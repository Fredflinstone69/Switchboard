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
    func listModels() async throws -> [ModelRef] { [] }
}

@Suite("SwitchboardAdapters Scaffold Tests")
struct SwitchboardAdaptersTests {
    @Test("EngineRegistry filters Tier 3 adapters unless enabled")
    func registryTierFiltering() async {
        let registry = EngineRegistry(adapters: [
            MockEngineAdapter(id: .ollama, displayName: "Ollama", tier: .tier1),
            MockEngineAdapter(id: .comfyUI, displayName: "ComfyUI", tier: .tier3),
        ])

        let withoutTier3 = await registry.allAdapters(includeTier3: false)
        #expect(withoutTier3.map(\.id) == [.ollama])

        let withTier3 = await registry.allAdapters(includeTier3: true)
        #expect(withTier3.count == 2)
    }
}
