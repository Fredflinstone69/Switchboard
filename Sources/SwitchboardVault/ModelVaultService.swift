import Foundation
import SwitchboardCore

/// Top-level `ModelVaultProtocol` coordinator in `SwitchboardVault`.
/// Coordinates `VaultScanner`, `BackgroundHasher`, `ZeroCopyLinker`, `ReclaimDiskService`,
/// and `ConversionJobQueue` while strictly enforcing all Switchboard safety invariants.
public actor ModelVaultService: ModelVaultProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let scanner: VaultScanner
    private let hasher: BackgroundHasher
    private let linker: ZeroCopyLinker
    private let reclaimService: ReclaimDiskService
    private let conversionQueue: ConversionJobQueue
    private let hashOnScan: Bool

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        scannerConfiguration: VaultScannerConfiguration = VaultScannerConfiguration(),
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        backupsDirectory: URL = SwitchboardPaths.live().backupsDirectory,
        engineRunningChecker: EngineRunningChecker? = nil,
        hashOnScan: Bool = true,
        trustOllamaBlobFilenames: Bool = true,
        conversionToolPaths: ConversionToolPaths = .detect(),
        freeSpaceProvider: @escaping FreeDiskSpaceProvider = ConversionJobQueue.systemAvailableBytes(forPath:)
    ) {
        self.database = database
        self.registry = registry
        self.hashOnScan = hashOnScan

        let resolvedChecker: EngineRunningChecker = engineRunningChecker ?? { engineID in
            guard let adapter = await registry.adapter(for: engineID) else {
                return false
            }
            return !(await adapter.canMutateFilesSafely())
        }

        let scanner = VaultScanner(configuration: scannerConfiguration)
        let hasher = BackgroundHasher(
            database: database,
            trustOllamaBlobFilenames: trustOllamaBlobFilenames
        )
        let linker = ZeroCopyLinker(
            database: database,
            hasher: hasher,
            commandRunner: commandRunner,
            scannerConfig: scannerConfiguration,
            backupsDirectory: backupsDirectory,
            engineRunningChecker: resolvedChecker
        )
        let reclaimService = ReclaimDiskService(
            database: database,
            hasher: hasher,
            linker: linker,
            backupsDirectory: backupsDirectory,
            engineRunningChecker: resolvedChecker
        )
        let conversionQueue = ConversionJobQueue(
            commandRunner: commandRunner,
            toolPaths: conversionToolPaths,
            freeSpaceProvider: freeSpaceProvider
        )

        self.scanner = scanner
        self.hasher = hasher
        self.linker = linker
        self.reclaimService = reclaimService
        self.conversionQueue = conversionQueue
    }

    // MARK: - Scanning & Inventory

    public func scanAll() async throws -> VaultScanReport {
        let startTime = Date()

        // 1. Merge discovered default engine folders with persisted user folders (reusing IDs by path).
        let existingFolders = try await database.fetchVaultFolders()
        var foldersByPath: [String: VaultFolder] = [:]
        for folder in existingFolders {
            let std = URL(fileURLWithPath: folder.path).standardizedFileURL.path
            foldersByPath[std] = folder
        }

        for discovered in scanner.discoverDefaultFolders() {
            let std = URL(fileURLWithPath: discovered.path).standardizedFileURL.path
            if foldersByPath[std] == nil {
                try await database.upsertVaultFolder(discovered)
                foldersByPath[std] = discovered
            }
        }

        let allFolders = Array(foldersByPath.values).sorted { $0.path < $1.path }
        let rawOutput = scanner.scan(folders: allFolders)

        // Build lookup of existing locations by path so we preserve IDs and avoid UNIQUE path collisions.
        let priorDetails = try await database.fetchAllAssetsWithLocations()
        var existingLocationByPath: [String: ModelLocation] = [:]
        for detail in priorDetails {
            for loc in detail.locations {
                existingLocationByPath[loc.path] = loc
            }
        }

        var pendingHashCount = 0
        var seenPaths = Set<String>()
        var warnings = rawOutput.warnings

        for item in rawOutput.items {
            seenPaths.insert(item.path)

            var resolvedSHA: String? = item.knownSHA256
            if resolvedSHA == nil && item.format == .gguf {
                if hashOnScan {
                    do {
                        resolvedSHA = try await hasher.sha256(forFileAt: item.path)
                    } catch {
                        pendingHashCount += 1
                        warnings.append("Failed to hash '\(item.path)': \(error.localizedDescription)")
                    }
                } else {
                    pendingHashCount += 1
                }
            }

            // Resolve or create deduplicated ModelAsset (reusing ID for matching sha256 or existing location).
            let assetID: String
            let createdAt: Date
            if let sha = resolvedSHA, let existingAsset = try await database.fetchAsset(sha256: sha) {
                assetID = existingAsset.id
                createdAt = existingAsset.createdAt
            } else if let priorLoc = existingLocationByPath[item.path],
                      let priorAsset = try await database.fetchAsset(id: priorLoc.assetID) {
                assetID = priorAsset.id
                createdAt = priorAsset.createdAt
            } else {
                assetID = UUID().uuidString
                createdAt = Date()
            }

            let metaJSON = Self.encodeAssetMetadata(item)
            let asset = ModelAsset(
                id: assetID,
                sha256: resolvedSHA,
                displayName: item.displayName,
                format: item.format,
                quantization: item.ggufMetadata?.quantizationLabel ?? item.metadataSummary["quantization"],
                parameterCountBillions: item.ggufMetadata?.parameterCountBillions,
                contextLength: item.ggufMetadata?.contextLength
                    ?? item.metadataSummary["context_length"].flatMap(Int.init),
                sizeBytes: item.sizeBytes,
                cloneability: item.cloneability,
                metadataJSON: metaJSON,
                createdAt: createdAt,
                updatedAt: Date()
            )
            try await database.upsertAsset(asset)

            let existingLoc = existingLocationByPath[item.path]
            let location = ModelLocation(
                id: existingLoc?.id ?? UUID().uuidString,
                assetID: assetID,
                engineID: item.engineID,
                sourceKind: item.sourceKind,
                path: item.path,
                manifestPath: item.manifestPath,
                sizeBytes: item.sizeBytes,
                inode: item.inode,
                volumeUUID: item.volumeUUID,
                isPrimary: existingLoc?.isPrimary ?? (item.sourceKind == .ollama || item.isProtected),
                isCloneOrLink: existingLoc?.isCloneOrLink ?? false,
                cloneStrategy: existingLoc?.cloneStrategy,
                isProtected: item.isProtected,
                fileMtime: item.fileMtime,
                lastSeenAt: Date()
            )
            try await database.upsertLocation(location)
            existingLocationByPath[item.path] = location
        }

        // Update lastScannedAt on scanned folders.
        let now = Date()
        for var folder in rawOutput.scannedFolders {
            folder.lastScannedAt = now
            try await database.upsertVaultFolder(folder)
        }

        // Prune stale locations inside scanned roots that no longer exist on disk.
        let scannedPrefixes = rawOutput.scannedFolders.map {
            URL(fileURLWithPath: $0.path).standardizedFileURL.path
        }
        for (oldPath, _) in existingLocationByPath where !seenPaths.contains(oldPath) {
            let underScannedRoot = scannedPrefixes.contains { prefix in
                oldPath == prefix || oldPath.hasPrefix(prefix + "/")
            }
            if underScannedRoot && !FileManager.default.fileExists(atPath: oldPath) {
                try await database.deleteLocation(path: oldPath)
            }
        }

        let updatedAssets = try await database.fetchAllAssetsWithLocations()
        let duplicateGroups = hasher.computeDuplicateGroups(from: updatedAssets)
        let totalLogicalBytes = updatedAssets.reduce(UInt64(0)) { $0 + $1.asset.sizeBytes }
        let estimatedDupBytes = duplicateGroups.reduce(UInt64(0)) { $0 + $1.reclaimableBytes }
        let totalLocations = updatedAssets.reduce(0) { $0 + $1.locations.count }

        return VaultScanReport(
            scannedFolders: rawOutput.scannedFolders.count,
            discoveredAssets: updatedAssets.count,
            discoveredLocations: totalLocations,
            totalLogicalBytes: totalLogicalBytes,
            estimatedDuplicateBytes: estimatedDupBytes,
            pendingHashCount: pendingHashCount,
            durationSeconds: Date().timeIntervalSince(startTime),
            warnings: warnings
        )
    }

    public func listAssets() async throws -> [VaultAssetDetail] {
        try await database.fetchAllAssetsWithLocations()
    }

    public func addVaultFolder(path: String, sourceKind: VaultSourceKind) async throws -> VaultFolder {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let forbiddenPrefixes = ["/System", "/usr", "/bin", "/sbin", "/private/etc", "/etc", "/dev"]
        for forbidden in forbiddenPrefixes {
            if stdPath == forbidden || stdPath.hasPrefix(forbidden + "/") {
                throw SwitchboardError.protectedPathViolation(
                    path: stdPath,
                    reason: "System directory cannot be added as a model vault folder."
                )
            }
        }

        let existing = try await database.fetchVaultFolders()
        if let match = existing.first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == stdPath }) {
            return match
        }

        let engineID: EngineID?
        switch sourceKind {
        case .ollama: engineID = .ollama
        case .lmStudio: engineID = .lmStudio
        case .strata: engineID = .strata
        case .jan: engineID = .jan
        case .huggingFace: engineID = .huggingFaceCache
        case .llamaCpp: engineID = .llamaCpp
        case .userFolder, .externalDrive: engineID = nil
        }

        let folder = VaultFolder(
            path: stdPath,
            sourceKind: sourceKind,
            engineID: engineID,
            isEnabled: true,
            isReadOnly: sourceKind == .huggingFace
        )
        try await database.upsertVaultFolder(folder)
        return folder
    }

    public func listVaultFolders() async throws -> [VaultFolder] {
        try await database.fetchVaultFolders()
    }

    // MARK: - Duplicate Detection & Reclaim Disk

    public func findDuplicates() async throws -> [DedupCandidate] {
        try await reclaimService.findDuplicates()
    }

    public func findDuplicateGroups() async throws -> [DuplicateGroup] {
        try await reclaimService.findDuplicateGroups()
    }

    public func buildReclaimPlan(candidateIDs: [String]? = nil) async throws -> ReclaimPlan {
        try await reclaimService.buildReclaimPlan(candidateIDs: candidateIDs)
    }

    public func executeReclaimPlan(_ plan: ReclaimPlan) async throws -> [UndoJournalEntry] {
        try await reclaimService.executeReclaimPlan(plan, allowTrueDelete: false)
    }

    public func executeReclaimPlan(
        _ plan: ReclaimPlan,
        allowTrueDelete: Bool
    ) async throws -> [UndoJournalEntry] {
        try await reclaimService.executeReclaimPlan(plan, allowTrueDelete: allowTrueDelete)
    }

    public func deleteDuplicateLocation(
        path: String,
        sha256: String,
        engineID: EngineID? = nil,
        allowTrueDelete: Bool = false
    ) async throws -> UndoJournalEntry {
        try await reclaimService.deleteDuplicate(
            atPath: path,
            sha256: sha256,
            engineID: engineID,
            allowTrueDelete: allowTrueDelete
        )
    }

    // MARK: - Zero-Copy Cross-Engine Sharing

    public func shareModel(
        assetID: String,
        toEngine targetEngineID: EngineID,
        desiredModelName: String? = nil
    ) async throws -> ModelShareResult {
        guard let asset = try await database.fetchAsset(id: assetID) else {
            throw SwitchboardError.modelNotFound(assetID)
        }
        let locations = try await database.fetchLocations(forAssetID: assetID)
        guard let sourceLoc = locations.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw SwitchboardError.modelNotFound(asset.displayName)
        }

        guard asset.cloneability.isCloneable else {
            throw SwitchboardError.nonCloneableModel(
                path: sourceLoc.path,
                reason: asset.cloneability.reason ?? "Model format '\(asset.format.rawValue)' is not zero-copy cloneable."
            )
        }

        let compatible = VaultScanner.compatibleEngines(for: asset.format)
        guard compatible.contains(targetEngineID) else {
            throw SwitchboardError.unsupportedOperation(
                engineID: targetEngineID,
                operation: "share \(asset.format.rawValue) model"
            )
        }

        let cleanName = Self.sanitizedModelFilename(
            desiredModelName ?? asset.displayName
        )

        if asset.format == .gguf && targetEngineID == .ollama {
            let ollamaName = desiredModelName ?? Self.ollamaTagName(from: asset.displayName)
            let reg = try await linker.registerWithOllama(
                ggufPath: sourceLoc.path,
                modelName: ollamaName,
                knownSHA256: asset.sha256
            )
            try await recordSharedLocation(
                assetID: asset.id,
                engineID: .ollama,
                sourceKind: .ollama,
                path: reg.blobPath,
                manifestPath: reg.manifestPath,
                sizeBytes: asset.sizeBytes,
                strategy: reg.strategyUsed
            )
            return ModelShareResult(
                batchID: reg.batchID,
                sourcePath: sourceLoc.path,
                destinationPath: reg.blobPath,
                targetEngineID: .ollama,
                strategyUsed: reg.strategyUsed,
                targetModelID: reg.modelName,
                bytesSavedByZeroCopy: reg.bytesSavedByZeroCopy
            )
        }

        if asset.format == .mlx {
            let destDir = resolveDestinationDirectory(for: targetEngineID, format: .mlx)
                .appendingPathComponent(cleanName, isDirectory: true)
            let result = try await linker.shareMLXDirectory(
                from: sourceLoc.path,
                to: destDir.path,
                targetEngineID: targetEngineID
            )
            try await recordSharedLocation(
                assetID: asset.id,
                engineID: targetEngineID,
                sourceKind: Self.sourceKind(for: targetEngineID),
                path: result.destinationPath,
                manifestPath: nil,
                sizeBytes: asset.sizeBytes,
                strategy: result.strategyUsed
            )
            return result
        }

        // GGUF -> LM Studio / Strata / Jan / llama.cpp
        let fileName = cleanName.lowercased().hasSuffix(".gguf") ? cleanName : "\(cleanName).gguf"
        let destURL = resolveDestinationDirectory(for: targetEngineID, format: .gguf)
            .appendingPathComponent(fileName)

        let result = try await linker.shareGGUF(
            from: sourceLoc.path,
            to: destURL.path,
            targetEngineID: targetEngineID,
            sha256: asset.sha256
        )
        try await recordSharedLocation(
            assetID: asset.id,
            engineID: targetEngineID,
            sourceKind: Self.sourceKind(for: targetEngineID),
            path: result.destinationPath,
            manifestPath: nil,
            sizeBytes: asset.sizeBytes,
            strategy: result.strategyUsed
        )
        return result
    }

    // MARK: - Undo Journal & Rollback

    public func rollback(batchID: String) async throws -> [UndoJournalEntry] {
        try await reclaimService.rollback(batchID: batchID)
    }

    public func undo(journalID: String) async throws -> UndoJournalEntry {
        try await reclaimService.undo(journalID: journalID)
    }

    public func listUndoJournal(limit: Int = 100) async throws -> [UndoJournalEntry] {
        try await database.fetchRecentUndoEntries(limit: limit)
    }

    // MARK: - Cross-Format Conversion Queue

    public func estimateConversion(_ request: ConversionRequest) async throws -> ConversionEstimate {
        try await conversionQueue.estimate(request)
    }

    public func enqueueConversion(_ request: ConversionRequest, autoStart: Bool = true) async throws -> ConversionJob {
        try await conversionQueue.enqueue(request, autoStart: autoStart)
    }

    public func cancelConversion(jobID: String) async {
        await conversionQueue.cancel(jobID: jobID)
    }

    public func conversionJob(id: String) async -> ConversionJob? {
        await conversionQueue.job(id: id)
    }

    public func listConversionJobs() async -> [ConversionJob] {
        await conversionQueue.allJobs()
    }

    // MARK: - Direct Service Accessors (Testing & Advanced Usage)

    public func hashFile(atPath path: String) async throws -> String {
        try await hasher.sha256(forFileAt: path)
    }

    public func pendingQueuedMutations() async -> [QueuedFileMutation] {
        await linker.pendingQueuedMutations()
    }

    // MARK: - Helpers

    private func resolveDestinationDirectory(for engineID: EngineID, format: ModelFormat) -> URL {
        switch engineID {
        case .lmStudio:
            return scanner.resolveLMStudioHome()
                .appendingPathComponent("models/switchboard-shared", isDirectory: true)
        case .strata:
            return scanner.resolveStrataDataDir()
                .appendingPathComponent("Models/switchboard-shared", isDirectory: true)
        case .jan:
            return scanner.configuration.homeDirectory
                .appendingPathComponent("jan/models/switchboard-shared", isDirectory: true)
        case .llamaCpp, .llamaCppHermes:
            return scanner.configuration.homeDirectory
                .appendingPathComponent(".cache/switchboard/llamacpp", isDirectory: true)
        case .mlxLM, .oMLX, .vllmMLX, .rapidMLX, .swama:
            return scanner.configuration.homeDirectory
                .appendingPathComponent(".cache/switchboard/mlx", isDirectory: true)
        case .ollama:
            return scanner.resolveOllamaModelsRoot()
        default:
            return scanner.configuration.homeDirectory
                .appendingPathComponent(".cache/switchboard/\(engineID.rawValue)", isDirectory: true)
        }
    }

    private func recordSharedLocation(
        assetID: String,
        engineID: EngineID,
        sourceKind: VaultSourceKind,
        path: String,
        manifestPath: String?,
        sizeBytes: UInt64,
        strategy: CloneStrategy
    ) async throws {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let existingLocs = try await database.fetchLocations(forAssetID: assetID)
        let existingID = existingLocs.first(where: { $0.path == stdPath })?.id ?? UUID().uuidString
        let statInfo = VaultScanner.fileStat(atPath: stdPath)

        let loc = ModelLocation(
            id: existingID,
            assetID: assetID,
            engineID: engineID,
            sourceKind: sourceKind,
            path: stdPath,
            manifestPath: manifestPath,
            sizeBytes: statInfo?.sizeBytes ?? sizeBytes,
            inode: statInfo?.inode,
            volumeUUID: statInfo?.volumeUUID,
            isPrimary: false,
            isCloneOrLink: strategy != .copy,
            cloneStrategy: strategy,
            isProtected: false,
            fileMtime: statInfo?.mtime,
            lastSeenAt: Date()
        )
        try await database.upsertLocation(loc)
    }

    private static func sourceKind(for engineID: EngineID) -> VaultSourceKind {
        switch engineID {
        case .ollama: return .ollama
        case .lmStudio: return .lmStudio
        case .strata: return .strata
        case .jan: return .jan
        case .huggingFaceCache: return .huggingFace
        case .llamaCpp, .llamaCppHermes: return .llamaCpp
        default: return .userFolder
        }
    }

    private static func sanitizedModelFilename(_ raw: String) -> String {
        let replaced = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = replaced.unicodeScalars.filter { allowed.contains($0) }
        let str = String(String.UnicodeScalarView(cleaned))
        return str.isEmpty ? "shared-model" : str
    }

    private static func ollamaTagName(from displayName: String) -> String {
        let lower = displayName.lowercased()
            .replacingOccurrences(of: ".gguf", with: "")
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "/", with: "-")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))
        let cleaned = String(String.UnicodeScalarView(lower.unicodeScalars.filter { allowed.contains($0) }))
        if cleaned.isEmpty { return "switchboard-model:latest" }
        return cleaned.contains(":") ? cleaned : "\(cleaned):latest"
    }

    private static func encodeAssetMetadata(_ item: ScannedModelItem) -> String? {
        var payload = item.metadataSummary
        payload["compatible_engines"] = item.compatibleEngines.map(\.rawValue).joined(separator: ",")
        if let proj = item.projectorPath {
            payload["projector_path"] = proj
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
