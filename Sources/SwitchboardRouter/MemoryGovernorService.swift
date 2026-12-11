import Foundation
import SwitchboardCore

/// Scaffold for the Memory Governor ("Traffic Cop") owned by the `router` worker.
public actor MemoryGovernorService: MemoryGovernorProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let systemMonitor: any SystemMonitorProtocol

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        systemMonitor: any SystemMonitorProtocol
    ) {
        self.database = database
        self.registry = registry
        self.systemMonitor = systemMonitor
    }

    public func currentPolicy() async throws -> MemoryPolicy {
        try await database.loadMemoryPolicy()
    }

    public func updatePolicy(_ policy: MemoryPolicy) async throws {
        try await database.saveMemoryPolicy(policy)
    }

    public func estimateMemory(for model: ModelRef, contextLength: Int?) async -> MemoryEstimate {
        let ctx = contextLength ?? model.contextLength ?? 8192
        let weights = model.sizeBytes
        // Baseline KV cache heuristic (refined by `router` worker using architecture metadata).
        let kvBytes = UInt64(ctx) * 131_072
        let overhead: UInt64 = 512 * 1_048_576
        return MemoryEstimate(
            weightsBytes: weights,
            kvCacheBytes: kvBytes,
            overheadBytes: overhead,
            contextLength: ctx,
            notes: "Baseline weights + KV cache estimate"
        )
    }

    public func evaluateLoad(model: ModelRef, options: ModelLoadOptions) async throws -> TrafficCopDecision {
        let estimate = await estimateMemory(for: model, contextLength: options.contextLength)
        let metrics = await systemMonitor.currentMetrics()
        let policy = try await currentPolicy()
        let usable = metrics.availableMemoryBytes > policy.safetyReserveBytes
            ? metrics.availableMemoryBytes - policy.safetyReserveBytes
            : 0
        if estimate.totalEstimatedBytes <= usable {
            return .allow(estimate: estimate)
        }
        let loaded = await registry.allLoadedModels(includeTier3: false)
        switch policy.enforcementMode {
        case .ask:
            return .needsUserConfirmation(estimate: estimate, availableBytes: usable, suggestedUnloads: loaded)
        case .autoUnloadLRU:
            return .willAutoUnload(estimate: estimate, modelsToUnload: loaded)
        case .refuse:
            return .refuse(reason: "Estimated memory exceeds available unified RAM budget.", estimate: estimate, availableBytes: usable)
        }
    }

    public func enforceIdleTimeouts() async throws -> [RunningModelInfo] {
        []
    }

    public func freeRAMNow(includeObserved: Bool) async throws -> PanicFreeReport {
        PanicFreeReport()
    }
}
