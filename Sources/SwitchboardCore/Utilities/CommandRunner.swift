import Foundation

/// Output captured from a subprocess invocation.
public struct CommandOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { exitCode == 0 }
}

/// Injectable, non-shell subprocess runner so adapters and vault services
/// can be deterministically unit-tested against captured CLI fixtures.
public protocol CommandRunnerProtocol: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        currentDirectory: String?,
        timeoutSeconds: Double?
    ) async throws -> CommandOutput
}

public extension CommandRunnerProtocol {
    func run(
        executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectory: String? = nil,
        timeoutSeconds: Double? = 30
    ) async throws -> CommandOutput {
        try await run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            currentDirectory: currentDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Default `Process`-based command runner that executes binaries directly (never via `/bin/sh -c`)
/// and drains stdout/stderr pipes concurrently while running to prevent POSIX pipe-buffer deadlocks.
public struct SystemCommandRunner: CommandRunnerProtocol, Sendable {
    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        currentDirectory: String?,
        timeoutSeconds: Double?
    ) async throws -> CommandOutput {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            if let environment {
                var merged = ProcessInfo.processInfo.environment
                for (k, v) in environment {
                    merged[k] = v
                }
                process.environment = merged
            }
            if let currentDirectory {
                process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
            }

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutBox = LockedDataBox()
            let stderrBox = LockedDataBox()
            let drainGroup = DispatchGroup()

            let stdoutHandle = stdoutPipe.fileHandleForReading
            let stderrHandle = stderrPipe.fileHandleForReading

            drainGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { drainGroup.leave() }
                while true {
                    let chunk = stdoutHandle.availableData
                    if chunk.isEmpty { break }
                    stdoutBox.append(chunk)
                }
            }

            drainGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { drainGroup.leave() }
                while true {
                    let chunk = stderrHandle.availableData
                    if chunk.isEmpty { break }
                    stderrBox.append(chunk)
                }
            }

            let timeoutTask: Task<Void, Never>? = timeoutSeconds.map { seconds in
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
                    if process.isRunning {
                        process.terminate()
                    }
                }
            }

            process.terminationHandler = { proc in
                timeoutTask?.cancel()
                drainGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    let outStr = String(data: stdoutBox.snapshot(), encoding: .utf8) ?? ""
                    let errStr = String(data: stderrBox.snapshot(), encoding: .utf8) ?? ""
                    continuation.resume(returning: CommandOutput(
                        exitCode: proc.terminationStatus,
                        stdout: outStr,
                        stderr: errStr
                    ))
                }
            }

            do {
                try process.run()
                // Close parent's write ends so EOF is delivered cleanly when child exits
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
            } catch {
                timeoutTask?.cancel()
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                continuation.resume(throwing: SwitchboardError.commandFailed(
                    executable: executable,
                    exitCode: -1,
                    stderr: error.localizedDescription
                ))
            }
        }
    }
}
