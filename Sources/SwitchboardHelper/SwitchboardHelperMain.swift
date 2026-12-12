import Foundation
import SwitchboardAdapters
import SwitchboardCore
import SwitchboardRouter
import SwitchboardVault

/// Concrete `SwitchboardServiceHandler` hosted inside `SwitchboardHelper` (and usable
/// in-process for smoke tests or standalone execution).
public actor SwitchboardBackendService: SwitchboardServiceHandler {
    private let database: DatabaseManager
    private let registry: EngineRegistry
    private let systemMonitor: SystemMetricsCollector
    private let vault: ModelVaultService
    private let router: SmartRouterServer
    private let memoryGovernor: MemoryGovernorService
    private let fitAdvisor: FitAdvisorService
    private let installer: EngineInstallerService
    private let startedAt = Date()

    public init(
        database: DatabaseManager,
        registry: EngineRegistry,
        systemMonitor: SystemMetricsCollector,
        vault: ModelVaultService,
        router: SmartRouterServer,
        memoryGovernor: MemoryGovernorService,
        fitAdvisor: FitAdvisorService,
        installer: EngineInstallerService? = nil
    ) {
        self.database = database
        self.registry = registry
        self.systemMonitor = systemMonitor
        self.vault = vault
        self.router = router
        self.memoryGovernor = memoryGovernor
        self.fitAdvisor = fitAdvisor
        self.installer = installer ?? EngineInstallerService(
            registry: registry,
            onInstallSucceeded: { engineID in
                var settings = (try? await database.loadAppSettings()) ?? AppSettings()
                if settings.tier3Flags.enable(for: engineID) {
                    try? await database.saveAppSettings(settings)
                    await registry.setTier3Flags(settings.tier3Flags)
                }
            }
        )
    }

    public func bootstrap(portOverride: UInt16? = nil, startRouter: Bool = true) async throws {
        let settings = try await database.loadAppSettings()
        await registry.setTier3Flags(settings.tier3Flags)

        // Apply any persisted per-engine config overrides (e.g. opt-in observed control).
        let configs = (try? await database.fetchAllEngineConfigs()) ?? []
        for cfg in configs {
            await registry.applyConfig(cfg)
        }

        // Apply optional CLI port override for this session (e.g., --foreground --port 14000).
        if let portOverride {
            var routerConfig = try await database.loadRouterConfig()
            routerConfig.port = portOverride
            try await router.updateConfig(routerConfig)
        }

        await memoryGovernor.startIdleMonitor(intervalSeconds: 30.0)

        if startRouter {
            try await router.start()
        }
    }

    public func shutdown() async {
        await memoryGovernor.stopIdleMonitor()
        try? await router.stop()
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
        await registry.setTier3Flags(settings.tier3Flags)

        async let hw = systemMonitor.hardwareProfile()
        async let metrics = systemMonitor.currentMetrics()
        async let allStatuses = registry.statusAll(includeTier3: true)
        async let routerStatus = router.status()
        async let policy = memoryGovernor.currentPolicy()
        async let assets = vault.listAssets()
        async let duplicates = vault.findDuplicates()

        let resolvedStatuses = await allStatuses
        let visibleEngines = resolvedStatuses.filter { status in
            status.tier != .tier3
                || settings.tier3Flags.isEnabled(for: status.engineID)
                || status.installed
        }

        let resolvedAssets = (try? await assets) ?? []
        let resolvedDuplicates = (try? await duplicates) ?? []
        let dupBytes = resolvedDuplicates.reduce(UInt64(0)) { $0 + $1.reclaimableBytes }

        return DashboardSnapshot(
            hardware: await hw,
            systemMetrics: await metrics,
            engines: visibleEngines,
            routerStatus: await routerStatus,
            memoryPolicy: (try? await policy) ?? MemoryPolicy(),
            totalIndexedAssets: resolvedAssets.count,
            estimatedDuplicateBytes: dupBytes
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
            await memoryGovernor.recordActivity(engineID: model.engineID, modelID: model.engineModelID)
            return .ok
        case .unload(let model):
            guard let adapter = await registry.adapter(for: model.engineID) else {
                throw SwitchboardError.engineNotInstalled(model.engineID)
            }
            try await adapter.unload(model: model)
            await memoryGovernor.clearActivity(engineID: model.engineID, modelID: model.engineModelID)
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

    public func handleInstaller(_ request: InstallerIPCRequest) async throws -> InstallerIPCResponse {
        switch request {
        case .fetchCatalog:
            return .catalog(await installer.catalog())
        case .fetchJobs:
            return .jobs(await installer.listJobs())
        case .install(let engineID):
            return .job(try await installer.startInstall(engineID: engineID))
        }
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

// MARK: - CLI Argument Parsing

private struct HelperCLIOptions: Sendable {
    var foreground = false
    var smokeTest = false
    var noXPC = false
    var noRouter = false
    var inMemoryDB = false
    var portOverride: UInt16?
    var customDBPath: String?

    static func parse(_ args: [String]) -> HelperCLIOptions {
        var opts = HelperCLIOptions()
        var idx = 1
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--foreground":
                opts.foreground = true
            case "--smoke-test":
                opts.smokeTest = true
                opts.foreground = true
                opts.noXPC = true
                opts.inMemoryDB = true
            case "--no-xpc":
                opts.noXPC = true
            case "--no-router":
                opts.noRouter = true
            case "--in-memory":
                opts.inMemoryDB = true
            case "--port":
                if idx + 1 < args.count, let port = UInt16(args[idx + 1]) {
                    opts.portOverride = port
                    idx += 1
                }
            case "--db":
                if idx + 1 < args.count {
                    opts.customDBPath = args[idx + 1]
                    idx += 1
                }
            case "--help", "-h":
                print("""
                SwitchboardHelper — Local AI Engine Control Center Daemon
                Usage: SwitchboardHelper [options]
                  --foreground       Run interactively in foreground (does not require LaunchAgent)
                  --smoke-test       Run self-check (in-memory DB, live detection, HTTP /health & /v1/models) and exit
                  --port <N>         Override SmartRouter HTTP listening port (default: 4000; smoke-test: 14000)
                  --db <path>        Use custom SQLite database path
                  --in-memory        Use ephemeral in-memory SQLite database
                  --no-xpc           Skip opening NSXPCListener
                  --no-router        Skip auto-starting SmartRouter HTTP server
                """)
                exit(0)
            default:
                break
            }
            idx += 1
        }
        return opts
    }
}

@main
enum SwitchboardHelperMain {
    private static func buildStack(options: HelperCLIOptions) throws -> SwitchboardBackendService {
        let paths = SwitchboardPaths.live()
        try paths.ensureDirectoriesExist()

        let db: DatabaseManager
        if options.inMemoryDB {
            db = try DatabaseManager(inMemory: true)
        } else if let customDB = options.customDBPath {
            db = try DatabaseManager(path: customDB)
        } else {
            db = try DatabaseManager.live(paths: paths)
        }

        let registry = SwitchboardAdaptersFactory.makeDefaultRegistry()
        let monitor = SystemMetricsCollector()
        let vault = ModelVaultService(
            database: db,
            registry: registry,
            backupsDirectory: paths.backupsDirectory
        )
        let governor = MemoryGovernorService(
            database: db,
            registry: registry,
            systemMonitor: monitor
        )
        let router = SmartRouterServer(
            database: db,
            registry: registry,
            memoryGovernor: governor
        )
        let fitAdvisor = FitAdvisorService(
            database: db,
            systemMonitor: monitor
        )

        return SwitchboardBackendService(
            database: db,
            registry: registry,
            systemMonitor: monitor,
            vault: vault,
            router: router,
            memoryGovernor: governor,
            fitAdvisor: fitAdvisor
        )
    }

    private static func runSmokeTest(backend: SwitchboardBackendService, port: UInt16) async throws {
        fputs("[smoke] 1/5 bootstrapping router on 127.0.0.1:\(port)...\n", stderr)
        try await backend.bootstrap(portOverride: port, startRouter: true)
        try await Task.sleep(nanoseconds: 350_000_000)

        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let modelsURL = URL(string: "http://127.0.0.1:\(port)/v1/models")!

        fputs("[smoke] 2/5 GET /health...\n", stderr)
        let (healthData, healthResp) = try await URLSession.shared.data(from: healthURL)
        let healthStatus = (healthResp as? HTTPURLResponse)?.statusCode ?? 0
        guard healthStatus == 200 else {
            throw SwitchboardError.internalError("Smoke test /health returned HTTP \(healthStatus)")
        }

        fputs("[smoke] 3/5 GET /v1/models...\n", stderr)
        let (modelsData, modelsResp) = try await URLSession.shared.data(from: modelsURL)
        let modelsStatus = (modelsResp as? HTTPURLResponse)?.statusCode ?? 0
        guard modelsStatus == 200 else {
            throw SwitchboardError.internalError("Smoke test /v1/models returned HTTP \(modelsStatus)")
        }

        fputs("[smoke] 4/5 handleGetSnapshot()...\n", stderr)
        let snapshot = try await backend.handleGetSnapshot()
        let installedEngines = snapshot.engines.filter(\.installed).map { engine in
            if let version = engine.version, !version.isEmpty {
                return "\(engine.engineID.rawValue)(\(engine.state.rawValue), v\(version))"
            }
            return "\(engine.engineID.rawValue)(\(engine.state.rawValue))"
        }
        let healthBody = String(data: healthData, encoding: .utf8) ?? ""
        let modelsBody = String(data: modelsData, encoding: .utf8) ?? ""

        fputs("[smoke] 5/5 shutting down...\n", stderr)
        print("""
        SwitchboardHelper smoke-test PASSED:
          Hardware: \(snapshot.hardware.chipName) (\(String(format: "%.0f", snapshot.hardware.totalMemoryGB)) GiB, macOS \(snapshot.hardware.macOSVersion), AFM=\(snapshot.hardware.supportsFoundationModels))
          Router:   http://127.0.0.1:\(port) -> /health HTTP \(healthStatus) (\(healthBody)), /v1/models HTTP \(modelsStatus) (\(modelsBody.count) bytes)
          Engines:  \(installedEngines.count) installed -> \(installedEngines.joined(separator: ", "))
        """)

        await backend.shutdown()
    }

    static func main() async {
        let options = HelperCLIOptions.parse(CommandLine.arguments)

        do {
            let backend = try buildStack(options: options)

            if options.smokeTest {
                let port = options.portOverride ?? 14000
                do {
                    try await runSmokeTest(backend: backend, port: port)
                    exit(0)
                } catch {
                    fputs("SwitchboardHelper smoke-test FAILED: \(error)\n", stderr)
                    exit(1)
                }
            }

            // Retain XPC objects for lifetime of helper daemon
            var retainedListener: NSXPCListener?
            var retainedDelegate: HelperXPCListenerDelegate?

            if !options.noXPC {
                let bridge = XPCServiceBridge(handler: backend)
                let delegate = HelperXPCListenerDelegate(bridge: bridge)
                let listener = NSXPCListener(machServiceName: SwitchboardConstants.helperMachServiceName)
                listener.delegate = delegate
                listener.resume()
                retainedDelegate = delegate
                retainedListener = listener
            }

            try await backend.bootstrap(
                portOverride: options.portOverride,
                startRouter: !options.noRouter
            )
            let status = try await backend.handleRouter(.status)
            if options.foreground, case .status(let routerStatus) = status {
                print("SwitchboardHelper running (pid=\(ProcessInfo.processInfo.processIdentifier), router=\(routerStatus.baseURLString), xpc=\(!options.noXPC ? SwitchboardConstants.helperMachServiceName : "disabled"))")
                fflush(stdout)
            }

            // Park cleanly forever without blocking any DispatchQueue
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
            _ = (retainedListener, retainedDelegate)
        } catch {
            fputs("SwitchboardHelper fatal startup error: \(error)\n", stderr)
            exit(1)
        }
    }
}
