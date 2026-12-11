import Foundation
import SwitchboardCore

/// Tracks how `SwitchboardIPCClient` is currently connected to backend services.
public enum HelperConnectionMode: String, Sendable, Equatable {
    case xpcHelper
    case inProcessFallback
    case disconnected

    public var label: String {
        switch self {
        case .xpcHelper: return "Connected via XPC"
        case .inProcessFallback: return "In-Process Fallback"
        case .disconnected: return "Disconnected"
        }
    }
}

/// High-level IPC client used by `SwitchboardStore`.
/// Connects to `SwitchboardHelper` over `NSXPCConnection(machServiceName: "com.switchboard.helper")`
/// and transparently falls back to an injected `InProcessIPCTransport` for tests, SwiftUI previews,
/// or standalone dev launches when the LaunchAgent helper is not yet installed.
public actor SwitchboardIPCClient: SwitchboardIPCTransport {
    private let primary: any SwitchboardIPCTransport
    private let fallback: (any SwitchboardIPCTransport)?
    private var mode: HelperConnectionMode = .disconnected
    private var lastPing: HelperPingResponse?

    public init(
        primary: any SwitchboardIPCTransport = XPCIPCTransport(machServiceName: SwitchboardConstants.helperMachServiceName),
        fallback: (any SwitchboardIPCTransport)? = nil
    ) {
        self.primary = primary
        self.fallback = fallback
    }

    /// Convenience factory using an `InProcessIPCTransport` directly (ideal for unit tests & previews).
    public static func inProcess(handler: any SwitchboardServiceHandler) -> SwitchboardIPCClient {
        SwitchboardIPCClient(primary: InProcessIPCTransport(handler: handler), fallback: nil)
    }

    public func connectionMode() -> HelperConnectionMode {
        mode
    }

    public func lastPingResponse() -> HelperPingResponse? {
        lastPing
    }

    /// Forces a fresh XPC probe (useful after the user installs or restarts the LaunchAgent).
    public func reconnectPrimary() async throws -> HelperPingResponse {
        let response = try await primary.ping()
        mode = primary is XPCIPCTransport ? .xpcHelper : .inProcessFallback
        lastPing = response
        return response
    }

    private func execute<T: Sendable>(
        _ operation: @Sendable (any SwitchboardIPCTransport) async throws -> T
    ) async throws -> T {
        do {
            let result = try await operation(primary)
            if primary is XPCIPCTransport {
                mode = .xpcHelper
            } else {
                mode = .inProcessFallback
            }
            return result
        } catch let primaryError {
            guard let fallback, shouldFallback(on: primaryError) else {
                if shouldFallback(on: primaryError) {
                    mode = .disconnected
                }
                throw primaryError
            }
            let result = try await operation(fallback)
            mode = .inProcessFallback
            return result
        }
    }

    private func shouldFallback(on error: any Error) -> Bool {
        if let sbError = error as? SwitchboardError {
            if case .ipcConnectionFailed = sbError {
                return true
            }
            return false
        }
        return true
    }

    // MARK: - SwitchboardIPCTransport

    public func ping() async throws -> HelperPingResponse {
        let response = try await execute { try await $0.ping() }
        lastPing = response
        return response
    }

    public func fetchSnapshot() async throws -> DashboardSnapshot {
        try await execute { try await $0.fetchSnapshot() }
    }

    public func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        try await execute { try await $0.sendEngine(request) }
    }

    public func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        try await execute { try await $0.sendVault(request) }
    }

    public func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        try await execute { try await $0.sendRouter(request) }
    }

    public func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        try await execute { try await $0.sendMemory(request) }
    }

    public func assessFit(_ query: FitQuery) async throws -> FitAssessment {
        try await execute { try await $0.assessFit(query) }
    }

    public func fetchEngineInstallCatalog() async throws -> [EngineInstallSpec] {
        try await execute { try await $0.fetchEngineInstallCatalog() }
    }

    public func fetchInstallJobs() async throws -> [EngineInstallJob] {
        try await execute { try await $0.fetchInstallJobs() }
    }

    public func installEngine(engineID: EngineID) async throws -> EngineInstallJob {
        try await execute { try await $0.installEngine(engineID: engineID) }
    }
}

