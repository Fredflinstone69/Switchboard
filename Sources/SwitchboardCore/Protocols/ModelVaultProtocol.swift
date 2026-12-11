import Foundation

/// Computes and caches SHA-256 digests for model files on disk.
public protocol ModelHasherProtocol: Sendable {
    /// Returns cached SHA-256 if path+size+mtime match, otherwise computes in background and updates cache.
    func sha256(forFileAt path: String) async throws -> String
}

/// Low-level zero-copy file sharing primitives (APFS `clonefile`, hardlink, symlink fallback).
public protocol CloneLinkServiceProtocol: Sendable {
    /// Returns the best supported clone strategy between `sourcePath` and `destinationPath`
    /// (prefers `.apfsClonefile` on same APFS volume, then `.hardlink`, then `.symlink`).
    func preferredStrategy(from sourcePath: String, to destinationPath: String) async -> CloneStrategy

    /// Executes a zero-copy clone/link from `sourcePath` to `destinationPath` using the chosen strategy.
    func cloneOrLink(from sourcePath: String, to destinationPath: String, strategy: CloneStrategy) async throws
}

/// Result of sharing a GGUF model from one engine/folder into another engine (e.g. via APFS clonefile or Ollama Modelfile).
public struct ModelShareResult: Codable, Sendable, Hashable {
    public let batchID: String
    public let sourcePath: String
    public let destinationPath: String
    public let targetEngineID: EngineID
    public let strategyUsed: CloneStrategy
    public let targetModelID: String?
    public let bytesSavedByZeroCopy: UInt64

    public init(
        batchID: String,
        sourcePath: String,
        destinationPath: String,
        targetEngineID: EngineID,
        strategyUsed: CloneStrategy,
        targetModelID: String? = nil,
        bytesSavedByZeroCopy: UInt64 = 0
    ) {
        self.batchID = batchID
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.targetEngineID = targetEngineID
        self.strategyUsed = strategyUsed
        self.targetModelID = targetModelID
        self.bytesSavedByZeroCopy = bytesSavedByZeroCopy
    }
}

/// High-level ModelVault coordinator implemented in `SwitchboardVault`.
public protocol ModelVaultProtocol: Sendable {
    /// Scans all enabled discovered & user-configured folders and updates SQLite inventory.
    func scanAll() async throws -> VaultScanReport

    /// Lists all indexed assets with their physical locations.
    func listAssets() async throws -> [VaultAssetDetail]

    /// Adds a user folder or external drive to scan.
    func addVaultFolder(path: String, sourceKind: VaultSourceKind) async throws -> VaultFolder

    /// Lists all configured/discovered vault folders.
    func listVaultFolders() async throws -> [VaultFolder]

    /// Finds duplicate model files sharing identical SHA-256 digests.
    func findDuplicates() async throws -> [DedupCandidate]

    /// Generates a dry-run reclaim plan without mutating any files.
    /// Enforces safety invariants: never deletes last copy, skips protected paths, flags running engines.
    func buildReclaimPlan(candidateIDs: [String]?) async throws -> ReclaimPlan

    /// Executes a previously built `ReclaimPlan`, recording every step in SQLite `undo_journal`.
    func executeReclaimPlan(_ plan: ReclaimPlan) async throws -> [UndoJournalEntry]

    /// Shares a cloneable GGUF asset with another engine (e.g. APFS clonefile into LM Studio or Ollama manifest+Modelfile).
    /// Throws `nonCloneableModel` for non-cloneable assets (e.g. Ollama multi-blob MLX tensors) and
    /// `engineBusyCannotMutateFiles` if target engine is currently running and requires offline mutation.
    func shareModel(assetID: String, toEngine targetEngineID: EngineID, desiredModelName: String?) async throws -> ModelShareResult

    /// Rolls back all journal entries belonging to `batchID`.
    func rollback(batchID: String) async throws -> [UndoJournalEntry]

    /// Lists recent undo journal entries.
    func listUndoJournal(limit: Int) async throws -> [UndoJournalEntry]
}
