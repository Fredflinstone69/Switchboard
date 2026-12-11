import Foundation

/// Memory Governor ("Traffic Cop") controlling unified memory budgets and LRU/idle eviction.
public protocol MemoryGovernorProtocol: Sendable {
    func currentPolicy() async throws -> MemoryPolicy
    func updatePolicy(_ policy: MemoryPolicy) async throws

    /// Estimates total unified RAM needed for weights + KV cache + runtime overhead.
    func estimateMemory(for model: ModelRef, contextLength: Int?) async -> MemoryEstimate

    /// Evaluates whether loading `model` is allowed under current unified memory & policy.
    func evaluateLoad(model: ModelRef, options: ModelLoadOptions) async throws -> TrafficCopDecision

    /// Executes LRU unloads or checks idle timeouts according to policy.
    func enforceIdleTimeouts() async throws -> [RunningModelInfo]

    /// "Free RAM now" panic action — unloads all eligible models from managed engines
    /// while respecting observed engines unless opted in.
    func freeRAMNow(includeObserved: Bool) async throws -> PanicFreeReport
}

/// Evaluates whether a local or Hugging Face model fits this Mac's chip & unified RAM.
public protocol FitAdvisorProtocol: Sendable {
    func assess(_ query: FitQuery) async throws -> FitAssessment
    func recordBenchmark(_ record: BenchmarkRecord) async throws
    func recentBenchmarks(limit: Int) async throws -> [BenchmarkRecord]
}

/// Local HTTP SmartRouter serving OpenAI (`/v1/*`) and Anthropic (`/v1/messages`) APIs.
public protocol SmartRouterProtocol: Sendable {
    func status() async -> RouterStatus
    func start() async throws
    func stop() async throws
    func updateConfig(_ config: RouterConfig) async throws
    func currentConfig() async throws -> RouterConfig

    func listAliases() async throws -> [ModelAlias]
    func upsertAlias(_ alias: ModelAlias) async throws
    func deleteAlias(name: String) async throws

    func createAPIKey(label: String) async throws -> CreatedAPIKey
    func listAPIKeys() async throws -> [APIKeyRecord]
    func revokeAPIKey(id: String) async throws

    func recentRequestLogs(limit: Int) async throws -> [RequestLogEntry]
}
