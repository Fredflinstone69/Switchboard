import Foundation
import SwitchboardCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Availability probe result for macOS on-device Apple Foundation Models.
public enum AppleFoundationModelAvailability: Sendable, Equatable {
    case available(contextSize: Int, variantName: String?)
    case unavailable(reason: String)
    case unsupportedOS
}

/// Converts cumulative `ResponseStream<String>.Snapshot.content` snapshots from Apple's
/// `FoundationModels` framework into strict incremental text deltas suitable for OpenAI/Anthropic SSE.
public struct AppleFoundationStreamDeltaTracker: Sendable, Equatable {
    private var lastCumulative: String = ""

    public init() {}

    /// Given the latest cumulative `snapshot.content`, returns ONLY the newly appended text delta.
    public mutating func nextDelta(fromCumulative cumulative: String) -> String {
        guard !cumulative.isEmpty else { return "" }
        if cumulative.hasPrefix(lastCumulative) {
            let delta = String(cumulative.dropFirst(lastCumulative.count))
            lastCumulative = cumulative
            return delta
        }
        // Fallback if snapshot length grew without strict prefix match (e.g. Unicode normalization):
        if cumulative.count > lastCumulative.count {
            let delta = String(cumulative.dropFirst(lastCumulative.count))
            lastCumulative = cumulative
            return delta
        }
        lastCumulative = cumulative
        return ""
    }

    public mutating func reset() {
        lastCumulative = ""
    }
}

/// Completion request parameters for `AppleFoundationModelsAdapter`.
public struct AppleFoundationCompletionRequest: Sendable, Equatable {
    public let prompt: String
    public let instructions: String?
    public let temperature: Double?
    public let maximumResponseTokens: Int?
    public let topP: Double?

    public init(
        prompt: String,
        instructions: String? = nil,
        temperature: Double? = nil,
        maximumResponseTokens: Int? = nil,
        topP: Double? = nil
    ) {
        self.prompt = prompt
        self.instructions = instructions
        self.temperature = temperature
        self.maximumResponseTokens = maximumResponseTokens
        self.topP = topP
    }
}

/// Serializes on-device `LanguageModelSession` calls because a session handles one request at a time.
private actor AppleFoundationSessionSerializer {
    func runCompletion(_ request: AppleFoundationCompletionRequest) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw SwitchboardError.unsupportedOperation(
                engineID: .appleFoundationModels,
                operation: "complete (requires macOS 26.0+)"
            )
        }
        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            throw SwitchboardError.engineNotRunning(.appleFoundationModels)
        }
        let session = LanguageModelSession(model: model, instructions: request.instructions)
        let options = Self.makeOptions(from: request)
        let response = try await session.respond(to: request.prompt, options: options)
        return response.content
        #else
        throw SwitchboardError.unsupportedOperation(
            engineID: .appleFoundationModels,
            operation: "complete (FoundationModels framework unavailable in SDK)"
        )
        #endif
    }

    func runStreaming(
        _ request: AppleFoundationCompletionRequest,
        onDelta: @Sendable (String) -> Void
    ) async throws {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw SwitchboardError.unsupportedOperation(
                engineID: .appleFoundationModels,
                operation: "streamCompletion (requires macOS 26.0+)"
            )
        }
        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            throw SwitchboardError.engineNotRunning(.appleFoundationModels)
        }
        let session = LanguageModelSession(model: model, instructions: request.instructions)
        let options = Self.makeOptions(from: request)
        let stream = session.streamResponse(to: request.prompt, options: options)
        var tracker = AppleFoundationStreamDeltaTracker()
        for try await snapshot in stream {
            // IMPORTANT: snapshot.content is CUMULATIVE — convert to strict text deltas!
            let delta = tracker.nextDelta(fromCumulative: snapshot.content)
            if !delta.isEmpty {
                onDelta(delta)
            }
        }
        #else
        throw SwitchboardError.unsupportedOperation(
            engineID: .appleFoundationModels,
            operation: "streamCompletion (FoundationModels framework unavailable in SDK)"
        )
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func makeOptions(from request: AppleFoundationCompletionRequest) -> GenerationOptions {
        let samplingMode: GenerationOptions.SamplingMode?
        if let topP = request.topP {
            samplingMode = .random(probabilityThreshold: topP)
        } else {
            samplingMode = nil
        }
        return GenerationOptions(
            samplingMode: samplingMode,
            temperature: request.temperature,
            maximumResponseTokens: request.maximumResponseTokens
        )
    }
    #endif
}

/// Tier 2 adapter for macOS 26+ on-device Apple Foundation Models (`FoundationModels.framework`).
/// - Guarded with `#if canImport(FoundationModels)` and `@available(macOS 26.0, *)` so it compiles cleanly on macOS 15+
/// - Probes `SystemLanguageModel.default.isAvailable`, `contextSize`, and `variant.displayName` (macOS 27+)
/// - Runs non-streaming `respond(to:)` and streaming `streamResponse(to:)` converting cumulative snapshots into text deltas
public struct AppleFoundationModelsAdapter: EngineAdapter, Sendable {
    public typealias AvailabilityProbe = @Sendable () -> AppleFoundationModelAvailability

