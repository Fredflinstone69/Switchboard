import Foundation
#if canImport(Hummingbird)
import Hummingbird
#endif
#if canImport(HummingbirdTesting)
import HummingbirdTesting
#endif
import Testing
@testable import SwitchboardCore
@testable import SwitchboardRouter

// MARK: - Test Doubles

private final class MockSystemMonitor: SystemMonitorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var profile: HardwareProfile
    private var metrics: SystemMetrics

    init(profile: HardwareProfile, metrics: SystemMetrics) {
        self.profile = profile
        self.metrics = metrics
    }

    func setMetrics(_ newMetrics: SystemMetrics) {
        lock.withLock { metrics = newMetrics }
    }

    func hardwareProfile() async -> HardwareProfile {
        lock.withLock { profile }
    }

    func currentMetrics() async -> SystemMetrics {
        lock.withLock { metrics }
    }
}

private actor MockEngineAdapter: EngineAdapter {
    nonisolated let id: EngineID
    nonisolated let displayName: String
    nonisolated let tier: EngineTier
    nonisolated let kind: EngineKind = .llm
    nonisolated let defaultManagementMode: EngineManagementMode
    nonisolated let capabilities: EngineCapabilities

    var installed: Bool
    var serving: Bool
    var endpoint: EngineEndpoint?
    var availableModels: [ModelRef]
    var loadedModels: [RunningModelInfo]
    var startCount = 0
    var loadCalls: [String] = []
    var unloadCalls: [String] = []

    init(
        id: EngineID,
        displayName: String? = nil,
        tier: EngineTier = .tier1,
        managementMode: EngineManagementMode = .managed,
        capabilities: EngineCapabilities = EngineCapabilities(
            canStartStop: true,
            canLoadUnload: true,
            supportsStreaming: true,
            supportsEmbeddings: true,
            supportsOpenAIAPI: true,
            supportsAnthropicAPI: false,
            supportsTools: true,
            supportedFormats: [.gguf, .mlx]
        ),
        installed: Bool = true,
        serving: Bool = true,
        endpoint: EngineEndpoint? = nil,
        availableModels: [ModelRef] = [],
        loadedModels: [RunningModelInfo] = []
    ) {
        self.id = id
        self.displayName = displayName ?? id.rawValue
        self.tier = tier
        self.defaultManagementMode = managementMode
        self.capabilities = capabilities
        self.installed = installed
        self.serving = serving
        self.endpoint = endpoint ?? EngineEndpoint(host: "127.0.0.1", port: 11434, apiProtocol: .openAI)
        self.availableModels = availableModels
        self.loadedModels = loadedModels
    }

    func detect() async -> EngineDetectionResult {
        EngineDetectionResult(
            engineID: id,
            installed: installed,
            discoveredEndpoints: endpoint.map { [$0] } ?? [],
            managementMode: defaultManagementMode
        )
    }

    func status() async -> EngineStatus {
        EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: installed,
            daemonRunning: serving,
            apiServing: serving,
            state: installed ? (serving ? .running : .stopped) : .notInstalled,
            endpoint: endpoint,
            loadedModels: loadedModels,
            managementMode: defaultManagementMode
        )
    }

    func start() async throws {
        if defaultManagementMode == .observed {
            throw SwitchboardError.observedEngineControlDenied(id)
        }
        startCount += 1
        serving = true
    }

    func stop() async throws {
        if defaultManagementMode == .observed {
            throw SwitchboardError.observedEngineControlDenied(id)
        }
        serving = false
    }

    func load(model: ModelRef, options: ModelLoadOptions) async throws {
        loadCalls.append(model.engineModelID)
        if !loadedModels.contains(where: { $0.modelID == model.engineModelID }) {
            loadedModels.append(
                RunningModelInfo(
                    engineID: id,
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
    }

    func unload(model: ModelRef) async throws {
        unloadCalls.append(model.engineModelID)
        loadedModels.removeAll { $0.modelID == model.engineModelID }
    }

    func listModels() async throws -> [ModelRef] {
        availableModels
    }
}

private actor MockEngineRegistry: EngineRegistryProtocol {
    private var adapters: [EngineID: any EngineAdapter] = [:]

    init(_ initial: [any EngineAdapter] = []) {
        for a in initial {
            adapters[a.id] = a
        }
    }

    func register(_ adapter: any EngineAdapter) async {
        adapters[adapter.id] = adapter
    }

    func adapter(for id: EngineID) async -> (any EngineAdapter)? {
        adapters[id]
    }

    func adapters(forNamespace namespace: String) async -> [any EngineAdapter] {
        adapters.values.filter { $0.namespace == namespace }.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    func allAdapters(includeTier3: Bool) async -> [any EngineAdapter] {
        adapters.values.filter { includeTier3 || $0.tier != .tier3 }
    }

    func detectAll(includeTier3: Bool) async -> [EngineDetectionResult] {
        var out: [EngineDetectionResult] = []
        for a in await allAdapters(includeTier3: includeTier3) {
            out.append(await a.detect())
        }
        return out
    }

    func statusAll(includeTier3: Bool) async -> [EngineStatus] {
        var out: [EngineStatus] = []
        for a in await allAdapters(includeTier3: includeTier3) {
            out.append(await a.status())
        }
        return out
    }

    func allModels(includeTier3: Bool) async -> [ModelRef] {
        var out: [ModelRef] = []
        for a in await allAdapters(includeTier3: includeTier3) {
            if let list = try? await a.listModels() {
                out.append(contentsOf: list)
            }
        }
        return out
    }

    func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo] {
        await statusAll(includeTier3: includeTier3).flatMap(\.loadedModels)
    }
}

private final class MockUpstreamTransport: RouterUpstreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    var recordedRequests: [RouterUpstreamRequest] = []
    private let sendHandler: @Sendable (RouterUpstreamRequest) async throws -> RouterUpstreamResponse
    private let streamHandler: @Sendable (RouterUpstreamRequest) async throws -> RouterUpstreamStreamResponse

    init(
        sendHandler: @escaping @Sendable (RouterUpstreamRequest) async throws -> RouterUpstreamResponse,
        streamHandler: @escaping @Sendable (RouterUpstreamRequest) async throws -> RouterUpstreamStreamResponse = { _ in
            RouterUpstreamStreamResponse(
                statusCode: 200,
                lines: AsyncThrowingStream { $0.finish() }
            )
        }
    ) {
        self.sendHandler = sendHandler
        self.streamHandler = streamHandler
    }

    func send(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamResponse {
        lock.withLock { recordedRequests.append(request) }
        return try await sendHandler(request)
    }

    func streamLines(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamStreamResponse {
        lock.withLock { recordedRequests.append(request) }
        return try await streamHandler(request)
    }
}

private struct MockAppleResponder: AppleFoundationModelResponder {
    let available: Bool
    let replyText: String
    let cumulativeSnapshots: [String]

    init(available: Bool = true, replyText: String = "Hello from AFM", cumulativeSnapshots: [String] = ["Hello", "Hello from", "Hello from AFM!"]) {
        self.available = available
        self.replyText = replyText
        self.cumulativeSnapshots = cumulativeSnapshots
    }

    func isAvailable() async -> Bool { available }

    func respond(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?) async throws -> String {
        replyText
    }

    func streamCumulativeSnapshots(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?
    ) -> AsyncThrowingStream<String, any Error> {
        let snaps = cumulativeSnapshots
        return AsyncThrowingStream { continuation in
            for snap in snaps {
                continuation.yield(snap)
            }
            continuation.finish()
        }
    }
}

private struct MockHuggingFaceFetcher: HuggingFaceMetadataFetching {
    let result: Result<HuggingFaceModelMetadata, any Error>

    func fetchMetadata(forRepoID repoID: String) async throws -> HuggingFaceModelMetadata {
        try result.get()
    }
}

// MARK: - 1. API Translation & Streaming Tests

@Suite("API Translator Tests")
struct APITranslatorTests {
    @Test("Anthropic request with system blocks, tool_use, and tool_result translates cleanly to OpenAI")
    func anthropicToOpenAIWithTools() {
        let req = AnthropicMessagesRequest(
            model: "coder",
            maxTokens: 2048,
            system: .blocks([
                AnthropicTextBlock(text: "You are a Swift expert."),
                AnthropicTextBlock(text: "Be concise."),
            ]),
            messages: [
                AnthropicMessage(role: "user", content: .text("Check weather in Paris")),
                AnthropicMessage(role: "assistant", content: .blocks([
                    .text("Let me look that up."),
                    .toolUse(id: "toolu_123", name: "get_weather", input: ["city": .string("Paris")]),
                ])),
                AnthropicMessage(role: "user", content: .blocks([
                    .toolResult(toolUseID: "toolu_123", content: .text("{\"temp_c\": 21}"), isError: false),
                    .text("Now summarize it."),
                ])),
            ],
            tools: [
                AnthropicTool(
                    name: "get_weather",
                    description: "Fetch weather",
                    inputSchema: ["type": .string("object")]
                ),
            ],
            toolChoice: AnthropicToolChoice(type: "any"),
            temperature: 0.2,
            stopSequences: ["END"],
            stream: false
        )

        let openAI = APITranslator.anthropicToOpenAI(req, targetModel: "qwen2.5-coder:32b")
        #expect(openAI.model == "qwen2.5-coder:32b")
        #expect(openAI.maxTokens == 2048)
        #expect(openAI.toolChoice == .required)
        #expect(openAI.tools?.count == 1)
        #expect(openAI.tools?.first?.function.name == "get_weather")
        #expect(openAI.messages.count == 5)
        #expect(openAI.messages[0].role == "system")
        #expect(openAI.messages[0].content?.plainText.contains("Swift expert") == true)
        #expect(openAI.messages[2].role == "assistant")
        #expect(openAI.messages[2].toolCalls?.first?.id == "toolu_123")
        #expect(openAI.messages[3].role == "tool")
        #expect(openAI.messages[3].toolCallID == "toolu_123")
        #expect(openAI.messages[4].role == "user")
        #expect(openAI.messages[4].content?.plainText == "Now summarize it.")
    }

    @Test("OpenAI response with tool calls and usage translates to Anthropic response")
    func openAIToAnthropicResponse() {
        let openAIResp = OpenAIChatCompletionResponse(
            id: "chatcmpl-abc123",
            model: "qwen3.5:4b",
            choices: [
                OpenAIChatChoice(
                    index: 0,
                    message: OpenAIMessage(
                        role: "assistant",
                        content: .text("Calling search tool."),
                        toolCalls: [
                            OpenAIToolCall(
                                id: "call_99",
                                function: OpenAIToolCallFunction(name: "search", arguments: "{\"q\":\"MLX\"}")
                            ),
                        ]
                    ),
                    finishReason: "tool_calls"
                ),
            ],
            usage: OpenAIUsage(promptTokens: 42, completionTokens: 17)
        )

        let anthropic = APITranslator.openAIToAnthropic(openAIResp, requestedModel: "ollama/qwen3.5:4b")
        #expect(anthropic.id == "msg_abc123")
        #expect(anthropic.model == "ollama/qwen3.5:4b")
        #expect(anthropic.stopReason == "tool_use")
        #expect(anthropic.usage.inputTokens == 42)
        #expect(anthropic.usage.outputTokens == 17)
        #expect(anthropic.content.count == 2)
        if case .toolUse(let id, let name, let input) = anthropic.content[1] {
            #expect(id == "call_99")
            #expect(name == "search")
            #expect(input["q"] == .string("MLX"))
        } else {
            Issue.record("Expected second Anthropic content block to be tool_use")
        }
    }

    @Test("OpenAI SSE stream translates into full Anthropic SSE lifecycle including text + tool_use")
    func openAIToAnthropicSSETranslation() {
        var translator = OpenAIToAnthropicSSETranslator(messageID: "msg_stream1", model: "coder")
        let lines = [
            "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"finish_reason\":null}]}",
            "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\"},\"finish_reason\":null}]}",
            "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"run\",\"arguments\":\"{\\\"x\\\":\"}}]},\"finish_reason\":null}]}",
            "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}",
            "data: [DONE]",
        ]

        var allFrames: [String] = []
        for line in lines {
            allFrames.append(contentsOf: translator.processOpenAISSELine(line))
        }
        let joined = allFrames.joined()
        #expect(joined.contains("event: message_start"))
        #expect(joined.contains("event: content_block_start"))
        #expect(joined.contains("\"type\":\"text_delta\""))
        #expect(joined.contains("\"text\":\"Hi \""))
        #expect(joined.contains("\"text\":\"there\""))
        #expect(joined.contains("\"type\":\"tool_use\""))
        #expect(joined.contains("\"type\":\"input_json_delta\""))
        #expect(joined.contains("event: content_block_stop"))
        #expect(joined.contains("event: message_delta"))
        #expect(joined.contains("\"stop_reason\":\"tool_use\""))
        #expect(joined.contains("event: message_stop"))
        #expect(translator.inputTokens == 10)
        #expect(translator.outputTokens == 5)
    }

    @Test("Apple Foundation Models cumulative snapshots convert strictly to incremental deltas")
    func appleCumulativeSnapshotDeltaTranslation() {
        var translator = CumulativeSnapshotDeltaTranslator(completionID: "chatcmpl-afm", model: "apple/foundation")
        #expect(translator.nextDelta(fromCumulativeSnapshot: "Hello") == "Hello")
        #expect(translator.nextDelta(fromCumulativeSnapshot: "Hello") == nil)
        #expect(translator.nextDelta(fromCumulativeSnapshot: "Hello, world") == ", world")
        #expect(translator.nextDelta(fromCumulativeSnapshot: "Hello, world!") == "!")
    }

    @Test("Ollama NDJSON lines translate cleanly to OpenAI SSE frames")
    func ollamaNDJSONToOpenAISSE() {
        let frames1 = APITranslator.ollamaNDJSONLineToOpenAISSE(
            "{\"model\":\"qwen3.5:4b\",\"message\":{\"role\":\"assistant\",\"content\":\"Swift\"},\"done\":false}",
            completionID: "chatcmpl-oll",
            requestedModel: "ollama/qwen3.5:4b"
        )
        let frames2 = APITranslator.ollamaNDJSONLineToOpenAISSE(
            "{\"model\":\"qwen3.5:4b\",\"message\":{\"role\":\"assistant\",\"content\":\"\"},\"done\":true,\"done_reason\":\"stop\",\"prompt_eval_count\":12,\"eval_count\":8}",
            completionID: "chatcmpl-oll",
            requestedModel: "ollama/qwen3.5:4b"
        )
        #expect(frames1.count == 1)
        #expect(frames1[0].contains("\"content\":\"Swift\""))
        #expect(frames2.count == 2)
        #expect(frames2[0].contains("\"finish_reason\":\"stop\""))
        #expect(frames2[1] == "data: [DONE]\n\n")
    }
}

// MARK: - 2. Memory Governor Tests

@Suite("MemoryGovernor Tests")
struct MemoryGovernorTests {
    private static let gib: UInt64 = 1_073_741_824

    @Test("Exact KV cache formula & weights + overhead estimation")
    func memoryEstimationFormula() async throws {
        let db = try DatabaseManager(inMemory: true)
        let reg = MockEngineRegistry()
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 8 * Self.gib, availableMemoryBytes: 24 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: reg, systemMonitor: monitor)

        let spec = ModelArchitectureSpec(numLayers: 32, numKVHeads: 8, headDim: 128, kvBytesPerElement: 2.0)
        // 2 * 32 * 8 * 128 * 8192 * 2 = 1,073,741,824 bytes (exact 1 GiB)
        #expect(spec.kvCacheBytes(contextLength: 8192) == Self.gib)

        let model = ModelRef(
            engineID: .ollama,
            engineModelID: "llama3:8b",
            format: .gguf,
            sizeBytes: 4 * Self.gib,
            parameterCountBillions: 8.0,
            quantization: "Q4_K_M",
            contextLength: 8192
        )
        let estimate = await governor.estimateMemory(for: model, contextLength: 8192, kvCacheQuantization: nil, architecture: spec)
        #expect(estimate.kvCacheBytes == Self.gib)
        #expect(estimate.weightsBytes >= 4 * Self.gib)
        #expect(estimate.overheadBytes >= 384 * 1_048_576)
        #expect(estimate.totalEstimatedBytes == estimate.weightsBytes + estimate.kvCacheBytes + estimate.overheadBytes)
    }

    @Test("Default context caps huge training context (262K) for 4B model when options.contextLength is nil")
    func hugeTrainingContextCappedByDefault() async throws {
        let db = try DatabaseManager(inMemory: true)
        let qwen4B = ModelRef(
            engineID: .ollama,
            engineModelID: "qwen3.5:4b",
            format: .ollamaTensor,
            sizeBytes: 3_970_000_000,
            parameterCountBillions: 4.5,
            quantization: "nvfp4",
            contextLength: 262_144
        )
        let ollama = MockEngineAdapter(id: .ollama, availableModels: [qwen4B])
        let reg = MockEngineRegistry([ollama])
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 15 * Self.gib, availableMemoryBytes: 17 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: reg, systemMonitor: monitor)
        try await governor.updatePolicy(MemoryPolicy(enforcementMode: .refuse, safetyReserveBytes: 4 * Self.gib, maxAIMemoryRatio: 0.75))

        // Nil caller context -> capped at 8192 instead of 262,144, so 4B model comfortably fits and is allowed
        let defaultEstimate = await governor.estimateMemory(for: qwen4B, contextLength: nil)
        #expect(defaultEstimate.contextLength == 8192)
        #expect(defaultEstimate.totalEstimatedBytes < 7 * Self.gib)

        let decision = try await governor.evaluateLoad(model: qwen4B, options: ModelLoadOptions(contextLength: nil))
        if case .allow(let est) = decision {
            #expect(est.contextLength == 8192)
        } else {
            Issue.record("Expected .allow for 4B model with nil options.contextLength, got \(decision)")
        }

        // Explicit caller context is still honored verbatim
        let explicitEstimate = await governor.estimateMemory(for: qwen4B, contextLength: 65_536)
        #expect(explicitEstimate.contextLength == 65_536)
        #expect(explicitEstimate.kvCacheBytes > defaultEstimate.kvCacheBytes)

        // Unnamespaced candidate resolution does NOT copy huge training contextLength into RouteTarget
        let router = SmartRouterServer(database: db, registry: reg, memoryGovernor: governor)
        let candidates = try await router.resolveRouteCandidates(for: "qwen3.5:4b")
        #expect(candidates.first?.contextLength == nil)
    }

    @Test("LRU eviction ordering and ask / autoUnloadLRU / refuse policies")
    func policiesAndLRUEviction() async throws {
        let db = try DatabaseManager(inMemory: true)
        let now = Date()

        let oldModel = RunningModelInfo(
            engineID: .ollama,
            modelID: "old-7b",
            sizeBytes: 6 * Self.gib,
            vramBytes: 6 * Self.gib,
            lastUsedAt: now.addingTimeInterval(-600)
        )
        let recentModel = RunningModelInfo(
            engineID: .lmStudio,
            modelID: "recent-7b",
            sizeBytes: 6 * Self.gib,
            vramBytes: 6 * Self.gib,
            lastUsedAt: now.addingTimeInterval(-60)
        )

        let ollama = MockEngineAdapter(id: .ollama, loadedModels: [oldModel])
        let lms = MockEngineAdapter(id: .lmStudio, loadedModels: [recentModel])
        let reg = MockEngineRegistry([ollama, lms])

        // 32 GiB total, 12 GiB available -> minus 4 GiB safety reserve = 8 GiB usable.
        // Incoming 10 GiB model needs ~11 GiB -> shortfall ~3 GiB -> evicting oldest 6 GiB model (`old-7b`) is enough!
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 20 * Self.gib, availableMemoryBytes: 12 * Self.gib)
        )

        let governor = MemoryGovernorService(database: db, registry: reg, systemMonitor: monitor)
        let incoming = ModelRef(
            engineID: .mlxLM,
            engineModelID: "qwen-14b-4bit",
            format: .mlx,
            sizeBytes: 9 * Self.gib,
            parameterCountBillions: 14.0,
            quantization: "4-bit",
            contextLength: 4096
        )

        // 1) `.ask` policy
        try await governor.updatePolicy(MemoryPolicy(enforcementMode: .ask, safetyReserveBytes: 4 * Self.gib, maxAIMemoryRatio: 0.75))
        let askDecision = try await governor.evaluateLoad(model: incoming, options: ModelLoadOptions(contextLength: 4096))
        if case .needsUserConfirmation(_, _, let suggested) = askDecision {
            #expect(suggested.count == 1)
            #expect(suggested.first?.modelID == "old-7b")
        } else {
            Issue.record("Expected .needsUserConfirmation in ask mode, got \(askDecision)")
        }
        #expect(await governor.pendingEvictionPlans().count == 1)

        // 2) `.refuse` policy
        try await governor.updatePolicy(MemoryPolicy(enforcementMode: .refuse, safetyReserveBytes: 4 * Self.gib, maxAIMemoryRatio: 0.75))
        let refuseDecision = try await governor.evaluateLoad(model: incoming, options: ModelLoadOptions(contextLength: 4096))
        if case .refuse(let reason, _, _) = refuseDecision {
            #expect(reason.contains("refuse"))
        } else {
            Issue.record("Expected .refuse in refuse mode, got \(refuseDecision)")
        }

        // 3) `.autoUnloadLRU` policy + automatic unload execution
        try await governor.updatePolicy(MemoryPolicy(enforcementMode: .autoUnloadLRU, safetyReserveBytes: 4 * Self.gib, maxAIMemoryRatio: 0.75))
        let autoDecision = try await governor.prepareForLoad(model: incoming, options: ModelLoadOptions(contextLength: 4096))
        if case .willAutoUnload(_, let victims) = autoDecision {
            #expect(victims.map(\.modelID) == ["old-7b"])
        } else {
            Issue.record("Expected .willAutoUnload in autoUnloadLRU mode, got \(autoDecision)")
        }
        #expect(await ollama.unloadCalls == ["old-7b"])
        #expect(await lms.unloadCalls.isEmpty)
    }

    @Test("Idle timeout unloader and Free RAM Now panic action respect observed Hermes engine")
    func idleTimeoutAndPanicFreeRAM() async throws {
        let db = try DatabaseManager(inMemory: true)
        let now = Date()

        let managedModel = RunningModelInfo(
            engineID: .ollama,
            modelID: "qwen3.5:4b",
            sizeBytes: 3 * Self.gib,
            vramBytes: 3 * Self.gib,
            lastUsedAt: now.addingTimeInterval(-1200)
        )
        let observedModel = RunningModelInfo(
            engineID: .llamaCppHermes,
            modelID: "hermes-model",
            sizeBytes: 4 * Self.gib,
            vramBytes: 4 * Self.gib,
            lastUsedAt: now.addingTimeInterval(-3600)
        )

        let ollama = MockEngineAdapter(id: .ollama, managementMode: .managed, loadedModels: [managedModel])
        let hermes = MockEngineAdapter(id: .llamaCppHermes, managementMode: .observed, loadedModels: [observedModel])
        let reg = MockEngineRegistry([ollama, hermes])
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 12 * Self.gib, availableMemoryBytes: 20 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: reg, systemMonitor: monitor)

        // Idle timeout (900s) unloads ollama model but skips observed Hermes model
        try await governor.updatePolicy(MemoryPolicy(idleUnloadTimeoutSeconds: 900, respectObservedEngines: true))
        let idleUnloaded = try await governor.enforceIdleTimeouts(now: now)
        #expect(idleUnloaded.map(\.modelID) == ["qwen3.5:4b"])
        #expect(await hermes.unloadCalls.isEmpty)

        // Reload managed model, then test panic freeRAMNow(includeObserved: false)
        try await ollama.load(model: ModelRef(engineID: .ollama, engineModelID: "qwen3.5:4b", sizeBytes: 3 * Self.gib), options: ModelLoadOptions())
        let panicReport = try await governor.freeRAMNow(includeObserved: false)
        #expect(panicReport.unloadedModels.map(\.modelID) == ["qwen3.5:4b"])
        #expect(panicReport.skippedObservedModels.map(\.modelID) == ["hermes-model"])
        #expect(panicReport.freedEstimatedBytes == 3 * Self.gib)
        #expect(await hermes.unloadCalls.isEmpty)
    }
}

