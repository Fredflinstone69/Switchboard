import Foundation

/// On-disk / runtime format of an AI model.
public enum ModelFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case gguf
    case mlx
    case safetensors
    /// Ollama 0.40+ multi-blob MLX/safetensors tensor layers (`application/vnd.ollama.image.tensor`).
    case ollamaTensor
    /// Strata `.pack` / `dflash2` / Strata native directory format.
    case strataPack
    case coreML
    case appleFoundation
    case binary
    case unknown
}

/// Whether a model file/directory can be safely zero-copy cloned via APFS `clonefile`.
public enum Cloneability: Codable, Sendable, Hashable {
    /// Single-file GGUF (including Ollama single-blob `application/vnd.ollama.image.model`) — eligible for zero-copy APFS clonefile.
    case cloneable
    /// Engine-internal multi-blob format (e.g. Ollama `application/vnd.ollama.image.tensor`, 700-1250 layers) — NEVER clone/share directly.
    case nonCloneableEngineInternal(reason: String)
    /// Multi-file directory where individual weight sharing is unsupported.
    case nonCloneableMultiFile(reason: String)
    /// Bundled or system-protected asset (e.g. `~/.lmstudio/.internal/bundled-models/`).
    case nonCloneableProtected(reason: String)
    /// Non-APFS or cross-volume boundary where `clonefile` is unavailable (symlink/copy fallback required).
    case nonCloneableFilesystem(reason: String)

    public var isCloneable: Bool {
        if case .cloneable = self { return true }
        return false
    }

    public var kindCode: String {
        switch self {
        case .cloneable: return "cloneable"
        case .nonCloneableEngineInternal: return "engine_internal"
        case .nonCloneableMultiFile: return "multi_file"
        case .nonCloneableProtected: return "protected"
        case .nonCloneableFilesystem: return "filesystem"
        }
    }

    public var reason: String? {
        switch self {
        case .cloneable: return nil
        case .nonCloneableEngineInternal(let r),
             .nonCloneableMultiFile(let r),
             .nonCloneableProtected(let r),
             .nonCloneableFilesystem(let r):
            return r
        }
    }

    public static func from(kindCode: String, reason: String?) -> Cloneability {
        let msg = reason ?? "Unspecified"
        switch kindCode {
        case "cloneable": return .cloneable
        case "engine_internal": return .nonCloneableEngineInternal(reason: msg)
        case "multi_file": return .nonCloneableMultiFile(reason: msg)
        case "protected": return .nonCloneableProtected(reason: msg)
        case "filesystem": return .nonCloneableFilesystem(reason: msg)
        default: return .nonCloneableEngineInternal(reason: msg)
        }
    }
}

public enum CloneStrategy: String, Codable, Sendable, Hashable, CaseIterable {
    case apfsClonefile
    case hardlink
    case symlink
    case copy
}

public enum VaultSourceKind: String, Codable, Sendable, Hashable, CaseIterable {
    case ollama
    case lmStudio
    case strata
    case jan
    case huggingFace
    case llamaCpp
    case userFolder
    case externalDrive
}

/// Canonical model reference returned by engines and used across SmartRouter, Vault, FitAdvisor, and UI.
public struct ModelRef: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let engineID: EngineID
    public let engineModelID: String
    public let namespacedID: String
    public let displayName: String
    public let format: ModelFormat
    public let sizeBytes: UInt64
    public let parameterCountBillions: Double?
    public let quantization: String?
    public let contextLength: Int?
    public let sha256: String?
    public let primaryPath: String?
    public let cloneability: Cloneability
    public let isBundled: Bool
    public let isLoaded: Bool
    public let tags: [String]

    public init(
        id: String? = nil,
        engineID: EngineID,
        engineModelID: String,
        namespacedID: String? = nil,
        displayName: String? = nil,
        format: ModelFormat = .unknown,
        sizeBytes: UInt64 = 0,
        parameterCountBillions: Double? = nil,
        quantization: String? = nil,
        contextLength: Int? = nil,
        sha256: String? = nil,
        primaryPath: String? = nil,
        cloneability: Cloneability = .cloneable,
        isBundled: Bool = false,
        isLoaded: Bool = false,
        tags: [String] = []
    ) {
        let ns = namespacedID ?? "\(engineID.defaultNamespace)/\(engineModelID)"
        self.id = id ?? "\(engineID.rawValue)::\(engineModelID)"
        self.engineID = engineID
        self.engineModelID = engineModelID
        self.namespacedID = ns
        self.displayName = displayName ?? engineModelID
        self.format = format
        self.sizeBytes = sizeBytes
        self.parameterCountBillions = parameterCountBillions
        self.quantization = quantization
        self.contextLength = contextLength
        self.sha256 = sha256
        self.primaryPath = primaryPath
        self.cloneability = cloneability
        self.isBundled = isBundled
        self.isLoaded = isLoaded
        self.tags = tags
    }
}

