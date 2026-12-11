#if canImport(GRDB)
import Foundation
import GRDB

// MARK: - GRDB Table Record Types

struct EngineConfigRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "engine_configs"

    let engineID: String
    let isEnabled: Bool
    let allowControlOfObserved: Bool
    let customEndpointURL: String?
    let customDataDir: String?
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case engineID = "engine_id"
        case isEnabled = "is_enabled"
        case allowControlOfObserved = "allow_control_observed"
        case customEndpointURL = "custom_endpoint_url"
        case customDataDir = "custom_data_dir"
        case updatedAt = "updated_at"
    }

    init(from model: EngineConfigRecord) {
        self.engineID = model.engineID.rawValue
        self.isEnabled = model.isEnabled
        self.allowControlOfObserved = model.allowControlOfObserved
        self.customEndpointURL = model.customEndpointURL
        self.customDataDir = model.customDataDir
        self.updatedAt = model.updatedAt
    }

    func toDomain() -> EngineConfigRecord {
        EngineConfigRecord(
            engineID: EngineID(rawValue: engineID),
            isEnabled: isEnabled,
            allowControlOfObserved: allowControlOfObserved,
            customEndpointURL: customEndpointURL,
            customDataDir: customDataDir,
            updatedAt: updatedAt
        )
    }
}

struct ModelAssetRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "model_assets"

    let id: String
    let sha256: String?
    let displayName: String
    let format: String
    let quantization: String?
    let parameterCountBillions: Double?
    let contextLength: Int?
    let sizeBytes: Int64
    let cloneability: String
    let cloneabilityReason: String?
    let metadataJSON: String?
    let createdAt: Date
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case sha256
        case displayName = "display_name"
        case format
        case quantization
        case parameterCountBillions = "parameter_count_b"
        case contextLength = "context_length"
        case sizeBytes = "size_bytes"
        case cloneability
        case cloneabilityReason = "cloneability_reason"
        case metadataJSON = "metadata_json"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(from model: ModelAsset) {
        self.id = model.id
        self.sha256 = model.sha256
        self.displayName = model.displayName
        self.format = model.format.rawValue
        self.quantization = model.quantization
        self.parameterCountBillions = model.parameterCountBillions
        self.contextLength = model.contextLength
        self.sizeBytes = Int64(bitPattern: model.sizeBytes)
        self.cloneability = model.cloneability.kindCode
        self.cloneabilityReason = model.cloneability.reason
        self.metadataJSON = model.metadataJSON
        self.createdAt = model.createdAt
        self.updatedAt = model.updatedAt
    }

    func toDomain() -> ModelAsset {
        ModelAsset(
            id: id,
            sha256: sha256,
            displayName: displayName,
            format: ModelFormat(rawValue: format) ?? .unknown,
            quantization: quantization,
            parameterCountBillions: parameterCountBillions,
            contextLength: contextLength,
            sizeBytes: UInt64(bitPattern: sizeBytes),
            cloneability: Cloneability.from(kindCode: cloneability, reason: cloneabilityReason),
            metadataJSON: metadataJSON,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

struct ModelLocationRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "model_locations"

    let id: String
    let assetID: String
    let engineID: String?
    let sourceKind: String
    let path: String
    let manifestPath: String?
    let sizeBytes: Int64
    let inode: Int64?
    let volumeUUID: String?
    let isPrimary: Bool
    let isCloneOrLink: Bool
    let cloneStrategy: String?
    let isProtected: Bool
    let fileMtime: Date?
    let lastSeenAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case assetID = "asset_id"
        case engineID = "engine_id"
        case sourceKind = "source_kind"
        case path
        case manifestPath = "manifest_path"
        case sizeBytes = "size_bytes"
        case inode
        case volumeUUID = "volume_uuid"
        case isPrimary = "is_primary"
        case isCloneOrLink = "is_clone_or_link"
        case cloneStrategy = "clone_strategy"
        case isProtected = "is_protected"
        case fileMtime = "file_mtime"
        case lastSeenAt = "last_seen_at"
    }

    init(from model: ModelLocation) {
        self.id = model.id
        self.assetID = model.assetID
        self.engineID = model.engineID?.rawValue
        self.sourceKind = model.sourceKind.rawValue
        self.path = model.path
        self.manifestPath = model.manifestPath
        self.sizeBytes = Int64(bitPattern: model.sizeBytes)
        self.inode = model.inode.map { Int64(bitPattern: $0) }
        self.volumeUUID = model.volumeUUID
        self.isPrimary = model.isPrimary
        self.isCloneOrLink = model.isCloneOrLink
        self.cloneStrategy = model.cloneStrategy?.rawValue
        self.isProtected = model.isProtected
        self.fileMtime = model.fileMtime
        self.lastSeenAt = model.lastSeenAt
    }

    func toDomain() -> ModelLocation {
        ModelLocation(
            id: id,
            assetID: assetID,
            engineID: engineID.map { EngineID(rawValue: $0) },
            sourceKind: VaultSourceKind(rawValue: sourceKind) ?? .userFolder,
            path: path,
            manifestPath: manifestPath,
            sizeBytes: UInt64(bitPattern: sizeBytes),
            inode: inode.map { UInt64(bitPattern: $0) },
            volumeUUID: volumeUUID,
            isPrimary: isPrimary,
            isCloneOrLink: isCloneOrLink,
            cloneStrategy: cloneStrategy.flatMap { CloneStrategy(rawValue: $0) },
            isProtected: isProtected,
            fileMtime: fileMtime,
            lastSeenAt: lastSeenAt
        )
    }
}

