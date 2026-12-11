import Foundation
import Testing
@testable import SwitchboardAdapters
@testable import SwitchboardCore

private struct MockEngineAdapter: EngineAdapter {
    let id: EngineID
    let displayName: String
    let tier: EngineTier
    let kind: EngineKind = .llm
    let capabilities = EngineCapabilities(supportedFormats: [.gguf])

    func detect() async -> EngineDetectionResult {
        EngineDetectionResult(engineID: id, installed: true, version: "1.0.0")
    }

    func status() async -> EngineStatus {
        EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            installed: true,
            daemonRunning: true,
            apiServing: true,
            state: .running
        )
    }

    func start() async throws {}
    func stop() async throws {}
    func load(model: ModelRef, options: ModelLoadOptions) async throws {}
    func unload(model: ModelRef) async throws {}
    func listModels() async throws -> [ModelRef] {
        [ModelRef(engineID: id, engineModelID: "demo-model", format: .gguf)]
    }
}

@Suite("SwitchboardAdapters Core, Registry, ProcessInspector & Telemetry Tests")
struct SwitchboardAdaptersTests {

    @Test("EngineRegistry filters Tier 3 adapters by default and supports per-flag Tier3FeatureFlags")
    func registryTierFiltering() async {
        let registry = EngineRegistry(adapters: [
            MockEngineAdapter(id: .ollama, displayName: "Ollama", tier: .tier1),
            DrawThingsAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none"),
            ComfyUIAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none"),
            WhisperCppAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none"),
            LocalTTSAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none"),
        ])

        let defaultAdapters = await registry.allAdapters(includeTier3: false)
        #expect(defaultAdapters.map(\.id) == [.ollama])

        let allWithTier3 = await registry.allAdapters(includeTier3: true)
        #expect(allWithTier3.count == 5)

        let onlyComfy = Tier3FeatureFlags(enableComfyUI: true)
        let filtered = await registry.allAdapters(flags: onlyComfy)
        #expect(filtered.map(\.id) == [.ollama, .comfyUI])

        await registry.setTier3Flags(Tier3FeatureFlags(enableWhisperCpp: true, enableLocalTTS: true))
        let updatedDefault = await registry.allAdapters(includeTier3: false)
        #expect(updatedDefault.map(\.id) == [.ollama, .localTTS, .whisperCpp])
    }

    @Test("SwitchboardAdaptersFactory registers all Tier 1, Tier 2, and Tier 3 adapters")
    func factoryRegistersAllAdapters() async {
        let registry = SwitchboardAdaptersFactory.makeDefaultRegistry(
            commandRunner: MockCommandRunner(),
            httpClient: MockHTTPClient(),
            homeDirectory: "/tmp/nonexistent-switchboard-home",
            environment: ["PATH": "/nonexistent"]
        )

        let tier1And2 = await registry.allAdapters(includeTier3: false)
        let tier1And2IDs = Set(tier1And2.map(\.id))
        #expect(tier1And2IDs.contains(.ollama))
        #expect(tier1And2IDs.contains(.lmStudio))
        #expect(tier1And2IDs.contains(.strata))
        #expect(tier1And2IDs.contains(.llamaCpp))
        #expect(tier1And2IDs.contains(.llamaCppHermes))
        #expect(tier1And2IDs.contains(.mlxLM))
        #expect(tier1And2IDs.contains(.vllmMLX))
        #expect(tier1And2IDs.contains(.oMLX))
        #expect(tier1And2IDs.contains(.rapidMLX))
        #expect(tier1And2IDs.contains(.swama))
        #expect(tier1And2IDs.contains(.jan))
        #expect(tier1And2IDs.contains(.appleFoundationModels))
        #expect(tier1And2IDs.contains(.huggingFaceCache))
        #expect(tier1And2IDs.contains(.exo))
        #expect(!tier1And2IDs.contains(.comfyUI))

        let all = await registry.allAdapters(includeTier3: true)
        #expect(all.count == 18)
    }