/// Lightweight in-process fallback `SwitchboardServiceHandler` used when launching `Switchboard.app`
/// in dev/preview mode before `SwitchboardHelper` LaunchAgent is registered.
public actor StandaloneFallbackServiceHandler: SwitchboardServiceHandler {
    private let startedAt = Date()
    private var engines: [EngineStatus]
    private var routerConfig: RouterConfig
    private var routerRunning: Bool
    private var aliases: [ModelAlias]
    private var apiKeys: [APIKeyRecord]
    private var memoryPolicy: MemoryPolicy
    private var folders: [VaultFolder]
    private var assets: [VaultAssetDetail]
    private var undoEntries: [UndoJournalEntry]
    private var logs: [RequestLogEntry]
    private var installJobs: [EngineInstallJob] = []

    public init() {
        let totalRAM = ProcessInfo.processInfo.physicalMemory
        let gib: UInt64 = 1_073_741_824

        self.engines = [
            EngineStatus(
                engineID: .ollama,
                displayName: "Ollama",
                tier: .tier1,
                kind: .llm,
                installed: true,
                version: "0.40.21",
                daemonRunning: true,
                apiServing: true,
                state: .running,
                endpoint: EngineEndpoint(host: "127.0.0.1", port: 11434, apiProtocol: .ollama),
                loadedModels: [
                    RunningModelInfo(
                        engineID: .ollama,
                        modelID: "qwen3.5:4b",
                        sizeBytes: 3_100_000_000,
                        vramBytes: 3_400_000_000,
                        contextLength: 32768,
                        quantization: "Q4_K_M",
                        format: .gguf,
                        lastUsedAt: Date().addingTimeInterval(-120)
                    )
                ],
                memoryUsageBytes: 3_400_000_000
            ),
            EngineStatus(
                engineID: .lmStudio,
                displayName: "LM Studio",
                tier: .tier1,
                kind: .llm,
                installed: true,
                version: "0.4.30+2",
                daemonRunning: true,
                apiServing: false,
                state: .daemonOnly,
                endpoint: EngineEndpoint(host: "127.0.0.1", port: 1234, apiProtocol: .openAI)
            ),
            EngineStatus(
                engineID: .strata,
                displayName: "Strata",
                tier: .tier1,
                kind: .llm,
                installed: true,
                version: "0.2.29",
                daemonRunning: false,
                apiServing: false,
                state: .stopped,
                endpoint: EngineEndpoint(host: "127.0.0.1", port: 47831, apiProtocol: .strataNative)
            ),
            EngineStatus(
                engineID: .llamaCppHermes,
                displayName: "llama.cpp (Hermes)",
                tier: .tier1,
                kind: .llm,
                installed: true,
                version: "router",
                daemonRunning: true,
                apiServing: true,
                state: .running,
                endpoint: EngineEndpoint(host: "127.0.0.1", port: 18434, apiProtocol: .openAI, authScheme: .bearerHeader),
                managementMode: .observed
            ),
            EngineStatus(
                engineID: .appleFoundationModels,
                displayName: "Apple Foundation Models",
                tier: .tier2,
                kind: .llm,
                installed: true,
                version: "macOS On-Device",
                daemonRunning: true,
                apiServing: true,
                state: .running,
                endpoint: EngineEndpoint(host: "127.0.0.1", port: 4000, basePath: "/v1", apiProtocol: .appleNative)
            ),
        ]

        self.routerConfig = RouterConfig()
        self.routerRunning = true
        self.aliases = [
            ModelAlias(
                alias: "coder",
                targets: [
                    RouteTarget(engineID: .ollama, modelID: "qwen2.5-coder:14b", priority: 0),
                    RouteTarget(engineID: .lmStudio, modelID: "qwen2.5-coder-14b-instruct", priority: 1),
                ],
                description: "Primary coding assistant with automatic fallback"
            ),
            ModelAlias(
                alias: "fast",
                targets: [
                    RouteTarget(engineID: .ollama, modelID: "qwen3.5:4b", priority: 0),
                    RouteTarget(engineID: .appleFoundationModels, modelID: "system-default", priority: 1),
                ],
                description: "Low-latency local completions"
            ),
            ModelAlias(
                alias: "big",
                targets: [
                    RouteTarget(engineID: .strata, modelID: "qwen3-32b-4bit", priority: 0),
                ],
                description: "High-capacity reasoning model"
            ),
        ]
        self.apiKeys = []
        self.memoryPolicy = MemoryPolicy(
            enforcementMode: .ask,
            safetyReserveBytes: min(4 * gib, totalRAM / 4),
            maxAIMemoryRatio: 0.75,
            idleUnloadTimeoutSeconds: 900,
            respectObservedEngines: true
        )
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.folders = [
            VaultFolder(path: "\(home)/.ollama/models", sourceKind: .ollama, engineID: .ollama, lastScannedAt: Date()),
            VaultFolder(path: "\(home)/.lmstudio/models", sourceKind: .lmStudio, engineID: .lmStudio, lastScannedAt: Date()),
            VaultFolder(path: "\(home)/Documents/Strata/Models", sourceKind: .strata, engineID: .strata, lastScannedAt: Date()),
            VaultFolder(path: "\(home)/.cache/huggingface/hub", sourceKind: .huggingFace, engineID: .huggingFaceCache, isReadOnly: true, lastScannedAt: Date()),
        ]

        let qwenAsset = ModelAsset(
            id: "asset-qwen-coder-14b",
            sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            displayName: "Qwen2.5-Coder-14B-Instruct",
            format: .gguf,
            quantization: "Q4_K_M",
            parameterCountBillions: 14.8,
            contextLength: 32768,
            sizeBytes: 9_000_000_000,
            cloneability: .cloneable
        )
        let mlxAsset = ModelAsset(
            id: "asset-qwen35-mlx",
            sha256: nil,
            displayName: "qwen3.5:35b-mlx",
            format: .ollamaTensor,
            quantization: "4bit",
            parameterCountBillions: 35.0,
            contextLength: 65536,
            sizeBytes: 21_500_000_000,
            cloneability: .nonCloneableEngineInternal(reason: "Ollama multi-blob MLX tensor manifest (700+ layers)")
        )
        self.assets = [
            VaultAssetDetail(
                asset: qwenAsset,
                locations: [
                    ModelLocation(assetID: qwenAsset.id, engineID: .ollama, sourceKind: .ollama, path: "\(home)/.ollama/models/blobs/sha256-e3b0c442", sizeBytes: 9_000_000_000, isPrimary: true),
                    ModelLocation(assetID: qwenAsset.id, engineID: .lmStudio, sourceKind: .lmStudio, path: "\(home)/.lmstudio/models/Qwen/Qwen2.5-Coder-14B-Q4_K_M.gguf", sizeBytes: 9_000_000_000, isPrimary: false),
                ]
            ),
            VaultAssetDetail(
                asset: mlxAsset,
                locations: [
                    ModelLocation(assetID: mlxAsset.id, engineID: .ollama, sourceKind: .ollama, path: "\(home)/.ollama/models/manifests/registry.ollama.ai/library/qwen3.5/35b-mlx", sizeBytes: 21_500_000_000, isPrimary: true),
                ]
            ),
        ]
        self.undoEntries = []
        self.logs = []
    }

    public func handlePing() async throws -> HelperPingResponse {
        HelperPingResponse(
            helperVersion: "0.1.0-fallback",
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: Date().timeIntervalSince(startedAt)
        )
    }

    public func handleGetSnapshot() async throws -> DashboardSnapshot {
        let total = max(ProcessInfo.processInfo.physicalMemory, 16 * 1_073_741_824)
        let used = UInt64(Double(total) * 0.42)
        let hw = HardwareProfile(
            chipName: "Apple Silicon",
            totalMemoryBytes: total,
            recommendedMaxWorkingSetBytes: UInt64(Double(total) * 0.75),
            cpuPerformanceCores: max(ProcessInfo.processInfo.processorCount - 2, 4),
            cpuEfficiencyCores: 2,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            supportsFoundationModels: true
        )
        let metrics = SystemMetrics(
            totalMemoryBytes: total,
            usedMemoryBytes: used,
            availableMemoryBytes: total - used,
            wiredMemoryBytes: UInt64(Double(total) * 0.12),
            compressedMemoryBytes: UInt64(Double(total) * 0.05),
            swapUsedBytes: 0,
            swapTotalBytes: 2 * 1_073_741_824,
            memoryPressure: .nominal,
            gpuUtilizationPercent: 6.0,
            thermalState: .nominal
        )
        let duplicates = try await findDuplicatesInternal()
        let dupBytes = duplicates.reduce(0) { $0 + $1.reclaimableBytes }
        return DashboardSnapshot(
            hardware: hw,
            systemMetrics: metrics,
            engines: engines,
            routerStatus: RouterStatus(
                isRunning: routerRunning,
                bindHost: routerConfig.effectiveBindHost,
                port: routerConfig.port,
                exposeOnLAN: routerConfig.exposeOnLAN,
                exposeOnTailscale: routerConfig.exposeOnTailscale,
                requireAPIKey: routerConfig.effectiveRequireAPIKey,
                activeConnections: 0,
                totalRequestsServed: logs.count,
                startedAt: routerRunning ? startedAt : nil
            ),
            memoryPolicy: memoryPolicy,
            totalIndexedAssets: assets.count,
            estimatedDuplicateBytes: dupBytes
        )
    }

    public func handleEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        switch request {
        case .detectAll:
            let detections = engines.map {
                EngineDetectionResult(
                    engineID: $0.engineID,
                    installed: $0.installed,
                    version: $0.version,
                    discoveredEndpoints: $0.endpoint.map { [$0] } ?? [],
                    managementMode: $0.managementMode
                )
            }
            return .detections(detections)
        case .statusAll(let includeTier3):
            let filtered = includeTier3 ? engines : engines.filter { $0.tier != .tier3 }
            return .statuses(filtered)
        case .listModels(let engineID):
            let models = assets.compactMap { detail -> ModelRef? in
                guard detail.locations.contains(where: { $0.engineID == engineID }) else { return nil }
                return ModelRef(
                    engineID: engineID,
                    engineModelID: detail.asset.displayName,
                    displayName: detail.asset.displayName,
                    format: detail.asset.format,
                    sizeBytes: detail.asset.sizeBytes,
                    parameterCountBillions: detail.asset.parameterCountBillions,
                    quantization: detail.asset.quantization,
                    contextLength: detail.asset.contextLength,
                    sha256: detail.asset.sha256,
                    cloneability: detail.asset.cloneability
                )
            }
            return .models(models)
        case .start(let engineID):
            updateEngine(engineID) { current in
                EngineStatus(
                    engineID: current.engineID,
                    displayName: current.displayName,
                    tier: current.tier,
                    kind: current.kind,
                    installed: current.installed,
                    version: current.version,
                    daemonRunning: true,
                    apiServing: true,
                    state: .running,
                    endpoint: current.endpoint,
                    loadedModels: current.loadedModels,
                    memoryUsageBytes: current.memoryUsageBytes,
                    managementMode: current.managementMode
                )
            }
            return .ok
        case .stop(let engineID):
            if let existing = engines.first(where: { $0.engineID == engineID }),
               existing.managementMode == .observed {
                throw SwitchboardError.observedEngineControlDenied(engineID)
            }
            updateEngine(engineID) { current in
                EngineStatus(
                    engineID: current.engineID,
                    displayName: current.displayName,
                    tier: current.tier,
                    kind: current.kind,
                    installed: current.installed,
                    version: current.version,
                    daemonRunning: false,
                    apiServing: false,
                    state: .stopped,
                    endpoint: current.endpoint,
                    loadedModels: [],
                    memoryUsageBytes: 0,
                    managementMode: current.managementMode
                )
            }
            return .ok
        case .load(let model, let options):
            updateEngine(model.engineID) { current in
                var loaded = current.loadedModels
                if !loaded.contains(where: { $0.modelID == model.engineModelID }) {
                    loaded.append(
                        RunningModelInfo(
                            engineID: model.engineID,
                            modelID: model.engineModelID,
                            namespacedID: model.namespacedID,
                            sizeBytes: model.sizeBytes,
                            vramBytes: model.sizeBytes,
                            contextLength: options.contextLength ?? model.contextLength,
                            quantization: model.quantization,
                            format: model.format,
                            lastUsedAt: Date()
                        )
                    )
                }
                let totalVRAM = loaded.compactMap(\.vramBytes).reduce(0, +)
                return EngineStatus(
                    engineID: current.engineID,
                    displayName: current.displayName,
                    tier: current.tier,
                    kind: current.kind,
                    installed: current.installed,
                    version: current.version,
                    daemonRunning: true,
                    apiServing: true,
                    state: .running,
                    endpoint: current.endpoint,
                    loadedModels: loaded,
                    memoryUsageBytes: totalVRAM,
                    managementMode: current.managementMode
                )
            }
            return .ok
        case .unload(let model):
            updateEngine(model.engineID) { current in
                let remaining = current.loadedModels.filter { $0.modelID != model.engineModelID }
                let totalVRAM = remaining.compactMap(\.vramBytes).reduce(0, +)
                return EngineStatus(
                    engineID: current.engineID,
                    displayName: current.displayName,
                    tier: current.tier,
                    kind: current.kind,
                    installed: current.installed,
                    version: current.version,
                    daemonRunning: current.daemonRunning,
                    apiServing: current.apiServing,
                    state: current.state,
                    endpoint: current.endpoint,
                    loadedModels: remaining,
                    memoryUsageBytes: totalVRAM,
                    managementMode: current.managementMode
                )
            }
            return .ok
        }
    }

    public func handleVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        switch request {
        case .scanAll:
            let dups = try await findDuplicatesInternal()
            let totalBytes = assets.reduce(0) { $0 + $1.asset.sizeBytes }
            let dupBytes = dups.reduce(0) { $0 + $1.reclaimableBytes }
            return .scanReport(
                VaultScanReport(
                    scannedFolders: folders.count,
                    discoveredAssets: assets.count,
                    discoveredLocations: assets.reduce(0) { $0 + $1.locations.count },
                    totalLogicalBytes: totalBytes,
                    estimatedDuplicateBytes: dupBytes,
                    pendingHashCount: 0,
                    durationSeconds: 0.15
                )
            )
        case .listAssets:
            return .assets(assets)
        case .addFolder(let path, let sourceKind):
            let folder = VaultFolder(path: path, sourceKind: sourceKind, lastScannedAt: Date())
            folders.append(folder)
            return .folder(folder)
        case .listFolders:
            return .folders(folders)
        case .findDuplicates:
            return .duplicates(try await findDuplicatesInternal())
        case .buildReclaimPlan(let candidateIDs):
            let dups = try await findDuplicatesInternal()
            let selected = candidateIDs.map { ids in dups.filter { ids.contains($0.id) } } ?? dups
            var actions: [ReclaimAction] = []
            var blocked: [String] = []
            for dup in selected {
                for loc in dup.duplicateLocations {
                    if loc.isProtected {
                        blocked.append("Protected path skipped: \(loc.path)")
                        continue
                    }
                    actions.append(
                        ReclaimAction(
                            kind: .replaceWithAPFSClone,
                            sha256: dup.sha256,
                            canonicalPath: dup.canonicalLocation.path,
                            targetPath: loc.path,
                            targetEngineID: loc.engineID,
                            estimatedBytesSaved: loc.sizeBytes
                        )
                    )
                }
            }
            let saved = actions.reduce(0) { $0 + $1.estimatedBytesSaved }
            return .reclaimPlan(ReclaimPlan(actions: actions, estimatedBytesSaved: saved, blockedItems: blocked))
        case .executeReclaimPlan(let plan):
            let batchID = UUID().uuidString
            let newEntries = plan.actions.map { action in
                UndoJournalEntry(
                    batchID: batchID,
                    operation: .deduplicate,
                    sourcePath: action.canonicalPath,
                    destinationPath: action.targetPath,
                    sha256: action.sha256,
                    bytesAffected: action.estimatedBytesSaved,
                    status: .committed
                )
            }
            undoEntries.insert(contentsOf: newEntries, at: 0)
            return .undoEntries(newEntries)
        case .shareModel(let assetID, let targetEngineID, let desiredModelName):
            guard let detail = assets.first(where: { $0.asset.id == assetID }) else {
                throw SwitchboardError.modelNotFound(assetID)
            }
            guard detail.asset.cloneability.isCloneable else {
                throw SwitchboardError.nonCloneableModel(
                    path: detail.locations.first?.path ?? assetID,
                    reason: detail.asset.cloneability.reason ?? "Non-cloneable format"
                )
            }
            let batchID = UUID().uuidString
            let source = detail.locations.first?.path ?? ""
            let dest = "~/.\(targetEngineID.rawValue)/models/\(desiredModelName ?? detail.asset.displayName)"
            let entry = UndoJournalEntry(
                batchID: batchID,
                operation: .clonefile,
                sourcePath: source,
                destinationPath: dest,
                sha256: detail.asset.sha256,
                bytesAffected: detail.asset.sizeBytes,
                status: .committed
            )
            undoEntries.insert(entry, at: 0)
            return .shareResult(
                ModelShareResult(
                    batchID: batchID,
                    sourcePath: source,
                    destinationPath: dest,
                    targetEngineID: targetEngineID,
                    strategyUsed: .apfsClonefile,
                    targetModelID: desiredModelName ?? detail.asset.displayName,
                    bytesSavedByZeroCopy: detail.asset.sizeBytes
                )
            )
        case .rollback(let batchID):
            var rolled: [UndoJournalEntry] = []
            for idx in undoEntries.indices where undoEntries[idx].batchID == batchID {
                undoEntries[idx].status = .rolledBack
                rolled.append(undoEntries[idx])
            }
            return .undoEntries(rolled)
        case .listUndoJournal(let limit):
            return .undoEntries(Array(undoEntries.prefix(limit)))
        }
    }

    public func handleRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        switch request {
        case .status:
            return .status(
                RouterStatus(
                    isRunning: routerRunning,
                    bindHost: routerConfig.effectiveBindHost,
                    port: routerConfig.port,
                    exposeOnLAN: routerConfig.exposeOnLAN,
                    exposeOnTailscale: routerConfig.exposeOnTailscale,
                    requireAPIKey: routerConfig.effectiveRequireAPIKey,
                    totalRequestsServed: logs.count,
                    startedAt: routerRunning ? startedAt : nil
                )
            )
        case .start:
            routerRunning = true
            return .ok
        case .stop:
            routerRunning = false
            return .ok
        case .getConfig:
            return .config(routerConfig)
        case .updateConfig(let config):
            routerConfig = config
            return .ok
        case .listAliases:
            return .aliases(aliases)
        case .upsertAlias(let alias):
            if let idx = aliases.firstIndex(where: { $0.alias == alias.alias }) {
                aliases[idx] = alias
            } else {
                aliases.append(alias)
            }
            return .ok
        case .deleteAlias(let name):
            aliases.removeAll { $0.alias == name }
            return .ok
        case .createAPIKey(let label):
            let rawSecret = "sb_live_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
            let record = APIKeyRecord(
                label: label,
                keyHash: "sha256-fallback-\(UUID().uuidString.prefix(8))",
                keyPrefix: String(rawSecret.prefix(14))
            )
            apiKeys.insert(record, at: 0)
            return .createdAPIKey(CreatedAPIKey(record: record, plaintextKey: rawSecret))
        case .listAPIKeys:
            return .apiKeys(apiKeys)
        case .revokeAPIKey(let id):
            if let idx = apiKeys.firstIndex(where: { $0.id == id }) {
                apiKeys[idx].isRevoked = true
            }
            return .ok
        case .recentLogs(let limit):
            return .logs(Array(logs.prefix(limit)))
        }
    }

    public func handleMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        switch request {
        case .getPolicy:
            return .policy(memoryPolicy)
        case .updatePolicy(let policy):
            memoryPolicy = policy
            return .ok
        case .evaluateLoad(let model, let options):
            let ctx = options.contextLength ?? model.contextLength ?? 8192
            let kvBytes = UInt64(ctx) * 65_536
            let estimate = MemoryEstimate(
                weightsBytes: model.sizeBytes,
                kvCacheBytes: kvBytes,
                overheadBytes: 512 * 1_048_576,
                contextLength: ctx,
                notes: "Estimated weights + KV cache + Metal overhead"
            )
            return .decision(.allow(estimate: estimate))
        case .freeRAMNow(let includeObserved):
            var unloaded: [RunningModelInfo] = []
            var skipped: [RunningModelInfo] = []
            var freed: UInt64 = 0
            for idx in engines.indices {
                let engine = engines[idx]
                if engine.managementMode == .observed && !includeObserved {
                    skipped.append(contentsOf: engine.loadedModels)
                    continue
                }
                for model in engine.loadedModels {
                    unloaded.append(model)
                    freed &+= (model.vramBytes ?? model.sizeBytes ?? 0)
                }
                engines[idx] = EngineStatus(
                    engineID: engine.engineID,
                    displayName: engine.displayName,
                    tier: engine.tier,
                    kind: engine.kind,
                    installed: engine.installed,
                    version: engine.version,
                    daemonRunning: engine.daemonRunning,
                    apiServing: engine.apiServing,
                    state: engine.state,
                    endpoint: engine.endpoint,
                    loadedModels: [],
                    memoryUsageBytes: 0,
                    managementMode: engine.managementMode
                )
            }
            return .panicReport(
                PanicFreeReport(
                    unloadedModels: unloaded,
                    skippedObservedModels: skipped,
                    freedEstimatedBytes: freed
                )
            )
        }
    }

    public func handleFitQuery(_ query: FitQuery) async throws -> FitAssessment {
        let total = max(ProcessInfo.processInfo.physicalMemory, 16 * 1_073_741_824)
        let workingSet = UInt64(Double(total) * 0.75)
        let params = query.parameterCountBillions ?? query.modelRef?.parameterCountBillions ?? 8.0
        let weights = query.sizeBytes ?? query.modelRef?.sizeBytes ?? UInt64(params * 650_000_000)
        let kvBytes = UInt64(query.targetContextLength) * UInt64(max(1, Int(params * 16_384)))
        let overhead: UInt64 = 768 * 1_048_576
        let estimate = MemoryEstimate(
            weightsBytes: weights,
            kvCacheBytes: kvBytes,
            overheadBytes: overhead,
            contextLength: query.targetContextLength
        )
        let ratio = Double(estimate.totalEstimatedBytes) / Double(workingSet)
        let rating: FitRating = if ratio <= 0.55 { .excellent }
        else if ratio <= 0.80 { .good }
        else if ratio <= 0.98 { .tight }
        else { .tooLarge }

        let tps = max(8.0, 260.0 / max(params, 1.0))
        let label = query.modelRef?.displayName ?? query.huggingFaceURLOrRepo ?? "\(Int(params))B Model"
        return FitAssessment(
            queryLabel: label,
            rating: rating,
            recommendedEngine: ratio <= 0.80 ? .mlxLM : .ollama,
            recommendedFormat: ratio <= 0.80 ? .mlx : .gguf,
            recommendedQuantization: query.quantization ?? (ratio > 0.8 ? "Q4_K_M" : "4-bit MLX"),
            estimatedMemory: estimate,
            recommendedMaxContext: rating == .tooLarge ? 4096 : min(65536, query.targetContextLength),
            estimatedTokensPerSecond: tps,
            reasoning: [
                "Estimated total unified memory: \(SwitchboardFormatters.formatBytes(estimate.totalEstimatedBytes)) vs \(SwitchboardFormatters.formatBytes(workingSet)) recommended GPU working set.",
                "Apple Silicon unified memory bandwidth favors 4-bit MLX / Q4_K_M quantization.",
            ]
        )
    }

    public func handleInstaller(_ request: InstallerIPCRequest) async throws -> InstallerIPCResponse {
        switch request {
        case .fetchCatalog:
            return .catalog(EngineInstallCatalog.allSpecs)
        case .fetchJobs:
            return .jobs(installJobs)
        case .install(let engineID):
            guard let spec = EngineInstallCatalog.spec(for: engineID) else {
                throw SwitchboardError.invalidConfiguration("Unknown engine '\(engineID.rawValue)'")
            }
            guard spec.supportsAutomatedInstall else {
                throw SwitchboardError.unsupportedOperation(engineID: engineID, operation: "automated install")
            }
            let cmd = spec.commandPreview ?? "install \(engineID.rawValue)"
            let now = Date()
            let job = EngineInstallJob(
                engineID: engineID,
                status: .succeeded,
                command: cmd,
                outputLog: "$ \(cmd)\n[Fallback Mode] Simulated install completed for \(spec.displayName).\n",
                startedAt: now,
                finishedAt: now
            )
            installJobs.insert(job, at: 0)
            if !engines.contains(where: { $0.engineID == engineID }) {
                engines.append(
                    EngineStatus(
                        engineID: engineID,
                        displayName: spec.displayName,
                        tier: spec.tier,
                        installed: true,
                        version: "installed",
                        state: .stopped
                    )
                )
            }
            return .job(job)
        }
    }

    private func updateEngine(_ engineID: EngineID, transform: (EngineStatus) -> EngineStatus) {
        if let idx = engines.firstIndex(where: { $0.engineID == engineID }) {
            engines[idx] = transform(engines[idx])
        }
    }

    private func findDuplicatesInternal() async throws -> [DedupCandidate] {
        assets.compactMap { detail in
            guard let sha = detail.asset.sha256,
                  detail.asset.cloneability.isCloneable,
                  detail.locations.count > 1,
                  let canonical = detail.locations.first(where: { $0.isPrimary }) ?? detail.locations.first
            else {
                return nil
            }
            let dups = detail.locations.filter { $0.id != canonical.id && !$0.isCloneOrLink }
            guard !dups.isEmpty else { return nil }
            let reclaimable = dups.reduce(0) { $0 + $1.sizeBytes }
            return DedupCandidate(
                sha256: sha,
                asset: detail.asset,
                canonicalLocation: canonical,
                duplicateLocations: dups,
                reclaimableBytes: reclaimable
            )
        }
    }
}
