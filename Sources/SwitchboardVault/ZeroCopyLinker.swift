import CryptoKit
import Darwin
import Foundation
import SwitchboardCore

/// Closure returning `true` when the given engine currently has ANY active process (daemon or API server).
public typealias EngineRunningChecker = @Sendable (EngineID) async -> Bool

/// Represents a deferred mutation queued when an engine is currently running and caller requested queueing.
public struct QueuedFileMutation: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let queuedAt: Date
    public let blockedEngineID: EngineID
    public let operation: UndoOperationType
    public let sourcePath: String
    public let destinationPath: String
    public let desiredModelName: String?

    public init(
        id: String = UUID().uuidString,
        queuedAt: Date = Date(),
        blockedEngineID: EngineID,
        operation: UndoOperationType,
        sourcePath: String,
        destinationPath: String,
        desiredModelName: String? = nil
    ) {
        self.id = id
        self.queuedAt = queuedAt
        self.blockedEngineID = blockedEngineID
        self.operation = operation
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.desiredModelName = desiredModelName
    }
}

/// Result of registering an existing GGUF into Ollama without re-pulling.
public struct OllamaRegistrationResult: Codable, Sendable, Hashable {
    public let batchID: String
    public let modelName: String
    public let blobPath: String
    public let manifestPath: String
    public let modelfilePath: String
    public let sha256: String
    public let strategyUsed: CloneStrategy
    public let bytesSavedByZeroCopy: UInt64

    public init(
        batchID: String,
        modelName: String,
        blobPath: String,
        manifestPath: String,
        modelfilePath: String,
        sha256: String,
        strategyUsed: CloneStrategy,
        bytesSavedByZeroCopy: UInt64
    ) {
        self.batchID = batchID
        self.modelName = modelName
        self.blobPath = blobPath
        self.manifestPath = manifestPath
        self.modelfilePath = modelfilePath
        self.sha256 = sha256
        self.strategyUsed = strategyUsed
        self.bytesSavedByZeroCopy = bytesSavedByZeroCopy
    }
}

