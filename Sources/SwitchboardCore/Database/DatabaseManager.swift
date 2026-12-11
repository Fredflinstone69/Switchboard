#if canImport(GRDB)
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
#else
import Foundation
import SQLite3

/// Native SQLite3 C-API fallback for `DatabaseManager` when compiling directly via Swift 6 CLT
/// without SwiftPM-linked GRDB. Uses the exact same schema, WAL mode, foreign keys, and public API.
public final class DatabaseManager: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw SwitchboardError.databaseError(msg)
        }
        self.db = handle
        try configureAndMigrate(enableWAL: true)
    }

    public init(inMemory: Bool = true) throws {
        var handle: OpaquePointer?
        let path = inMemory ? ":memory:" : ""
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open_v2(:memory:) failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw SwitchboardError.databaseError(msg)
        }
        self.db = handle
        try configureAndMigrate(enableWAL: false)
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        lock.unlock()
    }

    public static func live(paths: SwitchboardPaths = .live()) throws -> DatabaseManager {
        try paths.ensureDirectoriesExist()
        return try DatabaseManager(path: paths.databaseURL.path)
    }

    // MARK: - Low-Level SQLite Helpers

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let db else {
            throw SwitchboardError.databaseError("SQLite database handle is closed")
        }
        return try body(db)
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? lastError(db)
            if let errMsg { sqlite3_free(errMsg) }
            throw SwitchboardError.databaseError("SQLite error (\(rc)): \(msg)")
        }
    }

    private func lastError(_ db: OpaquePointer) -> String {
        sqlite3_errmsg(db).map { String(cString: $0) } ?? "Unknown SQLite error"
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SwitchboardError.databaseError("Prepare failed (\(rc)): \(lastError(db))")
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, Self.sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, index, Int64(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindBool(_ stmt: OpaquePointer, _ index: Int32, _ value: Bool) {
        sqlite3_bind_int64(stmt, index, value ? 1 : 0)
    }

    private func bindDate(_ stmt: OpaquePointer, _ index: Int32, _ value: Date?) {
        if let value {
            sqlite3_bind_double(stmt, index, value.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func colText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private func colInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private func colInt(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
        colInt64(stmt, index).map { Int($0) }
    }

    private func colDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private func colBool(_ stmt: OpaquePointer, _ index: Int32) -> Bool {
        sqlite3_column_int64(stmt, index) != 0
    }

    private func colDate(_ stmt: OpaquePointer, _ index: Int32) -> Date? {
        colDouble(stmt, index).map { Date(timeIntervalSince1970: $0) }
    }

    private func stepDone(_ db: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            throw SwitchboardError.databaseError("Step failed (\(rc)): \(lastError(db))")
        }
    }

    // MARK: - Schema Migration

    private func configureAndMigrate(enableWAL: Bool) throws {
        try withDB { db in
            try exec(db, "PRAGMA foreign_keys = ON;")
            try exec(db, "PRAGMA busy_timeout = 5000;")
            if enableWAL {
                try exec(db, "PRAGMA journal_mode = WAL;")
            }

            try exec(db, """
                CREATE TABLE IF NOT EXISTS engine_configs (
                    engine_id TEXT PRIMARY KEY,
                    is_enabled INTEGER NOT NULL DEFAULT 1,
                    allow_control_observed INTEGER NOT NULL DEFAULT 0,
                    custom_endpoint_url TEXT,
                    custom_data_dir TEXT,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS model_assets (
                    id TEXT PRIMARY KEY,
                    sha256 TEXT UNIQUE,
                    display_name TEXT NOT NULL,
                    format TEXT NOT NULL,
                    quantization TEXT,
                    parameter_count_b REAL,
                    context_length INTEGER,
                    size_bytes INTEGER NOT NULL,
                    cloneability TEXT NOT NULL,
                    cloneability_reason TEXT,
                    metadata_json TEXT,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS model_locations (
                    id TEXT PRIMARY KEY,
                    asset_id TEXT NOT NULL REFERENCES model_assets(id) ON DELETE CASCADE,
                    engine_id TEXT,
                    source_kind TEXT NOT NULL,
                    path TEXT NOT NULL UNIQUE,
                    manifest_path TEXT,
                    size_bytes INTEGER NOT NULL,
                    inode INTEGER,
                    volume_uuid TEXT,
                    is_primary INTEGER NOT NULL DEFAULT 0,
                    is_clone_or_link INTEGER NOT NULL DEFAULT 0,
                    clone_strategy TEXT,
                    is_protected INTEGER NOT NULL DEFAULT 0,
                    file_mtime REAL,
                    last_seen_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_model_locations_asset_id ON model_locations(asset_id);
                CREATE INDEX IF NOT EXISTS idx_model_locations_engine_id ON model_locations(engine_id);

                CREATE TABLE IF NOT EXISTS vault_folders (
                    id TEXT PRIMARY KEY,
                    path TEXT NOT NULL UNIQUE,
                    source_kind TEXT NOT NULL,
                    engine_id TEXT,
                    is_enabled INTEGER NOT NULL DEFAULT 1,
                    is_read_only INTEGER NOT NULL DEFAULT 0,
                    last_scanned_at REAL
                );

                CREATE TABLE IF NOT EXISTS hash_cache (
                    path TEXT PRIMARY KEY,
                    size_bytes INTEGER NOT NULL,
                    file_mtime REAL NOT NULL,
                    inode INTEGER,
                    sha256 TEXT NOT NULL,
                    hashed_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS undo_journal (
                    id TEXT PRIMARY KEY,
                    batch_id TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    operation TEXT NOT NULL,
                    source_path TEXT NOT NULL,
                    destination_path TEXT NOT NULL,
                    backup_path TEXT,
                    sha256 TEXT,
                    bytes_affected INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL,
                    error_message TEXT,
                    metadata_json TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_undo_journal_batch_id ON undo_journal(batch_id);
                CREATE INDEX IF NOT EXISTS idx_undo_journal_timestamp ON undo_journal(timestamp);

                CREATE TABLE IF NOT EXISTS model_aliases (
                    alias TEXT PRIMARY KEY,
                    targets_json TEXT NOT NULL,
                    description TEXT,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS api_keys (
                    id TEXT PRIMARY KEY,
                    label TEXT NOT NULL,
                    key_hash TEXT NOT NULL UNIQUE,
                    key_prefix TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    last_used_at REAL,
                    is_revoked INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS request_logs (
                    id TEXT PRIMARY KEY,
                    timestamp REAL NOT NULL,
                    endpoint TEXT NOT NULL,
                    requested_model TEXT NOT NULL,
                    resolved_engine_id TEXT,
                    resolved_model_id TEXT,
                    protocol_format TEXT NOT NULL,
                    streamed INTEGER NOT NULL,
                    status_code INTEGER NOT NULL,
                    prompt_tokens INTEGER,
                    completion_tokens INTEGER,
                    latency_ms REAL NOT NULL,
                    tokens_per_second REAL,
                    fallback_attempts INTEGER NOT NULL DEFAULT 0,
                    error_message TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_request_logs_timestamp ON request_logs(timestamp);

                CREATE TABLE IF NOT EXISTS benchmarks (
                    id TEXT PRIMARY KEY,
                    timestamp REAL NOT NULL,
                    engine_id TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    format TEXT NOT NULL,
                    quantization TEXT,
                    parameter_count_b REAL,
                    context_length INTEGER NOT NULL,
                    prompt_tps REAL,
                    generation_tps REAL NOT NULL,
                    peak_memory_bytes INTEGER,
                    chip_name TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_benchmarks_engine_format ON benchmarks(engine_id, format);

                CREATE TABLE IF NOT EXISTS app_settings (
                    key TEXT PRIMARY KEY,
                    value_json TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );
            """)
        }
    }

    // MARK: - Engine Configs

    public func upsertEngineConfig(_ record: EngineConfigRecord) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO engine_configs
                    (engine_id, is_enabled, allow_control_observed, custom_endpoint_url, custom_data_dir, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(engine_id) DO UPDATE SET
                    is_enabled = excluded.is_enabled,
                    allow_control_observed = excluded.allow_control_observed,
                    custom_endpoint_url = excluded.custom_endpoint_url,
                    custom_data_dir = excluded.custom_data_dir,
                    updated_at = excluded.updated_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.engineID.rawValue)
            bindBool(stmt, 2, record.isEnabled)
            bindBool(stmt, 3, record.allowControlOfObserved)
            bindText(stmt, 4, record.customEndpointURL)
            bindText(stmt, 5, record.customDataDir)
            bindDate(stmt, 6, record.updatedAt)
            try stepDone(db, stmt)
        }
    }

    public func fetchEngineConfig(for engineID: EngineID) async throws -> EngineConfigRecord? {
        try withDB { db in
            let sql = """
                SELECT engine_id, is_enabled, allow_control_observed, custom_endpoint_url, custom_data_dir, updated_at
                FROM engine_configs WHERE engine_id = ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, engineID.rawValue)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return EngineConfigRecord(
                engineID: EngineID(rawValue: colText(stmt, 0) ?? engineID.rawValue),
                isEnabled: colBool(stmt, 1),
                allowControlOfObserved: colBool(stmt, 2),
                customEndpointURL: colText(stmt, 3),
                customDataDir: colText(stmt, 4),
                updatedAt: colDate(stmt, 5) ?? Date()
            )
        }
    }

    public func fetchAllEngineConfigs() async throws -> [EngineConfigRecord] {
        try withDB { db in
            let sql = """
                SELECT engine_id, is_enabled, allow_control_observed, custom_endpoint_url, custom_data_dir, updated_at
                FROM engine_configs;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            var results: [EngineConfigRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(EngineConfigRecord(
                    engineID: EngineID(rawValue: colText(stmt, 0) ?? ""),
                    isEnabled: colBool(stmt, 1),
                    allowControlOfObserved: colBool(stmt, 2),
                    customEndpointURL: colText(stmt, 3),
                    customDataDir: colText(stmt, 4),
                    updatedAt: colDate(stmt, 5) ?? Date()
                ))
            }
            return results
        }
    }

    // MARK: - Model Vault Assets & Locations

    private func decodeAsset(_ stmt: OpaquePointer) -> ModelAsset {
        ModelAsset(
            id: colText(stmt, 0) ?? "",
            sha256: colText(stmt, 1),
            displayName: colText(stmt, 2) ?? "",
            format: ModelFormat(rawValue: colText(stmt, 3) ?? "") ?? .unknown,
            quantization: colText(stmt, 4),
            parameterCountBillions: colDouble(stmt, 5),
            contextLength: colInt(stmt, 6),
            sizeBytes: UInt64(bitPattern: colInt64(stmt, 7) ?? 0),
            cloneability: Cloneability.from(kindCode: colText(stmt, 8) ?? "cloneable", reason: colText(stmt, 9)),
            metadataJSON: colText(stmt, 10),
            createdAt: colDate(stmt, 11) ?? Date(),
            updatedAt: colDate(stmt, 12) ?? Date()
        )
    }

    private func decodeLocation(_ stmt: OpaquePointer) -> ModelLocation {
        ModelLocation(
            id: colText(stmt, 0) ?? "",
            assetID: colText(stmt, 1) ?? "",
            engineID: colText(stmt, 2).map { EngineID(rawValue: $0) },
            sourceKind: VaultSourceKind(rawValue: colText(stmt, 3) ?? "") ?? .userFolder,
            path: colText(stmt, 4) ?? "",
            manifestPath: colText(stmt, 5),
            sizeBytes: UInt64(bitPattern: colInt64(stmt, 6) ?? 0),
            inode: colInt64(stmt, 7).map { UInt64(bitPattern: $0) },
            volumeUUID: colText(stmt, 8),
            isPrimary: colBool(stmt, 9),
            isCloneOrLink: colBool(stmt, 10),
            cloneStrategy: colText(stmt, 11).flatMap { CloneStrategy(rawValue: $0) },
            isProtected: colBool(stmt, 12),
            fileMtime: colDate(stmt, 13),
            lastSeenAt: colDate(stmt, 14) ?? Date()
        )
    }

    public func upsertAsset(_ asset: ModelAsset) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO model_assets
                    (id, sha256, display_name, format, quantization, parameter_count_b, context_length,
                     size_bytes, cloneability, cloneability_reason, metadata_json, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    sha256 = excluded.sha256,
                    display_name = excluded.display_name,
                    format = excluded.format,
                    quantization = excluded.quantization,
                    parameter_count_b = excluded.parameter_count_b,
                    context_length = excluded.context_length,
                    size_bytes = excluded.size_bytes,
                    cloneability = excluded.cloneability,
                    cloneability_reason = excluded.cloneability_reason,
                    metadata_json = excluded.metadata_json,
                    updated_at = excluded.updated_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, asset.id)
            bindText(stmt, 2, asset.sha256)
            bindText(stmt, 3, asset.displayName)
            bindText(stmt, 4, asset.format.rawValue)
            bindText(stmt, 5, asset.quantization)
            bindDouble(stmt, 6, asset.parameterCountBillions)
            bindInt(stmt, 7, asset.contextLength)
            bindInt64(stmt, 8, Int64(bitPattern: asset.sizeBytes))
            bindText(stmt, 9, asset.cloneability.kindCode)
            bindText(stmt, 10, asset.cloneability.reason)
            bindText(stmt, 11, asset.metadataJSON)
            bindDate(stmt, 12, asset.createdAt)
            bindDate(stmt, 13, asset.updatedAt)
            try stepDone(db, stmt)
        }
    }

    public func fetchAsset(id: String) async throws -> ModelAsset? {
        try withDB { db in
            let sql = """
                SELECT id, sha256, display_name, format, quantization, parameter_count_b, context_length,
                       size_bytes, cloneability, cloneability_reason, metadata_json, created_at, updated_at
                FROM model_assets WHERE id = ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decodeAsset(stmt)
        }
    }

    public func fetchAsset(sha256: String) async throws -> ModelAsset? {
        try withDB { db in
            let sql = """
                SELECT id, sha256, display_name, format, quantization, parameter_count_b, context_length,
                       size_bytes, cloneability, cloneability_reason, metadata_json, created_at, updated_at
                FROM model_assets WHERE sha256 = ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sha256)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decodeAsset(stmt)
        }
    }

    public func upsertLocation(_ location: ModelLocation) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO model_locations
                    (id, asset_id, engine_id, source_kind, path, manifest_path, size_bytes, inode,
                     volume_uuid, is_primary, is_clone_or_link, clone_strategy, is_protected, file_mtime, last_seen_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    id = excluded.id,
                    asset_id = excluded.asset_id,
                    engine_id = excluded.engine_id,
                    source_kind = excluded.source_kind,
                    manifest_path = excluded.manifest_path,
                    size_bytes = excluded.size_bytes,
                    inode = excluded.inode,
                    volume_uuid = excluded.volume_uuid,
                    is_primary = excluded.is_primary,
                    is_clone_or_link = excluded.is_clone_or_link,
                    clone_strategy = excluded.clone_strategy,
                    is_protected = excluded.is_protected,
                    file_mtime = excluded.file_mtime,
                    last_seen_at = excluded.last_seen_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, location.id)
            bindText(stmt, 2, location.assetID)
            bindText(stmt, 3, location.engineID?.rawValue)
            bindText(stmt, 4, location.sourceKind.rawValue)
            bindText(stmt, 5, location.path)
            bindText(stmt, 6, location.manifestPath)
            bindInt64(stmt, 7, Int64(bitPattern: location.sizeBytes))
            bindInt64(stmt, 8, location.inode.map { Int64(bitPattern: $0) })
            bindText(stmt, 9, location.volumeUUID)
            bindBool(stmt, 10, location.isPrimary)
            bindBool(stmt, 11, location.isCloneOrLink)
            bindText(stmt, 12, location.cloneStrategy?.rawValue)
            bindBool(stmt, 13, location.isProtected)
            bindDate(stmt, 14, location.fileMtime)
            bindDate(stmt, 15, location.lastSeenAt)
            try stepDone(db, stmt)
        }
    }

    public func deleteLocation(path: String) async throws {
        try withDB { db in
            let stmt = try prepare(db, "DELETE FROM model_locations WHERE path = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, path)
            try stepDone(db, stmt)
        }
    }

    public func fetchAllAssetsWithLocations() async throws -> [VaultAssetDetail] {
        try withDB { db in
            let assetSQL = """
                SELECT id, sha256, display_name, format, quantization, parameter_count_b, context_length,
                       size_bytes, cloneability, cloneability_reason, metadata_json, created_at, updated_at
                FROM model_assets ORDER BY display_name ASC;
            """
            let aStmt = try prepare(db, assetSQL)
            defer { sqlite3_finalize(aStmt) }
            var assets: [ModelAsset] = []
            while sqlite3_step(aStmt) == SQLITE_ROW {
                assets.append(decodeAsset(aStmt))
            }

            let locSQL = """
                SELECT id, asset_id, engine_id, source_kind, path, manifest_path, size_bytes, inode,
                       volume_uuid, is_primary, is_clone_or_link, clone_strategy, is_protected, file_mtime, last_seen_at
                FROM model_locations;
            """
            let lStmt = try prepare(db, locSQL)
            defer { sqlite3_finalize(lStmt) }
            var locations: [ModelLocation] = []
            while sqlite3_step(lStmt) == SQLITE_ROW {
                locations.append(decodeLocation(lStmt))
            }

            let grouped = Dictionary(grouping: locations, by: \.assetID)
            return assets.map { asset in
                VaultAssetDetail(asset: asset, locations: grouped[asset.id] ?? [])
            }
        }
    }

    public func fetchLocations(forAssetID assetID: String) async throws -> [ModelLocation] {
        try withDB { db in
            let sql = """
                SELECT id, asset_id, engine_id, source_kind, path, manifest_path, size_bytes, inode,
                       volume_uuid, is_primary, is_clone_or_link, clone_strategy, is_protected, file_mtime, last_seen_at
                FROM model_locations WHERE asset_id = ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, assetID)
            var results: [ModelLocation] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(decodeLocation(stmt))
            }
            return results
        }
    }

    // MARK: - Vault Folders & Hash Cache

    public func upsertVaultFolder(_ folder: VaultFolder) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO vault_folders (id, path, source_kind, engine_id, is_enabled, is_read_only, last_scanned_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    id = excluded.id,
                    source_kind = excluded.source_kind,
                    engine_id = excluded.engine_id,
                    is_enabled = excluded.is_enabled,
                    is_read_only = excluded.is_read_only,
                    last_scanned_at = excluded.last_scanned_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, folder.id)
            bindText(stmt, 2, folder.path)
            bindText(stmt, 3, folder.sourceKind.rawValue)
            bindText(stmt, 4, folder.engineID?.rawValue)
            bindBool(stmt, 5, folder.isEnabled)
            bindBool(stmt, 6, folder.isReadOnly)
            bindDate(stmt, 7, folder.lastScannedAt)
            try stepDone(db, stmt)
        }
    }

    public func fetchVaultFolders() async throws -> [VaultFolder] {
        try withDB { db in
            let sql = """
                SELECT id, path, source_kind, engine_id, is_enabled, is_read_only, last_scanned_at
                FROM vault_folders ORDER BY path ASC;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            var results: [VaultFolder] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(VaultFolder(
                    id: colText(stmt, 0) ?? "",
                    path: colText(stmt, 1) ?? "",
                    sourceKind: VaultSourceKind(rawValue: colText(stmt, 2) ?? "") ?? .userFolder,
                    engineID: colText(stmt, 3).map { EngineID(rawValue: $0) },
                    isEnabled: colBool(stmt, 4),
                    isReadOnly: colBool(stmt, 5),
                    lastScannedAt: colDate(stmt, 6)
                ))
            }
            return results
        }
    }

    public func fetchHashCache(forPath path: String) async throws -> HashCacheEntry? {
        try withDB { db in
            let sql = "SELECT path, size_bytes, file_mtime, inode, sha256, hashed_at FROM hash_cache WHERE path = ?;"
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, path)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return HashCacheEntry(
                path: colText(stmt, 0) ?? path,
                sizeBytes: UInt64(bitPattern: colInt64(stmt, 1) ?? 0),
                fileMtime: colDate(stmt, 2) ?? Date(),
                inode: colInt64(stmt, 3).map { UInt64(bitPattern: $0) },
                sha256: colText(stmt, 4) ?? "",
                hashedAt: colDate(stmt, 5) ?? Date()
            )
        }
    }

    public func upsertHashCache(_ entry: HashCacheEntry) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO hash_cache (path, size_bytes, file_mtime, inode, sha256, hashed_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    size_bytes = excluded.size_bytes,
                    file_mtime = excluded.file_mtime,
                    inode = excluded.inode,
                    sha256 = excluded.sha256,
                    hashed_at = excluded.hashed_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.path)
            bindInt64(stmt, 2, Int64(bitPattern: entry.sizeBytes))
            bindDate(stmt, 3, entry.fileMtime)
            bindInt64(stmt, 4, entry.inode.map { Int64(bitPattern: $0) })
            bindText(stmt, 5, entry.sha256)
            bindDate(stmt, 6, entry.hashedAt)
            try stepDone(db, stmt)
        }
    }

    // MARK: - Undo Journal

    private func decodeUndo(_ stmt: OpaquePointer) -> UndoJournalEntry {
        UndoJournalEntry(
            id: colText(stmt, 0) ?? "",
            batchID: colText(stmt, 1) ?? "",
            timestamp: colDate(stmt, 2) ?? Date(),
            operation: UndoOperationType(rawValue: colText(stmt, 3) ?? "") ?? .deduplicate,
            sourcePath: colText(stmt, 4) ?? "",
            destinationPath: colText(stmt, 5) ?? "",
            backupPath: colText(stmt, 6),
            sha256: colText(stmt, 7),
            bytesAffected: UInt64(bitPattern: colInt64(stmt, 8) ?? 0),
            status: UndoEntryStatus(rawValue: colText(stmt, 9) ?? "") ?? .pending,
            errorMessage: colText(stmt, 10),
            metadataJSON: colText(stmt, 11)
        )
    }

    public func recordUndoEntry(_ entry: UndoJournalEntry) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO undo_journal
                    (id, batch_id, timestamp, operation, source_path, destination_path, backup_path,
                     sha256, bytes_affected, status, error_message, metadata_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    status = excluded.status,
                    error_message = excluded.error_message,
                    backup_path = excluded.backup_path,
                    bytes_affected = excluded.bytes_affected,
                    metadata_json = excluded.metadata_json;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id)
            bindText(stmt, 2, entry.batchID)
            bindDate(stmt, 3, entry.timestamp)
            bindText(stmt, 4, entry.operation.rawValue)
            bindText(stmt, 5, entry.sourcePath)
            bindText(stmt, 6, entry.destinationPath)
            bindText(stmt, 7, entry.backupPath)
            bindText(stmt, 8, entry.sha256)
            bindInt64(stmt, 9, Int64(bitPattern: entry.bytesAffected))
            bindText(stmt, 10, entry.status.rawValue)
            bindText(stmt, 11, entry.errorMessage)
            bindText(stmt, 12, entry.metadataJSON)
            try stepDone(db, stmt)
        }
    }

    public func fetchUndoEntries(batchID: String) async throws -> [UndoJournalEntry] {
        try withDB { db in
            let sql = """
                SELECT id, batch_id, timestamp, operation, source_path, destination_path, backup_path,
                       sha256, bytes_affected, status, error_message, metadata_json
                FROM undo_journal WHERE batch_id = ? ORDER BY timestamp DESC;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, batchID)
            var results: [UndoJournalEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(decodeUndo(stmt))
            }
            return results
        }
    }

    public func fetchRecentUndoEntries(limit: Int = 100) async throws -> [UndoJournalEntry] {
        try withDB { db in
            let sql = """
                SELECT id, batch_id, timestamp, operation, source_path, destination_path, backup_path,
                       sha256, bytes_affected, status, error_message, metadata_json
                FROM undo_journal ORDER BY timestamp DESC LIMIT ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindInt(stmt, 1, limit)
            var results: [UndoJournalEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(decodeUndo(stmt))
            }
            return results
        }
    }

    // MARK: - SmartRouter Aliases, API Keys & Logs

    public func upsertAlias(_ alias: ModelAlias) async throws {
        let targetsData = try SwitchboardIPCCodec.encode(alias.targets)
        guard let targetsJSON = String(data: targetsData, encoding: .utf8) else {
            throw SwitchboardError.databaseError("Failed to UTF-8 encode alias targets")
        }
        try withDB { db in
            let sql = """
                INSERT INTO model_aliases (alias, targets_json, description, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(alias) DO UPDATE SET
                    targets_json = excluded.targets_json,
                    description = excluded.description,
                    updated_at = excluded.updated_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, alias.alias)
            bindText(stmt, 2, targetsJSON)
            bindText(stmt, 3, alias.description)
            bindDate(stmt, 4, alias.updatedAt)
            try stepDone(db, stmt)
        }
    }

    public func deleteAlias(name: String) async throws {
        try withDB { db in
            let stmt = try prepare(db, "DELETE FROM model_aliases WHERE alias = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, name)
            try stepDone(db, stmt)
        }
    }

    public func fetchAliases() async throws -> [ModelAlias] {
        let rows: [(String, String, String?, Date)] = try withDB { db in
            let sql = "SELECT alias, targets_json, description, updated_at FROM model_aliases ORDER BY alias ASC;"
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            var out: [(String, String, String?, Date)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append((
                    colText(stmt, 0) ?? "",
                    colText(stmt, 1) ?? "[]",
                    colText(stmt, 2),
                    colDate(stmt, 3) ?? Date()
                ))
            }
            return out
        }
        return try rows.map { alias, targetsJSON, desc, updatedAt in
            let targets = try SwitchboardIPCCodec.decode([RouteTarget].self, from: Data(targetsJSON.utf8))
            return ModelAlias(alias: alias, targets: targets, description: desc, updatedAt: updatedAt)
        }
    }

    public func upsertAPIKey(_ record: APIKeyRecord) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO api_keys (id, label, key_hash, key_prefix, created_at, last_used_at, is_revoked)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    label = excluded.label,
                    last_used_at = excluded.last_used_at,
                    is_revoked = excluded.is_revoked;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id)
            bindText(stmt, 2, record.label)
            bindText(stmt, 3, record.keyHash)
            bindText(stmt, 4, record.keyPrefix)
            bindDate(stmt, 5, record.createdAt)
            bindDate(stmt, 6, record.lastUsedAt)
            bindBool(stmt, 7, record.isRevoked)
            try stepDone(db, stmt)
        }
    }

    private func decodeAPIKey(_ stmt: OpaquePointer) -> APIKeyRecord {
        APIKeyRecord(
            id: colText(stmt, 0) ?? "",
            label: colText(stmt, 1) ?? "",
            keyHash: colText(stmt, 2) ?? "",
            keyPrefix: colText(stmt, 3) ?? "",
            createdAt: colDate(stmt, 4) ?? Date(),
            lastUsedAt: colDate(stmt, 5),
            isRevoked: colBool(stmt, 6)
        )
    }

    public func fetchAPIKeys() async throws -> [APIKeyRecord] {
        try withDB { db in
            let sql = """
                SELECT id, label, key_hash, key_prefix, created_at, last_used_at, is_revoked
                FROM api_keys ORDER BY created_at DESC;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            var results: [APIKeyRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(decodeAPIKey(stmt))
            }
            return results
        }
    }

    public func fetchAPIKey(byHash hash: String) async throws -> APIKeyRecord? {
        try withDB { db in
            let sql = """
                SELECT id, label, key_hash, key_prefix, created_at, last_used_at, is_revoked
                FROM api_keys WHERE key_hash = ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, hash)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decodeAPIKey(stmt)
        }
    }

    public func revokeAPIKey(id: String) async throws {
        try withDB { db in
            let stmt = try prepare(db, "UPDATE api_keys SET is_revoked = 1 WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            try stepDone(db, stmt)
        }
    }

    public func insertRequestLog(_ entry: RequestLogEntry) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO request_logs
                    (id, timestamp, endpoint, requested_model, resolved_engine_id, resolved_model_id,
                     protocol_format, streamed, status_code, prompt_tokens, completion_tokens,
                     latency_ms, tokens_per_second, fallback_attempts, error_message)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id)
            bindDate(stmt, 2, entry.timestamp)
            bindText(stmt, 3, entry.endpoint)
            bindText(stmt, 4, entry.requestedModel)
            bindText(stmt, 5, entry.resolvedEngineID?.rawValue)
            bindText(stmt, 6, entry.resolvedModelID)
            bindText(stmt, 7, entry.protocolFormat.rawValue)
            bindBool(stmt, 8, entry.streamed)
            bindInt(stmt, 9, entry.statusCode)
            bindInt(stmt, 10, entry.promptTokens)
            bindInt(stmt, 11, entry.completionTokens)
            bindDouble(stmt, 12, entry.latencyMs)
            bindDouble(stmt, 13, entry.tokensPerSecond)
            bindInt(stmt, 14, entry.fallbackAttempts)
            bindText(stmt, 15, entry.errorMessage)
            try stepDone(db, stmt)
        }
    }

    public func fetchRecentRequestLogs(limit: Int = 200) async throws -> [RequestLogEntry] {
        try withDB { db in
            let sql = """
                SELECT id, timestamp, endpoint, requested_model, resolved_engine_id, resolved_model_id,
                       protocol_format, streamed, status_code, prompt_tokens, completion_tokens,
                       latency_ms, tokens_per_second, fallback_attempts, error_message
                FROM request_logs ORDER BY timestamp DESC LIMIT ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindInt(stmt, 1, limit)
            var results: [RequestLogEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(RequestLogEntry(
                    id: colText(stmt, 0) ?? "",
                    timestamp: colDate(stmt, 1) ?? Date(),
                    endpoint: colText(stmt, 2) ?? "",
                    requestedModel: colText(stmt, 3) ?? "",
                    resolvedEngineID: colText(stmt, 4).map { EngineID(rawValue: $0) },
                    resolvedModelID: colText(stmt, 5),
                    protocolFormat: RouterProtocolFormat(rawValue: colText(stmt, 6) ?? "") ?? .openAI,
                    streamed: colBool(stmt, 7),
                    statusCode: colInt(stmt, 8) ?? 200,
                    promptTokens: colInt(stmt, 9),
                    completionTokens: colInt(stmt, 10),
                    latencyMs: colDouble(stmt, 11) ?? 0,
                    tokensPerSecond: colDouble(stmt, 12),
                    fallbackAttempts: colInt(stmt, 13) ?? 0,
                    errorMessage: colText(stmt, 14)
                ))
            }
            return results
        }
    }

    // MARK: - Benchmarks

    public func insertBenchmark(_ record: BenchmarkRecord) async throws {
        try withDB { db in
            let sql = """
                INSERT INTO benchmarks
                    (id, timestamp, engine_id, model_id, format, quantization, parameter_count_b,
                     context_length, prompt_tps, generation_tps, peak_memory_bytes, chip_name)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    generation_tps = excluded.generation_tps,
                    prompt_tps = excluded.prompt_tps,
                    peak_memory_bytes = excluded.peak_memory_bytes;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id)
            bindDate(stmt, 2, record.timestamp)
            bindText(stmt, 3, record.engineID.rawValue)
            bindText(stmt, 4, record.modelID)
            bindText(stmt, 5, record.format.rawValue)
            bindText(stmt, 6, record.quantization)
            bindDouble(stmt, 7, record.parameterCountBillions)
            bindInt(stmt, 8, record.contextLength)
            bindDouble(stmt, 9, record.promptTokensPerSecond)
            bindDouble(stmt, 10, record.generationTokensPerSecond)
            bindInt64(stmt, 11, record.peakMemoryBytes.map { Int64(bitPattern: $0) })
            bindText(stmt, 12, record.chipName)
            try stepDone(db, stmt)
        }
    }

    public func fetchBenchmarks(limit: Int = 200) async throws -> [BenchmarkRecord] {
        try withDB { db in
            let sql = """
                SELECT id, timestamp, engine_id, model_id, format, quantization, parameter_count_b,
                       context_length, prompt_tps, generation_tps, peak_memory_bytes, chip_name
                FROM benchmarks ORDER BY timestamp DESC LIMIT ?;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindInt(stmt, 1, limit)
            var results: [BenchmarkRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(BenchmarkRecord(
                    id: colText(stmt, 0) ?? "",
                    timestamp: colDate(stmt, 1) ?? Date(),
                    engineID: EngineID(rawValue: colText(stmt, 2) ?? ""),
                    modelID: colText(stmt, 3) ?? "",
                    format: ModelFormat(rawValue: colText(stmt, 4) ?? "") ?? .unknown,
                    quantization: colText(stmt, 5),
                    parameterCountBillions: colDouble(stmt, 6),
                    contextLength: colInt(stmt, 7) ?? 0,
                    promptTokensPerSecond: colDouble(stmt, 8),
                    generationTokensPerSecond: colDouble(stmt, 9) ?? 0,
                    peakMemoryBytes: colInt64(stmt, 10).map { UInt64(bitPattern: $0) },
                    chipName: colText(stmt, 11) ?? ""
                ))
            }
            return results
        }
    }

    // MARK: - Key-Value Settings

    public func saveSetting<T: Encodable & Sendable>(_ value: T, forKey key: String) async throws {
        let data = try SwitchboardIPCCodec.encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw SwitchboardError.databaseError("Failed to encode setting '\(key)'")
        }
        try withDB { db in
            let sql = """
                INSERT INTO app_settings (key, value_json, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                    value_json = excluded.value_json,
                    updated_at = excluded.updated_at;
            """
            let stmt = try prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, json)
            bindDate(stmt, 3, Date())
            try stepDone(db, stmt)
        }
    }

    public func loadSetting<T: Decodable & Sendable>(_ type: T.Type, forKey key: String) async throws -> T? {
        let json: String? = try withDB { db in
            let stmt = try prepare(db, "SELECT value_json FROM app_settings WHERE key = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return colText(stmt, 0)
        }
        guard let json else { return nil }
        return try SwitchboardIPCCodec.decode(type, from: Data(json.utf8))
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
#endif