struct VaultFolderRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "vault_folders"

    let id: String
    let path: String
    let sourceKind: String
    let engineID: String?
    let isEnabled: Bool
    let isReadOnly: Bool
    let lastScannedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case path
        case sourceKind = "source_kind"
        case engineID = "engine_id"
        case isEnabled = "is_enabled"
        case isReadOnly = "is_read_only"
        case lastScannedAt = "last_scanned_at"
    }

    init(from model: VaultFolder) {
        self.id = model.id
        self.path = model.path
        self.sourceKind = model.sourceKind.rawValue
        self.engineID = model.engineID?.rawValue
        self.isEnabled = model.isEnabled
        self.isReadOnly = model.isReadOnly
        self.lastScannedAt = model.lastScannedAt
    }

    func toDomain() -> VaultFolder {
        VaultFolder(
            id: id,
            path: path,
            sourceKind: VaultSourceKind(rawValue: sourceKind) ?? .userFolder,
            engineID: engineID.map { EngineID(rawValue: $0) },
            isEnabled: isEnabled,
            isReadOnly: isReadOnly,
            lastScannedAt: lastScannedAt
        )
    }
}

struct HashCacheRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "hash_cache"

    let path: String
    let sizeBytes: Int64
    let fileMtime: Date
    let inode: Int64?
    let sha256: String
    let hashedAt: Date

    enum CodingKeys: String, CodingKey {
        case path
        case sizeBytes = "size_bytes"
        case fileMtime = "file_mtime"
        case inode
        case sha256
        case hashedAt = "hashed_at"
    }

    init(from model: HashCacheEntry) {
        self.path = model.path
        self.sizeBytes = Int64(bitPattern: model.sizeBytes)
        self.fileMtime = model.fileMtime
        self.inode = model.inode.map { Int64(bitPattern: $0) }
        self.sha256 = model.sha256
        self.hashedAt = model.hashedAt
    }

    func toDomain() -> HashCacheEntry {
        HashCacheEntry(
            path: path,
            sizeBytes: UInt64(bitPattern: sizeBytes),
            fileMtime: fileMtime,
            inode: inode.map { UInt64(bitPattern: $0) },
            sha256: sha256,
            hashedAt: hashedAt
        )
    }
}

struct UndoJournalRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "undo_journal"

    let id: String
    let batchID: String
    let timestamp: Date
    let operation: String
    let sourcePath: String
    let destinationPath: String
    let backupPath: String?
    let sha256: String?
    let bytesAffected: Int64
    let status: String
    let errorMessage: String?
    let metadataJSON: String?

    enum CodingKeys: String, CodingKey {
        case id
        case batchID = "batch_id"
        case timestamp
        case operation
        case sourcePath = "source_path"
        case destinationPath = "destination_path"
        case backupPath = "backup_path"
        case sha256
        case bytesAffected = "bytes_affected"
        case status
        case errorMessage = "error_message"
        case metadataJSON = "metadata_json"
    }

    init(from model: UndoJournalEntry) {
        self.id = model.id
        self.batchID = model.batchID
        self.timestamp = model.timestamp
        self.operation = model.operation.rawValue
        self.sourcePath = model.sourcePath
        self.destinationPath = model.destinationPath
        self.backupPath = model.backupPath
        self.sha256 = model.sha256
        self.bytesAffected = Int64(bitPattern: model.bytesAffected)
        self.status = model.status.rawValue
        self.errorMessage = model.errorMessage
        self.metadataJSON = model.metadataJSON
    }

    func toDomain() -> UndoJournalEntry {
        UndoJournalEntry(
            id: id,
            batchID: batchID,
            timestamp: timestamp,
            operation: UndoOperationType(rawValue: operation) ?? .deduplicate,
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            backupPath: backupPath,
            sha256: sha256,
            bytesAffected: UInt64(bitPattern: bytesAffected),
            status: UndoEntryStatus(rawValue: status) ?? .pending,
            errorMessage: errorMessage,
            metadataJSON: metadataJSON
        )
    }
}

struct ModelAliasRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "model_aliases"

    let alias: String
    let targetsJSON: String
    let description: String?
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case alias
        case targetsJSON = "targets_json"
        case description
        case updatedAt = "updated_at"
    }
}