/// Deduplicated logical model asset stored in SQLite (`model_assets`).
public struct ModelAsset: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let sha256: String?
    public let displayName: String
    public let format: ModelFormat
    public let quantization: String?
    public let parameterCountBillions: Double?
    public let contextLength: Int?
    public let sizeBytes: UInt64
    public let cloneability: Cloneability
    public let metadataJSON: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        sha256: String? = nil,
        displayName: String,
        format: ModelFormat,
        quantization: String? = nil,
        parameterCountBillions: Double? = nil,
        contextLength: Int? = nil,
        sizeBytes: UInt64,
        cloneability: Cloneability = .cloneable,
        metadataJSON: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.sha256 = sha256
        self.displayName = displayName
        self.format = format
        self.quantization = quantization
        self.parameterCountBillions = parameterCountBillions
        self.contextLength = contextLength
        self.sizeBytes = sizeBytes
        self.cloneability = cloneability
        self.metadataJSON = metadataJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Physical path on disk pointing to a `ModelAsset` (`model_locations`).
public struct ModelLocation: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let assetID: String
    public let engineID: EngineID?
    public let sourceKind: VaultSourceKind
    public let path: String
    public let manifestPath: String?
    public let sizeBytes: UInt64
    public let inode: UInt64?
    public let volumeUUID: String?
    public let isPrimary: Bool
    public let isCloneOrLink: Bool
    public let cloneStrategy: CloneStrategy?
    /// True for bundled/system-internal paths (e.g. `~/.lmstudio/.internal/bundled-models/`). Never deleted.
    public let isProtected: Bool
    public let fileMtime: Date?
    public let lastSeenAt: Date

    public init(
        id: String = UUID().uuidString,
        assetID: String,
        engineID: EngineID? = nil,
        sourceKind: VaultSourceKind,
        path: String,
        manifestPath: String? = nil,
        sizeBytes: UInt64,
        inode: UInt64? = nil,
        volumeUUID: String? = nil,
        isPrimary: Bool = false,
        isCloneOrLink: Bool = false,
        cloneStrategy: CloneStrategy? = nil,
        isProtected: Bool = false,
        fileMtime: Date? = nil,
        lastSeenAt: Date = Date()
    ) {
        self.id = id
        self.assetID = assetID
        self.engineID = engineID
        self.sourceKind = sourceKind
        self.path = path
        self.manifestPath = manifestPath
        self.sizeBytes = sizeBytes
        self.inode = inode
        self.volumeUUID = volumeUUID
        self.isPrimary = isPrimary
        self.isCloneOrLink = isCloneOrLink
        self.cloneStrategy = cloneStrategy
        self.isProtected = isProtected
        self.fileMtime = fileMtime
        self.lastSeenAt = lastSeenAt
    }
}

public struct VaultFolder: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let path: String
    public let sourceKind: VaultSourceKind
    public let engineID: EngineID?
    public var isEnabled: Bool
    public var isReadOnly: Bool
    public var lastScannedAt: Date?

    public init(
        id: String = UUID().uuidString,
        path: String,
        sourceKind: VaultSourceKind,
        engineID: EngineID? = nil,
        isEnabled: Bool = true,
        isReadOnly: Bool = false,
        lastScannedAt: Date? = nil
    ) {
        self.id = id
        self.path = path
        self.sourceKind = sourceKind
        self.engineID = engineID
        self.isEnabled = isEnabled
        self.isReadOnly = isReadOnly
        self.lastScannedAt = lastScannedAt
    }
}

public struct HashCacheEntry: Codable, Sendable, Hashable {
    public let path: String
    public let sizeBytes: UInt64
    public let fileMtime: Date
    public let inode: UInt64?
    public let sha256: String
    public let hashedAt: Date

    public init(
        path: String,
        sizeBytes: UInt64,
        fileMtime: Date,
        inode: UInt64?,
        sha256: String,
        hashedAt: Date = Date()
    ) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.fileMtime = fileMtime
        self.inode = inode
        self.sha256 = sha256
        self.hashedAt = hashedAt
    }
}

/// Asset bundled with all its physical locations for UI and dedup analysis.
public struct VaultAssetDetail: Codable, Sendable, Hashable, Identifiable {
    public var id: String { asset.id }
    public let asset: ModelAsset
    public let locations: [ModelLocation]

    public init(asset: ModelAsset, locations: [ModelLocation]) {
        self.asset = asset
        self.locations = locations
    }

    public var totalPhysicalBytesEstimate: UInt64 {
        let nonClones = locations.filter { !$0.isCloneOrLink }
        if nonClones.isEmpty { return asset.sizeBytes }
        return nonClones.reduce(0) { $0 + $1.sizeBytes }
    }
}

