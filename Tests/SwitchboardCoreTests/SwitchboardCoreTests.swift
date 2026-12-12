import Foundation
import Testing
@testable import SwitchboardCore

@Suite("SwitchboardCore Models, Database, and IPC")
struct SwitchboardCoreTests {

    @Test("EngineStatus distinguishes daemonRunning vs apiServing (LM Studio real-Mac contract)")
    func engineStatusDaemonVsServing() {
        let lmsDaemonOnly = EngineStatus(
            engineID: .lmStudio,
            displayName: "LM Studio",
            installed: true,
            version: "0.4.30+2",
            daemonRunning: true,
            apiServing: false,
            state: .daemonOnly
        )
        #expect(lmsDaemonOnly.daemonRunning == true)
        #expect(lmsDaemonOnly.apiServing == false)
        #expect(lmsDaemonOnly.isAnyProcessActive == true)

        let stopped = EngineStatus(
            engineID: .lmStudio,
            displayName: "LM Studio",
            installed: true,
            daemonRunning: false,
            apiServing: false,
            state: .stopped
        )
        #expect(stopped.isAnyProcessActive == false)
    }

    @Test("ParsedModelIdentifier handles namespaced IDs and aliases")
    func parsedModelIdentifiers() {
        let ollama = ParsedModelIdentifier("ollama/qwen3.5:4b")
        #expect(ollama.namespace == "ollama")
        #expect(ollama.modelName == "qwen3.5:4b")

        let hfStyle = ParsedModelIdentifier("mlx/mlx-community/Qwen2.5-Coder-7B-4bit")
        #expect(hfStyle.namespace == "mlx")
        #expect(hfStyle.modelName == "mlx-community/Qwen2.5-Coder-7B-4bit")

        let alias = ParsedModelIdentifier("coder")
        #expect(alias.namespace == nil)
        #expect(alias.modelName == "coder")

        let unnamespacedRepo = ParsedModelIdentifier("Qwen/Qwen2.5-7B-Instruct")
        #expect(unnamespacedRepo.namespace == nil)
        #expect(unnamespacedRepo.modelName == "Qwen/Qwen2.5-7B-Instruct")
    }

    @Test("RouterConfig enforces API key when LAN or Tailscale exposure is enabled")
    func routerConfigAuthSafetyInvariant() {
        var config = RouterConfig()
        #expect(config.effectiveBindHost == "127.0.0.1")
        #expect(config.effectiveRequireAPIKey == false)

        config.exposeOnLAN = true
        #expect(config.effectiveBindHost == "0.0.0.0")
        #expect(config.effectiveRequireAPIKey == true)

        config.exposeOnLAN = false
        config.exposeOnTailscale = true
        #expect(config.effectiveRequireAPIKey == true)
    }

    @Test("Cloneability distinguishes single-blob GGUF vs Ollama multi-blob MLX tensors")
    func cloneabilitySemantics() {
        let gguf = Cloneability.cloneable
        #expect(gguf.isCloneable == true)

        let ollamaMLX = Cloneability.nonCloneableEngineInternal(reason: "Ollama multi-blob MLX tensor layers")
        #expect(ollamaMLX.isCloneable == false)
        let roundTripped = Cloneability.from(kindCode: ollamaMLX.kindCode, reason: ollamaMLX.reason)
        #expect(roundTripped == ollamaMLX)
    }

