import Foundation
import SwitchboardCore

/// Optional explicit transformer architecture metadata used for exact KV-cache memory estimation.
public struct ModelArchitectureSpec: Codable, Sendable, Hashable {
    public let numLayers: Int
    public let numKVHeads: Int
    public let headDim: Int
    public let kvBytesPerElement: Double

    public init(
        numLayers: Int,
        numKVHeads: Int,
        headDim: Int,
        kvBytesPerElement: Double = 2.0
    ) {
        self.numLayers = numLayers
        self.numKVHeads = numKVHeads
        self.headDim = headDim
        self.kvBytesPerElement = kvBytesPerElement
    }

    /// Exact KV-cache size formula:
    /// `2 * layers * kvHeads * headDim * contextLength * bytesPerElement`
    public func kvCacheBytes(contextLength: Int) -> UInt64 {
        guard contextLength > 0, numLayers > 0, numKVHeads > 0, headDim > 0, kvBytesPerElement > 0 else {
            return 0
        }
        let raw = 2.0
            * Double(numLayers)
            * Double(numKVHeads)
            * Double(headDim)
            * Double(contextLength)
            * kvBytesPerElement
        return UInt64(raw.rounded(.up))
    }

    /// Infers sensible transformer KV-cache dimensions from parameter count and optional KV quantization.
    public static func inferred(
        parameterCountBillions: Double?,
        sizeBytes: UInt64,
        quantization: String?,
        kvCacheQuantization: String? = nil,
        modelName: String? = nil
    ) -> ModelArchitectureSpec {
        let paramsB = parameterCountBillions
            ?? Self.inferParametersBillions(sizeBytes: sizeBytes, quantization: quantization, modelName: modelName)
        let kvBytes = Self.kvBytesPerElement(for: kvCacheQuantization)

        // Check for MoE architectures with small active heads / moderate layers (e.g. 35B-A3B, 30B-A3B, 8x7B)
        let lowerName = (modelName ?? "").lowercased()
        let isMoE = lowerName.contains("moe") || lowerName.contains("-a3b") || lowerName.contains("8x7b") || lowerName.contains("a17b")

        let layers: Int
        let kvHeads: Int
        let headDim: Int

        switch paramsB {
        case ..<2.5:
            layers = 24
            kvHeads = 4
            headDim = 64
        case 2.5..<5.5:
            layers = 32
            kvHeads = 4
            headDim = 128
        case 5.5..<11.0:
            layers = 32
            kvHeads = 8
            headDim = 128
        case 11.0..<22.0:
            layers = 40
            kvHeads = 8
            headDim = 128
        case 22.0..<45.0:
            layers = isMoE ? 48 : 64
            kvHeads = isMoE ? 4 : 8
            headDim = 128
        case 45.0..<90.0:
            layers = 80
            kvHeads = 8
            headDim = 128
        default:
            layers = 96
            kvHeads = 8
            headDim = 128
        }

        return ModelArchitectureSpec(
            numLayers: layers,
            numKVHeads: kvHeads,
            headDim: headDim,
            kvBytesPerElement: kvBytes
        )
    }

    public static func kvBytesPerElement(for kvQuant: String?) -> Double {
        guard let q = kvQuant?.lowercased() else { return 2.0 } // FP16/BF16 default
        if q.contains("q4") || q.contains("4bit") || q.contains("int4") {
            return 0.5625
        }
        if q.contains("q8") || q.contains("fp8") || q.contains("8bit") || q.contains("int8") {
            return 1.0
        }
        if q.contains("fp32") || q.contains("f32") {
            return 4.0
        }
        return 2.0
    }

