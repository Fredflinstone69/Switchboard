import Darwin
import Foundation
import SwitchboardCore

/// Supported cross-format model conversion pipelines.
public enum ConversionKind: String, Codable, Sendable, Hashable, CaseIterable {
    /// Convert a Hugging Face / GGUF model to Apple Silicon MLX format (`mlx_lm.convert`).
    case ggufToMLX
    /// Convert an MLX / Hugging Face safetensors directory to GGUF (`convert_hf_to_gguf.py` + optional `llama-quantize`).
    case mlxToGGUF
    /// Re-quantize an existing GGUF file (`llama-quantize`).
    case quantizeGGUF
    /// Pack a GGUF / safetensors model into a Strata native pack (`strata`).
    case toStrataPack
}

public enum ConversionJobStatus: Codable, Sendable, Hashable {
    case queued
    case running
    case completed
    case cancelled
    case failed(String)

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed: return true
        case .queued, .running: return false
        }
    }
}

/// Request specifying a cross-format conversion job.
public struct ConversionRequest: Codable, Sendable, Hashable {
    public let kind: ConversionKind
    public let sourcePath: String
    public let destinationPath: String
    public let targetQuantization: String?
    public let qBits: Int?
    public let qGroupSize: Int?

    public init(
        kind: ConversionKind,
        sourcePath: String,
        destinationPath: String,
        targetQuantization: String? = nil,
        qBits: Int? = nil,
        qGroupSize: Int? = nil
    ) {
        self.kind = kind
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.targetQuantization = targetQuantization
        self.qBits = qBits
        self.qGroupSize = qGroupSize
    }
}

/// Pre-flight time and disk space estimate produced before starting a conversion job.
public struct ConversionEstimate: Codable, Sendable, Hashable {
    public let inputBytes: UInt64
    public let estimatedOutputBytes: UInt64
    public let requiredFreeBytes: UInt64
    public let availableFreeBytes: UInt64
    public let hasSufficientDiskSpace: Bool
    public let estimatedDurationSeconds: Double

    public init(
        inputBytes: UInt64,
        estimatedOutputBytes: UInt64,
        requiredFreeBytes: UInt64,
        availableFreeBytes: UInt64,
        hasSufficientDiskSpace: Bool,
        estimatedDurationSeconds: Double
    ) {
        self.inputBytes = inputBytes
        self.estimatedOutputBytes = estimatedOutputBytes
        self.requiredFreeBytes = requiredFreeBytes
        self.availableFreeBytes = availableFreeBytes
        self.hasSufficientDiskSpace = hasSufficientDiskSpace
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }
}

/// Tool executable paths discovered at runtime (injectable for deterministic testing).
public struct ConversionToolPaths: Sendable {
    public let mlxConvertExecutable: String
    public let llamaQuantizeExecutable: String
    public let convertHFToGGUFExecutable: String
    public let strataExecutable: String

    public init(
        mlxConvertExecutable: String = "/opt/homebrew/bin/mlx_lm.convert",
        llamaQuantizeExecutable: String = "/opt/homebrew/bin/llama-quantize",
        convertHFToGGUFExecutable: String = "/opt/homebrew/bin/convert_hf_to_gguf.py",
        strataExecutable: String = "/Applications/Strata.app/Contents/Resources/control/bin/strata"
    ) {
        self.mlxConvertExecutable = mlxConvertExecutable
        self.llamaQuantizeExecutable = llamaQuantizeExecutable
        self.convertHFToGGUFExecutable = convertHFToGGUFExecutable
        self.strataExecutable = strataExecutable
    }

    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> ConversionToolPaths {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let searchDirs = [
            "\(home)/.local/bin",
            "\(home)/.local/share/switchboard-tools/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/Applications/Strata.app/Contents/Resources/control/bin",
        ] + (environment["PATH"]?.split(separator: ":").map(String.init) ?? [])

        func find(_ names: [String], fallback: String) -> String {
            for dir in searchDirs {
                for name in names {
                    let candidate = "\(dir)/\(name)"
                    if fm.isExecutableFile(atPath: candidate) {
                        return candidate
                    }
                }
            }
            return fallback
        }

        return ConversionToolPaths(
            mlxConvertExecutable: find(["mlx_lm.convert"], fallback: "/opt/homebrew/bin/mlx_lm.convert"),
            llamaQuantizeExecutable: find(["llama-quantize"], fallback: "/opt/homebrew/bin/llama-quantize"),
            convertHFToGGUFExecutable: find(["convert_hf_to_gguf.py", "llama-convert-hf-to-gguf"], fallback: "/opt/homebrew/bin/convert_hf_to_gguf.py"),
            strataExecutable: find(["strata"], fallback: "/Applications/Strata.app/Contents/Resources/control/bin/strata")
        )
    }
}

