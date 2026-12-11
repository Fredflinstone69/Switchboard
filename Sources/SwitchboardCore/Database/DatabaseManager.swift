import Foundation
import GRDB

/// Manages the SQLite database (`~/Library/Application Support/Switchboard/switchboard.sqlite`)
/// using GRDB with WAL mode and schema migrations.
public final class DatabaseManager: Sendable {
    private let writer: any DatabaseWriter

    public init(path: String) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        // DatabasePool automatically enables SQLite WAL mode for concurrent reads/writes.
        let pool = try DatabasePool(path: path, configuration: config)
        self.writer = pool
        try Self.migrator.migrate(pool)
    }

    /// Creates an ephemeral in-memory SQLite database for deterministic unit testing.
    public init(inMemory: Bool = true) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(configuration: config)
        self.writer = queue
        try Self.migrator.migrate(queue)
    }

    public static func live(paths: SwitchboardPaths = .live()) throws -> DatabaseManager {
        try paths.ensureDirectoriesExist()
        return try DatabaseManager(path: paths.databaseURL.path)
    }

    // MARK: - Schema Migrations

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            try db.create(table: "engine_configs") { t in
                t.column("engine_id", .text).primaryKey()
                t.column("is_enabled", .boolean).notNull().defaults(to: true)
                t.column("allow_control_observed", .boolean).notNull().defaults(to: false)
                t.column("custom_endpoint_url", .text)
                t.column("custom_data_dir", .text)
                t.column("updated_at", .datetime).notNull()
            }

            try db.create(table: "model_assets") { t in
                t.column("id", .text).primaryKey()
                t.column("sha256", .text).unique()
                t.column("display_name", .text).notNull()
                t.column("format", .text).notNull()
                t.column("quantization", .text)
                t.column("parameter_count_b", .double)
                t.column("context_length", .integer)
                t.column("size_bytes", .integer).notNull()
                t.column("cloneability", .text).notNull()
                t.column("cloneability_reason", .text)
                t.column("metadata_json", .text)
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
            }

            try db.create(table: "model_locations") { t in
                t.column("id", .text).primaryKey()
                t.column("asset_id", .text).notNull()
                    .references("model_assets", onDelete: .cascade)
                t.column("engine_id", .text)
                t.column("source_kind", .text).notNull()
                t.column("path", .text).notNull().unique()
                t.column("manifest_path", .text)
                t.column("size_bytes", .integer).notNull()
                t.column("inode", .integer)
                t.column("volume_uuid", .text)
                t.column("is_primary", .boolean).notNull().defaults(to: false)
                t.column("is_clone_or_link", .boolean).notNull().defaults(to: false)
                t.column("clone_strategy", .text)
                t.column("is_protected", .boolean).notNull().defaults(to: false)
                t.column("file_mtime", .datetime)
                t.column("last_seen_at", .datetime).notNull()
            }
            try db.create(index: "idx_model_locations_asset_id", on: "model_locations", columns: ["asset_id"])
            try db.create(index: "idx_model_locations_engine_id", on: "model_locations", columns: ["engine_id"])

            try db.create(table: "vault_folders") { t in
                t.column("id", .text).primaryKey()
                t.column("path", .text).notNull().unique()
                t.column("source_kind", .text).notNull()
                t.column("engine_id", .text)
                t.column("is_enabled", .boolean).notNull().defaults(to: true)
                t.column("is_read_only", .boolean).notNull().defaults(to: false)
                t.column("last_scanned_at", .datetime)
            }

            try db.create(table: "hash_cache") { t in
                t.column("path", .text).primaryKey()
                t.column("size_bytes", .integer).notNull()
                t.column("file_mtime", .datetime).notNull()
                t.column("inode", .integer)
                t.column("sha256", .text).notNull()
                t.column("hashed_at", .datetime).notNull()
            }

            try db.create(table: "undo_journal") { t in
                t.column("id", .text).primaryKey()
                t.column("batch_id", .text).notNull()
                t.column("timestamp", .datetime).notNull()
                t.column("operation", .text).notNull()
                t.column("source_path", .text).notNull()
                t.column("destination_path", .text).notNull()
                t.column("backup_path", .text)
                t.column("sha256", .text)
                t.column("bytes_affected", .integer).notNull().defaults(to: 0)
                t.column("status", .text).notNull()
                t.column("error_message", .text)
                t.column("metadata_json", .text)
            }
            try db.create(index: "idx_undo_journal_batch_id", on: "undo_journal", columns: ["batch_id"])
            try db.create(index: "idx_undo_journal_timestamp", on: "undo_journal", columns: ["timestamp"])

            try db.create(table: "model_aliases") { t in
                t.column("alias", .text).primaryKey()
                t.column("targets_json", .text).notNull()
                t.column("description", .text)
                t.column("updated_at", .datetime).notNull()
            }

            try db.create(table: "api_keys") { t in
                t.column("id", .text).primaryKey()
                t.column("label", .text).notNull()
                t.column("key_hash", .text).notNull().unique()
                t.column("key_prefix", .text).notNull()
                t.column("created_at", .datetime).notNull()
                t.column("last_used_at", .datetime)
                t.column("is_revoked", .boolean).notNull().defaults(to: false)
            }

            try db.create(table: "request_logs") { t in
                t.column("id", .text).primaryKey()
                t.column("timestamp", .datetime).notNull()
                t.column("endpoint", .text).notNull()
                t.column("requested_model", .text).notNull()
                t.column("resolved_engine_id", .text)
                t.column("resolved_model_id", .text)
                t.column("protocol_format", .text).notNull()
                t.column("streamed", .boolean).notNull()
                t.column("status_code", .integer).notNull()
                t.column("prompt_tokens", .integer)
                t.column("completion_tokens", .integer)
                t.column("latency_ms", .double).notNull()
                t.column("tokens_per_second", .double)
                t.column("fallback_attempts", .integer).notNull().defaults(to: 0)
                t.column("error_message", .text)
            }
            try db.create(index: "idx_request_logs_timestamp", on: "request_logs", columns: ["timestamp"])

            try db.create(table: "benchmarks") { t in
                t.column("id", .text).primaryKey()
                t.column("timestamp", .datetime).notNull()
                t.column("engine_id", .text).notNull()
                t.column("model_id", .text).notNull()
                t.column("format", .text).notNull()
                t.column("quantization", .text)
                t.column("parameter_count_b", .double)
                t.column("context_length", .integer).notNull()
                t.column("prompt_tps", .double)
                t.column("generation_tps", .double).notNull()
                t.column("peak_memory_bytes", .integer)
                t.column("chip_name", .text).notNull()
            }
            try db.create(index: "idx_benchmarks_engine_format", on: "benchmarks", columns: ["engine_id", "format"])

            try db.create(table: "app_settings") { t in
                t.column("key", .text).primaryKey()
                t.column("value_json", .text).notNull()
                t.column("updated_at", .datetime).notNull()
            }
        }

        return migrator
    }

    // MARK: - Engine Configs

    public func upsertEngineConfig(_ record: EngineConfigRecord) async throws {
        let row = EngineConfigRow(from: record)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchEngineConfig(for engineID: EngineID) async throws -> EngineConfigRecord? {
        try await writer.read { db in
            try EngineConfigRow.fetchOne(db, key: engineID.rawValue)?.toDomain()
        }
    }

    public func fetchAllEngineConfigs() async throws -> [EngineConfigRecord] {
        try await writer.read { db in
            try EngineConfigRow.fetchAll(db).map { $0.toDomain() }
        }
    }

    // MARK: - Model Vault Assets & Locations

    public func upsertAsset(_ asset: ModelAsset) async throws {
        let row = ModelAssetRow(from: asset)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchAsset(id: String) async throws -> ModelAsset? {
        try await writer.read { db in
            try ModelAssetRow.fetchOne(db, key: id)?.toDomain()
        }
    }

    public func fetchAsset(sha256: String) async throws -> ModelAsset? {
        try await writer.read { db in
            try ModelAssetRow
                .filter(Column("sha256") == sha256)
                .fetchOne(db)?
                .toDomain()
        }
    }

    public func upsertLocation(_ location: ModelLocation) async throws {
        let row = ModelLocationRow(from: location)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func deleteLocation(path: String) async throws {
        try await writer.write { db in
            _ = try ModelLocationRow
                .filter(Column("path") == path)
                .deleteAll(db)
        }
    }

    public func fetchAllAssetsWithLocations() async throws -> [VaultAssetDetail] {
        try await writer.read { db in
            let assetRows = try ModelAssetRow
                .order(Column("display_name").asc)
                .fetchAll(db)
            let locationRows = try ModelLocationRow.fetchAll(db)
            let grouped = Dictionary(grouping: locationRows, by: \.assetID)
            return assetRows.map { row in
                let locs = (grouped[row.id] ?? []).map { $0.toDomain() }
                return VaultAssetDetail(asset: row.toDomain(), locations: locs)
            }
        }
    }

    public func fetchLocations(forAssetID assetID: String) async throws -> [ModelLocation] {
        try await writer.read { db in
            try ModelLocationRow
                .filter(Column("asset_id") == assetID)
                .fetchAll(db)
                .map { $0.toDomain() }
        }
    }

    // MARK: - Vault Folders & Hash Cache

    public func upsertVaultFolder(_ folder: VaultFolder) async throws {
        let row = VaultFolderRow(from: folder)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchVaultFolders() async throws -> [VaultFolder] {
        try await writer.read { db in
            try VaultFolderRow.order(Column("path").asc).fetchAll(db).map { $0.toDomain() }
        }
    }

    public func fetchHashCache(forPath path: String) async throws -> HashCacheEntry? {
        try await writer.read { db in
            try HashCacheRow.fetchOne(db, key: path)?.toDomain()
        }
    }

    public func upsertHashCache(_ entry: HashCacheEntry) async throws {
        let row = HashCacheRow(from: entry)
        try await writer.write { db in
            try row.save(db)
        }
    }

    // MARK: - Undo Journal

    public func recordUndoEntry(_ entry: UndoJournalEntry) async throws {
        let row = UndoJournalRow(from: entry)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchUndoEntries(batchID: String) async throws -> [UndoJournalEntry] {
        try await writer.read { db in
            try UndoJournalRow
                .filter(Column("batch_id") == batchID)
                .order(Column("timestamp").desc)
                .fetchAll(db)
                .map { $0.toDomain() }
        }
    }

    public func fetchRecentUndoEntries(limit: Int = 100) async throws -> [UndoJournalEntry] {
        try await writer.read { db in
            try UndoJournalRow
                .order(Column("timestamp").desc)
                .limit(limit)
                .fetchAll(db)
                .map { $0.toDomain() }
        }
    }

    // MARK: - SmartRouter Aliases, Config, API Keys & Logs

    public func upsertAlias(_ alias: ModelAlias) async throws {
        let targetsData = try SwitchboardIPCCodec.encode(alias.targets)
        guard let targetsJSON = String(data: targetsData, encoding: .utf8) else {
            throw SwitchboardError.databaseError("Failed to UTF-8 encode alias targets")
        }
        let row = ModelAliasRow(
            alias: alias.alias,
            targetsJSON: targetsJSON,
            description: alias.description,
            updatedAt: alias.updatedAt
        )
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func deleteAlias(name: String) async throws {
        try await writer.write { db in
            _ = try ModelAliasRow.deleteOne(db, key: name)
        }
    }

    public func fetchAliases() async throws -> [ModelAlias] {
        let rows = try await writer.read { db in
            try ModelAliasRow.order(Column("alias").asc).fetchAll(db)
        }
        return try rows.map { row in
            let data = Data(row.targetsJSON.utf8)
            let targets = try SwitchboardIPCCodec.decode([RouteTarget].self, from: data)
            return ModelAlias(
                alias: row.alias,
                targets: targets,
                description: row.description,
                updatedAt: row.updatedAt
            )
        }
    }

    public func upsertAPIKey(_ record: APIKeyRecord) async throws {
        let row = APIKeyRow(from: record)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchAPIKeys() async throws -> [APIKeyRecord] {
        try await writer.read { db in
            try APIKeyRow.order(Column("created_at").desc).fetchAll(db).map { $0.toDomain() }
        }
    }

    public func fetchAPIKey(byHash hash: String) async throws -> APIKeyRecord? {
        try await writer.read { db in
            try APIKeyRow.filter(Column("key_hash") == hash).fetchOne(db)?.toDomain()
        }
    }

    public func revokeAPIKey(id: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE api_keys SET is_revoked = 1 WHERE id = ?",
                arguments: [id]
            )
        }
    }

    public func insertRequestLog(_ entry: RequestLogEntry) async throws {
        let row = RequestLogRow(from: entry)
        try await writer.write { db in
            try row.insert(db)
        }
    }

    public func fetchRecentRequestLogs(limit: Int = 200) async throws -> [RequestLogEntry] {
        try await writer.read { db in
            try RequestLogRow
                .order(Column("timestamp").desc)
                .limit(limit)
                .fetchAll(db)
                .map { $0.toDomain() }
        }
    }

    // MARK: - Benchmarks

    public func insertBenchmark(_ record: BenchmarkRecord) async throws {
        let row = BenchmarkRow(from: record)
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func fetchBenchmarks(limit: Int = 200) async throws -> [BenchmarkRecord] {
        try await writer.read { db in
            try BenchmarkRow
                .order(Column("timestamp").desc)
                .limit(limit)
                .fetchAll(db)
                .map { $0.toDomain() }
        }
    }

    // MARK: - Key-Value Settings (RouterConfig, MemoryPolicy, AppSettings)

    public func saveSetting<T: Encodable & Sendable>(_ value: T, forKey key: String) async throws {
        let data = try SwitchboardIPCCodec.encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw SwitchboardError.databaseError("Failed to encode setting '\(key)'")
        }
        let row = AppSettingRow(key: key, valueJSON: json, updatedAt: Date())
        try await writer.write { db in
            try row.save(db)
        }
    }

    public func loadSetting<T: Decodable & Sendable>(_ type: T.Type, forKey key: String) async throws -> T? {
        guard let row = try await writer.read({ db in
            try AppSettingRow.fetchOne(db, key: key)
        }) else {
            return nil
        }
        return try SwitchboardIPCCodec.decode(type, from: Data(row.valueJSON.utf8))
    }

    public func loadRouterConfig() async throws -> RouterConfig {
        try await loadSetting(RouterConfig.self, forKey: "router_config") ?? RouterConfig()
    }

    public func saveRouterConfig(_ config: RouterConfig) async throws {
        try await saveSetting(config, forKey: "router_config")
    }

    public func loadMemoryPolicy() async throws -> MemoryPolicy {
        try await loadSetting(MemoryPolicy.self, forKey: "memory_policy") ?? MemoryPolicy()
    }

    public func saveMemoryPolicy(_ policy: MemoryPolicy) async throws {
        try await saveSetting(policy, forKey: "memory_policy")
    }

    public func loadAppSettings() async throws -> AppSettings {
        try await loadSetting(AppSettings.self, forKey: "app_settings") ?? AppSettings()
    }

    public func saveAppSettings(_ settings: AppSettings) async throws {
        try await saveSetting(settings, forKey: "app_settings")
    }
}
