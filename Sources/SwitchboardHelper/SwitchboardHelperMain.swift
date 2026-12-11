import Foundation
import SwitchboardAdapters
import SwitchboardCore
import SwitchboardRouter
import SwitchboardVault

/// Concrete `SwitchboardServiceHandler` hosted inside `SwitchboardHelper` (and usable
/// in-process as fallback during development/testing).
public actor SwitchboardBackendService: SwitchboardServiceHandler {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let systemMonitor: any SystemMonitorProtocol
    private let vault: any ModelVaultProtocol
    private let router: any SmartRouterProtocol
    private let memoryGovernor: any MemoryGovernorProtocol
    private let fitAdvisor: any FitAdvisorProtocol
    private let startedAt = Date()

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        systemMonitor: any SystemMonitorProtocol,
        vault: any ModelVaultProtocol,
        router: any SmartRouterProtocol,
        memoryGovernor: any MemoryGovernorProtocol,
        fitAdvisor: any FitAdvisorProtocol
    ) {
        self.database = database
        self.registry = registry
        self.systemMonitor = systemMonitor
        self.vault = vault
        self.router = router
        self.memoryGovernor = memoryGovernor
        self.fitAdvisor = fitAdvisor
    }

    public func handlePing() async throws -> HelperPingResponse {
        HelperPingResponse(
            helperVersion: "0.1.0",
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: Date().timeIntervalSince(startedAt)
        )
    }

    public func handleGetSnapshot() async throws -> DashboardSnapshot {
        let settings = try await database.loadAppSettings()
        async let hw = systemMonitor.hardwareProfile()
        async let metrics = systemMonitor.currentMetrics()
        async let engines = registry.statusAll(includeTier3: settings.tier3Flags.anyEnabled)
        async let routerStatus = router.status()
        async let policy = memoryGovernor.currentPolicy()
        async let assets = vault.listAssets()

        let resolvedAssets = (try? await assets) ?? []
        return DashboardSnapshot(
            hardware: await hw,
            systemMetrics: await metrics,
            engines: await engines,
            routerStatus: await routerStatus,
            memoryPolicy: (try? await policy) ?? MemoryPolicy(),
            totalIndexedAssets: resolvedAssets.count,
            estimatedDuplicateBytes: 0
        )
    }

    public func handleEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        switch request {
        case .detectAll(let includeTier3):
            return .detections(await registry.detectAll(includeTier3: includeTier3))
        case .statusAll(let includeTier3):
            return .statuses(await registry.statusAll(includeTier3: includeTier3))
        case .listModels(let engineID):
            guard let adapter = await registry.adapter(for: engineID) else {
                throw SwitchboardError.engineNotInstalled(engineID)
            }
            return .models(try await adapter.listModels())
        case .start(let engineID):
            guard let adapter = await registry.adapter(for: engineID) else {
                throw SwitchboardError.engineNotInstalled(engineID)
            }
            try await adapter.start()
            return .ok
        case .stop(let engineID):
            guard let adapter = await registry.adapter(for: engineID) else {
                throw SwitchboardError.engineNotInstalled(engineID)
            }
            try await adapter.stop()
            return .ok
        case .load(let model, let options):
            guard let adapter = await registry.adapter(for: model.engineID) else {
                throw SwitchboardError.engineNotInstalled(model.engineID)
            }
            try await adapter.load(model: model, options: options)
            return .ok
        case .unload(let model):
            guard let adapter = await registry.adapter(for: model.engineID) else {
                throw SwitchboardError.engineNotInstalled(model.engineID)
            }
            try await adapter.unload(model: model)
            return .ok
        }
    }

    public func handleVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        switch request {
        case .scanAll:
            return .scanReport(try await vault.scanAll())
        case .listAssets:
            return .assets(try await vault.listAssets())
        case .addFolder(let path, let kind):
            return .folder(try await vault.addVaultFolder(path: path, sourceKind: kind))
        case .listFolders:
            return .folders(try await vault.listVaultFolders())
        case .findDuplicates:
            return .duplicates(try await vault.findDuplicates())
        case .buildReclaimPlan(let ids):
            return .reclaimPlan(try await vault.buildReclaimPlan(candidateIDs: ids))
        case .executeReclaimPlan(let plan):
            return .undoEntries(try await vault.executeReclaimPlan(plan))
        case .shareModel(let assetID, let targetEngineID, let desiredName):
            return .shareResult(try await vault.shareModel(assetID: assetID, toEngine: targetEngineID, desiredModelName: desiredName))
        case .rollback(let batchID):
            return .undoEntries(try await vault.rollback(batchID: batchID))
        case .listUndoJournal(let limit):
            return .undoEntries(try await vault.listUndoJournal(limit: limit))
        }
    }

    public func handleRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        switch request {
        case .status:
            return .status(await router.status())
        case .start:
            try await router.start()
            return .ok
        case .stop:
            try await router.stop()
            return .ok
        case .getConfig:
            return .config(try await router.currentConfig())
        case .updateConfig(let config):
            try await router.updateConfig(config)
            return .ok
        case .listAliases:
            return .aliases(try await router.listAliases())
        case .upsertAlias(let alias):
            try await router.upsertAlias(alias)
            return .ok
        case .deleteAlias(let name):
            try await router.deleteAlias(name: name)
            return .ok
        case .createAPIKey(let label):
            return .createdAPIKey(try await router.createAPIKey(label: label))
        case .listAPIKeys:
            return .apiKeys(try await router.listAPIKeys())
        case .revokeAPIKey(let id):
            try await router.revokeAPIKey(id: id)
            return .ok
        case .recentLogs(let limit):
            return .logs(try await router.recentRequestLogs(limit: limit))
        }
    }

    public func handleMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        switch request {
        case .getPolicy:
            return .policy(try await memoryGovernor.currentPolicy())
        case .updatePolicy(let policy):
            try await memoryGovernor.updatePolicy(policy)
            return .ok
        case .evaluateLoad(let model, let options):
            return .decision(try await memoryGovernor.evaluateLoad(model: model, options: options))
        case .freeRAMNow(let includeObserved):
            return .panicReport(try await memoryGovernor.freeRAMNow(includeObserved: includeObserved))
        }
    }

    public func handleFitQuery(_ query: FitQuery) async throws -> FitAssessment {
        try await fitAdvisor.assess(query)
    }
}