    @Test("DatabaseManager v1 migrations and full CRUD round-trip")
    func databaseMigrationsAndCRUD() async throws {
        let db = try DatabaseManager(inMemory: true)

        // 1. Engine config
        let hermesCfg = EngineConfigRecord(
            engineID: .llamaCppHermes,
            isEnabled: true,
            allowControlOfObserved: false,
            customEndpointURL: "http://127.0.0.1:18434"
        )
        try await db.upsertEngineConfig(hermesCfg)
        let fetchedCfg = try await db.fetchEngineConfig(for: .llamaCppHermes)
        #expect(fetchedCfg?.allowControlOfObserved == false)
        #expect(fetchedCfg?.customEndpointURL == "http://127.0.0.1:18434")

        // 2. Model assets + locations (including non-cloneable Ollama tensor & protected LM Studio bundled)
        let ggufAsset = ModelAsset(
            id: "asset-gguf-1",
            sha256: "abc123def456",
            displayName: "Qwen2.5-Coder-7B-Q4_K_M",
            format: .gguf,
            quantization: "Q4_K_M",
            parameterCountBillions: 7.6,
            contextLength: 32768,
            sizeBytes: 4_683_000_000,
            cloneability: .cloneable
        )
        let mlxAsset = ModelAsset(
            id: "asset-mlx-1",
            sha256: nil,
            displayName: "qwen3.5:4b",
            format: .ollamaTensor,
            sizeBytes: 2_800_000_000,
            cloneability: .nonCloneableEngineInternal(reason: "application/vnd.ollama.image.tensor (850 layers)")
        )
        try await db.upsertAsset(ggufAsset)
        try await db.upsertAsset(mlxAsset)

        let loc1 = ModelLocation(
            assetID: ggufAsset.id,
            engineID: .ollama,
            sourceKind: .ollama,
            path: "/Users/test/.ollama/models/blobs/sha256-abc123def456",
            sizeBytes: 4_683_000_000,
            isPrimary: true
        )
        let loc2 = ModelLocation(
            assetID: ggufAsset.id,
            engineID: .lmStudio,
            sourceKind: .lmStudio,
            path: "/Users/test/.lmstudio/.internal/bundled-models/qwen.gguf",
            sizeBytes: 4_683_000_000,
            isProtected: true
        )
        try await db.upsertLocation(loc1)
        try await db.upsertLocation(loc2)

        let allDetails = try await db.fetchAllAssetsWithLocations()
        #expect(allDetails.count == 2)
        let ggufDetail = allDetails.first { $0.asset.id == ggufAsset.id }
        #expect(ggufDetail?.locations.count == 2)
        #expect(ggufDetail?.locations.contains(where: { $0.isProtected }) == true)

        // 3. Hash cache
        let cache = HashCacheEntry(
            path: loc1.path,
            sizeBytes: 4_683_000_000,
            fileMtime: Date(timeIntervalSince1970: 1_700_000_000),
            inode: 999111,
            sha256: "abc123def456"
        )
        try await db.upsertHashCache(cache)
        let fetchedCache = try await db.fetchHashCache(forPath: loc1.path)
        #expect(fetchedCache?.sha256 == "abc123def456")

        // 4. Undo journal
        let batchID = "batch-001"
        let undo = UndoJournalEntry(
            batchID: batchID,
            operation: .clonefile,
            sourcePath: loc1.path,
            destinationPath: "/tmp/cloned.gguf",
            sha256: "abc123def456",
            bytesAffected: 4_683_000_000,
            status: .committed
        )
        try await db.recordUndoEntry(undo)
        let fetchedUndo = try await db.fetchUndoEntries(batchID: batchID)
        #expect(fetchedUndo.count == 1)
        #expect(fetchedUndo.first?.status == .committed)

        // 5. Router aliases, API keys, request logs, benchmarks, settings
        let alias = ModelAlias(
            alias: "coder",
            targets: [
                RouteTarget(engineID: .ollama, modelID: "qwen2.5-coder:7b", priority: 0),
                RouteTarget(engineID: .lmStudio, modelID: "qwen2.5-coder-7b", priority: 1),
            ],
            description: "Primary coding model with fallback"
        )
        try await db.upsertAlias(alias)
        let aliases = try await db.fetchAliases()
        #expect(aliases.count == 1)
        #expect(aliases.first?.targets.count == 2)

        let apiKey = APIKeyRecord(label: "Laptop", keyHash: "sha256-deadbeef", keyPrefix: "sb_dead")
        try await db.upsertAPIKey(apiKey)
        try await db.revokeAPIKey(id: apiKey.id)
        let fetchedKey = try await db.fetchAPIKey(byHash: "sha256-deadbeef")
        #expect(fetchedKey?.isRevoked == true)

        let log = RequestLogEntry(
            endpoint: "/v1/messages",
            requestedModel: "coder",
            resolvedEngineID: .ollama,
            resolvedModelID: "qwen2.5-coder:7b",
            protocolFormat: .anthropic,
            streamed: true,
            statusCode: 200,
            promptTokens: 120,
            completionTokens: 256,
            latencyMs: 1420.5,
            tokensPerSecond: 64.2
        )
        try await db.insertRequestLog(log)
        let logs = try await db.fetchRecentRequestLogs(limit: 10)
        #expect(logs.count == 1)
        #expect(logs.first?.protocolFormat == .anthropic)

        let bench = BenchmarkRecord(
            engineID: .ollama,
            modelID: "qwen3.5:4b",
            format: .ollamaTensor,
            quantization: "4bit",
            parameterCountBillions: 4.0,
            contextLength: 8192,
            generationTokensPerSecond: 82.4,
            chipName: "Apple M1 Pro"
        )
        try await db.insertBenchmark(bench)
        let benches = try await db.fetchBenchmarks(limit: 10)
        #expect(benches.count == 1)

        var policy = try await db.loadMemoryPolicy()
        policy.enforcementMode = .autoUnloadLRU
        try await db.saveMemoryPolicy(policy)
        #expect(try await db.loadMemoryPolicy().enforcementMode == .autoUnloadLRU)
    }

