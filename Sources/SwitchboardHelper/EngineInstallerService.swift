import Foundation
import SwitchboardAdapters
import SwitchboardCore

/// Actor inside `SwitchboardHelper` that executes automated local AI engine installs
/// (Homebrew formula/cask, `uv tool`, and guided shell setup) without `sudo`, streams
/// stdout/stderr into `EngineInstallJob.outputLog`, prevents duplicate concurrent installs
/// of the same engine, and refreshes `EngineRegistry.detectAll(includeTier3: true)` on completion.
public actor EngineInstallerService {
    private let registry: EngineRegistry
    private let commandRunner: any CommandRunnerProtocol
    private let homeDirectory: String

    private var jobs: [EngineInstallJob] = []
    private var activeEngineIDs: Set<EngineID> = []
    private let maxJobHistory = 40
    private let maxLogCharacters = 65_536

    public init(
        registry: EngineRegistry,
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.registry = registry
        self.commandRunner = commandRunner
        self.homeDirectory = homeDirectory
    }

    public func catalog() -> [EngineInstallSpec] {
        EngineInstallCatalog.allSpecs
    }

    public func listJobs() -> [EngineInstallJob] {
        jobs
    }

    /// Starts an asynchronous install job for `engineID` (or returns the active running job if already in flight).
    public func startInstall(engineID: EngineID) throws -> EngineInstallJob {
        guard let spec = EngineInstallCatalog.spec(for: engineID) else {
            throw SwitchboardError.invalidConfiguration("Unknown engine '\(engineID.rawValue)'")
        }

        // Prevent duplicate concurrent installs of the same engine.
        if activeEngineIDs.contains(engineID),
           let existing = jobs.first(where: { $0.engineID == engineID && $0.status.isActive }) {
            return existing
        }

        let invocation = try resolveInvocation(for: spec)
        let job = EngineInstallJob(
            engineID: engineID,
            status: .running,
            command: invocation.displayCommand,
            outputLog: "$ \(invocation.displayCommand)\n",
            startedAt: Date()
        )

        activeEngineIDs.insert(engineID)
        jobs.insert(job, at: 0)
        if jobs.count > maxJobHistory {
            jobs = Array(jobs.prefix(maxJobHistory))
        }

        let jobID = job.id
        let env = buildInstallEnvironment()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.executeJob(
                jobID: jobID,
                engineID: engineID,
                executable: invocation.executable,
                arguments: invocation.arguments,
                environment: env
            )
        }

        return job
    }

    // MARK: - Private Execution Helpers

    private struct ResolvedInvocation: Sendable {
        let executable: String
        let arguments: [String]
        let displayCommand: String
    }

    private func resolveInvocation(for spec: EngineInstallSpec) throws -> ResolvedInvocation {
        switch spec.installMethod {
        case .homebrewFormula(let formula):
            guard let brew = findExecutable(named: "brew", candidates: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) else {
                throw SwitchboardError.invalidConfiguration(
                    "Homebrew (`brew`) was not found at /opt/homebrew/bin/brew or /usr/local/bin/brew. Install Homebrew from https://brew.sh first."
                )
            }
            return ResolvedInvocation(
                executable: brew,
                arguments: ["install", formula],
                displayCommand: "brew install \(formula)"
            )

        case .homebrewCask(let cask):
            guard let brew = findExecutable(named: "brew", candidates: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) else {
                throw SwitchboardError.invalidConfiguration(
                    "Homebrew (`brew`) was not found at /opt/homebrew/bin/brew or /usr/local/bin/brew. Install Homebrew from https://brew.sh first."
                )
            }
            return ResolvedInvocation(
                executable: brew,
                arguments: ["install", "--cask", cask],
                displayCommand: "brew install --cask \(cask)"
            )

        case .uvTool(let package):
            guard let uv = findExecutable(
                named: "uv",
                candidates: [
                    "/opt/homebrew/bin/uv",
                    "\(homeDirectory)/.local/bin/uv",
                    "/usr/local/bin/uv",
                ]
            ) else {
                throw SwitchboardError.invalidConfiguration(
                    "`uv` was not found in /opt/homebrew/bin or ~/.local/bin. Install it with `brew install uv` first."
                )
            }
            return ResolvedInvocation(
                executable: uv,
                arguments: ["tool", "install", package],
                displayCommand: "uv tool install \(package)"
            )

        case .shellSetup(let command, _):
            return ResolvedInvocation(
                executable: "/bin/zsh",
                arguments: ["-c", command],
                displayCommand: command
            )

        case .manualDownload(_, let instructions):
            throw SwitchboardError.unsupportedOperation(
                engineID: spec.engineID,
                operation: "automated install (\(instructions))"
            )

        case .builtInMacOS:
            throw SwitchboardError.unsupportedOperation(
                engineID: spec.engineID,
                operation: "automated install (built into macOS)"
            )
        }
    }

    private func findExecutable(named name: String, candidates: [String]) -> String? {
        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func buildInstallEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let standardPath = "/opt/homebrew/bin:\(homeDirectory)/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(standardPath):\(existing)"
        } else {
            env["PATH"] = standardPath
        }
        env["HOME"] = homeDirectory
        env["NONINTERACTIVE"] = "1"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        env["CLICOLOR"] = "0"
        env["NO_COLOR"] = "1"
        return env
    }

    private func executeJob(
        jobID: String,
        engineID: EngineID,
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) async {
        do {
            let result: CommandOutput
            if commandRunner is SystemCommandRunner {
                result = try await runStreamingProcess(
                    jobID: jobID,
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    timeoutSeconds: 600
                )
            } else {
                result = try await commandRunner.run(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    currentDirectory: homeDirectory,
                    timeoutSeconds: 600
                )
                let combined = [result.stdout, result.stderr]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                if !combined.isEmpty {
                    appendLog(jobID: jobID, chunk: combined + "\n")
                }
            }

            if result.succeeded {
                appendLog(jobID: jobID, chunk: "\n[Switchboard] Install finished cleanly (exit 0). Refreshing engine detection…\n")
                _ = await registry.detectAll(includeTier3: true)
                finishJob(jobID: jobID, engineID: engineID, status: .succeeded, errorMessage: nil)
            } else {
                let detail = lastMeaningfulErrorLine(from: result.stderr.isEmpty ? result.stdout : result.stderr)
                    ?? "Installer exited with status \(result.exitCode)"
                appendLog(jobID: jobID, chunk: "\n[Switchboard] Install failed (exit \(result.exitCode)): \(detail)\n")
                _ = await registry.detectAll(includeTier3: true)
                finishJob(jobID: jobID, engineID: engineID, status: .failed, errorMessage: detail)
            }
        } catch {
            appendLog(jobID: jobID, chunk: "\n[Switchboard] Error: \(error.localizedDescription)\n")
            finishJob(jobID: jobID, engineID: engineID, status: .failed, errorMessage: error.localizedDescription)
        }
    }

    private func appendLog(jobID: String, chunk: String) {
        guard !chunk.isEmpty,
              let idx = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        var updated = jobs[idx].outputLog + chunk
        if updated.count > maxLogCharacters {
            updated = "…(truncated earlier output)…\n" + String(updated.suffix(maxLogCharacters))
        }
        jobs[idx].outputLog = updated
    }

    private func finishJob(
        jobID: String,
        engineID: EngineID,
        status: EngineInstallJobStatus,
        errorMessage: String?
    ) {
        activeEngineIDs.remove(engineID)
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[idx].status = status
        jobs[idx].finishedAt = Date()
        jobs[idx].errorMessage = errorMessage
    }

    private func lastMeaningfulErrorLine(from text: String) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.last
    }

    /// Streams stdout and stderr chunks concurrently into `jobs[jobID].outputLog` while the process runs,
    /// avoiding POSIX pipe deadlocks and giving the SwiftUI log drawer real-time updates.
    private func runStreamingProcess(
        jobID: String,
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeoutSeconds: Double
    ) async throws -> CommandOutput {
        let onChunk: @Sendable (String) -> Void = { [weak self] text in
            guard let self else { return }
            Task { await self.appendLog(jobID: jobID, chunk: text) }
        }
        let workingDir = self.homeDirectory

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = URL(fileURLWithPath: workingDir)

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutBox = StreamingDataBox()
            let stderrBox = StreamingDataBox()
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
                    if let text = String(data: chunk, encoding: .utf8), !text.isEmpty {
                        onChunk(text)
                    }
                }
            }

            drainGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { drainGroup.leave() }
                while true {
                    let chunk = stderrHandle.availableData
                    if chunk.isEmpty { break }
                    stderrBox.append(chunk)
                    if let text = String(data: chunk, encoding: .utf8), !text.isEmpty {
                        onChunk(text)
                    }
                }
            }

            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(1.0, timeoutSeconds) * 1_000_000_000))
                if process.isRunning {
                    onChunk("\n[Switchboard] Timed out after \(Int(timeoutSeconds))s — terminating installer process.\n")
                    process.terminate()
                }
            }

            process.terminationHandler = { proc in
                timeoutTask.cancel()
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
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
            } catch {
                timeoutTask.cancel()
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

private final class StreamingDataBox: @unchecked Sendable {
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