    public static func bytesPerParameter(for quantization: String?) -> Double {
        guard let q = quantization?.lowercased(), !q.isEmpty else {
            return 0.58 // Default to ~Q4_K_M / 4-bit
        }
        if q.contains("fp32") || q.contains("f32") { return 4.0 }
        if q.contains("fp16") || q.contains("bf16") || q.contains("f16") { return 2.0 }
        if q.contains("q8") || q.contains("8bit") || q.contains("8-bit") || q.contains("fp8") || q.contains("int8") {
            return 1.06
        }
        if q.contains("q6") || q.contains("6bit") || q.contains("6-bit") { return 0.82 }
        if q.contains("q5") || q.contains("5bit") || q.contains("5-bit") { return 0.69 }
        if q.contains("q4") || q.contains("4bit") || q.contains("4-bit") || q.contains("nvfp4") || q.contains("awq") || q.contains("gptq") || q.contains("mxfp4") {
            return 0.56
        }
        if q.contains("q3") || q.contains("3bit") || q.contains("3-bit") { return 0.44 }
        if q.contains("q2") || q.contains("2bit") || q.contains("2-bit") || q.contains("iq2") { return 0.32 }
        return 0.58
    }

    public static func inferParametersBillions(
        sizeBytes: UInt64,
        quantization: String?,
        modelName: String?
    ) -> Double {
        if let name = modelName, let parsed = parseParametersBillions(from: name) {
            return parsed
        }
        if sizeBytes > 0 {
            let bpp = bytesPerParameter(for: quantization)
            let est = Double(sizeBytes) / (1_000_000_000.0 * bpp)
            return max(0.5, est)
        }
        return 7.0
    }

    public static func parseParametersBillions(from text: String) -> Double? {
        let lower = text.lowercased()
        // Handle MoE notation like "8x7b" or "8x22b"
        if let regex = try? NSRegularExpression(pattern: #"(\d+)\s*x\s*(\d+(?:\.\d+)?)\s*b\b"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r1 = Range(match.range(at: 1), in: lower),
           let r2 = Range(match.range(at: 2), in: lower),
           let experts = Double(lower[r1]),
           let perExpert = Double(lower[r2]) {
            // Effective total parameters accounting for shared attention/embeddings (~0.85x)
            return experts * perExpert * 0.85
        }
        // Standard "<num>b" (avoid matching "a3b" active-only tag before total size)
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^a-z0-9])(\d+(?:\.\d+)?)\s*b(?=$|[^a-z0-9])"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r1 = Range(match.range(at: 1), in: lower),
           let value = Double(lower[r1]),
           value >= 0.1 && value <= 2000.0 {
            return value
        }
        // Million-parameter models like "500m", "600m", "270m"
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^a-z0-9])(\d+(?:\.\d+)?)\s*m(?=$|[^a-z0-9])"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r1 = Range(match.range(at: 1), in: lower),
           let value = Double(lower[r1]),
           value >= 50 && value <= 999 {
            return value / 1000.0
        }
        return nil
    }
}

/// Pending eviction confirmation stored when `MemoryPolicy.enforcementMode == .ask`.
public struct PendingEvictionPlan: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let createdAt: Date
    public let requestedModel: ModelRef
    public let estimate: MemoryEstimate
    public let availableBytes: UInt64
    public let suggestedUnloads: [RunningModelInfo]

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        requestedModel: ModelRef,
        estimate: MemoryEstimate,
        availableBytes: UInt64,
        suggestedUnloads: [RunningModelInfo]
    ) {
        self.id = id
        self.createdAt = createdAt
        self.requestedModel = requestedModel
        self.estimate = estimate
        self.availableBytes = availableBytes
        self.suggestedUnloads = suggestedUnloads
    }
}

public typealias MemoryGovernor = MemoryGovernorService