    @Test("EngineRegistry runs detectAll, statusAll, and listAllModels concurrently")
    func registryConcurrentOperations() async {
        let registry = EngineRegistry(adapters: [
            MockEngineAdapter(id: .ollama, displayName: "Ollama", tier: .tier1),
            MockEngineAdapter(id: .lmStudio, displayName: "LM Studio", tier: .tier1),
        ])

        let detections = await registry.detectAll(includeTier3: false)
        #expect(detections.count == 2)

        let statuses = await registry.statusAll(includeTier3: false)
        #expect(statuses.count == 2)
        #expect(statuses.allSatisfy { $0.state == .running })

        let models = await registry.listAllModels(includeTier3: false)
        #expect(models.count == 2)
        #expect(models.map(\.namespacedID) == ["lmstudio/demo-model", "ollama/demo-model"])
    }

    @Test("ProcessInspector parses ps output, lsof IPv4/IPv6/wildcard sockets, host:port, and parameter sizes")
    func processInspectorParsers() {
        let psSample = """
          101     1 524288 /opt/homebrew/bin/ollama serve
        48475 11272 204800 /Users/example/.hermes/tools/llama-server --host 127.0.0.1 --port 18434
        """
        let procs = ProcessInspector.parsePSOutput(psSample)
        #expect(procs.count == 2)
        #expect(procs[0].pid == 101)
        #expect(procs[0].rssBytes == 524288 * 1024)
        #expect(procs[0].executableName == "ollama")
        #expect(procs[1].pid == 48475)
        #expect(procs[1].ppid == 11272)
        #expect(procs[1].executableName == "llama-server")

        let lsofSample = """
        p101
        collama
        n127.0.0.1:11434
        n[::1]:11434
        p48475
        cllama-server
        n*:18434
        """
        let sockets = ProcessInspector.parseLSOFOutput(lsofSample)
        #expect(sockets.count == 2)
        #expect(sockets[0].pid == 101)
        #expect(sockets[0].connectableHost == "127.0.0.1")
        #expect(sockets[0].port == 11434)
        #expect(sockets[1].pid == 48475)
        #expect(sockets[1].connectableHost == "127.0.0.1")
        #expect(sockets[1].port == 18434)

        let parsedURL = ProcessInspector.parseHostPort("http://127.0.0.1:18434/v1")
        #expect(parsedURL?.host == "127.0.0.1")
        #expect(parsedURL?.port == 18434)

        #expect(ProcessInspector.parseParameterCountBillions("55.5B") == 55.5)
        #expect(ProcessInspector.parseParameterCountBillions("500M") == 0.5)
        #expect(ProcessInspector.parseParameterCountBillions("") == nil)
    }

    @Test("BasicSystemMonitor returns valid no-sudo Apple Silicon hardware profile and live metrics")
    func systemMonitorTelemetry() async {
        let monitor = BasicSystemMonitor()
        let hw = await monitor.hardwareProfile()
        #expect(hw.totalMemoryBytes > 0)
        #expect(hw.recommendedMaxWorkingSetBytes > 0)
        #expect(hw.cpuPerformanceCores > 0)
        #expect(!hw.chipName.isEmpty)

        let metrics = await monitor.currentMetrics()
        #expect(metrics.totalMemoryBytes == hw.totalMemoryBytes)
        #expect(metrics.usedMemoryBytes <= metrics.totalMemoryBytes)
        #expect(metrics.usedMemoryBytes + metrics.availableMemoryBytes == metrics.totalMemoryBytes)

        #expect(BasicSystemMonitor.computeMemoryPressure(totalBytes: 100, usedBytes: 50, swapUsedBytes: 0, swapTotalBytes: 100) == .nominal)
        #expect(BasicSystemMonitor.computeMemoryPressure(totalBytes: 100, usedBytes: 80, swapUsedBytes: 0, swapTotalBytes: 100) == .warning)
        #expect(BasicSystemMonitor.computeMemoryPressure(totalBytes: 100, usedBytes: 92, swapUsedBytes: 0, swapTotalBytes: 100) == .critical)
    }
}