    public let id: EngineID = .appleFoundationModels
    public let displayName: String = "Apple Foundation Models"
    public let tier: EngineTier = .tier2
    public let kind: EngineKind = .llm
    public let defaultManagementMode: EngineManagementMode = .observed
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: true,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: true,
        supportsVision: false,
        supportedFormats: [.appleFoundation]
    )

    public static let defaultModelID = "foundation-default"

    private let probe: AvailabilityProbe
    private let serializer = AppleFoundationSessionSerializer()

    public init(probe: AvailabilityProbe? = nil) {
        self.probe = probe ?? Self.liveProbe
    }

    /// Probes the host macOS `FoundationModels.framework` safely at runtime.
    public static func liveProbe() -> AppleFoundationModelAvailability {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            return .unsupportedOS
        }
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            let variantName: String?
            if #available(macOS 27.0, *) {
                variantName = model.variant.displayName
            } else {
                variantName = nil
            }
            return .available(contextSize: model.contextSize, variantName: variantName)
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(reason: "Device not eligible for Apple Intelligence")
            case .appleIntelligenceNotEnabled:
                return .unavailable(reason: "Apple Intelligence is turned off in System Settings")
            case .modelNotReady:
                return .unavailable(reason: "On-device model assets are downloading or not ready")
            @unknown default:
                return .unavailable(reason: "Unavailable (\(reason))")
            }
        }
        #else
        return .unsupportedOS
        #endif
    }

    /// Exposes the current availability probe result.
    public func currentAvailability() -> AppleFoundationModelAvailability {
        probe()
    }

    // MARK: - Inference (Completion & Delta Streaming)

    /// Executes a non-streaming completion against `SystemLanguageModel.default`.
    public func complete(_ request: AppleFoundationCompletionRequest) async throws -> String {
        try await serializer.runCompletion(request)
    }

    /// Streams incremental text deltas from `LanguageModelSession.streamResponse(to:)`.
    public func streamCompletion(
        _ request: AppleFoundationCompletionRequest
    ) -> AsyncThrowingStream<String, any Error> {
        let serializer = self.serializer
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await serializer.runStreaming(request) { delta in
                        continuation.yield(delta)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        switch probe() {
        case .available(let contextSize, let variantName):
            var notes = ["On-device Apple Intelligence model available (contextSize=\(contextSize))"]
            if let variantName {
                notes.append("variant=\(variantName)")
            }
            return EngineDetectionResult(
                engineID: id,
                installed: true,
                version: variantName ?? "macOS FoundationModels",
                discoveredEndpoints: [
                    EngineEndpoint(
                        scheme: "apple-native",
                        host: "localhost",
                        port: 0,
                        apiProtocol: .appleNative,
                        authScheme: .none
                    )
                ],
                managementMode: defaultManagementMode,
                notes: notes
            )
        case .unavailable(let reason):
            return EngineDetectionResult(
                engineID: id,
                installed: true,
                managementMode: defaultManagementMode,
                notes: [reason]
            )
        case .unsupportedOS:
            return EngineDetectionResult(
                engineID: id,
                installed: false,
                managementMode: defaultManagementMode,
                notes: ["Requires macOS 26.0+ with FoundationModels.framework"]
            )
        }
    }

    public func status() async -> EngineStatus {
        switch probe() {
        case .available(let contextSize, let variantName):
            let loaded = RunningModelInfo(
                engineID: id,
                modelID: Self.defaultModelID,
                contextLength: contextSize,
                format: .appleFoundation,
                canUnload: false
            )
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                version: variantName ?? "FoundationModels",
                daemonRunning: true,
                apiServing: true,
                state: .running,
                endpoint: EngineEndpoint(
                    scheme: "apple-native",
                    host: "localhost",
                    port: 0,
                    apiProtocol: .appleNative,
                    authScheme: .none
                ),
                loadedModels: [loaded],
                managementMode: defaultManagementMode
            )
        case .unavailable(let reason):
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                daemonRunning: false,
                apiServing: false,
                state: .stopped,
                managementMode: defaultManagementMode,
                errorMessage: reason
            )
        case .unsupportedOS:
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                daemonRunning: false,
                apiServing: false,
                state: .notInstalled,
                managementMode: defaultManagementMode
            )
        }
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(
            engineID: id,
            operation: "start (system-managed by macOS Apple Intelligence)"
        )
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(
            engineID: id,
            operation: "stop (system-managed by macOS Apple Intelligence)"
        )
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(
            engineID: id,
            operation: "load (system-managed by macOS Apple Intelligence)"
        )
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(
            engineID: id,
            operation: "unload (system-managed by macOS Apple Intelligence)"
        )
    }

    public func listModels() async throws -> [ModelRef] {
        guard case .available(let contextSize, let variantName) = probe() else {
            return []
        }
        var tags = ["on-device", "apple-intelligence"]
        if let variantName, !variantName.isEmpty {
            tags.append("variant:\(variantName)")
        }
        return [
            ModelRef(
                engineID: id,
                engineModelID: Self.defaultModelID,
                displayName: variantName.map { "Apple Foundation Models (\($0))" } ?? "Apple Foundation Models",
                format: .appleFoundation,
                sizeBytes: 0,
                contextLength: contextSize,
                cloneability: .nonCloneableProtected(reason: "macOS system-managed Apple Intelligence model."),
                isBundled: true,
                isLoaded: true,
                tags: tags
            )
        ]
    }
}