/// Zero-copy file & directory sharing engine enforcing strict Switchboard safety invariants:
/// 1. Refuses (or queues) mutations when the target engine is running (`EngineRunningChecker`).
/// 2. Verifies all paths stay within `$HOME`, `/Volumes/*`, or user-approved folders, never touching protected paths.
/// 3. Records every mutation to SQLite `undo_journal` (`pending` -> `committed` / `failed`).
public actor ZeroCopyLinker: CloneLinkServiceProtocol {
    private let database: DatabaseManager
    private let hasher: any ModelHasherProtocol
    private let commandRunner: any CommandRunnerProtocol
    private let engineRunningChecker: EngineRunningChecker
    private let scannerConfig: VaultScannerConfiguration
    private let backupsDirectory: URL
    private var queuedMutations: [QueuedFileMutation] = []

    public init(
        database: DatabaseManager,
        hasher: any ModelHasherProtocol,
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        scannerConfig: VaultScannerConfiguration = VaultScannerConfiguration(),
        backupsDirectory: URL = SwitchboardPaths.live().backupsDirectory,
        engineRunningChecker: @escaping EngineRunningChecker
    ) {
        self.database = database
        self.hasher = hasher
        self.commandRunner = commandRunner
        self.scannerConfig = scannerConfig
        self.backupsDirectory = backupsDirectory
        self.engineRunningChecker = engineRunningChecker
    }

    /// Engines known to safely follow POSIX symlinks for model files/directories.
    public static func engineFollowsSymlinks(_ engineID: EngineID?) -> Bool {
        guard let engineID else { return true }
        switch engineID {
        case .ollama:
            // Ollama's content-addressed blob store should use APFS clones or hardlinks, never symlinks.
            return false
        case .lmStudio, .llamaCpp, .llamaCppHermes, .strata, .jan,
             .mlxLM, .oMLX, .vllmMLX, .rapidMLX, .swama, .huggingFaceCache:
            return true
        default:
            return false
        }
    }

    // MARK: - CloneLinkServiceProtocol

    public func preferredStrategy(from sourcePath: String, to destinationPath: String) async -> CloneStrategy {
        preferredStrategy(from: sourcePath, to: destinationPath, targetEngineID: nil)
    }

    public func preferredStrategy(
        from sourcePath: String,
        to destinationPath: String,
        targetEngineID: EngineID?
    ) -> CloneStrategy {
        if Self.supportsAPFSClone(from: sourcePath, to: destinationPath) {
            return .apfsClonefile
        }
        if Self.isSameVolume(pathA: sourcePath, pathB: destinationPath) && !Self.isDirectory(atPath: sourcePath) {
            return .hardlink
        }
        if Self.engineFollowsSymlinks(targetEngineID) {
            return .symlink
        }
        return .copy
    }

    public func cloneOrLink(
        from sourcePath: String,
        to destinationPath: String,
        strategy: CloneStrategy
    ) async throws {
        let approved = try await approvedUserRoots()
        try validatePathBoundary(sourcePath, approvedRoots: approved, allowProtected: true)
        try validatePathBoundary(destinationPath, approvedRoots: approved, allowProtected: false)
        try performRawCloneOrLink(from: sourcePath, to: destinationPath, strategy: strategy)
    }

    // MARK: - High-Level Journaled Sharing Operations

    /// Shares a GGUF file into a target engine path with full safety checks and SQLite undo journal logging.
    public func shareGGUF(
        from sourcePath: String,
        to destinationPath: String,
        targetEngineID: EngineID,
        sha256: String? = nil,
        batchID: String = UUID().uuidString,
        queueIfEngineRunning: Bool = false
    ) async throws -> ModelShareResult {
        try await enforceEngineNotRunning(
            engineID: targetEngineID,
            queueIfRunning: queueIfEngineRunning,
            operation: .clonefile,
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            desiredModelName: nil
        )

        let approved = try await approvedUserRoots()
        try validatePathBoundary(sourcePath, approvedRoots: approved, allowProtected: true)
        try validatePathBoundary(destinationPath, approvedRoots: approved, allowProtected: false)

        guard FileManager.default.fileExists(atPath: sourcePath) else {
            throw SwitchboardError.modelNotFound(sourcePath)
        }

        let strategy = preferredStrategy(from: sourcePath, to: destinationPath, targetEngineID: targetEngineID)
        let sizeBytes = VaultScanner.fileStat(atPath: sourcePath)?.sizeBytes ?? 0
        let operationType = Self.undoOperationType(for: strategy)

        var entry = UndoJournalEntry(
            batchID: batchID,
            operation: operationType,
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            backupPath: nil,
            sha256: sha256,
            bytesAffected: sizeBytes,
            status: .pending,
            metadataJSON: encodeMetadata([
                "target_engine": targetEngineID.rawValue,
                "strategy": strategy.rawValue,
            ])
        )
        try await database.recordUndoEntry(entry)

        do {
            try ensureParentDirectoryExists(for: destinationPath)
            try performRawCloneOrLink(from: sourcePath, to: destinationPath, strategy: strategy)
            entry.status = .committed
            try await database.recordUndoEntry(entry)
        } catch {
            entry.status = .failed
            entry.errorMessage = error.localizedDescription
            try? await database.recordUndoEntry(entry)
            throw error
        }

        let bytesSaved = strategy == .copy ? 0 : sizeBytes
        return ModelShareResult(
            batchID: batchID,
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            targetEngineID: targetEngineID,
            strategyUsed: strategy,
            targetModelID: URL(fileURLWithPath: destinationPath).deletingPathExtension().lastPathComponent,
            bytesSavedByZeroCopy: bytesSaved
        )
    }

    /// Registers an existing GGUF file with Ollama without re-pulling.
    /// Zero-copy clones/links the GGUF into `<ollamaRoot>/blobs/sha256-<hex>`, writes a valid Modelfile
    /// and OCI/Ollama manifest JSON, or invokes `ollama create` safely if `useOllamaCLI` is true.
    public func registerWithOllama(
        ggufPath: String,
        modelName: String,
        ollamaModelsRoot: URL? = nil,
        projectorPath: String? = nil,
        knownSHA256: String? = nil,
        useOllamaCLI: Bool = false,
        ollamaExecutablePath: String = "/opt/homebrew/bin/ollama",
        batchID: String = UUID().uuidString,
        queueIfEngineRunning: Bool = false
    ) async throws -> OllamaRegistrationResult {
        if !useOllamaCLI {
            // Direct blob/manifest mutation requires Ollama to be stopped.
            try await enforceEngineNotRunning(
                engineID: .ollama,
                queueIfRunning: queueIfEngineRunning,
                operation: .ollamaImport,
                sourcePath: ggufPath,
                destinationPath: ollamaModelsRoot?.path ?? scannerConfig.homeDirectory.appendingPathComponent(".ollama/models").path,
                desiredModelName: modelName
            )
        }

        let approved = try await approvedUserRoots()
        let rootURL = ollamaModelsRoot ?? VaultScanner(configuration: scannerConfig).resolveOllamaModelsRoot()
        try validatePathBoundary(ggufPath, approvedRoots: approved, allowProtected: true)
        try validatePathBoundary(rootURL.path, approvedRoots: approved, allowProtected: false)
        if let projectorPath {
            try validatePathBoundary(projectorPath, approvedRoots: approved, allowProtected: true)
        }

        guard FileManager.default.fileExists(atPath: ggufPath) else {
            throw SwitchboardError.modelNotFound(ggufPath)
        }

        let digestHex: String
        if let knownSHA256, knownSHA256.count == 64 {
            digestHex = knownSHA256.lowercased()
        } else {
            digestHex = try await hasher.sha256(forFileAt: ggufPath)
        }

        let sizeBytes = VaultScanner.fileStat(atPath: ggufPath)?.sizeBytes ?? 0
        let blobsDir = rootURL.appendingPathComponent("blobs", isDirectory: true)
        let blobURL = blobsDir.appendingPathComponent("sha256-\(digestHex)")

        let (namespace, name, tag) = Self.parseOllamaModelTag(modelName)
        let manifestURL = rootURL
            .appendingPathComponent("manifests/registry.ollama.ai", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(tag)

        let modelfileDir = rootURL.appendingPathComponent("switchboard-modelfiles", isDirectory: true)
        let safeFileName = "\(namespace)_\(name)_\(tag)".replacingOccurrences(of: "/", with: "_")
        let modelfileURL = modelfileDir.appendingPathComponent("\(safeFileName).Modelfile")

        // 1. Pre-populate Ollama blob via APFS clonefile (or hardlink) so zero extra disk is used!
        let strategy: CloneStrategy
        let alreadyExisted = FileManager.default.fileExists(atPath: blobURL.path)
        if alreadyExisted {
            strategy = .apfsClonefile
        } else {
            strategy = preferredStrategy(from: ggufPath, to: blobURL.path, targetEngineID: .ollama)
            var blobEntry = UndoJournalEntry(
                batchID: batchID,
                operation: .ollamaImport,
                sourcePath: ggufPath,
                destinationPath: blobURL.path,
                sha256: digestHex,
                bytesAffected: sizeBytes,
                status: .pending,
                metadataJSON: encodeMetadata([
                    "artifact": "ollama_blob",
                    "model_name": modelName,
                    "strategy": strategy.rawValue,
                ])
            )
            try await database.recordUndoEntry(blobEntry)
            do {
                try ensureParentDirectoryExists(for: blobURL.path)
                try performRawCloneOrLink(from: ggufPath, to: blobURL.path, strategy: strategy)
                blobEntry.status = .committed
                try await database.recordUndoEntry(blobEntry)
            } catch {
                blobEntry.status = .failed
                blobEntry.errorMessage = error.localizedDescription
                try? await database.recordUndoEntry(blobEntry)
                throw error
            }
        }

        // 2. Write Modelfile pointing at the blob.
        var modelfileLines = ["FROM \(blobURL.path)"]
        var projectorLayerJSON: [String: Any]?
        if let projectorPath, FileManager.default.fileExists(atPath: projectorPath) {
            let projDigest = try await hasher.sha256(forFileAt: projectorPath)
            let projBlobURL = blobsDir.appendingPathComponent("sha256-\(projDigest)")
            let projSourceSize = VaultScanner.fileStat(atPath: projectorPath)?.sizeBytes ?? 0
            if !FileManager.default.fileExists(atPath: projBlobURL.path) {
                let projStrategy = preferredStrategy(from: projectorPath, to: projBlobURL.path, targetEngineID: .ollama)
                var projEntry = UndoJournalEntry(
                    batchID: batchID,
                    operation: .ollamaImport,
                    sourcePath: projectorPath,
                    destinationPath: projBlobURL.path,
                    sha256: projDigest,
                    bytesAffected: projSourceSize,
                    status: .pending,
                    metadataJSON: encodeMetadata([
                        "artifact": "ollama_projector_blob",
                        "model_name": modelName,
                        "strategy": projStrategy.rawValue,
                    ])
                )
                try await database.recordUndoEntry(projEntry)
                do {
                    try ensureParentDirectoryExists(for: projBlobURL.path)
                    try performRawCloneOrLink(from: projectorPath, to: projBlobURL.path, strategy: projStrategy)
                    projEntry.status = .committed
                    try await database.recordUndoEntry(projEntry)
                } catch {
                    projEntry.status = .failed
                    projEntry.errorMessage = error.localizedDescription
                    try? await database.recordUndoEntry(projEntry)
                    throw error
                }
            }
            let projSize = VaultScanner.fileStat(atPath: projBlobURL.path)?.sizeBytes ?? projSourceSize
            projectorLayerJSON = [
                "mediaType": "application/vnd.ollama.image.projector",
                "digest": "sha256:\(projDigest)",
                "size": projSize,
            ]
            modelfileLines.append("ADAPTER \(projBlobURL.path)")
        }
        let modelfileContent = modelfileLines.joined(separator: "\n") + "\n"

        var modelfileEntry = UndoJournalEntry(
            batchID: batchID,
            operation: .ollamaImport,
            sourcePath: ggufPath,
            destinationPath: modelfileURL.path,
            sha256: digestHex,
            bytesAffected: UInt64(modelfileContent.utf8.count),
            status: .pending,
            metadataJSON: encodeMetadata(["artifact": "ollama_modelfile", "model_name": modelName])
        )
        try await database.recordUndoEntry(modelfileEntry)
        do {
            try ensureParentDirectoryExists(for: modelfileURL.path)
            try Data(modelfileContent.utf8).write(to: modelfileURL, options: .atomic)
            modelfileEntry.status = .committed
            try await database.recordUndoEntry(modelfileEntry)
        } catch {
            modelfileEntry.status = .failed
            modelfileEntry.errorMessage = error.localizedDescription
            try? await database.recordUndoEntry(modelfileEntry)
            throw error
        }

        if useOllamaCLI {
            let output = try await commandRunner.run(
                executable: ollamaExecutablePath,
                arguments: ["create", modelName, "-f", modelfileURL.path],
                environment: ["OLLAMA_MODELS": rootURL.path],
                currentDirectory: nil,
                timeoutSeconds: 300
            )
            guard output.succeeded else {
                throw SwitchboardError.commandFailed(
                    executable: ollamaExecutablePath,
                    exitCode: output.exitCode,
                    stderr: output.stderr
                )
            }
        } else {
            // 3. Write OCI config blob + Ollama manifest JSON directly (fast, deterministic, zero-copy).
            let ggufMeta = try? GGUFHeaderParser.parse(fileAt: blobURL.path)
            let configObj: [String: Any] = [
                "model_format": "gguf",
                "model_family": ggufMeta?.architecture ?? "llama",
                "model_families": [ggufMeta?.architecture ?? "llama"],
                "model_type": ggufMeta?.sizeLabel ?? "",
                "file_type": ggufMeta?.quantizationLabel ?? "",
                "architecture": "arm64",
                "os": "darwin",
                "rootfs": [
                    "type": "layers",
                    "diff_ids": ["sha256:\(digestHex)"],
                ],
            ]
            let configData = try JSONSerialization.data(withJSONObject: configObj, options: [.sortedKeys])
            let configDigest = Self.sha256Hex(of: configData)
            let configBlobURL = blobsDir.appendingPathComponent("sha256-\(configDigest)")

            var configEntry = UndoJournalEntry(
                batchID: batchID,
                operation: .ollamaImport,
                sourcePath: ggufPath,
                destinationPath: configBlobURL.path,
                sha256: configDigest,
                bytesAffected: UInt64(configData.count),
                status: .pending,
                metadataJSON: encodeMetadata(["artifact": "ollama_config_blob"])
            )
            try await database.recordUndoEntry(configEntry)
            do {
                try ensureParentDirectoryExists(for: configBlobURL.path)
                try configData.write(to: configBlobURL, options: .atomic)
                configEntry.status = .committed
                try await database.recordUndoEntry(configEntry)
            } catch {
                configEntry.status = .failed
                configEntry.errorMessage = error.localizedDescription
                try? await database.recordUndoEntry(configEntry)
                throw error
            }

            var layers: [[String: Any]] = [
                [
                    "mediaType": "application/vnd.ollama.image.model",
                    "digest": "sha256:\(digestHex)",
                    "size": sizeBytes,
                ],
            ]
            if let projectorLayerJSON {
                layers.append(projectorLayerJSON)
            }

            let manifestObj: [String: Any] = [
                "schemaVersion": 2,
                "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
                "config": [
                    "mediaType": "application/vnd.docker.container.image.v1+json",
                    "digest": "sha256:\(configDigest)",
                    "size": configData.count,
                ],
                "layers": layers,
                "runner": "llamacpp",
                "format": "gguf",
            ]
            let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted, .sortedKeys])

            var manifestEntry = UndoJournalEntry(
                batchID: batchID,
                operation: .ollamaImport,
                sourcePath: blobURL.path,
                destinationPath: manifestURL.path,
                sha256: digestHex,
                bytesAffected: UInt64(manifestData.count),
                status: .pending,
                metadataJSON: encodeMetadata(["artifact": "ollama_manifest", "model_name": modelName])
            )
            try await database.recordUndoEntry(manifestEntry)
            do {
                try ensureParentDirectoryExists(for: manifestURL.path)
                try manifestData.write(to: manifestURL, options: .atomic)
                manifestEntry.status = .committed
                try await database.recordUndoEntry(manifestEntry)
            } catch {
                manifestEntry.status = .failed
                manifestEntry.errorMessage = error.localizedDescription
                try? await database.recordUndoEntry(manifestEntry)
                throw error
            }
        }

        let bytesSaved = strategy == .copy ? 0 : sizeBytes
        return OllamaRegistrationResult(
            batchID: batchID,
            modelName: modelName,
            blobPath: blobURL.path,
            manifestPath: manifestURL.path,
            modelfilePath: modelfileURL.path,
            sha256: digestHex,
            strategyUsed: strategy,
            bytesSavedByZeroCopy: bytesSaved
        )
    }

    /// Shares an MLX model snapshot directory (e.g., from Hugging Face cache) into LM Studio's MLX
    /// directory or another MLX server folder using APFS clones. Resolves symlinks inside HF snapshots
    /// so every weight shard in the destination is a self-contained APFS zero-copy clone.
    public func shareMLXDirectory(
        from sourceDirPath: String,
        to destinationDirPath: String,
        targetEngineID: EngineID,
        batchID: String = UUID().uuidString,
        queueIfEngineRunning: Bool = false
    ) async throws -> ModelShareResult {
        try await enforceEngineNotRunning(
            engineID: targetEngineID,
            queueIfRunning: queueIfEngineRunning,
            operation: .clonefile,
            sourcePath: sourceDirPath,
            destinationPath: destinationDirPath,
            desiredModelName: nil
        )

        let approved = try await approvedUserRoots()
        try validatePathBoundary(sourceDirPath, approvedRoots: approved, allowProtected: true)
        try validatePathBoundary(destinationDirPath, approvedRoots: approved, allowProtected: false)

        let fm = FileManager.default
        guard Self.isDirectory(atPath: sourceDirPath) else {
            throw SwitchboardError.modelNotFound(sourceDirPath)
        }
        guard !fm.fileExists(atPath: destinationDirPath) else {
            throw SwitchboardError.invalidConfiguration("Destination directory already exists: \(destinationDirPath)")
        }

        let sourceURL = URL(fileURLWithPath: sourceDirPath, isDirectory: true)
        let destURL = URL(fileURLWithPath: destinationDirPath, isDirectory: true)

        let containsSymlinks = Self.directoryContainsSymlinks(at: sourceURL)
        let supportsClone = Self.supportsAPFSClone(from: sourceDirPath, to: destinationDirPath)
        let strategy: CloneStrategy = supportsClone
            ? .apfsClonefile
            : (Self.engineFollowsSymlinks(targetEngineID) ? .symlink : .copy)

        var totalBytes: UInt64 = 0
        var entry = UndoJournalEntry(
            batchID: batchID,
            operation: Self.undoOperationType(for: strategy),
            sourcePath: sourceDirPath,
            destinationPath: destinationDirPath,
            bytesAffected: 0,
            status: .pending,
            metadataJSON: encodeMetadata([
                "kind": "mlx_directory",
                "target_engine": targetEngineID.rawValue,
                "strategy": strategy.rawValue,
            ])
        )
        try await database.recordUndoEntry(entry)

        do {
            try ensureParentDirectoryExists(for: destinationDirPath)

            if strategy == .apfsClonefile && !containsSymlinks {
                // Single atomic APFS directory clonefile!
                try performRawCloneOrLink(from: sourceDirPath, to: destinationDirPath, strategy: .apfsClonefile)
                totalBytes = Self.directoryFileBytes(at: destURL)
            } else if strategy == .apfsClonefile {
                // HF cache snapshots contain relative symlinks into ../../blobs/<hash>.
                // Materialize directory structure and APFS-clone each resolved target file individually.
                try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                let items = Self.enumerateURLs(at: sourceURL)
                let srcPrefix = sourceURL.standardizedFileURL.path + "/"
                for itemURL in items {
                    let stdItem = itemURL.standardizedFileURL.path
                    guard stdItem.hasPrefix(srcPrefix) else { continue }
                    let relPath = String(stdItem.dropFirst(srcPrefix.count))
                    let targetItemURL = destURL.appendingPathComponent(relPath)

                    let resolved = itemURL.resolvingSymlinksInPath()
                    if Self.isDirectory(atPath: resolved.path) {
                        try fm.createDirectory(at: targetItemURL, withIntermediateDirectories: true)
                    } else {
                        try ensureParentDirectoryExists(for: targetItemURL.path)
                        let fileStrategy = preferredStrategy(
                            from: resolved.path,
                            to: targetItemURL.path,
                            targetEngineID: targetEngineID
                        )
                        try performRawCloneOrLink(from: resolved.path, to: targetItemURL.path, strategy: fileStrategy)
                        totalBytes += VaultScanner.fileStat(atPath: resolved.path)?.sizeBytes ?? 0
                    }
                }
            } else if strategy == .symlink {
                try fm.createSymbolicLink(atPath: destinationDirPath, withDestinationPath: sourceDirPath)
                totalBytes = Self.directoryFileBytes(at: sourceURL)
            } else {
                try fm.copyItem(at: sourceURL, to: destURL)
                totalBytes = Self.directoryFileBytes(at: destURL)
            }

            let committed = UndoJournalEntry(
                id: entry.id,
                batchID: batchID,
                timestamp: entry.timestamp,
                operation: entry.operation,
                sourcePath: sourceDirPath,
                destinationPath: destinationDirPath,
                backupPath: nil,
                sha256: nil,
                bytesAffected: totalBytes,
                status: .committed,
                errorMessage: nil,
                metadataJSON: entry.metadataJSON
            )
            try await database.recordUndoEntry(committed)
        } catch {
            entry.status = .failed
            entry.errorMessage = error.localizedDescription
            try? await database.recordUndoEntry(entry)
            throw error
        }

        let bytesSaved = strategy == .copy ? 0 : totalBytes
        return ModelShareResult(
            batchID: batchID,
            sourcePath: sourceDirPath,
            destinationPath: destinationDirPath,
            targetEngineID: targetEngineID,
            strategyUsed: strategy,
            targetModelID: destURL.lastPathComponent,
            bytesSavedByZeroCopy: bytesSaved
        )
    }

    // MARK: - Queued Mutations Accessors

    public func pendingQueuedMutations() -> [QueuedFileMutation] {
        queuedMutations
    }

    public func clearQueuedMutation(id: String) {
        queuedMutations.removeAll { $0.id == id }
    }

    // MARK: - Safety Guards

    public func enforceEngineNotRunning(
        engineID: EngineID?,
        queueIfRunning: Bool = false,
        operation: UndoOperationType = .clonefile,
        sourcePath: String = "",
        destinationPath: String = "",
        desiredModelName: String? = nil
    ) async throws {
        guard let engineID else { return }
        if await engineRunningChecker(engineID) {
            if queueIfRunning {
                queuedMutations.append(QueuedFileMutation(
                    blockedEngineID: engineID,
                    operation: operation,
                    sourcePath: sourcePath,
                    destinationPath: destinationPath,
                    desiredModelName: desiredModelName
                ))
            }
            throw SwitchboardError.engineBusyCannotMutateFiles(engineID)
        }
    }

    public func validatePathBoundary(
        _ path: String,
        approvedRoots: [String],
        allowProtected: Bool
    ) throws {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let scanner = VaultScanner(configuration: scannerConfig)

        if !allowProtected && Self.isProtectedPath(stdPath) {
            throw SwitchboardError.protectedPathViolation(
                path: stdPath,
                reason: "Path is inside a protected engine-internal bundled directory."
            )
        }

        guard scanner.isPathAllowedForScanning(stdPath, userAddedRoots: approvedRoots) else {
            throw SwitchboardError.protectedPathViolation(
                path: stdPath,
                reason: "Path is outside $HOME, /Volumes/*, and user-approved vault folders."
            )
        }
    }

    public static func isProtectedPath(_ path: String) -> Bool {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        return std.contains("/.internal/bundled-models/")
            || std.hasSuffix("/.internal/bundled-models")
            || std.hasPrefix("/System/")
            || std.hasPrefix("/Applications/")
    }

    private func approvedUserRoots() async throws -> [String] {
        let folders = try await database.fetchVaultFolders()
        return folders.map(\.path) + [backupsDirectory.standardizedFileURL.path]
    }

    // MARK: - Low-Level POSIX / APFS Primitives

    public func performRawCloneOrLink(
        from sourcePath: String,
        to destinationPath: String,
        strategy: CloneStrategy
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw SwitchboardError.modelNotFound(sourcePath)
        }
        try ensureParentDirectoryExists(for: destinationPath)

        switch strategy {
        case .apfsClonefile:
            let rc = Darwin.clonefile(sourcePath, destinationPath, 0)
            if rc != 0 {
                let err = errno
                throw SwitchboardError.internalError(
                    "APFS clonefile('\(sourcePath)' -> '\(destinationPath)') failed: \(String(cString: strerror(err))) (errno \(err))"
                )
            }
        case .hardlink:
            let rc = Darwin.link(sourcePath, destinationPath)
            if rc != 0 {
                let err = errno
                throw SwitchboardError.internalError(
                    "Hardlink('\(sourcePath)' -> '\(destinationPath)') failed: \(String(cString: strerror(err))) (errno \(err))"
                )
            }
        case .symlink:
            try fm.createSymbolicLink(atPath: destinationPath, withDestinationPath: sourcePath)
        case .copy:
            try fm.copyItem(atPath: sourcePath, toPath: destinationPath)
        }
    }

    /// Checks whether `sourcePath` and `destinationPath` reside on the same APFS volume.
    public static func supportsAPFSClone(from sourcePath: String, to destinationPath: String) -> Bool {
        guard isSameVolume(pathA: sourcePath, pathB: destinationPath) else {
            return false
        }
        return isAPFSVolume(forPath: sourcePath)
    }

    public static func isAPFSVolume(forPath path: String) -> Bool {
        let probePath = existingAncestorPath(for: path)
        var sfs = statfs()
        guard statfs(probePath, &sfs) == 0 else { return false }
        let fsType = withUnsafePointer(to: sfs.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { cStr in
                String(cString: cStr)
            }
        }
        return fsType.lowercased() == "apfs"
    }

    public static func isSameVolume(pathA: String, pathB: String) -> Bool {
        let probeA = existingAncestorPath(for: pathA)
        let probeB = existingAncestorPath(for: pathB)
        var statA = stat()
        var statB = stat()
        guard stat(probeA, &statA) == 0, stat(probeB, &statB) == 0 else {
            return false
        }
        return statA.st_dev == statB.st_dev
    }

    /// Returns the physical block-device byte offset of the first data extent of a file (`F_LOG2PHYS_EXT`).
    /// On APFS, a `clonefile` pair shares the exact same physical `l2p_devoffset` while having distinct `st_ino` inodes.
    public static func physicalExtentOffset(atPath path: String) -> Int64? {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var l2p = log2phys(l2p_flags: 0, l2p_contigbytes: 4096, l2p_devoffset: 0)
        let rc = Darwin.fcntl(fd, F_LOG2PHYS_EXT, &l2p)
        guard rc == 0 else { return nil }
        return l2p.l2p_devoffset
    }

    /// Returns true if two files on disk map to the exact same physical APFS/disk extent offset.
    public static func sharesPhysicalExtents(pathA: String, pathB: String) -> Bool {
        guard let offA = physicalExtentOffset(atPath: pathA),
              let offB = physicalExtentOffset(atPath: pathB) else {
            return false
        }
        return offA == offB && offA != 0
    }

    /// Returns `st_blocks` (512-byte sectors) and inode (`st_ino`) for a file on disk.
    public static func fileBlockStats(atPath path: String) -> (inode: UInt64, blocks512: Int64, bytes: UInt64)? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return (UInt64(st.st_ino), st.st_blocks, UInt64(max(0, st.st_size)))
    }

    // MARK: - Private Helpers

    private static func existingAncestorPath(for path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return url.path
    }

    private static func isDirectory(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func enumerateURLs(at url: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return []
        }
        var results: [URL] = []
        for case let item as URL in enumerator {
            results.append(item)
        }
        return results
    }

    private static func directoryContainsSymlinks(at url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isSymbolicLinkKey]
        ) else {
            return false
        }
        for case let item as URL in enumerator {
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return true
            }
        }
        return false
    }

    private static func directoryFileBytes(at url: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let item as URL in enumerator {
            if let stat = VaultScanner.fileStat(atPath: item.path) {
                total += stat.sizeBytes
            }
        }
        return total
    }

    private func ensureParentDirectoryExists(for path: String) throws {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    private static func undoOperationType(for strategy: CloneStrategy) -> UndoOperationType {
        switch strategy {
        case .apfsClonefile: return .clonefile
        case .hardlink: return .hardlink
        case .symlink: return .symlink
        case .copy: return .clonefile
        }
    }

    private static func parseOllamaModelTag(_ raw: String) -> (namespace: String, name: String, tag: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameAndTag = trimmed.split(separator: ":", maxSplits: 1).map(String.init)
        let fullName = nameAndTag.first ?? "custom"
        let tag = nameAndTag.count > 1 && !nameAndTag[1].isEmpty ? nameAndTag[1] : "latest"

        let parts = fullName.split(separator: "/").map(String.init)
        if parts.count >= 2 {
            return (parts[0], parts[1], tag)
        }
        return ("library", fullName, tag)
    }

    private static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func encodeMetadata(_ dict: [String: String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