// MARK: - 3. FitAdvisor Tests

@Suite("FitAdvisor Tests")
struct FitAdvisorTests {
    private static let gib: UInt64 = 1_073_741_824

    private func makeM1ProMonitor() -> MockSystemMonitor {
        MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1",
                supportsFoundationModels: true
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 10 * Self.gib, availableMemoryBytes: 22 * Self.gib)
        )
    }

    @Test("Evaluates 4B MLX vs 35B MoE vs 70B dense on 32 GB M1 Pro")
    func fitVerdictsOn32GBM1Pro() async throws {
        let db = try DatabaseManager(inMemory: true)
        let advisor = FitAdvisorService(
            database: db,
            systemMonitor: makeM1ProMonitor(),
            metadataFetcher: MockHuggingFaceFetcher(result: .failure(SwitchboardError.internalError("offline")))
        )

        // 1) 4B MLX model -> fitsComfortably (.excellent)
        let smallModel = ModelRef(
            engineID: .mlxLM,
            engineModelID: "qwen3.5-4b-4bit",
            format: .mlx,
            sizeBytes: UInt64(2.6 * Double(Self.gib)),
            parameterCountBillions: 4.0,
            quantization: "4-bit",
            contextLength: 32768
        )
        let smallFit = try await advisor.assess(FitQuery(modelRef: smallModel, targetContextLength: 8192))
        #expect(smallFit.rating == .excellent)
        #expect(smallFit.verdict == .fitsComfortably)
        #expect(smallFit.recommendedFormat == .mlx)
        #expect((smallFit.estimatedTokensPerSecond ?? 0) > 40.0)
        #expect(smallFit.reasoning.joined(separator: " ").contains("MLX 4-bit"))

        // 2) 35B-A3B MoE model (~21 GiB 4-bit weights) -> tight or good, fast active MoE TPS
        let moeModel = ModelRef(
            engineID: .ollama,
            engineModelID: "qwen3-35b-a3b-q4_k_m",
            format: .gguf,
            sizeBytes: 21 * Self.gib,
            parameterCountBillions: 35.0,
            quantization: "Q4_K_M"
        )
        let moeFit = try await advisor.assess(FitQuery(modelRef: moeModel, targetContextLength: 8192))
        #expect(moeFit.rating == .tight || moeFit.rating == .tooLarge)

        // 3) 70B Q4_K_M (~42 GiB weights) on 32 GB M1 Pro -> tooLarge / requiresStreaming -> Strata
        let hugeFit = try await advisor.assess(
            FitQuery(
                huggingFaceURLOrRepo: "https://huggingface.co/bartowski/Llama-3.3-70B-Instruct-GGUF",
                quantization: "Q4_K_M",
                targetContextLength: 8192
            )
        )
        #expect(hugeFit.rating == .tooLarge)
        #expect(hugeFit.verdict == .requiresStreaming)
        #expect(hugeFit.recommendedEngine == .strata)
        #expect(hugeFit.recommendedFormat == .strataPack)
        #expect(hugeFit.reasoning.joined(separator: " ").contains("Strata"))
    }

    @Test("FitAdvisor uses GRDB local benchmark history when available and parses HF Hub JSON")
    func benchmarkCalibrationAndHFMetadata() async throws {
        let db = try DatabaseManager(inMemory: true)
        let hfMetadata = HuggingFaceModelMetadata(
            repoID: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit",
            parameterCountBillions: 7.6,
            estimatedWeightBytes: UInt64(4.5 * Double(Self.gib)),
            detectedFormat: .mlx,
            detectedQuantization: "4BIT",
            nativeContextLength: 32768
        )
        let advisor = FitAdvisorService(
            database: db,
            systemMonitor: makeM1ProMonitor(),
            metadataFetcher: MockHuggingFaceFetcher(result: .success(hfMetadata))
        )

        try await advisor.recordBenchmark(
            BenchmarkRecord(
                engineID: .mlxLM,
                modelID: "qwen-7b-4bit",
                format: .mlx,
                quantization: "4-bit",
                parameterCountBillions: 7.6,
                contextLength: 8192,
                generationTokensPerSecond: 61.5,
                chipName: "Apple M1 Pro"
            )
        )

        let assessment = try await advisor.assess(
            FitQuery(huggingFaceURLOrRepo: "https://huggingface.co/mlx-community/Qwen2.5-Coder-7B-Instruct-4bit")
        )
        #expect(assessment.rating == .excellent)
        #expect(assessment.estimatedTokensPerSecond == 61.5)
        #expect(assessment.reasoning.joined(separator: " ").contains("calibrated from local"))
    }
}

