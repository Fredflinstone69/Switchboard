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

/// Default `Process`-based command runner that executes binaries directly (never via `/bin/sh -c`).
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
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(data: outData, encoding: .utf8) ?? ""
                let errStr = String(data: errData, encoding: .utf8) ?? ""
                continuation.resume(returning: CommandOutput(
                    exitCode: proc.terminationStatus,
                    stdout: outStr,
                    stderr: errStr
                ))
            }

            do {
                try process.run()
            } catch {
                timeoutTask?.cancel()
                continuation.resume(throwing: SwitchboardError.commandFailed(
                    executable: executable,
                    exitCode: -1,
                    stderr: error.localizedDescription
                ))
            }
        }
    }
}
