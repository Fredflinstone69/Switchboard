import Foundation
import Testing
@testable import SwitchboardCore
@testable import SwitchboardUI

// MARK: - Recording Mock Service Handler for InProcessIPCTransport

private actor MockSwitchboardServiceHandler: SwitchboardServiceHandler {
    var startedEngines: [EngineID] = []
    var stoppedEngines: [EngineID] = []
    var loadedModels: [ModelRef] = []
    var unloadedModels: [ModelRef] = []
    var savedAliases: [ModelAlias] = []
    var deletedAliases: [String] = []
    var executedReclaimPlanIDs: [String] = []
    var rolledBackBatchIDs: [String] = []
    var sharedAssets: [(String, EngineID, String?)] = []

    var evaluateDecisionOverride: TrafficCopDecision?
    var routerConfig = RouterConfig()
    var aliases: [ModelAlias] = [
        ModelAlias(
            alias: "coder",
            targets: [RouteTarget(engineID: .ollama, modelID: "qwen2.5-coder:14b", priority: 0)],
            description: "Coding default"
        )
    ]
    var apiKeys: [APIKeyRecord] = []
    var undoEntries: [UndoJournalEntry] = []
    var memoryPolicy = MemoryPolicy()
    var routerRunning = true
    var installedEngineIDs: Set<EngineID> = [.ollama, .lmStudio, .llamaCppHermes]
    var installJobs: [EngineInstallJob] = []

    func setEvaluateDecision(_ decision: TrafficCopDecision?) {
        self.evaluateDecisionOverride = decision
    }

    func handlePing() async throws -> HelperPingResponse {
        HelperPingResponse(helperVersion: "0.2.0-test", pid: 4242, uptimeSeconds: 125)
    }

    func handleGetSnapshot() async throws -> DashboardSnapshot {
        let gib: UInt64 = 1_073_741_824
        var engines: [EngineStatus] = [
                EngineStatus(
                    engineID: .ollama,
                    displayName: "Ollama",
                    tier: .tier1,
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
                            sizeBytes: 3 * gib,
                            vramBytes: 3 * gib,
                            contextLength: 32768,
                            quantization: "Q4_K_M",
                            format: .gguf
                        )
                    ]
                ),
                EngineStatus(
                    engineID: .lmStudio,
                    displayName: "LM Studio",
                    tier: .tier1,
                    installed: true,
                    version: "0.4.30+2",
                    daemonRunning: true,
                    apiServing: false,
                    state: .daemonOnly,
                    endpoint: EngineEndpoint(host: "127.0.0.1", port: 1234, apiProtocol: .openAI)
                ),
                EngineStatus(
                    engineID: .llamaCppHermes,
                    displayName: "llama.cpp (Hermes)",
                    tier: .tier1,
                    installed: true,
                    version: "router",
                    daemonRunning: true,
                    apiServing: true,
                    state: .running,
                    endpoint: EngineEndpoint(host: "127.0.0.1", port: 18434, apiProtocol: .openAI),
                    managementMode: .observed
                ),
            ]
        if installedEngineIDs.contains(.comfyUI) {
            engines.append(
                EngineStatus(
                    engineID: .comfyUI,
                    displayName: "ComfyUI",
                    tier: .tier3,
                    kind: .image,
                    installed: true,
                    version: "1.2.5",
                    daemonRunning: false,
                    apiServing: false,
                    state: .stopped,
                    endpoint: EngineEndpoint(host: "127.0.0.1", port: 8188, apiProtocol: .customHTTP),
                    managementMode: .statusOnly
                )
            )
        }
        return DashboardSnapshot(
            hardware: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * gib,
                recommendedMaxWorkingSetBytes: 24 * gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                macOSVersion: "27.2.1",
                supportsFoundationModels: true
            ),
            systemMetrics: SystemMetrics(
                totalMemoryBytes: 32 * gib,
                usedMemoryBytes: 14 * gib,
                availableMemoryBytes: 18 * gib,
                wiredMemoryBytes: 4 * gib,
                compressedMemoryBytes: 1 * gib,
                swapUsedBytes: 512 * 1_048_576,
                swapTotalBytes: 2 * gib,
                memoryPressure: .nominal,
                gpuUtilizationPercent: 22.5,
                thermalState: .nominal
            ),
            engines: engines,
            routerStatus: RouterStatus(
                isRunning: routerRunning,
                bindHost: routerConfig.effectiveBindHost,
                port: routerConfig.port,
                exposeOnLAN: routerConfig.exposeOnLAN,
                exposeOnTailscale: routerConfig.exposeOnTailscale,
                requireAPIKey: routerConfig.effectiveRequireAPIKey
            ),
            memoryPolicy: memoryPolicy,
            totalIndexedAssets: 2,
            estimatedDuplicateBytes: 9 * gib
        )
    }

    func handleEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        switch request {
        case .detectAll:
            let detections = EngineInstallCatalog.allKnownEngineIDs.map { id in
                EngineDetectionResult(
                    engineID: id,
                    installed: installedEngineIDs.contains(id),
                    version: installedEngineIDs.contains(id) ? "1.0.0" : nil
                )
            }
            return .detections(detections)
        case .statusAll:
            return .statuses([])
        case .listModels(let engineID):
            return .models([
                ModelRef(
                    engineID: engineID,
                    engineModelID: "qwen3.5:4b",
                    displayName: "Qwen 3.5 4B",
                    format: .gguf,
                    sizeBytes: 3 * 1_073_741_824,
                    parameterCountBillions: 4.0,
                    quantization: "Q4_K_M",
                    contextLength: 32768
                )
            ])
        case .start(let engineID):
            startedEngines.append(engineID)
            return .ok
        case .stop(let engineID):
            if engineID == .llamaCppHermes {
                throw SwitchboardError.observedEngineControlDenied(engineID)
            }
            stoppedEngines.append(engineID)
            return .ok
        case .load(let model, _):
            loadedModels.append(model)
            return .ok
        case .unload(let model):
            unloadedModels.append(model)
            return .ok
        }
    }

    func handleVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        let gib: UInt64 = 1_073_741_824
        let qwenAsset = ModelAsset(
            id: "asset-1",
            sha256: "abcdef1234567890abcdef1234567890",
            displayName: "Qwen2.5-Coder-14B",
            format: .gguf,
            quantization: "Q4_K_M",
            parameterCountBillions: 14.8,
            sizeBytes: 9 * gib,
            cloneability: .cloneable
        )
        let loc1 = ModelLocation(assetID: "asset-1", engineID: .ollama, sourceKind: .ollama, path: "/Users/test/.ollama/blobs/sha256-abc", sizeBytes: 9 * gib, isPrimary: true)
        let loc2 = ModelLocation(assetID: "asset-1", engineID: .lmStudio, sourceKind: .lmStudio, path: "/Users/test/.lmstudio/models/qwen.gguf", sizeBytes: 9 * gib, isPrimary: false)

        switch request {
        case .scanAll:
            return .scanReport(
                VaultScanReport(
                    scannedFolders: 3,
                    discoveredAssets: 2,
                    discoveredLocations: 3,
                    totalLogicalBytes: 25 * gib,
                    estimatedDuplicateBytes: 9 * gib
                )
            )
        case .listAssets:
            return .assets([VaultAssetDetail(asset: qwenAsset, locations: [loc1, loc2])])
        case .addFolder(let path, let kind):
            return .folder(VaultFolder(path: path, sourceKind: kind))
        case .listFolders:
            return .folders([VaultFolder(path: "/Users/test/.ollama/models", sourceKind: .ollama, engineID: .ollama)])
        case .findDuplicates:
            return .duplicates([
                DedupCandidate(
                    sha256: "abcdef1234567890abcdef1234567890",
                    asset: qwenAsset,
                    canonicalLocation: loc1,
                    duplicateLocations: [loc2],
                    reclaimableBytes: 9 * gib
                )
            ])
        case .buildReclaimPlan:
            return .reclaimPlan(
                ReclaimPlan(
                    id: "plan-1",
                    actions: [
                        ReclaimAction(
                            kind: .replaceWithAPFSClone,
                            sha256: "abcdef1234567890abcdef1234567890",
                            canonicalPath: loc1.path,
                            targetPath: loc2.path,
                            targetEngineID: .lmStudio,
                            estimatedBytesSaved: 9 * gib
                        )
                    ],
                    estimatedBytesSaved: 9 * gib
                )
            )
        case .executeReclaimPlan(let plan):
            executedReclaimPlanIDs.append(plan.id)
            let entry = UndoJournalEntry(
                id: "undo-1",
                batchID: "batch-reclaim-1",
                operation: .deduplicate,
                sourcePath: loc1.path,
                destinationPath: loc2.path,
                sha256: qwenAsset.sha256,
                bytesAffected: plan.estimatedBytesSaved,
                status: .committed
            )
            undoEntries.insert(entry, at: 0)
            return .undoEntries([entry])
        case .shareModel(let assetID, let targetEngineID, let desiredName):
            sharedAssets.append((assetID, targetEngineID, desiredName))
            return .shareResult(
                ModelShareResult(
                    batchID: "batch-share-1",
                    sourcePath: loc1.path,
                    destinationPath: "/Users/test/.lmstudio/models/shared.gguf",
                    targetEngineID: targetEngineID,
                    strategyUsed: .apfsClonefile,
                    targetModelID: desiredName,
                    bytesSavedByZeroCopy: 9 * gib
                )
            )
        case .rollback(let batchID):
            rolledBackBatchIDs.append(batchID)
            for idx in undoEntries.indices where undoEntries[idx].batchID == batchID {
                undoEntries[idx].status = .rolledBack
            }
            return .undoEntries(undoEntries.filter { $0.batchID == batchID })
        case .listUndoJournal:
            return .undoEntries(undoEntries)
        }
    }

    func handleRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        switch request {
        case .status:
            return .status(
                RouterStatus(
                    isRunning: routerRunning,
                    bindHost: routerConfig.effectiveBindHost,
                    port: routerConfig.port,
                    exposeOnLAN: routerConfig.exposeOnLAN,
                    exposeOnTailscale: routerConfig.exposeOnTailscale,
                    requireAPIKey: routerConfig.effectiveRequireAPIKey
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
            savedAliases.append(alias)
            if let idx = aliases.firstIndex(where: { $0.alias == alias.alias }) {
                aliases[idx] = alias
            } else {
                aliases.append(alias)
            }
            return .ok
        case .deleteAlias(let name):
            deletedAliases.append(name)
            aliases.removeAll { $0.alias == name }
            return .ok
        case .createAPIKey(let label):
            let record = APIKeyRecord(label: label, keyHash: "hash-\(label)", keyPrefix: "sb_live_test12")
            apiKeys.append(record)
            return .createdAPIKey(CreatedAPIKey(record: record, plaintextKey: "sb_live_test1234567890"))
        case .listAPIKeys:
            return .apiKeys(apiKeys)
        case .revokeAPIKey(let id):
            if let idx = apiKeys.firstIndex(where: { $0.id == id }) {
                apiKeys[idx].isRevoked = true
            }
            return .ok
        case .recentLogs:
            return .logs([])
        }
    }

    func handleMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        let gib: UInt64 = 1_073_741_824
        switch request {
        case .getPolicy:
            return .policy(memoryPolicy)
        case .updatePolicy(let policy):
            memoryPolicy = policy
            return .ok
        case .evaluateLoad(let model, let options):
            if let override = evaluateDecisionOverride {
                return .decision(override)
            }
            let estimate = MemoryEstimate(
                weightsBytes: model.sizeBytes,
                kvCacheBytes: 1 * gib,
                overheadBytes: 512 * 1_048_576,
                contextLength: options.contextLength ?? 8192
            )
            return .decision(.allow(estimate: estimate))
        case .freeRAMNow:
            return .panicReport(
                PanicFreeReport(
                    unloadedModels: [
                        RunningModelInfo(engineID: .ollama, modelID: "qwen3.5:4b", vramBytes: 3 * gib)
                    ],
                    freedEstimatedBytes: 3 * gib
                )
            )
        }
    }

    func handleFitQuery(_ query: FitQuery) async throws -> FitAssessment {
        let gib: UInt64 = 1_073_741_824
        return FitAssessment(
            queryLabel: query.huggingFaceURLOrRepo ?? query.modelRef?.displayName ?? "Model",
            rating: .good,
            recommendedEngine: .mlxLM,
            recommendedFormat: .mlx,
            recommendedQuantization: "4-bit",
            estimatedMemory: MemoryEstimate(
                weightsBytes: 16 * gib,
                kvCacheBytes: 2 * gib,
                overheadBytes: 1 * gib,
                contextLength: query.targetContextLength
            ),
            recommendedMaxContext: 32768,
            estimatedTokensPerSecond: 38.4,
            reasoning: ["Fits comfortably inside 24 GB working set."]
        )
    }

    func handleInstaller(_ request: InstallerIPCRequest) async throws -> InstallerIPCResponse {
        switch request {
        case .fetchCatalog:
            return .catalog(EngineInstallCatalog.allSpecs)
        case .fetchJobs:
            return .jobs(installJobs)
        case .install(let engineID):
            guard let spec = EngineInstallCatalog.spec(for: engineID) else {
                throw SwitchboardError.invalidConfiguration("Unknown engine \(engineID.rawValue)")
            }
            guard spec.supportsAutomatedInstall else {
                throw SwitchboardError.unsupportedOperation(engineID: engineID, operation: "automated install")
            }
            let job = EngineInstallJob(
                engineID: engineID,
                status: .succeeded,
                command: spec.commandPreview ?? "install",
                outputLog: "$ \(spec.commandPreview ?? "install")\nInstalled \(spec.displayName)\n",
                finishedAt: Date()
            )
            installJobs.insert(job, at: 0)
            installedEngineIDs.insert(engineID)
            return .job(job)
        }
    }
}