/// Memory Governor ("Traffic Cop") managing unified RAM estimation, LRU eviction planning,
/// policy enforcement (`ask` / `autoUnloadLRU` / `refuse`), idle auto-unloads, and panic RAM recovery.
public actor MemoryGovernorService: MemoryGovernorProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let systemMonitor: any SystemMonitorProtocol

    /// Tracks last activity timestamp per loaded model key (`engineID::modelID`).
    private var lastActivityByModelKey: [String: Date] = [:]
    /// Pending user-confirmation eviction plans created in `.ask` mode.
    private var pendingPlans: [String: PendingEvictionPlan] = [:]
    /// Optional periodic idle-unload background task.
    private var idleMonitorTask: Task<Void, Never>?

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        systemMonitor: any SystemMonitorProtocol
    ) {
        self.database = database
        self.registry = registry
        self.systemMonitor = systemMonitor
    }

    deinit {
        idleMonitorTask?.cancel()
    }

    // MARK: - Policy Management

    public func currentPolicy() async throws -> MemoryPolicy {
        try await database.loadMemoryPolicy()
    }

    public func updatePolicy(_ policy: MemoryPolicy) async throws {
        try await database.saveMemoryPolicy(policy)
    }

    // MARK: - Activity Tracking (LRU & Idle Timeout)

    public func recordActivity(engineID: EngineID, modelID: String, at date: Date = Date()) {
        lastActivityByModelKey[Self.modelKey(engineID: engineID, modelID: modelID)] = date
    }

    public func clearActivity(engineID: EngineID, modelID: String) {
        lastActivityByModelKey.removeValue(forKey: Self.modelKey(engineID: engineID, modelID: modelID))
    }

    public func lastActivity(engineID: EngineID, modelID: String) -> Date? {
        lastActivityByModelKey[Self.modelKey(engineID: engineID, modelID: modelID)]
    }

    // MARK: - Memory Estimation (Weights + KV Cache + Runtime Overhead)

    public func estimateMemory(for model: ModelRef, contextLength: Int?) async -> MemoryEstimate {
        estimateMemory(
            for: model,
            contextLength: contextLength,
            kvCacheQuantization: nil,
            architecture: nil
        )
    }

    public func estimateMemory(
        for model: ModelRef,
        contextLength: Int?,
        kvCacheQuantization: String? = nil,
        architecture: ModelArchitectureSpec? = nil
    ) -> MemoryEstimate {
        // When caller omits an explicit context length, cap the default runtime estimate
        // to 8192 tokens rather than using a model's max training context (e.g. 262,144+).
        let effectiveContext = contextLength ?? min(model.contextLength ?? 8192, 8192)
        let ctx = max(512, effectiveContext)

        // Apple Foundation Models are system-managed by macOS with minimal app footprint.
        if model.format == .appleFoundation || model.engineID == .appleFoundationModels {
            return MemoryEstimate(
                weightsBytes: 0,
                kvCacheBytes: 0,
                overheadBytes: 128 * 1_048_576,
                contextLength: min(ctx, 4096),
                notes: "Apple Foundation Models (system-managed on-device runtime)"
            )
        }

        // 1. Weights size (adjusted for format/quantization)
        let rawWeights: UInt64
        if model.sizeBytes > 0 {
            let formatMultiplier: Double
            switch model.format {
            case .gguf:
                formatMultiplier = 1.03
            case .mlx, .ollamaTensor, .safetensors:
                formatMultiplier = 1.05
            case .strataPack:
                // Strata can stream cold experts from SSD when large; estimate resident working set.
                formatMultiplier = model.sizeBytes > (16 * 1_073_741_824) ? 0.35 : 1.04
            default:
                formatMultiplier = 1.05
            }
            rawWeights = UInt64((Double(model.sizeBytes) * formatMultiplier).rounded(.up))
        } else {
            let paramsB = model.parameterCountBillions
                ?? ModelArchitectureSpec.parseParametersBillions(from: model.displayName)
                ?? ModelArchitectureSpec.parseParametersBillions(from: model.engineModelID)
                ?? 7.0
            let bpp = ModelArchitectureSpec.bytesPerParameter(for: model.quantization)
            rawWeights = UInt64((paramsB * 1_000_000_000.0 * bpp).rounded(.up))
        }

        // 2. KV cache via `2 * layers * kvHeads * headDim * contextLength * bytesPerElement`
        let spec = architecture ?? ModelArchitectureSpec.inferred(
            parameterCountBillions: model.parameterCountBillions,
            sizeBytes: model.sizeBytes,
            quantization: model.quantization,
            kvCacheQuantization: kvCacheQuantization,
            modelName: "\(model.displayName) \(model.engineModelID)"
        )
        let kvBytes = spec.kvCacheBytes(contextLength: ctx)

        // 3. Runtime & Metal scratch buffer overhead reserve (384 MiB .. 2 GiB, scaled with model size)
        let minOverhead: UInt64 = 384 * 1_048_576
        let maxOverhead: UInt64 = 2 * 1_073_741_824
        let proportionalOverhead = rawWeights / 10
        let overhead = min(maxOverhead, max(minOverhead, proportionalOverhead))

        let quantLabel = model.quantization ?? "default"
        let notes = "Weights (\(model.format.rawValue)/\(quantLabel)) + KV (\(spec.numLayers)L×\(spec.numKVHeads)H×\(spec.headDim)D @ \(ctx) ctx) + Metal runtime overhead"

        return MemoryEstimate(
            weightsBytes: rawWeights,
            kvCacheBytes: kvBytes,
            overheadBytes: overhead,
            contextLength: ctx,
            notes: notes
        )
    }

    // MARK: - Traffic Cop Load Evaluation & LRU Eviction Plan

    public func evaluateLoad(model: ModelRef, options: ModelLoadOptions) async throws -> TrafficCopDecision {
        let estimate = estimateMemory(
            for: model,
            contextLength: options.contextLength,
            kvCacheQuantization: options.kvCacheQuantization
        )
        let metrics = await systemMonitor.currentMetrics()
        let policy = try await currentPolicy()
        let statuses = await registry.statusAll(includeTier3: false)
        let configsByID = Dictionary(
            uniqueKeysWithValues: ((try? await database.fetchAllEngineConfigs()) ?? []).map { ($0.engineID, $0) }
        )

        // Check if this exact model is already resident on the target engine.
        for engineStatus in statuses where engineStatus.engineID == model.engineID {
            if engineStatus.loadedModels.contains(where: { $0.modelID == model.engineModelID }) {
                recordActivity(engineID: model.engineID, modelID: model.engineModelID)
                return .allow(estimate: estimate)
            }
        }

        // Compute current usable RAM headroom without causing swap thrashing.
        let allLoaded = statuses.flatMap(\.loadedModels)
        let currentAIBytes = allLoaded.reduce(UInt64(0)) { $0 &+ ($1.vramBytes ?? $1.sizeBytes ?? 0) }
        let usable = computeUsableBudgetBytes(
            metrics: metrics,
            policy: policy,
            currentAIBytes: currentAIBytes
        )

        if estimate.totalEstimatedBytes <= usable {
            return .allow(estimate: estimate)
        }

        let shortfall = estimate.totalEstimatedBytes - usable

        // Build ordered LRU eviction candidates across all eligible managed engines.
        let evictableModels = collectEvictableModelsLRU(
            statuses: statuses,
            configsByID: configsByID,
            policy: policy,
            excludingEngine: model.engineID,
            excludingModelID: model.engineModelID
        )

        var selectedEvictions: [RunningModelInfo] = []
        var reclaimedBytes: UInt64 = 0
        for candidate in evictableModels {
            selectedEvictions.append(candidate)
            reclaimedBytes &+= estimatedResidentBytes(for: candidate)
            if reclaimedBytes >= shortfall {
                break
            }
        }

        // Check whether evicting eligible models would actually free enough RAM to fit.
        let fitsAfterEviction = !selectedEvictions.isEmpty && (usable &+ reclaimedBytes) >= estimate.totalEstimatedBytes

        switch policy.enforcementMode {
        case .refuse:
            let reqGB = formatGiB(estimate.totalEstimatedBytes)
            let availGB = formatGiB(usable)
            return .refuse(
                reason: "Model requires ~\(reqGB), but only \(availGB) is available within your memory policy (refuse mode).",
                estimate: estimate,
                availableBytes: usable
            )

        case .ask:
            if !fitsAfterEviction {
                let reqGB = formatGiB(estimate.totalEstimatedBytes)
                let maxPossibleGB = formatGiB(usable &+ reclaimedBytes)
                return .refuse(
                    reason: "Model requires ~\(reqGB), which exceeds unified RAM headroom (\(maxPossibleGB) even after unloading managed models).",
                    estimate: estimate,
                    availableBytes: usable
                )
            }
            let plan = PendingEvictionPlan(
                requestedModel: model,
                estimate: estimate,
                availableBytes: usable,
                suggestedUnloads: selectedEvictions
            )
            pendingPlans[plan.id] = plan
            return .needsUserConfirmation(
                estimate: estimate,
                availableBytes: usable,
                suggestedUnloads: selectedEvictions
            )

        case .autoUnloadLRU:
            if !fitsAfterEviction {
                let reqGB = formatGiB(estimate.totalEstimatedBytes)
                let maxPossibleGB = formatGiB(usable &+ reclaimedBytes)
                return .refuse(
                    reason: "Cannot fit model (~\(reqGB)) even after auto-unloading all LRU managed models (\(maxPossibleGB) available).",
                    estimate: estimate,
                    availableBytes: usable
                )
            }
            return .willAutoUnload(
                estimate: estimate,
                modelsToUnload: selectedEvictions
            )
        }
    }

    /// Evaluates load policy and, when in `.autoUnloadLRU` mode, automatically unloads the planned
    /// LRU models via `unloadCallback` (defaulting to `EngineRegistryProtocol` adapter `unload`).
    public func prepareForLoad(
        model: ModelRef,
        options: ModelLoadOptions = ModelLoadOptions(),
        unloadCallback: (@Sendable (RunningModelInfo) async throws -> Void)? = nil
    ) async throws -> TrafficCopDecision {
        let decision = try await evaluateLoad(model: model, options: options)
        switch decision {
        case .allow:
            recordActivity(engineID: model.engineID, modelID: model.engineModelID)
            return decision

        case .willAutoUnload(_, let modelsToUnload):
            for victim in modelsToUnload {
                if let unloadCallback {
                    try await unloadCallback(victim)
                } else {
                    try await unloadRunningModel(victim)
                }
                clearActivity(engineID: victim.engineID, modelID: victim.modelID)
            }
            recordActivity(engineID: model.engineID, modelID: model.engineModelID)
            return decision

        case .needsUserConfirmation, .refuse:
            return decision
        }
    }

    // MARK: - Pending Eviction Confirmation Handling (`ask` mode)

    public func pendingEvictionPlans() -> [PendingEvictionPlan] {
        pendingPlans.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func approveEvictionPlan(
        id: String,
        unloadCallback: (@Sendable (RunningModelInfo) async throws -> Void)? = nil
    ) async throws -> [RunningModelInfo] {
        guard let plan = pendingPlans.removeValue(forKey: id) else {
            return []
        }
        var unloaded: [RunningModelInfo] = []
        for victim in plan.suggestedUnloads {
            if let unloadCallback {
                try await unloadCallback(victim)
            } else {
                try await unloadRunningModel(victim)
            }
            clearActivity(engineID: victim.engineID, modelID: victim.modelID)
            unloaded.append(victim)
        }
        recordActivity(engineID: plan.requestedModel.engineID, modelID: plan.requestedModel.engineModelID)
        return unloaded
    }

    public func rejectEvictionPlan(id: String) {
        pendingPlans.removeValue(forKey: id)
    }

    // MARK: - Idle Timeout Auto-Unloader

    public func enforceIdleTimeouts() async throws -> [RunningModelInfo] {
        try await enforceIdleTimeouts(now: Date())
    }

    /// Deterministic overload accepting an explicit `now` timestamp for unit testing.
    public func enforceIdleTimeouts(now: Date) async throws -> [RunningModelInfo] {
        let policy = try await currentPolicy()
        guard let timeoutSeconds = policy.idleUnloadTimeoutSeconds, timeoutSeconds > 0 else {
            return []
        }

        let statuses = await registry.statusAll(includeTier3: false)
        let configsByID = Dictionary(
            uniqueKeysWithValues: ((try? await database.fetchAllEngineConfigs()) ?? []).map { ($0.engineID, $0) }
        )

        var unloaded: [RunningModelInfo] = []

        for engineStatus in statuses {
            guard isEngineEligibleForAutoUnload(engineStatus, configsByID: configsByID, policy: policy) else {
                continue
            }
            for model in engineStatus.loadedModels where model.canUnload {
                let key = Self.modelKey(engineID: model.engineID, modelID: model.modelID)
                let lastUsed = lastActivityByModelKey[key] ?? model.lastUsedAt
                guard let lastUsed else {
                    // First time seeing this model — seed activity timestamp so we don't immediately evict it.
                    lastActivityByModelKey[key] = now
                    continue
                }
                if now.timeIntervalSince(lastUsed) >= Double(timeoutSeconds) {
                    do {
                        try await unloadRunningModel(model)
                        lastActivityByModelKey.removeValue(forKey: key)
                        unloaded.append(model)
                    } catch {
                        // Continue checking other models if one engine unload fails.
                        continue
                    }
                }
            }
        }

        return unloaded
    }

    /// Starts a periodic background loop calling `enforceIdleTimeouts()` every `intervalSeconds`.
    public func startIdleMonitor(intervalSeconds: Double = 30.0) {
        idleMonitorTask?.cancel()
        let sleepInterval = max(1.0, intervalSeconds)
        idleMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(sleepInterval))
                guard !Task.isCancelled, let self else { break }
                _ = try? await self.enforceIdleTimeouts()
            }
        }
    }

    public func stopIdleMonitor() {
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
    }

    // MARK: - Panic Action: Free RAM Now

    public func freeRAMNow(includeObserved: Bool = false) async throws -> PanicFreeReport {
        let statuses = await registry.statusAll(includeTier3: true)
        let configsByID = Dictionary(
            uniqueKeysWithValues: ((try? await database.fetchAllEngineConfigs()) ?? []).map { ($0.engineID, $0) }
        )

        var unloadedModels: [RunningModelInfo] = []
        var skippedObservedModels: [RunningModelInfo] = []
        var freedEstimatedBytes: UInt64 = 0
        var errors: [String] = []

        for engineStatus in statuses {
            guard !engineStatus.loadedModels.isEmpty else { continue }

            let allowObserved = configsByID[engineStatus.engineID]?.allowControlOfObserved ?? false
            if engineStatus.managementMode == .observed && !includeObserved && !allowObserved {
                skippedObservedModels.append(contentsOf: engineStatus.loadedModels)
                continue
            }
            if engineStatus.managementMode == .statusOnly {
                skippedObservedModels.append(contentsOf: engineStatus.loadedModels)
                continue
            }

            for model in engineStatus.loadedModels {
                guard model.canUnload else {
                    skippedObservedModels.append(model)
                    continue
                }
                do {
                    try await unloadRunningModel(model)
                    clearActivity(engineID: model.engineID, modelID: model.modelID)
                    unloadedModels.append(model)
                    freedEstimatedBytes &+= estimatedResidentBytes(for: model)
                } catch {
                    errors.append("\(model.namespacedID): \(error.localizedDescription)")
                }
            }
        }

        // Clear stale pending eviction plans since memory state changed drastically.
        pendingPlans.removeAll()

        return PanicFreeReport(
            unloadedModels: unloadedModels,
            skippedObservedModels: skippedObservedModels,
            freedEstimatedBytes: freedEstimatedBytes,
            errors: errors
        )
    }

    // MARK: - Helpers

    private func computeUsableBudgetBytes(
        metrics: SystemMetrics,
        policy: MemoryPolicy,
        currentAIBytes: UInt64
    ) -> UInt64 {
        // Avoid swap thrashing: tighten reserve if macOS is already under warning/critical pressure.
        var effectiveReserve = policy.safetyReserveBytes
        if metrics.memoryPressure == .critical {
            effectiveReserve &+= 2 * 1_073_741_824
        } else if metrics.memoryPressure == .warning {
            effectiveReserve &+= 1 * 1_073_741_824
        }

        let liveHeadroom = metrics.availableMemoryBytes > effectiveReserve
            ? (metrics.availableMemoryBytes - effectiveReserve)
            : 0

        let maxRatio = min(0.95, max(0.10, policy.maxAIMemoryRatio))
        let aiCeiling = UInt64(Double(metrics.totalMemoryBytes) * maxRatio)
        let aiHeadroom = aiCeiling > currentAIBytes ? (aiCeiling - currentAIBytes) : 0

        return min(liveHeadroom, aiHeadroom)
    }

    private func collectEvictableModelsLRU(
        statuses: [EngineStatus],
        configsByID: [EngineID: EngineConfigRecord],
        policy: MemoryPolicy,
        excludingEngine: EngineID,
        excludingModelID: String
    ) -> [RunningModelInfo] {
        var candidates: [(model: RunningModelInfo, lastUsed: Date)] = []

        for engineStatus in statuses {
            guard isEngineEligibleForAutoUnload(engineStatus, configsByID: configsByID, policy: policy) else {
                continue
            }
            for model in engineStatus.loadedModels {
                guard model.canUnload else { continue }
                if model.engineID == excludingEngine && model.modelID == excludingModelID {
                    continue
                }
                let key = Self.modelKey(engineID: model.engineID, modelID: model.modelID)
                let ts = lastActivityByModelKey[key] ?? model.lastUsedAt ?? .distantPast
                candidates.append((model, ts))
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.lastUsed != rhs.lastUsed {
                return lhs.lastUsed < rhs.lastUsed // Oldest activity first (true LRU)
            }
            return lhs.model.namespacedID < rhs.model.namespacedID
        }
        return candidates.map(\.model)
    }

    private func isEngineEligibleForAutoUnload(
        _ status: EngineStatus,
        configsByID: [EngineID: EngineConfigRecord],
        policy: MemoryPolicy
    ) -> Bool {
        switch status.managementMode {
        case .managed:
            return true
        case .observed:
            if !policy.respectObservedEngines {
                return true
            }
            return configsByID[status.engineID]?.allowControlOfObserved ?? false
        case .statusOnly:
            return false
        }
    }

    private func unloadRunningModel(_ running: RunningModelInfo) async throws {
        guard let adapter = await registry.adapter(for: running.engineID) else {
            throw SwitchboardError.engineNotInstalled(running.engineID)
        }
        let ref = ModelRef(
            engineID: running.engineID,
            engineModelID: running.modelID,
            namespacedID: running.namespacedID,
            format: running.format ?? .unknown,
            sizeBytes: running.sizeBytes ?? running.vramBytes ?? 0,
            quantization: running.quantization,
            contextLength: running.contextLength,
            isLoaded: true
        )
        try await adapter.unload(model: ref)
    }

    private func estimatedResidentBytes(for model: RunningModelInfo) -> UInt64 {
        if let vram = model.vramBytes, vram > 0 { return vram }
        if let size = model.sizeBytes, size > 0 { return size }
        return 1_073_741_824 // Fallback 1 GiB if engine reported neither
    }

    private static func modelKey(engineID: EngineID, modelID: String) -> String {
        "\(engineID.rawValue)::\(modelID)"
    }

    private func formatGiB(_ bytes: UInt64) -> String {
        String(format: "%.1f GiB", Double(bytes) / 1_073_741_824.0)
    }
}
