import Foundation
import Hummingbird
import SwitchboardCore

/// Scaffold for the local OpenAI (`/v1/*`) + Anthropic (`/v1/messages`) HTTP SmartRouter.
/// Owned by the `router` worker.
public actor SmartRouterServer: SmartRouterProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let memoryGovernor: any MemoryGovernorProtocol

    private var serverTask: Task<Void, Never>?
    private var isRunningFlag = false
    private var startedAt: Date?
    private var lastError: String?
    private var activeConnections = 0
    private var totalRequestsServed = 0

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        memoryGovernor: any MemoryGovernorProtocol
    ) {
        self.database = database
        self.registry = registry
        self.memoryGovernor = memoryGovernor
    }

    public func status() async -> RouterStatus {
        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        return RouterStatus(
            isRunning: isRunningFlag,
            bindHost: config.effectiveBindHost,
            port: config.port,
            exposeOnLAN: config.exposeOnLAN,
            exposeOnTailscale: config.exposeOnTailscale,
            requireAPIKey: config.effectiveRequireAPIKey,
            activeConnections: activeConnections,
            totalRequestsServed: totalRequestsServed,
            startedAt: startedAt,
            lastError: lastError
        )
    }

    public func start() async throws {
        guard !isRunningFlag else { return }
        let config = try await database.loadRouterConfig()
        let router = Self.buildHealthOnlyRouter()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.effectiveBindHost, port: Int(config.port)))
        )
        isRunningFlag = true
        startedAt = Date()
        lastError = nil
        serverTask = Task {
            do {
                try await app.runService()
            } catch {
                await self.markStopped(error: error.localizedDescription)
            }
        }
    }

    public func stop() async throws {
        serverTask?.cancel()
        serverTask = nil
        isRunningFlag = false
        startedAt = nil
    }

    private func markStopped(error: String?) {
        isRunningFlag = false
        lastError = error
    }

    /// Minimal Hummingbird router confirming end-to-end compilation & testability.
    /// The `router` worker expands this with `/v1/chat/completions`, `/v1/completions`,
    /// `/v1/embeddings`, `/v1/models`, `/v1/messages`, SSE translation, alias fallback, and API key auth.
    public static func buildHealthOnlyRouter() -> Router<BasicRequestContext> {
        let router = Router()
        router.get("/health") { _, _ in
            "{\"status\":\"ok\",\"service\":\"switchboard-router\"}"
        }
        return router
    }

    public func updateConfig(_ config: RouterConfig) async throws {
        try await database.saveRouterConfig(config)
    }

    public func currentConfig() async throws -> RouterConfig {
        try await database.loadRouterConfig()
    }

    public func listAliases() async throws -> [ModelAlias] {
        try await database.fetchAliases()
    }

    public func upsertAlias(_ alias: ModelAlias) async throws {
        try await database.upsertAlias(alias)
    }

    public func deleteAlias(name: String) async throws {
        try await database.deleteAlias(name: name)
    }

    public func createAPIKey(label: String) async throws -> CreatedAPIKey {
        let raw = "sb_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let prefix = String(raw.prefix(10))
        // Placeholder hash — `router` worker replaces with CryptoKit SHA256 hex digest.
        let record = APIKeyRecord(label: label, keyHash: raw, keyPrefix: prefix)
        try await database.upsertAPIKey(record)
        return CreatedAPIKey(record: record, plaintextKey: raw)
    }

    public func listAPIKeys() async throws -> [APIKeyRecord] {
        try await database.fetchAPIKeys()
    }

    public func revokeAPIKey(id: String) async throws {
        try await database.revokeAPIKey(id: id)
    }

    public func recentRequestLogs(limit: Int = 200) async throws -> [RequestLogEntry] {
        try await database.fetchRecentRequestLogs(limit: limit)
    }
}