struct APIKeyRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "api_keys"

    let id: String
    let label: String
    let keyHash: String
    let keyPrefix: String
    let createdAt: Date
    let lastUsedAt: Date?
    let isRevoked: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case keyHash = "key_hash"
        case keyPrefix = "key_prefix"
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
        case isRevoked = "is_revoked"
    }

    init(from model: APIKeyRecord) {
        self.id = model.id
        self.label = model.label
        self.keyHash = model.keyHash
        self.keyPrefix = model.keyPrefix
        self.createdAt = model.createdAt
        self.lastUsedAt = model.lastUsedAt
        self.isRevoked = model.isRevoked
    }

    func toDomain() -> APIKeyRecord {
        APIKeyRecord(
            id: id,
            label: label,
            keyHash: keyHash,
            keyPrefix: keyPrefix,
            createdAt: createdAt,
            lastUsedAt: lastUsedAt,
            isRevoked: isRevoked
        )
    }
}

struct RequestLogRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "request_logs"

    let id: String
    let timestamp: Date
    let endpoint: String
    let requestedModel: String
    let resolvedEngineID: String?
    let resolvedModelID: String?
    let protocolFormat: String
    let streamed: Bool
    let statusCode: Int
    let promptTokens: Int?
    let completionTokens: Int?
    let latencyMs: Double
    let tokensPerSecond: Double?
    let fallbackAttempts: Int
    let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case endpoint
        case requestedModel = "requested_model"
        case resolvedEngineID = "resolved_engine_id"
        case resolvedModelID = "resolved_model_id"
        case protocolFormat = "protocol_format"
        case streamed
        case statusCode = "status_code"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case latencyMs = "latency_ms"
        case tokensPerSecond = "tokens_per_second"
        case fallbackAttempts = "fallback_attempts"
        case errorMessage = "error_message"
    }

    init(from model: RequestLogEntry) {
        self.id = model.id
        self.timestamp = model.timestamp
        self.endpoint = model.endpoint
        self.requestedModel = model.requestedModel
        self.resolvedEngineID = model.resolvedEngineID?.rawValue
        self.resolvedModelID = model.resolvedModelID
        self.protocolFormat = model.protocolFormat.rawValue
        self.streamed = model.streamed
        self.statusCode = model.statusCode
        self.promptTokens = model.promptTokens
        self.completionTokens = model.completionTokens
        self.latencyMs = model.latencyMs
        self.tokensPerSecond = model.tokensPerSecond
        self.fallbackAttempts = model.fallbackAttempts
        self.errorMessage = model.errorMessage
    }

    func toDomain() -> RequestLogEntry {
        RequestLogEntry(
            id: id,
            timestamp: timestamp,
            endpoint: endpoint,
            requestedModel: requestedModel,
            resolvedEngineID: resolvedEngineID.map { EngineID(rawValue: $0) },
            resolvedModelID: resolvedModelID,
            protocolFormat: RouterProtocolFormat(rawValue: protocolFormat) ?? .openAI,
            streamed: streamed,
            statusCode: statusCode,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            latencyMs: latencyMs,
            tokensPerSecond: tokensPerSecond,
            fallbackAttempts: fallbackAttempts,
            errorMessage: errorMessage
        )
    }
}

struct BenchmarkRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "benchmarks"

    let id: String
    let timestamp: Date
    let engineID: String
    let modelID: String
    let format: String
    let quantization: String?
    let parameterCountBillions: Double?
    let contextLength: Int
    let promptTPS: Double?
    let generationTPS: Double
    let peakMemoryBytes: Int64?
    let chipName: String

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case engineID = "engine_id"
        case modelID = "model_id"
        case format
        case quantization
        case parameterCountBillions = "parameter_count_b"
        case contextLength = "context_length"
        case promptTPS = "prompt_tps"
        case generationTPS = "generation_tps"
        case peakMemoryBytes = "peak_memory_bytes"
        case chipName = "chip_name"
    }

    init(from model: BenchmarkRecord) {
        self.id = model.id
        self.timestamp = model.timestamp
        self.engineID = model.engineID.rawValue
        self.modelID = model.modelID
        self.format = model.format.rawValue
        self.quantization = model.quantization
        self.parameterCountBillions = model.parameterCountBillions
        self.contextLength = model.contextLength
        self.promptTPS = model.promptTokensPerSecond
        self.generationTPS = model.generationTokensPerSecond
        self.peakMemoryBytes = model.peakMemoryBytes.map { Int64(bitPattern: $0) }
        self.chipName = model.chipName
    }

    func toDomain() -> BenchmarkRecord {
        BenchmarkRecord(
            id: id,
            timestamp: timestamp,
            engineID: EngineID(rawValue: engineID),
            modelID: modelID,
            format: ModelFormat(rawValue: format) ?? .unknown,
            quantization: quantization,
            parameterCountBillions: parameterCountBillions,
            contextLength: contextLength,
            promptTokensPerSecond: promptTPS,
            generationTokensPerSecond: generationTPS,
            peakMemoryBytes: peakMemoryBytes.map { UInt64(bitPattern: $0) },
            chipName: chipName
        )
    }
}

struct AppSettingRow: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "app_settings"

    let key: String
    let valueJSON: String
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case key
        case valueJSON = "value_json"
        case updatedAt = "updated_at"
    }
}
#endif