final class HelperXPCListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let bridge: XPCServiceBridge

    init(bridge: XPCServiceBridge) {
        self.bridge = bridge
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: (any SwitchboardXPCProtocol).self)
        newConnection.exportedObject = bridge
        newConnection.resume()
        return true
    }
}

@main
enum SwitchboardHelperMain {
    static func main() {
        do {
            let db = try DatabaseManager.live()
            let registry = SwitchboardAdaptersFactory.makeDefaultRegistry()
            let monitor = BasicSystemMonitor()
            let vault = ModelVaultService(database: db, registry: registry)
            let governor = MemoryGovernorService(database: db, registry: registry, systemMonitor: monitor)
            let router = SmartRouterServer(database: db, registry: registry, memoryGovernor: governor)
            let fitAdvisor = FitAdvisorService(database: db, systemMonitor: monitor)

            let backend = SwitchboardBackendService(
                database: db,
                registry: registry,
                systemMonitor: monitor,
                vault: vault,
                router: router,
                memoryGovernor: governor,
                fitAdvisor: fitAdvisor
            )
            let bridge = XPCServiceBridge(handler: backend)
            let delegate = HelperXPCListenerDelegate(bridge: bridge)
            let listener = NSXPCListener(machServiceName: SwitchboardConstants.helperMachServiceName)
            listener.delegate = delegate
            listener.resume()

            dispatchMain()
        } catch {
            fputs("SwitchboardHelper fatal startup error: \(error)\n", stderr)
            exit(1)
        }
    }
}