/// Snapshot of a queued, active, or completed conversion job.
public struct ConversionJob: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let request: ConversionRequest
    public let estimate: ConversionEstimate
    public var status: ConversionJobStatus
    public var progress: Double
    public let createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var logExcerpt: String?

    public init(
        id: String = UUID().uuidString,
        request: ConversionRequest,
        estimate: ConversionEstimate,
        status: ConversionJobStatus = .queued,
        progress: Double = 0,
        createdAt: Date = Date(),
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        logExcerpt: String? = nil
    ) {
        self.id = id
        self.request = request
        self.estimate = estimate
        self.status = status
        self.progress = progress
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.logExcerpt = logExcerpt
    }
}

public typealias FreeDiskSpaceProvider = @Sendable (String) -> UInt64

/// Actor-based sequential FIFO conversion job queue for cross-format conversions
/// (`GGUF <-> MLX` via `mlx_lm.convert` / `llama-quantize`, `-> Strata pack`).
/// Always verifies estimated time and available disk space before accepting or running jobs.
public actor ConversionJobQueue {
    private let commandRunner: any CommandRunnerProtocol
    private let toolPaths: ConversionToolPaths
    private let freeSpaceProvider: FreeDiskSpaceProvider

    private var jobs: [String: ConversionJob] = [:]
    private var orderedIDs: [String] = []
    private var pendingQueue: [String] = []
    private var workerTask: Task<Void, Never>?

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        toolPaths: ConversionToolPaths = .detect(),
        freeSpaceProvider: @escaping FreeDiskSpaceProvider = ConversionJobQueue.systemAvailableBytes(forPath:)
    ) {
        self.commandRunner = commandRunner
        self.toolPaths = toolPaths
        self.freeSpaceProvider = freeSpaceProvider
    }

    // MARK: - Pre-Flight Estimation & Disk Space Check

    /// Computes estimated output size, required free disk space (with headroom), and duration for a conversion request.
    public func estimate(_ request: ConversionRequest) throws -> ConversionEstimate {
        let fm = FileManager.default
        guard fm.fileExists(atPath: request.sourcePath) else {
            throw SwitchboardError.modelNotFound(request.sourcePath)
        }

        let inputBytes = Self.itemSizeBytes(atPath: request.sourcePath)
        let (outputMultiplier, scratchMultiplier, mbPerSecond): (Double, Double, Double)
        switch request.kind {
        case .ggufToMLX:
            let bits = Double(request.qBits ?? 4)
            outputMultiplier = max(0.45, min(1.8, bits / 4.5))
            scratchMultiplier = 0.25
            mbPerSecond = 85.0
        case .mlxToGGUF:
            let targetQ = request.targetQuantization?.uppercased() ?? "Q4_K_M"
            outputMultiplier = targetQ.contains("F16") ? 2.0 : 1.05
            scratchMultiplier = 0.5
            mbPerSecond = 70.0
        case .quantizeGGUF:
            outputMultiplier = Self.quantizeSizeMultiplier(for: request.targetQuantization)
            scratchMultiplier = 0.15
            mbPerSecond = 140.0
        case .toStrataPack:
            outputMultiplier = 1.05
            scratchMultiplier = 0.25
            mbPerSecond = 95.0
        }

        let estOutput = max(UInt64(4096), UInt64(Double(inputBytes) * outputMultiplier))
        let headroom = max(UInt64(16 * 1024 * 1024), UInt64(Double(inputBytes) * scratchMultiplier))
        let requiredFree = estOutput + headroom

        let destParent = URL(fileURLWithPath: request.destinationPath).deletingLastPathComponent().path
        let available = freeSpaceProvider(destParent)
        let inputMB = max(1.0, Double(inputBytes) / (1024.0 * 1024.0))
        let estSeconds = max(1.0, (inputMB / mbPerSecond).rounded())

        return ConversionEstimate(
            inputBytes: inputBytes,
            estimatedOutputBytes: estOutput,
            requiredFreeBytes: requiredFree,
            availableFreeBytes: available,
            hasSufficientDiskSpace: available >= requiredFree,
            estimatedDurationSeconds: estSeconds
        )
    }

    // MARK: - Queue Operations

    /// Validates disk space, enqueues a conversion job, and starts sequential queue processing.
    public func enqueue(_ request: ConversionRequest, autoStart: Bool = true) throws -> ConversionJob {
        let est = try estimate(request)
        guard est.hasSufficientDiskSpace else {
            let needMiB = est.requiredFreeBytes / (1024 * 1024)
            let availMiB = est.availableFreeBytes / (1024 * 1024)
            throw SwitchboardError.invalidConfiguration(
                "Insufficient free disk space for \(request.kind.rawValue): need ~\(needMiB) MiB, only \(availMiB) MiB available."
            )
        }

        let job = ConversionJob(request: request, estimate: est, status: .queued)
        jobs[job.id] = job
        orderedIDs.append(job.id)
        pendingQueue.append(job.id)

        if autoStart {
            ensureWorkerRunning()
        }
        return job
    }

    /// Cancels a queued job (has no effect on already terminal jobs).
    public func cancel(jobID: String) {
        guard var job = jobs[jobID], !job.status.isTerminal else { return }
        job.status = .cancelled
        job.finishedAt = Date()
        jobs[jobID] = job
        pendingQueue.removeAll { $0 == jobID }
    }

    public func job(id: String) -> ConversionJob? {
        jobs[id]
    }

    public func allJobs() -> [ConversionJob] {
        orderedIDs.compactMap { jobs[$0] }
    }

    /// Runs the next queued job immediately (useful for deterministic unit tests and manual draining).
    @discardableResult
    public func processNextJob() async -> ConversionJob? {
        while !pendingQueue.isEmpty {
            let nextID = pendingQueue.removeFirst()
            guard var job = jobs[nextID] else { continue }
            if job.status == .cancelled { continue }

            job.status = .running
            job.startedAt = Date()
            job.progress = 0.1
            jobs[nextID] = job

            do {
                // Re-check free disk space right before execution.
                let freshEstimate = try estimate(job.request)
                guard freshEstimate.hasSufficientDiskSpace else {
                    throw SwitchboardError.invalidConfiguration(
                        "Insufficient free disk space when starting job \(job.id)."
                    )
                }

                let output = try await runConversion(job.request)
                job.progress = 1.0
                job.status = .completed
                job.finishedAt = Date()
                let snippet = String((output.stdout.isEmpty ? output.stderr : output.stdout).prefix(500))
                job.logExcerpt = snippet.isEmpty ? nil : snippet
                jobs[nextID] = job
                return job
            } catch {
                job.status = .failed(error.localizedDescription)
                job.finishedAt = Date()
                job.logExcerpt = error.localizedDescription
                jobs[nextID] = job
                return job
            }
        }
        return nil
    }

    /// Waits until a specific job reaches a terminal state (`.completed`, `.failed`, `.cancelled`).
    public func waitForJob(id: String, timeoutSeconds: Double = 30) async -> ConversionJob? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let current = jobs[id], current.status.isTerminal {
                return current
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return jobs[id]
    }

    // MARK: - Execution Pipelines

    private func ensureWorkerRunning() {
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            guard let self else { return }
            while await self.hasPendingWork() {
                _ = await self.processNextJob()
            }
            await self.clearWorkerTask()
        }
    }

    private func hasPendingWork() -> Bool {
        !pendingQueue.isEmpty
    }

    private func clearWorkerTask() {
        workerTask = nil
    }

    private func runConversion(_ request: ConversionRequest) async throws -> CommandOutput {
        let destParent = URL(fileURLWithPath: request.destinationPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: destParent, withIntermediateDirectories: true)

        switch request.kind {
        case .ggufToMLX:
            var args = [
                "--hf-path", request.sourcePath,
                "--mlx-path", request.destinationPath,
            ]
            if let qBits = request.qBits {
                args.append(contentsOf: ["-q", "--q-bits", "\(qBits)"])
                if let groupSize = request.qGroupSize {
                    args.append(contentsOf: ["--q-group-size", "\(groupSize)"])
                }
            }
            let out = try await commandRunner.run(
                executable: toolPaths.mlxConvertExecutable,
                arguments: args,
                environment: nil,
                currentDirectory: nil,
                timeoutSeconds: 3600
            )
            guard out.succeeded else {
                throw SwitchboardError.commandFailed(
                    executable: toolPaths.mlxConvertExecutable,
                    exitCode: out.exitCode,
                    stderr: out.stderr
                )
            }
            return out

        case .quantizeGGUF:
            let quant = request.targetQuantization ?? "Q4_K_M"
            let out = try await commandRunner.run(
                executable: toolPaths.llamaQuantizeExecutable,
                arguments: [request.sourcePath, request.destinationPath, quant],
                environment: nil,
                currentDirectory: nil,
                timeoutSeconds: 3600
            )
            guard out.succeeded else {
                throw SwitchboardError.commandFailed(
                    executable: toolPaths.llamaQuantizeExecutable,
                    exitCode: out.exitCode,
                    stderr: out.stderr
                )
            }
            return out

        case .mlxToGGUF:
            let quant = request.targetQuantization
            let needsQuantize = quant != nil && quant?.uppercased() != "F16" && quant?.uppercased() != "BF16"
            let intermediatePath = needsQuantize
                ? request.destinationPath + ".f16.gguf"
                : request.destinationPath

            let convOut = try await commandRunner.run(
                executable: toolPaths.convertHFToGGUFExecutable,
                arguments: [request.sourcePath, "--outfile", intermediatePath, "--outtype", "f16"],
                environment: nil,
                currentDirectory: nil,
                timeoutSeconds: 3600
            )
            guard convOut.succeeded else {
                throw SwitchboardError.commandFailed(
                    executable: toolPaths.convertHFToGGUFExecutable,
                    exitCode: convOut.exitCode,
                    stderr: convOut.stderr
                )
            }

            if needsQuantize, let targetQ = quant {
                defer { try? FileManager.default.removeItem(atPath: intermediatePath) }
                let qOut = try await commandRunner.run(
                    executable: toolPaths.llamaQuantizeExecutable,
                    arguments: [intermediatePath, request.destinationPath, targetQ],
                    environment: nil,
                    currentDirectory: nil,
                    timeoutSeconds: 3600
                )
                guard qOut.succeeded else {
                    throw SwitchboardError.commandFailed(
                        executable: toolPaths.llamaQuantizeExecutable,
                        exitCode: qOut.exitCode,
                        stderr: qOut.stderr
                    )
                }
                return qOut
            }
            return convOut

        case .toStrataPack:
            var args = ["pack", request.sourcePath, "--output", request.destinationPath]
            if let quant = request.targetQuantization {
                args.append(contentsOf: ["--quant", quant])
            }
            let out = try await commandRunner.run(
                executable: toolPaths.strataExecutable,
                arguments: args,
                environment: nil,
                currentDirectory: nil,
                timeoutSeconds: 3600
            )
            guard out.succeeded else {
                throw SwitchboardError.commandFailed(
                    executable: toolPaths.strataExecutable,
                    exitCode: out.exitCode,
                    stderr: out.stderr
                )
            }
            return out
        }
    }

    // MARK: - Disk Space & Sizing Helpers

    public static func systemAvailableBytes(forPath path: String) -> UInt64 {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage,
           important > 0 {
            return UInt64(important)
        }
        if let attrs = try? fm.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.uint64Value
        }
        return 0
    }

    private static func itemSizeBytes(atPath path: String) -> UInt64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return VaultScanner.fileStat(atPath: path)?.sizeBytes ?? 0
        }
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let stat = VaultScanner.fileStat(atPath: fileURL.resolvingSymlinksInPath().path) {
                total += stat.sizeBytes
            }
        }
        return total
    }

    private static func quantizeSizeMultiplier(for quant: String?) -> Double {
        guard let q = quant?.uppercased() else { return 0.55 }
        if q.contains("Q2") || q.contains("IQ2") { return 0.35 }
        if q.contains("Q3") || q.contains("IQ3") { return 0.45 }
        if q.contains("Q4") || q.contains("IQ4") { return 0.55 }
        if q.contains("Q5") { return 0.65 }
        if q.contains("Q6") { return 0.75 }
        if q.contains("Q8") { return 0.90 }
        return 1.0
    }
}
