import Foundation
import SwitchboardCore

/// Scaffold implementation of `ModelVaultProtocol` owned by the `vault` worker.
/// Replaces stubs with scanners (Ollama, LM Studio + home pointer, Strata `data_dir`, Jan, HF cache, user/external),
/// background SHA-256 hasher, APFS `clonefile` / hardlink / symlink sharing, Ollama Modelfile creator,
/// dry-run Reclaim Disk planner, and transactional SQLite undo journal execution.
public actor ModelVaultService: ModelVaultProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol

    public init(database: DatabaseManager, registry: any EngineRegistryProtocol) {
        self.database = database
        self.registry = registry
    }

    public func scanAll() async throws -> VaultScanReport {
        let folders = try await database.fetchVaultFolders()
        let assets = try await database.fetchAllAssetsWithLocations()
        let logicalBytes = assets.reduce(UInt64(0)) { $0 + $1.asset.sizeBytes }
        return VaultScanReport(
            scannedFolders: folders.count,
            discoveredAssets: assets.count,
            discoveredLocations: assets.reduce(0) { $0 + $1.locations.count },
            totalLogicalBytes: logicalBytes,
            estimatedDuplicateBytes: 0,
            pendingHashCount: 0,
            durationSeconds: 0,
            warnings: []
        )
    }

    public func listAssets() async throws -> [VaultAssetDetail] {
        try await database.fetchAllAssetsWithLocations()
    }

    public func addVaultFolder(path: String, sourceKind: VaultSourceKind) async throws -> VaultFolder {
        let folder = VaultFolder(path: path, sourceKind: sourceKind)
        try await database.upsertVaultFolder(folder)
        return folder
    }

    public func listVaultFolders() async throws -> [VaultFolder] {
        try await database.fetchVaultFolders()
    }

    public func findDuplicates() async throws -> [DedupCandidate] {
        []
    }

    public func buildReclaimPlan(candidateIDs: [String]?) async throws -> ReclaimPlan {
        ReclaimPlan(actions: [], estimatedBytesSaved: 0)
    }

    public func executeReclaimPlan(_ plan: ReclaimPlan) async throws -> [UndoJournalEntry] {
        []
    }

    public func shareModel(
        assetID: String,
        toEngine targetEngineID: EngineID,
        desiredModelName: String?
    ) async throws -> ModelShareResult {
        throw SwitchboardError.unsupportedOperation(engineID: targetEngineID, operation: "shareModel (pending vault worker)")
    }

    public func rollback(batchID: String) async throws -> [UndoJournalEntry] {
        try await database.fetchUndoEntries(batchID: batchID)
    }

    public func listUndoJournal(limit: Int = 100) async throws -> [UndoJournalEntry] {
        try await database.fetchRecentUndoEntries(limit: limit)
    }
}