    @Test("SwitchboardIPCCodec round-trips SwitchboardError across NSError boundary")
    func ipcErrorRoundTrip() {
        let original = SwitchboardError.lastCopyProtectionTriggered(sha256: "abcdef1234567890", path: "/models/a.gguf")
        let nsErr = SwitchboardIPCCodec.toNSError(original)
        let decoded = SwitchboardIPCCodec.fromNSError(nsErr)
        #expect(decoded == original)
    }

    @Test("EngineInstallCatalog covers all 18 EngineIDs with valid Apple Silicon install specs")
    func engineInstallCatalogCoverage() {
        let specs = EngineInstallCatalog.allSpecs
        let allIDs = EngineInstallCatalog.allKnownEngineIDs
        #expect(allIDs.count == 18)
        #expect(specs.count == allIDs.count)

        let specIDs = Set(specs.map(\.engineID))
        #expect(specIDs == Set(allIDs))

        for spec in specs {
            #expect(!spec.displayName.isEmpty)
            #expect(!spec.summary.isEmpty)
            #expect(spec.downloadURL.hasPrefix("https://"))
            #expect(!spec.supportedFormats.isEmpty)
            if spec.supportsAutomatedInstall {
                #expect(spec.commandPreview?.isEmpty == false)
            }
        }

        #expect(EngineInstallCatalog.spec(for: .ollama)?.installMethod == .homebrewCask("ollama"))
        #expect(EngineInstallCatalog.spec(for: .llamaCpp)?.installMethod == .homebrewFormula("llama.cpp"))
        #expect(EngineInstallCatalog.spec(for: .mlxLM)?.installMethod == .uvTool("mlx-lm"))
        #expect(
            EngineInstallCatalog.spec(for: .rapidMLX)?.installMethod == .homebrewTapFormula(
                tap: "raullenchai/rapid-mlx",
                tapURL: nil,
                formula: "rapid-mlx"
            )
        )
        #expect(EngineInstallCatalog.spec(for: .rapidMLX)?.downloadURL == "https://github.com/raullenchai/Rapid-MLX")
        #expect(EngineInstallCatalog.spec(for: .strata)?.downloadURL == "https://github.com/Niko1221/Strata/releases/latest")
        #expect(EngineInstallCatalog.spec(for: .appleFoundationModels)?.installMethod == .builtInMacOS)
        #expect(EngineInstallCatalog.spec(for: .huggingFaceCache)?.supportsAutomatedInstall == true)
        #expect(
            EngineInstallCatalog.spec(for: .oMLX)?.installMethod == .homebrewTapFormula(
                tap: "jundot/omlx",
                tapURL: "https://github.com/jundot/omlx",
                formula: "omlx"
            )
        )
        #expect(EngineInstallCatalog.spec(for: .oMLX)?.commandPreview?.contains("jundot/omlx") == true)
    }

    @Test("Rapid-MLX and oMLX use formula-scoped Homebrew Tap Trust and error parser surfaces tap-trust blocks")
    func homebrewTapTrustFormulaSpecsAndDiagnostics() throws {
        let rapidSpec = try #require(EngineInstallCatalog.spec(for: .rapidMLX))
        #expect(rapidSpec.supportsAutomatedInstall == true)
        #expect(rapidSpec.requiresManualStep == false)
        #expect(rapidSpec.installMethod.badgeLabel == "Homebrew Tap")
        #expect(
            rapidSpec.commandPreview
                == "brew tap raullenchai/rapid-mlx && brew trust --formula raullenchai/rapid-mlx/rapid-mlx && brew install raullenchai/rapid-mlx/rapid-mlx"
        )

        let omlxSpec = try #require(EngineInstallCatalog.spec(for: .oMLX))
        #expect(omlxSpec.supportsAutomatedInstall == true)
        #expect(omlxSpec.requiresManualStep == false)
        #expect(omlxSpec.installMethod.badgeLabel == "Homebrew Tap")
        #expect(
            omlxSpec.commandPreview
                == "brew tap jundot/omlx https://github.com/jundot/omlx && brew trust --formula jundot/omlx/omlx && brew install jundot/omlx/omlx"
        )

        // Never trust whole taps; must always be formula-scoped `--formula`.
        for spec in [rapidSpec, omlxSpec] {
            let preview = try #require(spec.commandPreview)
            #expect(preview.contains("brew trust --formula "))
        }

        // Verify Tap Trust stderr produces an actionable summary instead of trailing docs URL.
        let tapTrustStderr = """
        Warning: The following taps are not trusted:
          raullenchai/rapid-mlx
        Homebrew is currently ignoring formulae, casks and commands from these taps because tap trust is required.
        Error: No available formula with the name "raullenchai/rapid-mlx/rapid-mlx".
        For more information, see:
          https://docs.brew.sh/Tap-Trust
        """
        let summary = EngineInstallErrorParser.extractFailureSummary(stdout: "", stderr: tapTrustStderr, exitCode: 1)
        #expect(summary.contains("Tap Trust"))
        #expect(summary.contains("brew trust --formula"))
        #expect(summary.contains("Error: No available formula"))

        // Verify Tier3FeatureFlags per-engine helpers.
        var flags = Tier3FeatureFlags()
        #expect(flags.isEnabled(for: .comfyUI) == false)
        #expect(flags.isEnabled(for: .drawThings) == false)
        #expect(flags.isEnabled(for: .whisperCpp) == false)
        #expect(flags.isEnabled(for: .localTTS) == false)
        #expect(flags.isEnabled(for: .ollama) == true)
        #expect(flags.enable(for: .comfyUI) == true)
        #expect(flags.enable(for: .comfyUI) == false)
        #expect(flags.isEnabled(for: .comfyUI) == true)
        #expect(flags.anyEnabled == true)
    }

    @Test("InstallerIPCRequest and EngineInstallJob round-trip cleanly via SwitchboardIPCCodec")
    func installerIPCRoundTrip() throws {
        let req = InstallerIPCRequest.install(engineID: .whisperCpp)
        let reqData = try SwitchboardIPCCodec.encode(req)
        let decodedReq = try SwitchboardIPCCodec.decode(InstallerIPCRequest.self, from: reqData)
        if case .install(let engineID) = decodedReq {
            #expect(engineID == .whisperCpp)
        } else {
            Issue.record("Expected .install request")
        }

        let job = EngineInstallJob(
            id: "job-1",
            engineID: .whisperCpp,
            status: .running,
            command: "brew install whisper-cpp",
            outputLog: "$ brew install whisper-cpp\n==> Downloading…\n"
        )
        let respData = try SwitchboardIPCCodec.encode(InstallerIPCResponse.job(job))
        let decodedResp = try SwitchboardIPCCodec.decode(InstallerIPCResponse.self, from: respData)
        if case .job(let decodedJob) = decodedResp {
            #expect(decodedJob.id == "job-1")
            #expect(decodedJob.engineID == .whisperCpp)
            #expect(decodedJob.status == .running)
            #expect(decodedJob.command == "brew install whisper-cpp")
        } else {
            Issue.record("Expected .job response")
        }
    }
}
