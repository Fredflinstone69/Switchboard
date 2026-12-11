import Foundation
import SwitchboardCore

/// Concrete thread-safe registry coordinating all installed and discovered engine adapters.
/// Owned by the `adapters` worker for full adapter registration & refresh policies.
public actor EngineRegistry: EngineRegistryProtocol {
    private var adaptersByID: [EngineID: any EngineAdapter] = [:]

    public init(adapters: [any EngineAdapter] = []) {
        for adapter in adapters {
            self.adaptersByID[adapter.id] = adapter
        }
    }

    public func register(_ adapter: any EngineAdapter) async {
        adaptersByID[adapter.id] = adapter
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

    public func allAdapters(includeTier3: Bool) async -> [any EngineAdapter] {
        adaptersByID.values
            .filter { includeTier3 || $0.tier != .tier3 }
            .sorted { ($0.tier, $0.id.rawValue) < ($1.tier, $1.id.rawValue) }
    }

    public func detectAll(includeTier3: Bool) async -> [EngineDetectionResult] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await withTaskGroup(of: EngineDetectionResult.self) { group in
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

    public func statusAll(includeTier3: Bool) async -> [EngineStatus] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await withTaskGroup(of: EngineStatus.self) { group in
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

    public func allModels(includeTier3: Bool) async -> [ModelRef] {
        let targets = await allAdapters(includeTier3: includeTier3)
        return await withTaskGroup(of: [ModelRef].self) { group in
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

    public func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo] {
        let statuses = await statusAll(includeTier3: includeTier3)
        return statuses.flatMap(\.loadedModels)
    }
}