// MARK: - 4. SmartRouterServer HTTP, Fallback Chain & Auth Tests

@Suite("SmartRouterServer Tests")
struct SmartRouterServerTests {
    private static let gib: UInt64 = 1_073_741_824

    @Test("Health endpoint responds 200 OK via HummingbirdTesting")
    func healthEndpoint() async throws {
        let router = SmartRouterServer.buildHealthOnlyRouter()
        let app = Application(router: router)
        try await app.test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                let body = String(buffer: response.body)
                #expect(body.contains("switchboard-router"))
            }
        }
    }

    @Test("Alias fallback chain automatically fails over when primary fails memory check, and logs stats to GRDB")
    func aliasFallbackOnMemoryRefusalAndAnthropicTranslation() async throws {
        let db = try DatabaseManager(inMemory: true)

        // Primary model is 70B (42 GiB) -> MemoryGovernor refuses on 32 GB Mac!
        // Fallback model is 4B (3 GiB) on LM Studio (initially stopped -> auto-starts on demand!)
        let bigModel = ModelRef(
            engineID: .ollama,
            engineModelID: "llama3:70b",
            format: .gguf,
            sizeBytes: 42 * Self.gib,
            parameterCountBillions: 70.0,
            quantization: "Q4_K_M"
        )
        let smallModel = ModelRef(
            engineID: .lmStudio,
            engineModelID: "qwen3.5-4b",
            format: .mlx,
            sizeBytes: 3 * Self.gib,
            parameterCountBillions: 4.0,
            quantization: "4-bit"
        )

        let ollama = MockEngineAdapter(
            id: .ollama,
            serving: true,
            endpoint: EngineEndpoint(host: "127.0.0.1", port: 11434, apiProtocol: .openAI),
            availableModels: [bigModel]
        )
        let lms = MockEngineAdapter(
            id: .lmStudio,
            serving: false, // Stopped initially — router must start on demand!
            endpoint: EngineEndpoint(host: "127.0.0.1", port: 1234, apiProtocol: .openAI),
            availableModels: [smallModel]
        )
        let registry = MockEngineRegistry([ollama, lms])

        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                gpuCores: 16,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 12 * Self.gib, availableMemoryBytes: 20 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: registry, systemMonitor: monitor)
        try await governor.updatePolicy(MemoryPolicy(enforcementMode: .refuse))

        let transport = MockUpstreamTransport(
            sendHandler: { req in
                let openAIReply = OpenAIChatCompletionResponse(
                    id: "chatcmpl-fallback",
                    model: "qwen3.5-4b",
                    choices: [
                        OpenAIChatChoice(
                            message: OpenAIMessage(role: "assistant", content: .text("Fallback succeeded!")),
                            finishReason: "stop"
                        ),
                    ],
                    usage: OpenAIUsage(promptTokens: 15, completionTokens: 6)
                )
                return RouterUpstreamResponse(statusCode: 200, body: try JSONEncoder().encode(openAIReply))
            }
        )

        let server = SmartRouterServer(
            database: db,
            registry: registry,
            memoryGovernor: governor,
            upstreamTransport: transport,
            appleModelResponder: MockAppleResponder()
        )

        try await server.upsertAlias(
            ModelAlias(
                alias: "coder",
                targets: [
                    RouteTarget(engineID: .ollama, modelID: "llama3:70b", priority: 0),
                    RouteTarget(engineID: .lmStudio, modelID: "qwen3.5-4b", priority: 1),
                ],
                description: "Primary 70B with 4B fallback"
            )
        )

        let app = Application(router: server.buildRouter())
        try await app.test(.router) { client in
            // Call Anthropic double-prefix alias `/v1/v1/messages` with alias `coder`
            let anthropicBody = AnthropicMessagesRequest(
                model: "coder",
                maxTokens: 256,
                messages: [AnthropicMessage(role: "user", content: .text("Hello"))]
            )
            let bodyBytes = try JSONEncoder().encode(anthropicBody)
            var buffer = ByteBufferAllocator().buffer(capacity: bodyBytes.count)
            buffer.writeBytes(bodyBytes)

            try await client.execute(
                uri: "/v1/v1/messages",
                method: .post,
                headers: [.contentType: "application/json"],
                body: buffer
            ) { response in
                #expect(response.status == .ok)
                let decoded = try JSONDecoder().decode(
                    AnthropicMessagesResponse.self,
                    from: Data(response.body.readableBytesView)
                )
                #expect(decoded.stopReason == "end_turn")
                #expect(decoded.usage.inputTokens == 15)
                #expect(decoded.usage.outputTokens == 6)
                if case .text(let t) = decoded.content.first {
                    #expect(t == "Fallback succeeded!")
                } else {
                    Issue.record("Expected text block from fallback response")
                }
            }
        }

        // Verify LM Studio was auto-started & model loaded on demand
        #expect(await lms.startCount == 1)
        #expect(await lms.loadCalls == ["qwen3.5-4b"])
        #expect(transport.recordedRequests.first?.url.port == 1234)

        // Allow async GRDB log write to settle and verify fallbackAttempts == 1
        try await Task.sleep(for: .milliseconds(50))
        let logs = try await server.recentRequestLogs(limit: 10)
        #expect(logs.first?.resolvedEngineID == .lmStudio)
        #expect(logs.first?.fallbackAttempts == 1)
    }

    @Test("Non-loopback LAN exposure strictly requires valid Bearer or x-api-key auth")
    func lanExposureRequiresAPIKeyAuth() async throws {
        let db = try DatabaseManager(inMemory: true)
        let registry = MockEngineRegistry()
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                macOSVersion: "27.2.1"
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 8 * Self.gib, availableMemoryBytes: 24 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: registry, systemMonitor: monitor)
        let server = SmartRouterServer(
            database: db,
            registry: registry,
            memoryGovernor: governor,
            appleModelResponder: MockAppleResponder()
        )

        // Enable LAN exposure — even with requireAPIKey=false, effectiveRequireAPIKey MUST enforce auth!
        try await server.updateConfig(RouterConfig(exposeOnLAN: true, requireAPIKey: false))
        let created = try await server.createAPIKey(label: "LAN client")

        // Verify plaintext key is NOT stored in SQLite (only SHA-256 hash)
        let stored = try await server.listAPIKeys()
        #expect(stored.first?.keyHash != created.plaintextKey)
        #expect(stored.first?.keyHash == SmartRouterServer.sha256Hex(created.plaintextKey))

        let app = Application(router: server.buildRouter())
        try await app.test(.router) { client in
            // 1) Missing auth -> 401
            try await client.execute(uri: "/v1/models", method: .get) { response in
                #expect(response.status == .unauthorized)
            }

            // 2) Valid Bearer auth -> 200
            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [.authorization: "Bearer \(created.plaintextKey)"]
            ) { response in
                #expect(response.status == .ok)
            }

            // 3) Valid x-api-key auth -> 200
            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [HTTPField.Name("x-api-key")!: created.plaintextKey]
            ) { response in
                #expect(response.status == .ok)
            }

            // 4) Revoke key -> 401
            try await server.revokeAPIKey(id: created.record.id)
            try await client.execute(
                uri: "/v1/models",
                method: .get,
                headers: [.authorization: "Bearer \(created.plaintextKey)"]
            ) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test("Apple Foundation Models route streams incremental Anthropic SSE events from cumulative snapshots")
    func appleFoundationModelsStreamingRoute() async throws {
        let db = try DatabaseManager(inMemory: true)
        let registry = MockEngineRegistry()
        let monitor = MockSystemMonitor(
            profile: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * Self.gib,
                recommendedMaxWorkingSetBytes: 24 * Self.gib,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                macOSVersion: "27.2.1",
                supportsFoundationModels: true
            ),
            metrics: SystemMetrics(totalMemoryBytes: 32 * Self.gib, usedMemoryBytes: 8 * Self.gib, availableMemoryBytes: 24 * Self.gib)
        )
        let governor = MemoryGovernorService(database: db, registry: registry, systemMonitor: monitor)
        let server = SmartRouterServer(
            database: db,
            registry: registry,
            memoryGovernor: governor,
            appleModelResponder: MockAppleResponder(
                available: true,
                cumulativeSnapshots: ["Hello", "Hello Apple", "Hello Apple Silicon!"]
            )
        )

        let app = Application(router: server.buildRouter())
        try await app.test(.router) { client in
            let req = AnthropicMessagesRequest(
                model: "apple/foundation",
                maxTokens: 128,
                messages: [AnthropicMessage(role: "user", content: .text("Say hi"))],
                stream: true
            )
            let bytes = try JSONEncoder().encode(req)
            var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)

            try await client.execute(
                uri: "/v1/messages",
                method: .post,
                headers: [.contentType: "application/json"],
                body: buffer
            ) { response in
                #expect(response.status == .ok)
                let body = String(buffer: response.body)
                #expect(body.contains("event: message_start"))
                #expect(body.contains("\"text\":\"Hello\""))
                #expect(body.contains("\"text\":\" Apple\""))
                #expect(body.contains("\"text\":\" Silicon!\""))
                #expect(body.contains("event: message_stop"))
            }
        }
    }
}