private struct FailingXPCTransport: SwitchboardIPCTransport {
    func ping() async throws -> HelperPingResponse { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func fetchSnapshot() async throws -> DashboardSnapshot { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func assessFit(_ query: FitQuery) async throws -> FitAssessment { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func fetchEngineInstallCatalog() async throws -> [EngineInstallSpec] { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func fetchInstallJobs() async throws -> [EngineInstallJob] { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
    func installEngine(engineID: EngineID) async throws -> EngineInstallJob { throw SwitchboardError.ipcConnectionFailed("No LaunchAgent") }
}

// MARK: - Store & IPC Client Tests

@Suite("SwitchboardStore & IPC Client Tests")
struct SwitchboardStoreTests {
    @Test("SwitchboardIPCClient falls back seamlessly to InProcessIPCTransport when XPC fails")
    func ipcClientFallback() async throws {
        let handler = MockSwitchboardServiceHandler()
        let client = SwitchboardIPCClient(
            primary: FailingXPCTransport(),
            fallback: InProcessIPCTransport(handler: handler)
        )

        let ping = try await client.ping()
        #expect(ping.helperVersion == "0.2.0-test")
        #expect(await client.connectionMode() == .inProcessFallback)

        let snapshot = try await client.fetchSnapshot()
        #expect(snapshot.hardware.chipName == "Apple M1 Pro")
        #expect(snapshot.engines.count == 3)
    }

    @Test("SwitchboardStore bootstrap, engine actions, and observed-engine safety")
    @MainActor
    func storeEngineLifecycle() async {
        let handler = MockSwitchboardServiceHandler()
        let store = SwitchboardStore(client: .inProcess(handler: handler))

        await store.bootstrap()
        #expect(store.snapshot?.hardware.chipName == "Apple M1 Pro")
        #expect(store.helperPing?.pid == 4242)
        #expect(store.engines.count == 3)
        #expect(store.vaultAssets.count == 1)
        #expect(store.duplicateGroups.count == 1)

        await store.startEngine(.lmStudio)
        await store.stopEngine(.ollama)
        #expect(await handler.startedEngines == [.lmStudio])
        #expect(await handler.stoppedEngines == [.ollama])
        #expect(store.lastErrorMessage == nil)

        // Stopping an observed engine must surface the typed error cleanly.
        await store.stopEngine(.llamaCppHermes)
        #expect(store.lastErrorMessage?.contains("observed") == true)
    }

    @Test("SwitchboardStore Traffic Cop confirmation and approveEviction flow")
    @MainActor
    func storeTrafficCopEvictionFlow() async {
        let handler = MockSwitchboardServiceHandler()
        let gib: UInt64 = 1_073_741_824
        let victim = RunningModelInfo(engineID: .ollama, modelID: "qwen3.5:4b", vramBytes: 3 * gib)
        let estimate = MemoryEstimate(weightsBytes: 18 * gib, kvCacheBytes: 2 * gib, overheadBytes: gib, contextLength: 16384)
        await handler.setEvaluateDecision(
            .needsUserConfirmation(estimate: estimate, availableBytes: 16 * gib, suggestedUnloads: [victim])
        )

        let store = SwitchboardStore(client: .inProcess(handler: handler))
        let requested = ModelRef(engineID: .lmStudio, engineModelID: "qwen-32b", sizeBytes: 18 * gib)

        await store.loadModel(requested, options: ModelLoadOptions(contextLength: 16384))
        #expect(store.pendingEvictionPrompt != nil)
        #expect(store.pendingEvictionPrompt?.suggestedUnloads.count == 1)
        #expect(await handler.loadedModels.isEmpty)

        // Approve eviction -> unloads victim then loads requested model
        await store.approveEviction(approve: true)
        #expect(store.pendingEvictionPrompt == nil)
        #expect(await handler.unloadedModels.map(\.engineModelID) == ["qwen3.5:4b"])
        #expect(await handler.loadedModels.map(\.engineModelID) == ["qwen-32b"])
    }

    @Test("SwitchboardStore Free RAM Now, Vault scan/share/reclaim/undo")
    @MainActor
    func storeVaultAndReclaimWorkflow() async {
        let handler = MockSwitchboardServiceHandler()
        let store = SwitchboardStore(client: .inProcess(handler: handler))

        await store.freeRAMNow()
        #expect(store.lastPanicReport?.unloadedModels.count == 1)
        #expect(store.statusBannerMessage?.contains("Freed") == true)

        await store.scanVault()
        #expect(store.lastScanReport?.scannedFolders == 3)
        #expect(store.duplicateGroups.count == 1)

        await store.shareModel(assetID: "asset-1", to: .lmStudio, desiredModelName: "qwen-coder")
        #expect(store.lastShareResult?.strategyUsed == .apfsClonefile)

        await store.previewReclaimDisk()
        let plan = store.reclaimPreviewPlan
        #expect(plan != nil)
        #expect(plan?.actions.count == 1)

        if let plan {
            await store.executeReclaimDisk(plan)
        }
        #expect(store.reclaimPreviewPlan == nil)
        #expect(await handler.executedReclaimPlanIDs == ["plan-1"])
        #expect(store.undoJournal.first?.status == .committed)

        await store.undoJournalEntry(batchID: "batch-reclaim-1")
        #expect(await handler.rolledBackBatchIDs == ["batch-reclaim-1"])
        #expect(store.undoJournal.first?.status == .rolledBack)
    }

    @Test("SwitchboardStore router aliases, LAN toggle enforces API key, and Fit Advisor")
    @MainActor
    func storeRouterAndFitAdvisor() async {
        let handler = MockSwitchboardServiceHandler()
        let store = SwitchboardStore(client: .inProcess(handler: handler))
        await store.bootstrap()

        let fastAlias = ModelAlias(
            alias: "fast",
            targets: [RouteTarget(engineID: .ollama, modelID: "qwen3.5:4b", priority: 0)]
        )
        await store.saveAlias(fastAlias)
        #expect(store.aliases.contains(where: { $0.alias == "fast" }))

        // Enabling LAN access MUST enforce API key authentication and generate an initial key.
        await store.toggleNetworkAccess(lan: true, tailscale: false)
        #expect(store.routerConfig.exposeOnLAN == true)
        #expect(store.routerConfig.effectiveRequireAPIKey == true)
        #expect(store.lastCreatedAPIKey?.plaintextKey.hasPrefix("sb_live_") == true)

        await store.evaluateFit(FitQuery(huggingFaceURLOrRepo: "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF", targetContextLength: 32768))
        #expect(store.fitResult?.rating == .good)
        #expect(store.fitResult?.recommendedEngine == .mlxLM)
        #expect(store.fitResult?.estimatedTokensPerSecond == 38.4)
    }

    @Test("SwitchboardStore engine installer navigation, installEngine transitions, and detection refresh")
    @MainActor
    func storeEngineInstallerLifecycle() async {
        let handler = MockSwitchboardServiceHandler()
        let store = SwitchboardStore(client: .inProcess(handler: handler))
        await store.bootstrap()

        #expect(store.installSpecs.count == 18)
        #expect(store.isEngineInstalled(.ollama) == true)
        #expect(store.isEngineInstalled(.llamaCpp) == false)
        let initialUninstalled = store.uninstalledEngineCount
        #expect(initialUninstalled == 15)

        // Dashboard quick-install button navigates to Install Engines tab with target highlighted.
        store.openInstaller(for: .llamaCpp)
        #expect(store.selectedSection == .installEngines)
        #expect(store.highlightedInstallEngineID == .llamaCpp)

        // Installing an automated engine records a job and updates detection.
        await store.installEngine(.llamaCpp)
        #expect(store.installJobs.first?.engineID == .llamaCpp)
        #expect(store.installJobs.first?.status == .succeeded)
        #expect(store.isEngineInstalled(.llamaCpp) == true)
        #expect(store.uninstalledEngineCount == initialUninstalled - 1)
        #expect(store.lastErrorMessage == nil)

        // Attempting automated install on a manual-only engine surfaces a clean error.
        await store.installEngine(.drawThings)
        #expect(store.lastErrorMessage != nil)
    }

    @Test("Installing Tier 3 ComfyUI immediately reflects Installed status in Install Engines, auto-enables Tier 3 flag, and surfaces on Dashboard")
    @MainActor
    func tier3ComfyUIInstallReflectionInStore() async {
        let handler = MockSwitchboardServiceHandler()
        let store = SwitchboardStore(client: .inProcess(handler: handler))
        await store.bootstrap()

        #expect(store.isEngineInstalled(.comfyUI) == false)
        #expect(store.appSettings.tier3Flags.enableComfyUI == false)
        #expect(store.engines.contains(where: { $0.engineID == .comfyUI }) == false)

        await store.installEngine(.comfyUI)
        #expect(store.installJobs.first?.engineID == .comfyUI)
        #expect(store.installJobs.first?.status == .succeeded)
        #expect(store.isEngineInstalled(.comfyUI) == true)
        #expect(store.appSettings.tier3Flags.enableComfyUI == true)
        #expect(store.engines.contains(where: { $0.engineID == .comfyUI && $0.installed }) == true)
        #expect(store.engines.first(where: { $0.engineID == .comfyUI })?.version == "1.2.5")

        let comfyStopped = EngineStatus(
            engineID: .comfyUI,
            displayName: "ComfyUI",
            tier: .tier3,
            kind: .image,
            installed: true,
            version: "1.2.5",
            daemonRunning: false,
            apiServing: false,
            state: .stopped,
            managementMode: .statusOnly
        )
        let comfyMissing = EngineStatus(
            engineID: .comfyUI,
            displayName: "ComfyUI",
            tier: .tier3,
            kind: .image,
            installed: false,
            state: .notInstalled,
            managementMode: .statusOnly
        )
        #expect(SwitchboardFormatters.engineStateLabel(comfyStopped) == "Installed (Stopped)")
        #expect(SwitchboardFormatters.engineStateColor(comfyStopped) != SwitchboardFormatters.engineStateColor(comfyMissing))
    }
}

// MARK: - Formatting & Curl Snippet Tests

@Suite("SwitchboardFormatters Tests")
struct SwitchboardFormattersTests {
    @Test("Byte formatting handles B, KB, MB, and GB cleanly")
    func byteFormatting() {
        #expect(SwitchboardFormatters.formatBytes(512) == "512 B")
        #expect(SwitchboardFormatters.formatBytes(2048) == "2 KB")
        #expect(SwitchboardFormatters.formatBytes(512 * 1_048_576) == "512 MB")
        #expect(SwitchboardFormatters.formatBytes(14 * 1_073_741_824) == "14.0 GB")
    }

    @Test("Tokens/sec, context length, duration, and pressure labels")
    func telemetryFormatters() {
        #expect(SwitchboardFormatters.formatTokensPerSecond(nil) == "—")
        #expect(SwitchboardFormatters.formatTokensPerSecond(42.67) == "42.7 tok/s")
        #expect(SwitchboardFormatters.formatTokensPerSecond(128.4) == "128 tok/s")

        #expect(SwitchboardFormatters.formatContextLength(8192) == "8K")
        #expect(SwitchboardFormatters.formatContextLength(131072) == "128K")
        #expect(SwitchboardFormatters.formatDuration(seconds: 900) == "15m")
        #expect(SwitchboardFormatters.formatDuration(seconds: 3900) == "1h 5m")

        #expect(SwitchboardFormatters.pressureLabel(.nominal) == "Nominal")
        #expect(SwitchboardFormatters.pressureLabel(.warning) == "Warning")
        #expect(SwitchboardFormatters.pressureLabel(.critical) == "Critical")

        let daemonOnly = EngineStatus(engineID: .lmStudio, displayName: "LM Studio", installed: true, daemonRunning: true, apiServing: false, state: .daemonOnly)
        #expect(SwitchboardFormatters.engineStateLabel(daemonOnly) == "Daemon Only (API Off)")
        let serving = EngineStatus(engineID: .ollama, displayName: "Ollama", installed: true, daemonRunning: true, apiServing: true, state: .running)
        #expect(SwitchboardFormatters.engineStateLabel(serving) == "Running + Serving")
    }

    @Test("Endpoint port formatting never inserts thousands commas and labels Apple Foundation Models In-Process")
    func endpointPortFormatting() {
        let hermes = EngineEndpoint(host: "127.0.0.1", port: 18434, apiProtocol: .openAI)
        #expect(SwitchboardFormatters.formatEngineEndpoint(hermes, engineID: .llamaCppHermes) == "127.0.0.1:18434")
        #expect(SwitchboardFormatters.formatEndpointPortBadge(hermes, engineID: .llamaCppHermes) == ":18434")

        let jan = EngineEndpoint(host: "127.0.0.1", port: 1337, apiProtocol: .openAI)
        #expect(SwitchboardFormatters.formatEngineEndpoint(jan, engineID: .jan) == "127.0.0.1:1337")
        #expect(SwitchboardFormatters.formatEngineEndpoint(jan, engineID: .jan)?.contains(",") == false)

        let afm = EngineEndpoint(scheme: "apple-native", host: "localhost", port: 0, apiProtocol: .appleNative)
        #expect(SwitchboardFormatters.formatEngineEndpoint(afm, engineID: .appleFoundationModels) == "In-Process (macOS)")
        #expect(SwitchboardFormatters.formatEndpointPortBadge(afm, engineID: .appleFoundationModels) == "In-Process (macOS)")

        let zeroPort = EngineEndpoint(host: "localhost", port: 0, apiProtocol: .none)
        #expect(SwitchboardFormatters.formatEngineEndpoint(zeroPort, engineID: .strata) == "In-Process (macOS)")
        #expect(SwitchboardFormatters.formatEngineEndpoint(nil, engineID: .ollama) == nil)
    }

    @Test("OpenAI and Anthropic curl snippets include auth headers only when required")
    func curlSnippetGeneration() {
        let openAINoAuth = SwitchboardFormatters.openAICurlSnippet(
            baseURL: "http://127.0.0.1:4000",
            model: "coder",
            requireAPIKey: false
        )
        #expect(openAINoAuth.contains("http://127.0.0.1:4000/v1/chat/completions"))
        #expect(openAINoAuth.contains("\"model\": \"coder\""))
        #expect(!openAINoAuth.contains("Authorization: Bearer"))

        let openAIAuth = SwitchboardFormatters.openAICurlSnippet(
            baseURL: "http://0.0.0.0:4000",
            model: "ollama/qwen3.5:4b",
            requireAPIKey: true,
            apiKeyPlaceholder: "sb_live_secret"
        )
        #expect(openAIAuth.contains("Authorization: Bearer sb_live_secret"))

        let anthropicAuth = SwitchboardFormatters.anthropicCurlSnippet(
            baseURL: "http://127.0.0.1:4000",
            model: "big",
            requireAPIKey: true,
            apiKeyPlaceholder: "sb_live_secret"
        )
        #expect(anthropicAuth.contains("http://127.0.0.1:4000/v1/messages"))
        #expect(anthropicAuth.contains("anthropic-version: 2023-06-01"))
        #expect(anthropicAuth.contains("x-api-key: sb_live_secret"))
    }
}

// MARK: - Vault Filter & Search State Tests

@Suite("VaultFilterState Tests")
struct VaultFilterStateTests {
    @Test("Search, format, duplicates-only, and sort orders filter VaultAssetDetail accurately")
    @MainActor
    func filterAndSortVaultAssets() {
        let gib: UInt64 = 1_073_741_824
        let qwenGGUF = VaultAssetDetail(
            asset: ModelAsset(id: "a1", sha256: "s1", displayName: "Qwen2.5-Coder-14B", format: .gguf, quantization: "Q4_K_M", parameterCountBillions: 14.8, sizeBytes: 9 * gib, cloneability: .cloneable),
            locations: [
                ModelLocation(assetID: "a1", engineID: .ollama, sourceKind: .ollama, path: "/a", sizeBytes: 9 * gib),
                ModelLocation(assetID: "a1", engineID: .lmStudio, sourceKind: .lmStudio, path: "/b", sizeBytes: 9 * gib),
            ]
        )
        let llamaMLX = VaultAssetDetail(
            asset: ModelAsset(id: "a2", sha256: nil, displayName: "Llama-3.3-70B-4bit", format: .ollamaTensor, quantization: "4bit", parameterCountBillions: 70.0, sizeBytes: 40 * gib, cloneability: .nonCloneableEngineInternal(reason: "Ollama MLX tensors")),
            locations: [
                ModelLocation(assetID: "a2", engineID: .ollama, sourceKind: .ollama, path: "/c", sizeBytes: 40 * gib),
            ]
        )
        let strataModel = VaultAssetDetail(
            asset: ModelAsset(id: "a3", sha256: "s3", displayName: "Gemma-3-12B-Pack", format: .strataPack, quantization: "Q6_K", parameterCountBillions: 12.0, sizeBytes: 11 * gib, cloneability: .cloneable),
            locations: [
                ModelLocation(assetID: "a3", engineID: .strata, sourceKind: .strata, path: "/d", sizeBytes: 11 * gib),
            ]
        )
        let all = [qwenGGUF, llamaMLX, strataModel]
        let filter = VaultFilterState()

        // Default sort: size descending (40 GB -> 11 GB -> 9 GB)
        let defaultSorted = filter.filteredAssets(from: all)
        #expect(defaultSorted.map(\.asset.id) == ["a2", "a3", "a1"])

        // Search by quantization
        filter.searchText = "Q4_K_M"
        #expect(filter.filteredAssets(from: all).map(\.asset.id) == ["a1"])

        // Search by engine display name
        filter.searchText = "Strata"
        #expect(filter.filteredAssets(from: all).map(\.asset.id) == ["a3"])

        // Format filter
        filter.reset()
        filter.selectedFormat = .ollamaTensor
        #expect(filter.filteredAssets(from: all).map(\.asset.id) == ["a2"])

        // Duplicates only
        filter.reset()
        filter.duplicatesOnly = true
        #expect(filter.filteredAssets(from: all, duplicateCountsByAssetID: ["a1": 1]).map(\.asset.id) == ["a1"])

        // Cloneable only excludes Ollama MLX tensor asset
        filter.reset()
        filter.cloneableOnly = true
        #expect(filter.filteredAssets(from: all).map(\.asset.id) == ["a3", "a1"])

        // Sort alphabetically
        filter.reset()
        filter.sortOrder = .nameAscending
        #expect(filter.filteredAssets(from: all).map(\.asset.id) == ["a3", "a2", "a1"])
        #expect(filter.hasActiveFilters == false)
    }
}