public struct DedupCandidate: Codable, Sendable, Hashable, Identifiable {
    public var id: String { sha256 }
    public let sha256: String
    public let asset: ModelAsset
    public let canonicalLocation: ModelLocation
    public let duplicateLocations: [ModelLocation]
    public let reclaimableBytes: UInt64
    public let blockedReasons: [String]

    public init(
        sha256: String,
        asset: ModelAsset,
        canonicalLocation: ModelLocation,
        duplicateLocations: [ModelLocation],
        reclaimableBytes: UInt64,
        blockedReasons: [String] = []
    ) {
        self.sha256 = sha256
        self.asset = asset
        self.canonicalLocation = canonicalLocation
        self.duplicateLocations = duplicateLocations
        self.reclaimableBytes = reclaimableBytes
        self.blockedReasons = blockedReasons
    }
}

public enum ReclaimActionKind: String, Codable, Sendable, Hashable {
    case replaceWithAPFSClone
    case replaceWithHardlink
    case replaceWithSymlink
    case deleteDuplicate
}

public struct ReclaimAction: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: ReclaimActionKind
    public let sha256: String
    public let canonicalPath: String
    public let targetPath: String
    public let targetEngineID: EngineID?
    public let estimatedBytesSaved: UInt64

    public init(
        id: String = UUID().uuidString,
        kind: ReclaimActionKind,
        sha256: String,
        canonicalPath: String,
        targetPath: String,
        targetEngineID: EngineID? = nil,
        estimatedBytesSaved: UInt64
    ) {
        self.id = id
        self.kind = kind
        self.sha256 = sha256
        self.canonicalPath = canonicalPath
        self.targetPath = targetPath
        self.targetEngineID = targetEngineID
        self.estimatedBytesSaved = estimatedBytesSaved
    }
}

/// Dry-run output for Reclaim Disk before any filesystem mutation occurs.
public struct ReclaimPlan: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let createdAt: Date
    public let actions: [ReclaimAction]
    public let estimatedBytesSaved: UInt64
    public let warnings: [String]
    public let blockedItems: [String]

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        actions: [ReclaimAction],
        estimatedBytesSaved: UInt64,
        warnings: [String] = [],
        blockedItems: [String] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.actions = actions
        self.estimatedBytesSaved = estimatedBytesSaved
        self.warnings = warnings
        self.blockedItems = blockedItems
    }
}

public struct VaultScanReport: Codable, Sendable, Hashable {
    public let scannedFolders: Int
    public let discoveredAssets: Int
    public let discoveredLocations: Int
    public let totalLogicalBytes: UInt64
    public let estimatedDuplicateBytes: UInt64
    public let pendingHashCount: Int
    public let durationSeconds: Double
    public let warnings: [String]

    public init(
        scannedFolders: Int = 0,
        discoveredAssets: Int = 0,
        discoveredLocations: Int = 0,
        totalLogicalBytes: UInt64 = 0,
        estimatedDuplicateBytes: UInt64 = 0,
        pendingHashCount: Int = 0,
        durationSeconds: Double = 0,
        warnings: [String] = []
    ) {
        self.scannedFolders = scannedFolders
        self.discoveredAssets = discoveredAssets
        self.discoveredLocations = discoveredLocations
        self.totalLogicalBytes = totalLogicalBytes
        self.estimatedDuplicateBytes = estimatedDuplicateBytes
        self.pendingHashCount = pendingHashCount
        self.durationSeconds = durationSeconds
        self.warnings = warnings
    }
}

public enum UndoOperationType: String, Codable, Sendable, Hashable {
    case clonefile
    case hardlink
    case symlink
    case deduplicate
    case ollamaImport
    case move
    case deleteDuplicate
}

public enum UndoEntryStatus: String, Codable, Sendable, Hashable {
    case pending
    case committed
    case rolledBack
    case failed
}

/// Atomic SQLite undo journal entry (`undo_journal`) for every ModelVault filesystem mutation.
public struct UndoJournalEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let batchID: String
    public let timestamp: Date
    public let operation: UndoOperationType
    public let sourcePath: String
    public let destinationPath: String
    public let backupPath: String?
    public let sha256: String?
    public let bytesAffected: UInt64
    public var status: UndoEntryStatus
    public var errorMessage: String?
    public let metadataJSON: String?

    public init(
        id: String = UUID().uuidString,
        batchID: String,
        timestamp: Date = Date(),
        operation: UndoOperationType,
        sourcePath: String,
        destinationPath: String,
        backupPath: String? = nil,
        sha256: String? = nil,
        bytesAffected: UInt64 = 0,
        status: UndoEntryStatus = .pending,
        errorMessage: String? = nil,
        metadataJSON: String? = nil
    ) {
        self.id = id
        self.batchID = batchID
        self.timestamp = timestamp
        self.operation = operation
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.backupPath = backupPath
        self.sha256 = sha256
        self.bytesAffected = bytesAffected
        self.status = status
        self.errorMessage = errorMessage
        self.metadataJSON = metadataJSON
    }
}
