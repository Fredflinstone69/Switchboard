import Foundation
import SwitchboardCore

/// Concrete thread-safe actor coordinating all registered `EngineAdapter` instances.
/// Provides concurrent `detectAll`, `statusAll`, `allModels` / `listAllModels`,
/// and fine-grained `Tier3FeatureFlags` gating.
public actor EngineRegistry: EngineRegistryProtocol {
    private var adaptersByID: [EngineID: any EngineAdapter] = [:]
    private var tier3Flags: Tier3FeatureFlags

    public init(
        adapters: [any EngineAdapter] = [],
        tier3Flags: Tier3FeatureFlags = Tier3FeatureFlags()
    ) {
        self.tier3Flags = tier3Flags
        for adapter in adapters {
            self.adaptersByID[adapter.id] = adapter
        }
    }

    // MARK: - Registration & Configuration

    public func register(_ adapter: any EngineAdapter) async {
        adaptersByID[adapter.id] = adapter
    }

    public func unregister(_ id: EngineID) async {
        adaptersByID.removeValue(forKey: id)
    }

    public func setTier3Flags(_ flags: Tier3FeatureFlags) async {
        self.tier3Flags = flags
    }

    public func currentTier3Flags() async -> Tier3FeatureFlags {
        tier3Flags
    }

    /// Applies persisted `EngineConfigRecord` overrides (such as opt-in control of observed Hermes `llama-server`).
    public func applyConfig(_ config: EngineConfigRecord) async {
        if let llamaAdapter = adaptersByID[config.engineID] as? LlamaCppAdapter {
            await llamaAdapter.setAllowControlOfObserved(config.allowControlOfObserved)
        }
    }

    public func adapter(for id: EngineID) async -> (any EngineAdapter)? {
        adaptersByID[id]
    }

    public func adapters(forNamespace namespace: String) async -> [any EngineAdapter] {
        let lower = namespace.lowercased()
        return adaptersByID.values
            .filter { $0.namespace.lowercased() == lower }
            .sorted { $0.id.rawValue < $1.id.rawValue }
    }

    // MARK: - Tier 3 Flag Gating

    public func allAdapters(includeTier3: Bool) async -> [any EngineAdapter] {
        if includeTier3 {
            return adaptersByID.values
                .sorted { ($0.tier, $0.id.rawValue) < ($1.tier, $1.id.rawValue) }
        }
        return await allAdapters(flags: tier3Flags)
    }

    /// Returns all Tier 1 & Tier 2 adapters plus only the specific Tier 3 adapters enabled in `flags`.
    public func allAdapters(flags: Tier3FeatureFlags) async -> [any EngineAdapter] {
        adaptersByID.values
            .filter { adapter in
                guard adapter.tier == .tier3 else { return true }
                if let gated = adapter as? any Tier3FlagGatedAdapter {
                    return gated.isEnabled(in: flags)
                }
                return flags.anyEnabled
            }
            .sorted { ($0.tier, $0.id.rawValue) < ($1.tier, $1.id.rawValue) }
    }

    // MARK: - Concurrent Registry Operations

    public func detectAll(includeTier3: Bool) async -> [EngineDetectionResult] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await runDetect(targets: targets)
    }

    public func detectAll(flags: Tier3FeatureFlags) async -> [EngineDetectionResult] {
        let targets = await allAdapters(flags: flags)
        return await runDetect(targets: targets)
    }

    public func statusAll(includeTier3: Bool) async -> [EngineStatus] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await runStatus(targets: targets)
    }

    public func statusAll(flags: Tier3FeatureFlags) async -> [EngineStatus] {
        let targets = await allAdapters(flags: flags)
        return await runStatus(targets: targets)
    }

    public func allModels(includeTier3: Bool) async -> [ModelRef] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await runListModels(targets: targets)
    }

    /// Convenience alias matching the adapter registry specification.
    public func listAllModels(includeTier3: Bool = false) async -> [ModelRef] {
        await allModels(includeTier3: includeTier3)
    }

    public func listAllModels(flags: Tier3FeatureFlags) async -> [ModelRef] {
        let targets = await allAdapters(flags: flags)
        return await runListModels(targets: targets)
    }

    public func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo] {
        let statuses = await statusAll(includeTier3: includeTier3)
        return statuses.flatMap(\.loadedModels)
    }

    // MARK: - Private TaskGroup Runners

    private func runDetect(targets: [any EngineAdapter]) async -> [EngineDetectionResult] {
        await withTaskGroup(of: EngineDetectionResult.self) { group in
            for adapter in targets {
                group.addTask { await adapter.detect() }
            }
            var results: [EngineDetectionResult] = []
            for await item in group {
                results.append(item)
            }
            return results.sorted { $0.engineID.rawValue < $1.engineID.rawValue }
        }
    }

    private func runStatus(targets: [any EngineAdapter]) async -> [EngineStatus] {
        await withTaskGroup(of: EngineStatus.self) { group in
            for adapter in targets {
                group.addTask { await adapter.status() }
            }
            var results: [EngineStatus] = []
            for await item in group {
                results.append(item)
            }
            return results.sorted { $0.engineID.rawValue < $1.engineID.rawValue }
        }
    }

    private func runListModels(targets: [any EngineAdapter]) async -> [ModelRef] {
        await withTaskGroup(of: [ModelRef].self) { group in
            for adapter in targets {
                group.addTask {
                    (try? await adapter.listModels()) ?? []
                }
            }
            var models: [ModelRef] = []
            for await list in group {
                models.append(contentsOf: list)
            }
            return models.sorted { $0.namespacedID < $1.namespacedID }
        }
    }
}
