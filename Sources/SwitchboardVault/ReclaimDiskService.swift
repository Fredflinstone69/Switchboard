import Foundation
import SwitchboardCore

/// Dry-run disk reclamation planner, safe executor, and SQLite undo-journal rollback engine.
/// Enforces all non-negotiable Switchboard safety invariants:
/// - Always generates a dry-run `ReclaimPlan` before mutating disk.
/// - Never deletes the last verified copy of a SHA-256 unless `allowTrueDelete: true` is explicitly passed.
/// - Never mutates files belonging to a currently running engine.
/// - Never touches protected/bundled paths or non-cloneable assets.
/// - Logs every mutation to `undo_journal` and supports both `undo(journalID:)` and `rollback(batchID:)`.
public actor ReclaimDiskService {
    private let database: DatabaseManager
    private let hasher: BackgroundHasher
    private let linker: ZeroCopyLinker
    private let engineRunningChecker: EngineRunningChecker
    private let backupsDirectory: URL

    public init(
        database: DatabaseManager,
        hasher: BackgroundHasher,
        linker: ZeroCopyLinker,
        backupsDirectory: URL = SwitchboardPaths.live().backupsDirectory,
        engineRunningChecker: @escaping EngineRunningChecker
    ) {
        self.database = database
        self.hasher = hasher
        self.linker = linker
        self.backupsDirectory = backupsDirectory
        self.engineRunningChecker = engineRunningChecker
    }

    // MARK: - Duplicate Detection & Dry-Run Planning

    public func findDuplicateGroups() async throws -> [DuplicateGroup] {
        let assets = try await database.fetchAllAssetsWithLocations()
        return hasher.computeDuplicateGroups(from: assets)
    }

    public func findDuplicates() async throws -> [DedupCandidate] {
        try await findDuplicateGroups().map { $0.toDedupCandidate() }
    }

    /// Produces a read-only dry-run `ReclaimPlan` detailing exact bytes recoverable, canonical copies kept,
    /// duplicate copies to replace with APFS clones/links, warnings, and any blocked items.
    public func buildReclaimPlan(candidateIDs: [String]? = nil) async throws -> ReclaimPlan {
        let groups = try await findDuplicateGroups()
        let filterSet = candidateIDs.map(Set.init)

        var actions: [ReclaimAction] = []
        var warnings: [String] = []
        var blockedItems: [String] = []
        var totalSaved: UInt64 = 0

        for group in groups {
            if let filterSet,
               !filterSet.contains(group.sha256) && !filterSet.contains(group.asset.id) {
                continue
            }

            if !group.asset.cloneability.isCloneable {
                let reason = group.asset.cloneability.reason ?? "Non-cloneable model format"
                blockedItems.append("\(group.asset.displayName): \(reason)")
                continue
            }

            for reason in group.blockedReasons {
                blockedItems.append("\(group.asset.displayName): \(reason)")
            }

            let canonicalPath = group.canonicalLocation.path
            guard FileManager.default.fileExists(atPath: canonicalPath) else {
                warnings.append("Canonical copy missing on disk for '\(group.asset.displayName)': \(canonicalPath)")
                continue
            }

            for dup in group.duplicateLocations {
                if dup.isProtected || ZeroCopyLinker.isProtectedPath(dup.path) {
                    blockedItems.append("Protected path cannot be modified: \(dup.path)")
                    continue
                }

                if let engineID = dup.engineID, await engineRunningChecker(engineID) {
                    blockedItems.append(
                        "Engine '\(engineID.rawValue)' is currently running; stop it before reclaiming '\(dup.path)'."
                    )
                    warnings.append("Skipped running engine '\(engineID.rawValue)' for \(dup.path)")
                    continue
                }

                let strategy = await linker.preferredStrategy(
                    from: canonicalPath,
                    to: dup.path,
                    targetEngineID: dup.engineID
                )

                let actionKind: ReclaimActionKind
                switch strategy {
                case .apfsClonefile:
                    actionKind = .replaceWithAPFSClone
                case .hardlink:
                    actionKind = .replaceWithHardlink
                case .symlink:
                    actionKind = .replaceWithSymlink
                case .copy:
                    blockedItems.append(
                        "Cross-volume copy required (no zero-copy savings possible) for '\(dup.path)'."
                    )
                    continue
                }

                actions.append(ReclaimAction(
                    kind: actionKind,
                    sha256: group.sha256,
                    canonicalPath: canonicalPath,
                    targetPath: dup.path,
                    targetEngineID: dup.engineID,
                    estimatedBytesSaved: dup.sizeBytes
                ))
                totalSaved += dup.sizeBytes
            }
        }

        return ReclaimPlan(
            actions: actions,
            estimatedBytesSaved: totalSaved,
            warnings: warnings,
            blockedItems: blockedItems
        )
    }

    // MARK: - Plan Execution

    /// Executes a dry-run `ReclaimPlan`, re-validating every safety invariant before mutating each file
    /// and recording every step in SQLite `undo_journal`.
    public func executeReclaimPlan(
        _ plan: ReclaimPlan,
        allowTrueDelete: Bool = false
    ) async throws -> [UndoJournalEntry] {
        let batchID = plan.id
        var results: [UndoJournalEntry] = []
        let approvedRoots = try await approvedUserRoots()

        for action in plan.actions {
            // 1. Re-verify engine is not running right before mutation.
            if let engineID = action.targetEngineID, await engineRunningChecker(engineID) {
                throw SwitchboardError.engineBusyCannotMutateFiles(engineID)
            }

            // 2. Verify path boundaries & protected path rules.
            try await linker.validatePathBoundary(action.canonicalPath, approvedRoots: approvedRoots, allowProtected: true)
            try await linker.validatePathBoundary(action.targetPath, approvedRoots: approvedRoots, allowProtected: false)

            // 3. Verify canonical copy & target copy exist and are distinct paths.
            let stdCanonical = URL(fileURLWithPath: action.canonicalPath).standardizedFileURL.path
            let stdTarget = URL(fileURLWithPath: action.targetPath).standardizedFileURL.path

            guard FileManager.default.fileExists(atPath: stdTarget) else {
                throw SwitchboardError.modelNotFound(stdTarget)
            }

            // 4. Last-copy protection invariant: verify at least one other verified copy of this SHA-256 exists.
            try await verifySurvivingCopyExists(
                sha256: action.sha256,
                canonicalPath: stdCanonical,
                excludingTargetPath: stdTarget,
                allowTrueDelete: allowTrueDelete && action.kind == .deleteDuplicate
            )

            let entry = try await executeSingleAction(
                action,
                batchID: batchID,
                canonicalPath: stdCanonical,
                targetPath: stdTarget
            )
            results.append(entry)
        }

        return results
    }

    /// Safely deletes a duplicate location. Refuses to delete the last verified copy of `sha256`
    /// unless `allowTrueDelete: true` is explicitly passed.
    public func deleteDuplicate(
        atPath targetPath: String,
        sha256: String,
        engineID: EngineID? = nil,
        allowTrueDelete: Bool = false,
        batchID: String = UUID().uuidString
    ) async throws -> UndoJournalEntry {
        if let engineID, await engineRunningChecker(engineID) {
            throw SwitchboardError.engineBusyCannotMutateFiles(engineID)
        }

        let approvedRoots = try await approvedUserRoots()
        try await linker.validatePathBoundary(targetPath, approvedRoots: approvedRoots, allowProtected: false)

        let stdTarget = URL(fileURLWithPath: targetPath).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: stdTarget) else {
            throw SwitchboardError.modelNotFound(stdTarget)
        }

        let survivingCopy = try await findVerifiedSurvivingCopy(sha256: sha256, excludingPath: stdTarget)
        if survivingCopy == nil && !allowTrueDelete {
            throw SwitchboardError.lastCopyProtectionTriggered(sha256: sha256, path: stdTarget)
        }

        let sizeBytes = VaultScanner.fileStat(atPath: stdTarget)?.sizeBytes ?? 0
        let backupURL = try makeBackupURL(batchID: batchID, originalPath: stdTarget)

        var entry = UndoJournalEntry(
            batchID: batchID,
            operation: .deleteDuplicate,
            sourcePath: survivingCopy ?? stdTarget,
            destinationPath: stdTarget,
            backupPath: backupURL.path,
            sha256: sha256,
            bytesAffected: sizeBytes,
            status: .pending,
            metadataJSON: encodeMetadata([
                "allow_true_delete": allowTrueDelete ? "true" : "false",
                "target_engine": engineID?.rawValue ?? "",
            ])
        )
        try await database.recordUndoEntry(entry)

        do {
            try FileManager.default.createDirectory(
                at: backupURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(atPath: stdTarget, toPath: backupURL.path)
            try await database.deleteLocation(path: stdTarget)
            entry.status = .committed
            try await database.recordUndoEntry(entry)
            return entry
        } catch {
            entry.status = .failed
            entry.errorMessage = error.localizedDescription
            try? await database.recordUndoEntry(entry)
            throw error
        }
    }

    // MARK: - Undo / Rollback

    /// Rolls back a single undo journal entry by its unique `journalID`.
    public func undo(journalID: String) async throws -> UndoJournalEntry {
        let recent = try await database.fetchRecentUndoEntries(limit: 1000)
        guard let entry = recent.first(where: { $0.id == journalID }) else {
            throw SwitchboardError.undoFailed(batchID: journalID, reason: "Journal entry not found.")
        }
        return try await rollbackEntry(entry)
    }

    /// Rolls back all committed entries belonging to `batchID` in reverse chronological order.
    public func rollback(batchID: String) async throws -> [UndoJournalEntry] {
        // `fetchUndoEntries(batchID:)` already returns entries ordered by timestamp DESC (newest first).
        let entries = try await database.fetchUndoEntries(batchID: batchID)
        guard !entries.isEmpty else {
            throw SwitchboardError.undoFailed(batchID: batchID, reason: "No journal entries found for batch.")
        }

        var rolledBack: [UndoJournalEntry] = []
        for entry in entries {
            if entry.status == .rolledBack {
                rolledBack.append(entry)
                continue
            }
            if entry.status != .committed {
                continue
            }
            let updated = try await rollbackEntry(entry)
            rolledBack.append(updated)
        }
        return rolledBack
    }

    // MARK: - Private Execution Helpers

    private func executeSingleAction(
        _ action: ReclaimAction,
        batchID: String,
        canonicalPath: String,
        targetPath: String
    ) async throws -> UndoJournalEntry {
        let fm = FileManager.default
        let sizeBytes = VaultScanner.fileStat(atPath: targetPath)?.sizeBytes ?? action.estimatedBytesSaved

        if action.kind == .deleteDuplicate {
            return try await deleteDuplicate(
                atPath: targetPath,
                sha256: action.sha256,
                engineID: action.targetEngineID,
                allowTrueDelete: false,
                batchID: batchID
            )
        }

        let strategy: CloneStrategy
        switch action.kind {
        case .replaceWithAPFSClone: strategy = .apfsClonefile
        case .replaceWithHardlink: strategy = .hardlink
        case .replaceWithSymlink: strategy = .symlink
        case .deleteDuplicate: strategy = .apfsClonefile
        }

        let stagingURL = try makeBackupURL(batchID: batchID, originalPath: targetPath)
        var entry = UndoJournalEntry(
            batchID: batchID,
            operation: .deduplicate,
            sourcePath: canonicalPath,
            destinationPath: targetPath,
            backupPath: stagingURL.path,
            sha256: action.sha256,
            bytesAffected: sizeBytes,
            status: .pending,
            metadataJSON: encodeMetadata([
                "strategy": strategy.rawValue,
                "action_kind": action.kind.rawValue,
                "target_engine": action.targetEngineID?.rawValue ?? "",
            ])
        )
        try await database.recordUndoEntry(entry)

        do {
            try fm.createDirectory(at: stagingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Step 1: Move duplicate safely to staging backup path.
            try fm.moveItem(atPath: targetPath, toPath: stagingURL.path)

            do {
                // Step 2: Create zero-copy replacement from canonical copy.
                try await linker.performRawCloneOrLink(
                    from: canonicalPath,
                    to: targetPath,
                    strategy: strategy
                )

                // Step 3: Verify replacement exists and has expected byte size.
                guard let newStat = VaultScanner.fileStat(atPath: targetPath),
                      newStat.sizeBytes == sizeBytes else {
                    throw SwitchboardError.internalError(
                        "Post-clone verification failed for '\(targetPath)'."
                    )
                }

                // Step 4: Remove staged duplicate so physical APFS blocks are freed immediately!
                // Undo remains 100% possible by materializing an independent copy from `sourcePath`.
                try? fm.removeItem(atPath: stagingURL.path)

                // Step 5: Update model_locations record in SQLite to reflect clone/link status.
                try await updateLocationAfterClone(
                    path: targetPath,
                    strategy: strategy,
                    newInode: newStat.inode
                )

                let committed = UndoJournalEntry(
                    id: entry.id,
                    batchID: entry.batchID,
                    timestamp: entry.timestamp,
                    operation: entry.operation,
                    sourcePath: entry.sourcePath,
                    destinationPath: entry.destinationPath,
                    backupPath: nil,
                    sha256: entry.sha256,
                    bytesAffected: entry.bytesAffected,
                    status: .committed,
                    errorMessage: nil,
                    metadataJSON: entry.metadataJSON
                )
                try await database.recordUndoEntry(committed)
                return committed
            } catch {
                // Atomic recovery: restore original duplicate from staging path!
                if fm.fileExists(atPath: targetPath) {
                    try? fm.removeItem(atPath: targetPath)
                }
                if fm.fileExists(atPath: stagingURL.path) {
                    try? fm.moveItem(atPath: stagingURL.path, toPath: targetPath)
                }
                throw error
            }
        } catch {
            entry.status = .failed
            entry.errorMessage = error.localizedDescription
            try? await database.recordUndoEntry(entry)
            throw error
        }
    }

    private func rollbackEntry(_ entry: UndoJournalEntry) async throws -> UndoJournalEntry {
        let fm = FileManager.default
        let destPath = entry.destinationPath

        // Enforce running-engine check if metadata records a target engine.
        if let meta = decodeMetadata(entry.metadataJSON),
           let engRaw = meta["target_engine"],
           !engRaw.isEmpty {
            let engID = EngineID(rawValue: engRaw)
            if await engineRunningChecker(engID) {
                throw SwitchboardError.engineBusyCannotMutateFiles(engID)
            }
        }

        do {
            switch entry.operation {
            case .deduplicate:
                if let backup = entry.backupPath, fm.fileExists(atPath: backup) {
                    if fm.fileExists(atPath: destPath) {
                        try fm.removeItem(atPath: destPath)
                    }
                    try fm.moveItem(atPath: backup, toPath: destPath)
                } else {
                    // Restore an independent (non-cloned, non-linked) physical file copy from `sourcePath`.
                    guard fm.fileExists(atPath: entry.sourcePath) else {
                        throw SwitchboardError.undoFailed(
                            batchID: entry.batchID,
                            reason: "Cannot restore '\(destPath)': source '\(entry.sourcePath)' no longer exists."
                        )
                    }
                    let tempRestore = destPath + ".switchboard-restore-\(UUID().uuidString.prefix(8))"
                    try Self.writeIndependentByteCopy(from: entry.sourcePath, to: tempRestore)
                    if let expectedSHA = entry.sha256, !expectedSHA.isEmpty {
                        let actualSHA = try BackgroundHasher.computeStreamingSHA256(atPath: tempRestore)
                        guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                            try? fm.removeItem(atPath: tempRestore)
                            throw SwitchboardError.undoFailed(
                                batchID: entry.batchID,
                                reason: "SHA-256 verification failed during rollback restore."
                            )
                        }
                    }
                    if fm.fileExists(atPath: destPath) || Self.isSymlink(atPath: destPath) {
                        try fm.removeItem(atPath: destPath)
                    }
                    try fm.moveItem(atPath: tempRestore, toPath: destPath)
                }

                if let restoredStat = VaultScanner.fileStat(atPath: destPath) {
                    try await updateLocationAfterRollback(path: destPath, newInode: restoredStat.inode)
                }

            case .deleteDuplicate:
                if let backup = entry.backupPath, fm.fileExists(atPath: backup) {
                    try fm.createDirectory(
                        at: URL(fileURLWithPath: destPath).deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if fm.fileExists(atPath: destPath) {
                        try fm.removeItem(atPath: destPath)
                    }
                    try fm.moveItem(atPath: backup, toPath: destPath)
                } else if fm.fileExists(atPath: entry.sourcePath) && entry.sourcePath != destPath {
                    try fm.createDirectory(
                        at: URL(fileURLWithPath: destPath).deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try Self.writeIndependentByteCopy(from: entry.sourcePath, to: destPath)
                } else {
                    throw SwitchboardError.undoFailed(
                        batchID: entry.batchID,
                        reason: "Neither backup nor surviving copy exists to restore '\(destPath)'."
                    )
                }

            case .clonefile, .hardlink, .symlink, .ollamaImport:
                // These created a new artifact at `destinationPath`. Remove it ONLY if `sourcePath` still exists
                // (or if this artifact is metadata like a manifest/modelfile).
                let isMetadataArtifact = decodeMetadata(entry.metadataJSON)?["artifact"]
                    .map { $0 == "ollama_manifest" || $0 == "ollama_modelfile" || $0 == "ollama_config_blob" }
                    ?? false
                if !isMetadataArtifact && !fm.fileExists(atPath: entry.sourcePath) {
                    throw SwitchboardError.lastCopyProtectionTriggered(
                        sha256: entry.sha256 ?? "unknown",
                        path: destPath
                    )
                }
                if fm.fileExists(atPath: destPath) || Self.isSymlink(atPath: destPath) {
                    try fm.removeItem(atPath: destPath)
                }
                try await database.deleteLocation(path: destPath)

            case .move:
                if fm.fileExists(atPath: destPath) {
                    try fm.moveItem(atPath: destPath, toPath: entry.sourcePath)
                }
            }

            var updated = entry
            updated.status = .rolledBack
            updated.errorMessage = nil
            try await database.recordUndoEntry(updated)
            return updated
        } catch let sbError as SwitchboardError {
            throw sbError
        } catch {
            throw SwitchboardError.undoFailed(batchID: entry.batchID, reason: error.localizedDescription)
        }
    }

    // MARK: - Last-Copy Verification Helpers

    private func verifySurvivingCopyExists(
        sha256: String,
        canonicalPath: String,
        excludingTargetPath targetPath: String,
        allowTrueDelete: Bool
    ) async throws {
        if allowTrueDelete {
            return
        }
        guard canonicalPath != targetPath else {
            throw SwitchboardError.lastCopyProtectionTriggered(sha256: sha256, path: targetPath)
        }
        guard FileManager.default.fileExists(atPath: canonicalPath) else {
            throw SwitchboardError.lastCopyProtectionTriggered(sha256: sha256, path: targetPath)
        }
        if !sha256.isEmpty {
            let actualCanonicalSHA = try await hasher.sha256(forFileAt: canonicalPath)
            guard actualCanonicalSHA.lowercased() == sha256.lowercased() else {
                throw SwitchboardError.lastCopyProtectionTriggered(sha256: sha256, path: targetPath)
            }
        }
    }

    private func findVerifiedSurvivingCopy(sha256: String, excludingPath excludedPath: String) async throws -> String? {
        guard let asset = try await database.fetchAsset(sha256: sha256) else {
            return nil
        }
        let locations = try await database.fetchLocations(forAssetID: asset.id)
        let stdExcluded = URL(fileURLWithPath: excludedPath).standardizedFileURL.path

        for loc in locations {
            let stdLoc = URL(fileURLWithPath: loc.path).standardizedFileURL.path
            guard stdLoc != stdExcluded else { continue }
            guard FileManager.default.fileExists(atPath: stdLoc) else { continue }
            // Ensure this surviving path is not a symlink pointing at the excluded file!
            let resolved = URL(fileURLWithPath: stdLoc).resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved != stdExcluded else { continue }
            let actual = try await hasher.sha256(forFileAt: stdLoc)
            if actual.lowercased() == sha256.lowercased() {
                return stdLoc
            }
        }
        return nil
    }

    private func updateLocationAfterClone(path: String, strategy: CloneStrategy, newInode: UInt64) async throws {
        let all = try await database.fetchAllAssetsWithLocations()
        for detail in all {
            if let existing = detail.locations.first(where: { $0.path == path }) {
                let updated = ModelLocation(
                    id: existing.id,
                    assetID: existing.assetID,
                    engineID: existing.engineID,
                    sourceKind: existing.sourceKind,
                    path: existing.path,
                    manifestPath: existing.manifestPath,
                    sizeBytes: existing.sizeBytes,
                    inode: newInode,
                    volumeUUID: existing.volumeUUID,
                    isPrimary: existing.isPrimary,
                    isCloneOrLink: true,
                    cloneStrategy: strategy,
                    isProtected: existing.isProtected,
                    fileMtime: VaultScanner.fileStat(atPath: path)?.mtime ?? existing.fileMtime,
                    lastSeenAt: Date()
                )
                try await database.upsertLocation(updated)
                return
            }
        }
    }

    private func updateLocationAfterRollback(path: String, newInode: UInt64) async throws {
        let all = try await database.fetchAllAssetsWithLocations()
        for detail in all {
            if let existing = detail.locations.first(where: { $0.path == path }) {
                let updated = ModelLocation(
                    id: existing.id,
                    assetID: existing.assetID,
                    engineID: existing.engineID,
                    sourceKind: existing.sourceKind,
                    path: existing.path,
                    manifestPath: existing.manifestPath,
                    sizeBytes: existing.sizeBytes,
                    inode: newInode,
                    volumeUUID: existing.volumeUUID,
                    isPrimary: existing.isPrimary,
                    isCloneOrLink: false,
                    cloneStrategy: nil,
                    isProtected: existing.isProtected,
                    fileMtime: VaultScanner.fileStat(atPath: path)?.mtime ?? existing.fileMtime,
                    lastSeenAt: Date()
                )
                try await database.upsertLocation(updated)
                return
            }
        }
    }

    /// Streams raw bytes from `source` to `destination` creating a genuinely independent physical copy
    /// (does NOT use APFS `clonefile` unlike `FileManager.copyItem`, which implicitly clones on APFS!).
    private static func writeIndependentByteCopy(from sourcePath: String, to destinationPath: String) throws {
        let fm = FileManager.default
        let destURL = URL(fileURLWithPath: destinationPath)
        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: destinationPath, contents: nil)

        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: sourcePath))
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destURL)
        defer { try? writer.close() }

        let chunkSize = 4 * 1024 * 1024
        while true {
            let chunk: Data? = try autoreleasepool {
                try reader.read(upToCount: chunkSize)
            }
            guard let data = chunk, !data.isEmpty else { break }
            try writer.write(contentsOf: data)
        }
    }

    private static func isSymlink(atPath path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private func makeBackupURL(batchID: String, originalPath: String) throws -> URL {
        let filename = URL(fileURLWithPath: originalPath).lastPathComponent
        let batchDir = backupsDirectory.appendingPathComponent(batchID, isDirectory: true)
        try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
        return batchDir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(filename)")
    }

    private func approvedUserRoots() async throws -> [String] {
        let folders = try await database.fetchVaultFolders()
        return folders.map(\.path) + [backupsDirectory.standardizedFileURL.path]
    }

    private func encodeMetadata(_ dict: [String: String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func decodeMetadata(_ json: String?) -> [String: String]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }
}