// MARK: - 5. Live SystemMetricsCollector Sanity Test

@Suite("SystemMetricsCollector Live Sanity Tests")
struct SystemMetricsCollectorTests {
    @Test("Collects live no-sudo Apple Silicon memory, swap, GPU, thermal, and optional die temperature")
    func liveTelemetrySanity() async {
        let collector = SystemMetricsCollector()
        let hw = await collector.hardwareProfile()
        let ext = await collector.currentExtendedMetrics()
        let m = ext.metrics

        #expect(hw.totalMemoryBytes > 0)
        #expect(!hw.chipName.isEmpty)
        #expect(hw.cpuPerformanceCores > 0)

        #expect(m.totalMemoryBytes == hw.totalMemoryBytes)
        #expect(m.usedMemoryBytes > 0)
        #expect(m.usedMemoryBytes <= m.totalMemoryBytes)
        #expect(m.availableMemoryBytes <= m.totalMemoryBytes)
        #expect(m.usedMemoryBytes + m.availableMemoryBytes == m.totalMemoryBytes)

        if let gpu = m.gpuUtilizationPercent {
            #expect(gpu >= 0 && gpu <= 100)
        }
        if let dieTemp = ext.socDieTemperatureCelsius {
            #expect(dieTemp >= 10.0 && dieTemp <= 125.0)
        }
    }
}
