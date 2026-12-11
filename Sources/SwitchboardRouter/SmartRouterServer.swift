import CryptoKit
import Foundation
#if canImport(Hummingbird)
import Hummingbird
#endif
import SwitchboardCore
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Upstream HTTP Transport Abstraction (Testable & Live)

public struct RouterUpstreamRequest: Sendable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data?
    public let timeoutSeconds: Double

    public init(
        url: URL,
        method: String = "POST",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutSeconds: Double = 300
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct RouterUpstreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public struct RouterUpstreamStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let lines: AsyncThrowingStream<String, any Error>

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        lines: AsyncThrowingStream<String, any Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.lines = lines
    }
}

public protocol RouterUpstreamTransport: Sendable {
    func send(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamResponse
    func streamLines(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamStreamResponse
}

public struct URLSessionUpstreamTransport: RouterUpstreamTransport, Sendable {
    public init() {}

    public func send(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamResponse {
        var urlRequest = URLRequest(url: request.url, timeoutInterval: request.timeoutSeconds)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw SwitchboardError.internalError("Non-HTTP response from \(request.url.absoluteString)")
        }
        let responseHeaders = Self.extractHeaders(http)
        return RouterUpstreamResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)
    }

    public func streamLines(_ request: RouterUpstreamRequest) async throws -> RouterUpstreamStreamResponse {
        var urlRequest = URLRequest(url: request.url, timeoutInterval: request.timeoutSeconds)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw SwitchboardError.internalError("Non-HTTP streaming response from \(request.url.absoluteString)")
        }
        let responseHeaders = Self.extractHeaders(http)
        let lineStream = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return RouterUpstreamStreamResponse(statusCode: http.statusCode, headers: responseHeaders, lines: lineStream)
    }

    private static func extractHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            result[String(describing: k).lowercased()] = String(describing: v)
        }
        return result
    }
}

// MARK: - Apple Foundation Models In-Process Bridge Abstraction

public protocol AppleFoundationModelResponder: Sendable {
    func isAvailable() async -> Bool
    func respond(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?) async throws -> String
    func streamCumulativeSnapshots(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?
    ) -> AsyncThrowingStream<String, any Error>
}

/// Live on-device Apple Foundation Models responder (macOS 26+/27+), serialized via actor
/// to respect `LanguageModelSession`'s single-concurrent-request requirement.
public actor LiveAppleFoundationModelResponder: AppleFoundationModelResponder {
    public init() {}

    public func isAvailable() async -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    public func respond(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?
    ) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.isAvailable else {
                throw SwitchboardError.engineNotRunning(.appleFoundationModels)
            }
            let session = LanguageModelSession(instructions: instructions)
            let options = GenerationOptions(
                samplingMode: nil,
                temperature: temperature,
                maximumResponseTokens: maxTokens
            )
            let response = try await session.respond(to: prompt, options: options)
            return response.content
        }
        #endif
        throw SwitchboardError.unsupportedOperation(
            engineID: .appleFoundationModels,
            operation: "Apple Foundation Models requires macOS 26.0+"
        )
    }

    public nonisolated func streamCumulativeSnapshots(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?
    ) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runSerializedStream(
                    instructions: instructions,
                    prompt: prompt,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    continuation: continuation
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runSerializedStream(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?,
        continuation: AsyncThrowingStream<String, any Error>.Continuation
    ) async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.isAvailable else {
                continuation.finish(throwing: SwitchboardError.engineNotRunning(.appleFoundationModels))
                return
            }
            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = GenerationOptions(
                    samplingMode: nil,
                    temperature: temperature,
                    maximumResponseTokens: maxTokens
                )
                let stream = session.streamResponse(to: prompt, options: options)
                for try await snapshot in stream {
                    continuation.yield(snapshot.content)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            return
        }
        #endif
        continuation.finish(
            throwing: SwitchboardError.unsupportedOperation(
                engineID: .appleFoundationModels,
                operation: "Apple Foundation Models requires macOS 26.0+"
            )
        )
    }
}

// MARK: - SmartRouter HTTP Server

/// Local OpenAI (`/v1/*`) + Anthropic (`/v1/messages`, `/v1/v1/messages`) HTTP SmartRouter
/// powered by Hummingbird 2, binding to `127.0.0.1:4000` by default.
public actor SmartRouterServer: SmartRouterProtocol {
    private let database: DatabaseManager
    private let registry: any EngineRegistryProtocol
    private let memoryGovernor: any MemoryGovernorProtocol
    private let upstreamTransport: any RouterUpstreamTransport
    private let appleResponder: any AppleFoundationModelResponder

    private var serverTask: Task<Void, Never>?
    private var isRunningFlag = false
    private var startedAt: Date?
    private var lastError: String?
    private var activeConnections = 0
    private var totalRequestsServed = 0

    private static let maxRequestBodyBytes = 16 * 1024 * 1024 // 16 MiB
    private static let xApiKeyHeader = HTTPField.Name("x-api-key")!

    public init(
        database: DatabaseManager,
        registry: any EngineRegistryProtocol,
        memoryGovernor: any MemoryGovernorProtocol,
        upstreamTransport: (any RouterUpstreamTransport)? = nil,
        appleModelResponder: (any AppleFoundationModelResponder)? = nil
    ) {
        self.database = database
        self.registry = registry
        self.memoryGovernor = memoryGovernor
        self.upstreamTransport = upstreamTransport ?? URLSessionUpstreamTransport()
        self.appleResponder = appleModelResponder ?? LiveAppleFoundationModelResponder()
    }

    // MARK: - Lifecycle & Status

    public func status() async -> RouterStatus {
        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        return RouterStatus(
            isRunning: isRunningFlag,
            bindHost: config.effectiveBindHost,
            port: config.port,
            exposeOnLAN: config.exposeOnLAN,
            exposeOnTailscale: config.exposeOnTailscale,
            requireAPIKey: Self.requiresAuthentication(config),
            activeConnections: activeConnections,
            totalRequestsServed: totalRequestsServed,
            startedAt: startedAt,
            lastError: lastError
        )
    }

    public func start() async throws {
        guard !isRunningFlag else { return }
        let config = try await database.loadRouterConfig()
        let router = buildRouter()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.effectiveBindHost, port: Int(config.port)))
        )
        isRunningFlag = true
        startedAt = Date()
        lastError = nil
        serverTask = Task {
            do {
                try await app.runService()
            } catch {
                self.markStopped(error: error.localizedDescription)
            }
        }
    }

    public func stop() async throws {
        serverTask?.cancel()
        serverTask = nil
        isRunningFlag = false
        startedAt = nil
    }

    private func markStopped(error: String?) {
        isRunningFlag = false
        lastError = error
    }

    // MARK: - Configuration, Aliases, API Keys & Logs

    public func updateConfig(_ config: RouterConfig) async throws {
        try await database.saveRouterConfig(config)
    }

    public func currentConfig() async throws -> RouterConfig {
        try await database.loadRouterConfig()
    }

    public func listAliases() async throws -> [ModelAlias] {
        try await database.fetchAliases()
    }

    public func upsertAlias(_ alias: ModelAlias) async throws {
        try await database.upsertAlias(alias)
    }

    public func deleteAlias(name: String) async throws {
        try await database.deleteAlias(name: name)
    }

    public func createAPIKey(label: String) async throws -> CreatedAPIKey {
        let randomKey = SymmetricKey(size: .bits256)
        let randomHex = randomKey.withUnsafeBytes { bytes in
            bytes.prefix(24).map { String(format: "%02x", $0) }.joined()
        }
        let plaintext = "sb_\(randomHex)"
        let hash = Self.sha256Hex(plaintext)
        let prefix = String(plaintext.prefix(11))
        let record = APIKeyRecord(label: label, keyHash: hash, keyPrefix: prefix)
        try await database.upsertAPIKey(record)
        return CreatedAPIKey(record: record, plaintextKey: plaintext)
    }

    public func listAPIKeys() async throws -> [APIKeyRecord] {
        try await database.fetchAPIKeys()
    }

    public func revokeAPIKey(id: String) async throws {
        try await database.revokeAPIKey(id: id)
    }

    public func recentRequestLogs(limit: Int = 200) async throws -> [RequestLogEntry] {
        try await database.fetchRecentRequestLogs(limit: limit)
    }

    public func validateAPIKey(_ rawKey: String) async throws -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hash = Self.sha256Hex(trimmed)
        guard var record = try await database.fetchAPIKey(byHash: hash), !record.isRevoked else {
            return false
        }
        record.lastUsedAt = Date()
        let updated = record
        Task { [database] in
            try? await database.upsertAPIKey(updated)
        }
        return true
    }

    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Hummingbird 2 Router Construction

    /// Builds the full Hummingbird 2 HTTP router for production serving and `HummingbirdTesting`.
    public nonisolated func buildRouter() -> Router<BasicRequestContext> {
        let router = Router(context: BasicRequestContext.self)

        router.get("/health") { _, _ in
            await self.handleHealth()
        }

        router.get("/v1/models") { request, _ in
            await self.handleListModels(request: request)
        }

        router.post("/v1/chat/completions") { request, _ in
            await self.handleOpenAIChatCompletions(request: request)
        }

        router.post("/v1/completions") { request, _ in
            await self.handleOpenAICompletions(request: request)
        }

        router.post("/v1/embeddings") { request, _ in
            await self.handleOpenAIEmbeddings(request: request)
        }

        router.post("/v1/messages") { request, _ in
            await self.handleAnthropicMessages(request: request, endpointPath: "/v1/messages")
        }

        // Double-prefix alias for clients/SDKs whose base URL already ends with `/v1`
        router.post("/v1/v1/messages") { request, _ in
            await self.handleAnthropicMessages(request: request, endpointPath: "/v1/v1/messages")
        }

        return router
    }

    /// Minimal health-only router preserved for lightweight sanity checks.
    public static func buildHealthOnlyRouter() -> Router<BasicRequestContext> {
        let router = Router(context: BasicRequestContext.self)
        router.get("/health") { _, _ in
            "{\"status\":\"ok\",\"service\":\"switchboard-router\"}"
        }
        return router
    }

    // MARK: - Model Resolution & Ordered Fallback Chains

    /// Resolves a requested model identifier into an ordered list of candidate `RouteTarget`s.
    /// Supports user aliases (`coder`, `fast`, `big`), namespaced IDs (`ollama/...`, `lmstudio/...`,
    /// `strata/...`, `llamacpp/...`, `mlx/...`, `apple/...`), and direct unnamespaced model IDs.
    public func resolveRouteCandidates(for requestedModel: String) async throws -> [RouteTarget] {
        let trimmed = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SwitchboardError.modelNotFound(requestedModel)
        }

        // 1. Check user-defined aliases first (case-insensitive match, sorted by priority)
        let aliases = try await database.fetchAliases()
        if let matchedAlias = aliases.first(where: { $0.alias.caseInsensitiveCompare(trimmed) == .orderedSame }),
           !matchedAlias.targets.isEmpty {
            return matchedAlias.targets.sorted { $0.priority < $1.priority }
        }

        // 2. Check explicit namespace prefix (e.g. `ollama/qwen3.5:4b`, `apple/foundation`)
        let parsed = ParsedModelIdentifier(trimmed)
        if let namespace = parsed.namespace {
            let adapters = await registry.adapters(forNamespace: namespace)
            if !adapters.isEmpty {
                var runningTargets: [RouteTarget] = []
                var stoppedTargets: [RouteTarget] = []
                for (index, adapter) in adapters.enumerated() {
                    let st = await adapter.status()
                    let target = RouteTarget(
                        engineID: adapter.id,
                        modelID: parsed.modelName,
                        namespacedID: "\(namespace)/\(parsed.modelName)",
                        priority: index
                    )
                    if st.apiServing || adapter.id == .appleFoundationModels {
                        runningTargets.append(target)
                    } else if st.installed {
                        stoppedTargets.append(target)
                    }
                }
                let combined = runningTargets + stoppedTargets
                if !combined.isEmpty {
                    return combined
                }
            }
            if namespace == "apple" {
                return [
                    RouteTarget(
                        engineID: .appleFoundationModels,
                        modelID: parsed.modelName,
                        namespacedID: "apple/\(parsed.modelName)",
                        priority: 0
                    ),
                ]
            }
        }

        // 3. Search discovered models across all engines (preferring loaded -> running -> installed)
        let allModels = await registry.allModels(includeTier3: false)
        let exactMatches = allModels.filter {
            $0.namespacedID.caseInsensitiveCompare(trimmed) == .orderedSame
                || $0.engineModelID.caseInsensitiveCompare(trimmed) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame
        }

        if !exactMatches.isEmpty {
            let statuses = Dictionary(
                uniqueKeysWithValues: (await registry.statusAll(includeTier3: false)).map { ($0.engineID, $0) }
            )
            let sorted = exactMatches.sorted { lhs, rhs in
                if lhs.isLoaded != rhs.isLoaded { return lhs.isLoaded }
                let lServing = statuses[lhs.engineID]?.apiServing ?? false
                let rServing = statuses[rhs.engineID]?.apiServing ?? false
                if lServing != rServing { return lServing }
                return lhs.namespacedID < rhs.namespacedID
            }
            return sorted.enumerated().map { idx, ref in
                RouteTarget(
                    engineID: ref.engineID,
                    modelID: ref.engineModelID,
                    namespacedID: ref.namespacedID,
                    contextLength: ref.contextLength,
                    priority: idx
                )
            }
        }

        throw SwitchboardError.modelNotFound(requestedModel)
    }

    // MARK: - Route Handlers

    private func handleHealth() -> Response {
        let payload: [String: JSONValue] = [
            "status": .string("ok"),
            "service": .string("switchboard-router"),
            "version": .string("0.1.0"),
            "active_connections": .int(activeConnections),
            "total_requests": .int(totalRequestsServed),
        ]
        return Self.jsonResponse(status: .ok, data: Data(JSONValue.object(payload).toJSONString().utf8))
    }

    private func handleListModels(request: Request) async -> Response {
        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        if let authError = await enforceAuthIfRequired(request: request, config: config, format: .openAI) {
            return authError
        }

        var items: [OpenAIModelObject] = []
        var seen = Set<String>()

        // Include user aliases first
        let aliases = (try? await database.fetchAliases()) ?? []
        for alias in aliases {
            if seen.insert(alias.alias).inserted {
                items.append(
                    OpenAIModelObject(
                        id: alias.alias,
                        created: Int(alias.updatedAt.timeIntervalSince1970),
                        ownedBy: "switchboard-alias"
                    )
                )
            }
        }

        // Include all discovered engine models (namespaced)
        let models = await registry.allModels(includeTier3: false)
        for model in models {
            if seen.insert(model.namespacedID).inserted {
                items.append(
                    OpenAIModelObject(
                        id: model.namespacedID,
                        created: 0,
                        ownedBy: model.engineID.defaultNamespace
                    )
                )
            }
        }

        // Include Apple Foundation Models if available on-device and not already registered
        if await appleResponder.isAvailable(), seen.insert("apple/foundation").inserted {
            items.append(OpenAIModelObject(id: "apple/foundation", created: 0, ownedBy: "apple"))
        }

        let response = OpenAIModelsListResponse(data: items)
        return Self.encodeJSONResponse(response)
    }

    private func handleOpenAIChatCompletions(request: Request) async -> Response {
        let startClock = ContinuousClock.now
        activeConnections += 1
        defer { activeConnections = max(0, activeConnections - 1) }

        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        if let authError = await enforceAuthIfRequired(request: request, config: config, format: .openAI) {
            return authError
        }

        let bodyData: Data
        let chatReq: OpenAIChatCompletionRequest
        do {
            let buffer = try await request.body.collect(upTo: Self.maxRequestBodyBytes)
            bodyData = Data(buffer.readableBytesView)
            chatReq = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: bodyData)
        } catch {
            return Self.errorResponse(
                status: .badRequest,
                message: "Invalid OpenAI chat completion request: \(error.localizedDescription)",
                format: .openAI
            )
        }

        let isStream = chatReq.stream ?? false
        return await executeRoutedInference(
            endpointPath: "/v1/chat/completions",
            requestedModel: chatReq.model,
            incomingFormat: .openAI,
            isStream: isStream,
            config: config,
            startClock: startClock
        ) { prepared in
            if prepared.target.engineID == .appleFoundationModels {
                return try await self.executeAppleFoundationModel(
                    openAIRequest: chatReq,
                    requestedModel: chatReq.model,
                    incomingFormat: .openAI,
                    isStream: isStream,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
            }

            guard let endpoint = prepared.status.endpoint, let baseURL = endpoint.baseURL else {
                throw SwitchboardError.engineNotRunning(prepared.target.engineID)
            }

            if prepared.adapter.capabilities.supportsOpenAIAPI || endpoint.apiProtocol == .openAI {
                var upstreamReq = chatReq
                upstreamReq.model = prepared.target.modelID
                let payload = try JSONEncoder().encode(upstreamReq)
                let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/chat/completions")
                let headers = Self.buildUpstreamHeaders(endpoint: endpoint)

                if isStream {
                    let streamResp = try await self.upstreamTransport.streamLines(
                        RouterUpstreamRequest(
                            url: url,
                            method: "POST",
                            headers: headers,
                            body: payload,
                            timeoutSeconds: config.requestTimeoutSeconds
                        )
                    )
                    guard (200..<300).contains(streamResp.statusCode) else {
                        throw SwitchboardError.upstreamError(
                            engineID: prepared.target.engineID,
                            statusCode: streamResp.statusCode,
                            message: "Upstream returned HTTP \(streamResp.statusCode)"
                        )
                    }
                    let response = self.wrapOpenAIPassthroughStream(
                        upstreamLines: streamResp.lines,
                        endpointPath: "/v1/chat/completions",
                        requestedModel: chatReq.model,
                        target: prepared.target,
                        startClock: startClock,
                        fallbackAttempts: prepared.attemptIndex
                    )
                    return ExecutionOutcome(response: response, alreadyLogged: true)
                } else {
                    let resp = try await self.upstreamTransport.send(
                        RouterUpstreamRequest(
                            url: url,
                            method: "POST",
                            headers: headers,
                            body: payload,
                            timeoutSeconds: config.requestTimeoutSeconds
                        )
                    )
                    guard (200..<300).contains(resp.statusCode) else {
                        let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                        throw SwitchboardError.upstreamError(
                            engineID: prepared.target.engineID,
                            statusCode: resp.statusCode,
                            message: msg
                        )
                    }
                    let decoded = try? JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: resp.body)
                    return ExecutionOutcome(
                        response: Self.jsonResponse(status: .ok, data: resp.body),
                        promptTokens: decoded?.usage?.promptTokens,
                        completionTokens: decoded?.usage?.completionTokens
                    )
                }
            }

            // Ollama native `/api/chat` fallback when engine does not expose OpenAI `/v1/chat/completions`
            if endpoint.apiProtocol == .ollama {
                return try await self.executeViaOllamaChat(
                    openAIRequest: chatReq,
                    requestedModel: chatReq.model,
                    target: prepared.target,
                    endpoint: endpoint,
                    baseURL: baseURL,
                    incomingFormat: .openAI,
                    isStream: isStream,
                    timeoutSeconds: config.requestTimeoutSeconds,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
            }

            // Native Anthropic upstream fallback for OpenAI clients
            if prepared.adapter.capabilities.supportsAnthropicAPI || endpoint.apiProtocol == .anthropic {
                let anthropicReq = APITranslator.openAIToAnthropicRequest(chatReq, targetModel: prepared.target.modelID)
                let payload = try JSONEncoder().encode(anthropicReq)
                let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/messages")
                var headers = Self.buildUpstreamHeaders(endpoint: endpoint)
                headers["anthropic-version"] = "2023-06-01"

                if isStream {
                    let streamResp = try await self.upstreamTransport.streamLines(
                        RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                    )
                    guard (200..<300).contains(streamResp.statusCode) else {
                        throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: streamResp.statusCode, message: "Upstream Anthropic stream HTTP \(streamResp.statusCode)")
                    }
                    let response = self.wrapAnthropicToOpenAIStream(
                        upstreamLines: streamResp.lines,
                        requestedModel: chatReq.model,
                        target: prepared.target,
                        startClock: startClock,
                        fallbackAttempts: prepared.attemptIndex
                    )
                    return ExecutionOutcome(response: response, alreadyLogged: true)
                } else {
                    let resp = try await self.upstreamTransport.send(
                        RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                    )
                    guard (200..<300).contains(resp.statusCode) else {
                        let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                        throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: resp.statusCode, message: msg)
                    }
                    let anthropicResp = try JSONDecoder().decode(AnthropicMessagesResponse.self, from: resp.body)
                    let openAIResp = APITranslator.anthropicToOpenAIResponse(anthropicResp, requestedModel: chatReq.model)
                    return ExecutionOutcome(
                        response: Self.encodeJSONResponse(openAIResp),
                        promptTokens: openAIResp.usage?.promptTokens,
                        completionTokens: openAIResp.usage?.completionTokens
                    )
                }
            }

            throw SwitchboardError.unsupportedOperation(engineID: prepared.target.engineID, operation: "chat/completions")
        }
    }

    private func handleOpenAICompletions(request: Request) async -> Response {
        let startClock = ContinuousClock.now
        activeConnections += 1
        defer { activeConnections = max(0, activeConnections - 1) }

        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        if let authError = await enforceAuthIfRequired(request: request, config: config, format: .openAI) {
            return authError
        }

        let compReq: OpenAICompletionRequest
        do {
            let buffer = try await request.body.collect(upTo: Self.maxRequestBodyBytes)
            compReq = try JSONDecoder().decode(OpenAICompletionRequest.self, from: Data(buffer.readableBytesView))
        } catch {
            return Self.errorResponse(
                status: .badRequest,
                message: "Invalid OpenAI completions request: \(error.localizedDescription)",
                format: .openAI
            )
        }

        let isStream = compReq.stream ?? false
        return await executeRoutedInference(
            endpointPath: "/v1/completions",
            requestedModel: compReq.model,
            incomingFormat: .openAI,
            isStream: isStream,
            config: config,
            startClock: startClock
        ) { prepared in
            guard let endpoint = prepared.status.endpoint, let baseURL = endpoint.baseURL else {
                throw SwitchboardError.engineNotRunning(prepared.target.engineID)
            }
            var upstreamReq = compReq
            upstreamReq.model = prepared.target.modelID
            let payload = try JSONEncoder().encode(upstreamReq)
            let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/completions")
            let headers = Self.buildUpstreamHeaders(endpoint: endpoint)

            if isStream {
                let streamResp = try await self.upstreamTransport.streamLines(
                    RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                )
                guard (200..<300).contains(streamResp.statusCode) else {
                    throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: streamResp.statusCode, message: "Upstream returned HTTP \(streamResp.statusCode)")
                }
                let response = self.wrapOpenAIPassthroughStream(
                    upstreamLines: streamResp.lines,
                    endpointPath: "/v1/completions",
                    requestedModel: compReq.model,
                    target: prepared.target,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
                return ExecutionOutcome(response: response, alreadyLogged: true)
            } else {
                let resp = try await self.upstreamTransport.send(
                    RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                )
                guard (200..<300).contains(resp.statusCode) else {
                    let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                    throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: resp.statusCode, message: msg)
                }
                let decoded = try? JSONDecoder().decode(OpenAICompletionResponse.self, from: resp.body)
                return ExecutionOutcome(
                    response: Self.jsonResponse(status: .ok, data: resp.body),
                    promptTokens: decoded?.usage?.promptTokens,
                    completionTokens: decoded?.usage?.completionTokens
                )
            }
        }
    }

    private func handleOpenAIEmbeddings(request: Request) async -> Response {
        let startClock = ContinuousClock.now
        activeConnections += 1
        defer { activeConnections = max(0, activeConnections - 1) }

        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        if let authError = await enforceAuthIfRequired(request: request, config: config, format: .openAI) {
            return authError
        }

        let embReq: OpenAIEmbeddingRequest
        do {
            let buffer = try await request.body.collect(upTo: Self.maxRequestBodyBytes)
            embReq = try JSONDecoder().decode(OpenAIEmbeddingRequest.self, from: Data(buffer.readableBytesView))
        } catch {
            return Self.errorResponse(
                status: .badRequest,
                message: "Invalid OpenAI embeddings request: \(error.localizedDescription)",
                format: .openAI
            )
        }

        return await executeRoutedInference(
            endpointPath: "/v1/embeddings",
            requestedModel: embReq.model,
            incomingFormat: .openAI,
            isStream: false,
            config: config,
            startClock: startClock
        ) { prepared in
            guard let endpoint = prepared.status.endpoint, let baseURL = endpoint.baseURL else {
                throw SwitchboardError.engineNotRunning(prepared.target.engineID)
            }
            var upstreamReq = embReq
            upstreamReq.model = prepared.target.modelID
            let payload = try JSONEncoder().encode(upstreamReq)
            let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/embeddings")
            let headers = Self.buildUpstreamHeaders(endpoint: endpoint)

            let resp = try await self.upstreamTransport.send(
                RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
            )
            guard (200..<300).contains(resp.statusCode) else {
                let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: resp.statusCode, message: msg)
            }
            let decoded = try? JSONDecoder().decode(OpenAIEmbeddingResponse.self, from: resp.body)
            return ExecutionOutcome(
                response: Self.jsonResponse(status: .ok, data: resp.body),
                promptTokens: decoded?.usage?.promptTokens,
                completionTokens: 0
            )
        }
    }

    private func handleAnthropicMessages(request: Request, endpointPath: String) async -> Response {
        let startClock = ContinuousClock.now
        activeConnections += 1
        defer { activeConnections = max(0, activeConnections - 1) }

        let config = (try? await database.loadRouterConfig()) ?? RouterConfig()
        if let authError = await enforceAuthIfRequired(request: request, config: config, format: .anthropic) {
            return authError
        }

        let anthropicReq: AnthropicMessagesRequest
        do {
            let buffer = try await request.body.collect(upTo: Self.maxRequestBodyBytes)
            anthropicReq = try JSONDecoder().decode(AnthropicMessagesRequest.self, from: Data(buffer.readableBytesView))
        } catch {
            return Self.errorResponse(
                status: .badRequest,
                message: "Invalid Anthropic messages request: \(error.localizedDescription)",
                format: .anthropic
            )
        }

        let isStream = anthropicReq.stream ?? false
        return await executeRoutedInference(
            endpointPath: endpointPath,
            requestedModel: anthropicReq.model,
            incomingFormat: .anthropic,
            isStream: isStream,
            config: config,
            startClock: startClock
        ) { prepared in
            if prepared.target.engineID == .appleFoundationModels {
                let openAIEquiv = APITranslator.anthropicToOpenAI(anthropicReq, targetModel: prepared.target.modelID)
                return try await self.executeAppleFoundationModel(
                    openAIRequest: openAIEquiv,
                    requestedModel: anthropicReq.model,
                    incomingFormat: .anthropic,
                    isStream: isStream,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
            }

            guard let endpoint = prepared.status.endpoint, let baseURL = endpoint.baseURL else {
                throw SwitchboardError.engineNotRunning(prepared.target.engineID)
            }

            // If upstream natively supports Anthropic `/v1/messages` (e.g. Strata), pass directly
            if prepared.adapter.capabilities.supportsAnthropicAPI || endpoint.apiProtocol == .anthropic {
                var nativeReq = anthropicReq
                nativeReq.model = prepared.target.modelID
                let payload = try JSONEncoder().encode(nativeReq)
                let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/messages")
                var headers = Self.buildUpstreamHeaders(endpoint: endpoint)
                headers["anthropic-version"] = "2023-06-01"

                if isStream {
                    let streamResp = try await self.upstreamTransport.streamLines(
                        RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                    )
                    guard (200..<300).contains(streamResp.statusCode) else {
                        throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: streamResp.statusCode, message: "Upstream returned HTTP \(streamResp.statusCode)")
                    }
                    let response = self.wrapRawSSEPassthroughStream(
                        upstreamLines: streamResp.lines,
                        endpointPath: endpointPath,
                        requestedModel: anthropicReq.model,
                        format: .anthropic,
                        target: prepared.target,
                        startClock: startClock,
                        fallbackAttempts: prepared.attemptIndex
                    )
                    return ExecutionOutcome(response: response, alreadyLogged: true)
                } else {
                    let resp = try await self.upstreamTransport.send(
                        RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                    )
                    guard (200..<300).contains(resp.statusCode) else {
                        let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                        throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: resp.statusCode, message: msg)
                    }
                    let decoded = try? JSONDecoder().decode(AnthropicMessagesResponse.self, from: resp.body)
                    return ExecutionOutcome(
                        response: Self.jsonResponse(status: .ok, data: resp.body),
                        promptTokens: decoded?.usage.inputTokens,
                        completionTokens: decoded?.usage.outputTokens
                    )
                }
            }

            // Translate Anthropic -> OpenAI for OpenAI-compatible engines (Ollama, LM Studio, llama.cpp, MLX)
            let openAIReq = APITranslator.anthropicToOpenAI(anthropicReq, targetModel: prepared.target.modelID)

            if endpoint.apiProtocol == .ollama && !prepared.adapter.capabilities.supportsOpenAIAPI {
                return try await self.executeViaOllamaChat(
                    openAIRequest: openAIReq,
                    requestedModel: anthropicReq.model,
                    target: prepared.target,
                    endpoint: endpoint,
                    baseURL: baseURL,
                    incomingFormat: .anthropic,
                    isStream: isStream,
                    timeoutSeconds: config.requestTimeoutSeconds,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
            }

            let payload = try JSONEncoder().encode(openAIReq)
            let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/v1/chat/completions")
            let headers = Self.buildUpstreamHeaders(endpoint: endpoint)

            if isStream {
                let streamResp = try await self.upstreamTransport.streamLines(
                    RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                )
                guard (200..<300).contains(streamResp.statusCode) else {
                    throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: streamResp.statusCode, message: "Upstream returned HTTP \(streamResp.statusCode)")
                }
                let response = self.wrapOpenAIToAnthropicStream(
                    upstreamLines: streamResp.lines,
                    endpointPath: endpointPath,
                    requestedModel: anthropicReq.model,
                    target: prepared.target,
                    startClock: startClock,
                    fallbackAttempts: prepared.attemptIndex
                )
                return ExecutionOutcome(response: response, alreadyLogged: true)
            } else {
                let resp = try await self.upstreamTransport.send(
                    RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: config.requestTimeoutSeconds)
                )
                guard (200..<300).contains(resp.statusCode) else {
                    let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                    throw SwitchboardError.upstreamError(engineID: prepared.target.engineID, statusCode: resp.statusCode, message: msg)
                }
                let openAIResp = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: resp.body)
                let anthropicResp = APITranslator.openAIToAnthropic(openAIResp, requestedModel: anthropicReq.model)
                return ExecutionOutcome(
                    response: Self.encodeJSONResponse(anthropicResp),
                    promptTokens: anthropicResp.usage.inputTokens,
                    completionTokens: anthropicResp.usage.outputTokens
                )
            }
        }
    }

    // MARK: - Core Routing, On-Demand Start/Load, Memory Governor & Fallback Loop

    private struct PreparedTarget {
        let target: RouteTarget
        let adapter: any EngineAdapter
        let status: EngineStatus
        let attemptIndex: Int
    }

    private struct ExecutionOutcome {
        let response: Response
        let promptTokens: Int?
        let completionTokens: Int?
        let alreadyLogged: Bool

        init(
            response: Response,
            promptTokens: Int? = nil,
            completionTokens: Int? = nil,
            alreadyLogged: Bool = false
        ) {
            self.response = response
            self.promptTokens = promptTokens
            self.completionTokens = completionTokens
            self.alreadyLogged = alreadyLogged
        }
    }

    private func executeRoutedInference(
        endpointPath: String,
        requestedModel: String,
        incomingFormat: RouterProtocolFormat,
        isStream: Bool,
        config: RouterConfig,
        startClock: ContinuousClock.Instant,
        execute: (PreparedTarget) async throws -> ExecutionOutcome
    ) async -> Response {
        let candidates: [RouteTarget]
        do {
            candidates = try await resolveRouteCandidates(for: requestedModel)
        } catch {
            let latencyMs = Self.elapsedMs(since: startClock)
            scheduleRequestLog(
                RequestLogEntry(
                    endpoint: endpointPath,
                    requestedModel: requestedModel,
                    protocolFormat: incomingFormat,
                    streamed: isStream,
                    statusCode: 404,
                    latencyMs: latencyMs,
                    errorMessage: error.localizedDescription
                ),
                enabled: config.enableRequestLogging
            )
            return Self.errorResponse(
                status: .notFound,
                message: error.localizedDescription,
                format: incomingFormat
            )
        }

        var attemptErrors: [String] = []

        for (index, candidate) in candidates.enumerated() {
            do {
                let prepared = try await prepareCandidate(candidate, attemptIndex: index, config: config)
                let outcome = try await execute(prepared)

                totalRequestsServed += 1
                if let govService = memoryGovernor as? MemoryGovernorService {
                    await govService.recordActivity(engineID: candidate.engineID, modelID: candidate.modelID)
                }

                if !outcome.alreadyLogged {
                    let latencyMs = Self.elapsedMs(since: startClock)
                    let tps: Double?
                    if let comp = outcome.completionTokens, comp > 0, latencyMs > 0 {
                        tps = ((Double(comp) / (latencyMs / 1000.0)) * 10.0).rounded() / 10.0
                    } else {
                        tps = nil
                    }
                    scheduleRequestLog(
                        RequestLogEntry(
                            endpoint: endpointPath,
                            requestedModel: requestedModel,
                            resolvedEngineID: candidate.engineID,
                            resolvedModelID: candidate.modelID,
                            protocolFormat: incomingFormat,
                            streamed: isStream,
                            statusCode: outcome.response.status.code,
                            promptTokens: outcome.promptTokens,
                            completionTokens: outcome.completionTokens,
                            latencyMs: latencyMs,
                            tokensPerSecond: tps,
                            fallbackAttempts: index
                        ),
                        enabled: config.enableRequestLogging
                    )
                }

                return outcome.response
            } catch {
                attemptErrors.append("\(candidate.namespacedID): \(error.localizedDescription)")
                continue
            }
        }

        let summary = attemptErrors.isEmpty
            ? "No available engine could serve '\(requestedModel)'."
            : "All routing candidates failed for '\(requestedModel)': \(attemptErrors.joined(separator: "; "))"
        let latencyMs = Self.elapsedMs(since: startClock)
        scheduleRequestLog(
            RequestLogEntry(
                endpoint: endpointPath,
                requestedModel: requestedModel,
                protocolFormat: incomingFormat,
                streamed: isStream,
                statusCode: 503,
                latencyMs: latencyMs,
                fallbackAttempts: max(0, candidates.count - 1),
                errorMessage: summary
            ),
            enabled: config.enableRequestLogging
        )
        return Self.errorResponse(
            status: .serviceUnavailable,
            message: summary,
            format: incomingFormat
        )
    }

    private func prepareCandidate(
        _ target: RouteTarget,
        attemptIndex: Int,
        config: RouterConfig
    ) async throws -> PreparedTarget {
        guard let adapter = await registry.adapter(for: target.engineID) else {
            if target.engineID == .appleFoundationModels, await appleResponder.isAvailable() {
                let syntheticStatus = EngineStatus(
                    engineID: .appleFoundationModels,
                    displayName: "Apple Foundation Models",
                    tier: .tier2,
                    kind: .llm,
                    installed: true,
                    daemonRunning: true,
                    apiServing: true,
                    state: .running,
                    managementMode: .managed
                )
                return PreparedTarget(
                    target: target,
                    adapter: SyntheticAppleAdapter(),
                    status: syntheticStatus,
                    attemptIndex: attemptIndex
                )
            }
            throw SwitchboardError.engineNotInstalled(target.engineID)
        }

        var status = await adapter.status()
        guard status.installed else {
            throw SwitchboardError.engineNotInstalled(target.engineID)
        }

        // 1. On-demand engine start (never start observed engines unless opted in)
        if !status.apiServing && target.engineID != .appleFoundationModels {
            guard config.autoStartEnginesOnDemand else {
                throw SwitchboardError.engineNotRunning(target.engineID)
            }
            if status.managementMode == .observed {
                let cfg = try? await database.fetchEngineConfig(for: target.engineID)
                guard cfg?.allowControlOfObserved == true else {
                    throw SwitchboardError.observedEngineControlDenied(target.engineID)
                }
            }
            try await adapter.start()
            status = await adapter.status()
            guard status.apiServing else {
                throw SwitchboardError.engineNotRunning(target.engineID)
            }
        }

        // 2. On-demand model load mediated through MemoryGovernor
        let alreadyLoaded = status.loadedModels.contains {
            $0.modelID.caseInsensitiveCompare(target.modelID) == .orderedSame
        }

        if !alreadyLoaded && config.autoLoadModelsOnDemand && adapter.capabilities.canLoadUnload {
            let availableModels = (try? await adapter.listModels()) ?? []
            let modelRef = availableModels.first(where: {
                $0.engineModelID.caseInsensitiveCompare(target.modelID) == .orderedSame
            }) ?? ModelRef(
                engineID: target.engineID,
                engineModelID: target.modelID,
                namespacedID: target.namespacedID,
                contextLength: target.contextLength
            )
            let loadOptions = ModelLoadOptions(contextLength: target.contextLength)
            let decision = try await memoryGovernor.evaluateLoad(model: modelRef, options: loadOptions)

            switch decision {
            case .allow:
                try await adapter.load(model: modelRef, options: loadOptions)

            case .willAutoUnload(_, let victims):
                for victim in victims {
                    if let victimAdapter = await registry.adapter(for: victim.engineID) {
                        let victimRef = ModelRef(
                            engineID: victim.engineID,
                            engineModelID: victim.modelID,
                            namespacedID: victim.namespacedID,
                            format: victim.format ?? .unknown,
                            sizeBytes: victim.sizeBytes ?? victim.vramBytes ?? 0,
                            isLoaded: true
                        )
                        try await victimAdapter.unload(model: victimRef)
                        if let gov = memoryGovernor as? MemoryGovernorService {
                            await gov.clearActivity(engineID: victim.engineID, modelID: victim.modelID)
                        }
                    }
                }
                try await adapter.load(model: modelRef, options: loadOptions)

            case .needsUserConfirmation(let estimate, let available, _):
                throw SwitchboardError.insufficientMemory(
                    requiredBytes: estimate.totalEstimatedBytes,
                    availableBytes: available,
                    reason: "Memory policy requires user approval to evict loaded models before loading \(target.namespacedID)."
                )

            case .refuse(let reason, let estimate, let available):
                throw SwitchboardError.insufficientMemory(
                    requiredBytes: estimate.totalEstimatedBytes,
                    availableBytes: available,
                    reason: reason
                )
            }

            status = await adapter.status()
        }

        return PreparedTarget(
            target: target,
            adapter: adapter,
            status: status,
            attemptIndex: attemptIndex
        )
    }

    // MARK: - Apple Foundation Models Execution

    private func executeAppleFoundationModel(
        openAIRequest: OpenAIChatCompletionRequest,
        requestedModel: String,
        incomingFormat: RouterProtocolFormat,
        isStream: Bool,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) async throws -> ExecutionOutcome {
        guard await appleResponder.isAvailable() else {
            throw SwitchboardError.engineNotRunning(.appleFoundationModels)
        }

        let systemText = openAIRequest.messages
            .filter { $0.role == "system" || $0.role == "developer" }
            .compactMap { $0.content?.plainText }
            .joined(separator: "\n\n")
        let instructions = systemText.isEmpty ? nil : systemText

        let conversationPrompt = openAIRequest.messages
            .filter { $0.role != "system" && $0.role != "developer" }
            .map { msg -> String in
                let content = msg.content?.plainText ?? ""
                return msg.role == "user" ? content : "\(msg.role.capitalized): \(content)"
            }
            .joined(separator: "\n")

        let maxTokens = openAIRequest.maxCompletionTokens ?? openAIRequest.maxTokens

        if isStream {
            let snapshots = appleResponder.streamCumulativeSnapshots(
                instructions: instructions,
                prompt: conversationPrompt,
                temperature: openAIRequest.temperature,
                maxTokens: maxTokens
            )
            let enableLogging = (try? await database.loadRouterConfig().enableRequestLogging) ?? true
            let sseStream = AsyncThrowingStream<String, any Error> { continuation in
                let task = Task { [weak self] in
                    var translator = CumulativeSnapshotDeltaTranslator(model: requestedModel)
                    var emittedChunks = 0
                    do {
                        for try await cumulative in snapshots {
                            if incomingFormat == .anthropic {
                                let frames = translator.anthropicSSE(forCumulativeSnapshot: cumulative)
                                for frame in frames {
                                    continuation.yield(frame)
                                    emittedChunks += 1
                                }
                            } else if let frame = translator.openAISSE(forCumulativeSnapshot: cumulative) {
                                continuation.yield(frame)
                                emittedChunks += 1
                            }
                        }
                        let finalFrames = incomingFormat == .anthropic
                            ? translator.anthropicFinalSSE()
                            : translator.openAIFinalSSE()
                        for frame in finalFrames {
                            continuation.yield(frame)
                        }
                        continuation.finish()
                        await self?.scheduleRequestLog(
                            RequestLogEntry(
                                endpoint: incomingFormat == .anthropic ? "/v1/messages" : "/v1/chat/completions",
                                requestedModel: requestedModel,
                                resolvedEngineID: .appleFoundationModels,
                                resolvedModelID: "foundation",
                                protocolFormat: incomingFormat,
                                streamed: true,
                                statusCode: 200,
                                completionTokens: emittedChunks,
                                latencyMs: Self.elapsedMs(since: startClock),
                                fallbackAttempts: fallbackAttempts
                            ),
                            enabled: enableLogging
                        )
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            return ExecutionOutcome(response: Self.sseResponse(stream: sseStream), alreadyLogged: true)
        } else {
            let reply = try await appleResponder.respond(
                instructions: instructions,
                prompt: conversationPrompt,
                temperature: openAIRequest.temperature,
                maxTokens: maxTokens
            )
            let estOutTokens = max(1, reply.split(whereSeparator: \.isWhitespace).count)
            let estInTokens = max(1, conversationPrompt.split(whereSeparator: \.isWhitespace).count)
            let openAIResp = OpenAIChatCompletionResponse(
                model: requestedModel,
                choices: [
                    OpenAIChatChoice(
                        index: 0,
                        message: OpenAIMessage(role: "assistant", content: .text(reply)),
                        finishReason: "stop"
                    ),
                ],
                usage: OpenAIUsage(promptTokens: estInTokens, completionTokens: estOutTokens)
            )
            if incomingFormat == .anthropic {
                let anthropicResp = APITranslator.openAIToAnthropic(openAIResp, requestedModel: requestedModel)
                return ExecutionOutcome(
                    response: Self.encodeJSONResponse(anthropicResp),
                    promptTokens: estInTokens,
                    completionTokens: estOutTokens
                )
            }
            return ExecutionOutcome(
                response: Self.encodeJSONResponse(openAIResp),
                promptTokens: estInTokens,
                completionTokens: estOutTokens
            )
        }
    }

    // MARK: - Ollama Native `/api/chat` Fallback Execution

    private func executeViaOllamaChat(
        openAIRequest: OpenAIChatCompletionRequest,
        requestedModel: String,
        target: RouteTarget,
        endpoint: EngineEndpoint,
        baseURL: URL,
        incomingFormat: RouterProtocolFormat,
        isStream: Bool,
        timeoutSeconds: Double,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) async throws -> ExecutionOutcome {
        let ollamaReq = APITranslator.openAIToOllamaChat(openAIRequest, targetModel: target.modelID)
        let payload = try JSONEncoder().encode(ollamaReq)
        let url = Self.resolveEndpointURL(baseURL: baseURL, path: "/api/chat")
        let headers = Self.buildUpstreamHeaders(endpoint: endpoint)

        if isStream {
            let streamResp = try await upstreamTransport.streamLines(
                RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: timeoutSeconds)
            )
            guard (200..<300).contains(streamResp.statusCode) else {
                throw SwitchboardError.upstreamError(engineID: target.engineID, statusCode: streamResp.statusCode, message: "Ollama /api/chat HTTP \(streamResp.statusCode)")
            }
            let enableLogging = (try? await database.loadRouterConfig().enableRequestLogging) ?? true
            let sseStream = AsyncThrowingStream<String, any Error> { continuation in
                let task = Task { [weak self] in
                    let completionID = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
                    var anthropicTranslator = OpenAIToAnthropicSSETranslator(model: requestedModel)
                    do {
                        for try await line in streamResp.lines {
                            let openAIFrames = APITranslator.ollamaNDJSONLineToOpenAISSE(
                                line,
                                completionID: completionID,
                                requestedModel: requestedModel
                            )
                            if incomingFormat == .anthropic {
                                for frame in openAIFrames {
                                    for aFrame in anthropicTranslator.processOpenAISSELine(frame) {
                                        continuation.yield(aFrame)
                                    }
                                }
                            } else {
                                for frame in openAIFrames {
                                    continuation.yield(frame)
                                }
                            }
                        }
                        if incomingFormat == .anthropic {
                            for frame in anthropicTranslator.finish() {
                                continuation.yield(frame)
                            }
                        }
                        continuation.finish()
                        await self?.scheduleRequestLog(
                            RequestLogEntry(
                                endpoint: incomingFormat == .anthropic ? "/v1/messages" : "/v1/chat/completions",
                                requestedModel: requestedModel,
                                resolvedEngineID: target.engineID,
                                resolvedModelID: target.modelID,
                                protocolFormat: incomingFormat,
                                streamed: true,
                                statusCode: 200,
                                latencyMs: Self.elapsedMs(since: startClock),
                                fallbackAttempts: fallbackAttempts
                            ),
                            enabled: enableLogging
                        )
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            return ExecutionOutcome(response: Self.sseResponse(stream: sseStream), alreadyLogged: true)
        } else {
            let resp = try await upstreamTransport.send(
                RouterUpstreamRequest(url: url, method: "POST", headers: headers, body: payload, timeoutSeconds: timeoutSeconds)
            )
            guard (200..<300).contains(resp.statusCode) else {
                let msg = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.statusCode)"
                throw SwitchboardError.upstreamError(engineID: target.engineID, statusCode: resp.statusCode, message: msg)
            }
            let ollamaResp = try JSONDecoder().decode(OllamaChatResponse.self, from: resp.body)
            let openAIResp = APITranslator.ollamaChatToOpenAI(ollamaResp, requestedModel: requestedModel)
            if incomingFormat == .anthropic {
                let anthropicResp = APITranslator.openAIToAnthropic(openAIResp, requestedModel: requestedModel)
                return ExecutionOutcome(
                    response: Self.encodeJSONResponse(anthropicResp),
                    promptTokens: anthropicResp.usage.inputTokens,
                    completionTokens: anthropicResp.usage.outputTokens
                )
            }
            return ExecutionOutcome(
                response: Self.encodeJSONResponse(openAIResp),
                promptTokens: openAIResp.usage?.promptTokens,
                completionTokens: openAIResp.usage?.completionTokens
            )
        }
    }

    // MARK: - SSE Stream Wrappers

    private func wrapOpenAIPassthroughStream(
        upstreamLines: AsyncThrowingStream<String, any Error>,
        endpointPath: String,
        requestedModel: String,
        target: RouteTarget,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) -> Response {
        let sseStream = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task { [weak self] in
                var promptTokens: Int?
                var completionTokens: Int?
                var firstTokenClock: ContinuousClock.Instant?
                var chunkCount = 0
                do {
                    for try await line in upstreamLines {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        if firstTokenClock == nil && trimmed.hasPrefix("data:") && !trimmed.contains("[DONE]") {
                            firstTokenClock = ContinuousClock.now
                        }
                        if trimmed.hasPrefix("data:"), !trimmed.contains("[DONE]") {
                            chunkCount += 1
                            let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            if let data = jsonStr.data(using: .utf8),
                               let chunk = try? JSONDecoder().decode(OpenAIChatCompletionChunk.self, from: data),
                               let usage = chunk.usage {
                                promptTokens = usage.promptTokens
                                completionTokens = usage.completionTokens
                            }
                        }
                        continuation.yield("\(trimmed)\n\n")
                    }
                    continuation.finish()
                    let latencyMs = Self.elapsedMs(since: startClock)
                    let genSeconds = firstTokenClock.map { Self.elapsedMs(since: $0) / 1000.0 } ?? (latencyMs / 1000.0)
                    let outTokens = completionTokens ?? chunkCount
                    let tps = (outTokens > 0 && genSeconds > 0.001) ? ((Double(outTokens) / genSeconds) * 10.0).rounded() / 10.0 : nil
                    await self?.logStreamCompletion(
                        endpointPath: endpointPath,
                        requestedModel: requestedModel,
                        target: target,
                        format: .openAI,
                        promptTokens: promptTokens,
                        completionTokens: outTokens,
                        latencyMs: latencyMs,
                        tps: tps,
                        fallbackAttempts: fallbackAttempts
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Self.sseResponse(stream: sseStream)
    }

    private func wrapOpenAIToAnthropicStream(
        upstreamLines: AsyncThrowingStream<String, any Error>,
        endpointPath: String,
        requestedModel: String,
        target: RouteTarget,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) -> Response {
        let sseStream = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task { [weak self] in
                var translator = OpenAIToAnthropicSSETranslator(model: requestedModel)
                var firstTokenClock: ContinuousClock.Instant?
                do {
                    for try await line in upstreamLines {
                        let frames = translator.processOpenAISSELine(line)
                        if !frames.isEmpty && firstTokenClock == nil {
                            firstTokenClock = ContinuousClock.now
                        }
                        for frame in frames {
                            continuation.yield(frame)
                        }
                    }
                    for frame in translator.finish() {
                        continuation.yield(frame)
                    }
                    continuation.finish()
                    let latencyMs = Self.elapsedMs(since: startClock)
                    let genSeconds = firstTokenClock.map { Self.elapsedMs(since: $0) / 1000.0 } ?? (latencyMs / 1000.0)
                    let outTokens = translator.outputTokens > 0 ? translator.outputTokens : nil
                    let tps = outTokens.flatMap { out in
                        genSeconds > 0.001 ? ((Double(out) / genSeconds) * 10.0).rounded() / 10.0 : nil
                    }
                    await self?.logStreamCompletion(
                        endpointPath: endpointPath,
                        requestedModel: requestedModel,
                        target: target,
                        format: .anthropic,
                        promptTokens: translator.inputTokens > 0 ? translator.inputTokens : nil,
                        completionTokens: outTokens,
                        latencyMs: latencyMs,
                        tps: tps,
                        fallbackAttempts: fallbackAttempts
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Self.sseResponse(stream: sseStream)
    }

    private func wrapAnthropicToOpenAIStream(
        upstreamLines: AsyncThrowingStream<String, any Error>,
        requestedModel: String,
        target: RouteTarget,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) -> Response {
        let sseStream = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task { [weak self] in
                var translator = AnthropicToOpenAISSETranslator(model: requestedModel)
                do {
                    for try await line in upstreamLines {
                        for frame in translator.processAnthropicSSELine(line) {
                            continuation.yield(frame)
                        }
                    }
                    continuation.finish()
                    await self?.logStreamCompletion(
                        endpointPath: "/v1/chat/completions",
                        requestedModel: requestedModel,
                        target: target,
                        format: .openAI,
                        promptTokens: nil,
                        completionTokens: nil,
                        latencyMs: Self.elapsedMs(since: startClock),
                        tps: nil,
                        fallbackAttempts: fallbackAttempts
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Self.sseResponse(stream: sseStream)
    }

    private func wrapRawSSEPassthroughStream(
        upstreamLines: AsyncThrowingStream<String, any Error>,
        endpointPath: String,
        requestedModel: String,
        format: RouterProtocolFormat,
        target: RouteTarget,
        startClock: ContinuousClock.Instant,
        fallbackAttempts: Int
    ) -> Response {
        let sseStream = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task { [weak self] in
                do {
                    for try await line in upstreamLines {
                        if line.isEmpty {
                            continuation.yield("\n")
                        } else {
                            continuation.yield("\(line)\n")
                        }
                    }
                    continuation.finish()
                    await self?.logStreamCompletion(
                        endpointPath: endpointPath,
                        requestedModel: requestedModel,
                        target: target,
                        format: format,
                        promptTokens: nil,
                        completionTokens: nil,
                        latencyMs: Self.elapsedMs(since: startClock),
                        tps: nil,
                        fallbackAttempts: fallbackAttempts
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Self.sseResponse(stream: sseStream)
    }

    private func logStreamCompletion(
        endpointPath: String,
        requestedModel: String,
        target: RouteTarget,
        format: RouterProtocolFormat,
        promptTokens: Int?,
        completionTokens: Int?,
        latencyMs: Double,
        tps: Double?,
        fallbackAttempts: Int
    ) async {
        let enabled = (try? await database.loadRouterConfig().enableRequestLogging) ?? true
        scheduleRequestLog(
            RequestLogEntry(
                endpoint: endpointPath,
                requestedModel: requestedModel,
                resolvedEngineID: target.engineID,
                resolvedModelID: target.modelID,
                protocolFormat: format,
                streamed: true,
                statusCode: 200,
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                latencyMs: latencyMs,
                tokensPerSecond: tps,
                fallbackAttempts: fallbackAttempts
            ),
            enabled: enabled
        )
    }

    private func scheduleRequestLog(_ entry: RequestLogEntry, enabled: Bool) {
        guard enabled else { return }
        let db = self.database
        Task {
            try? await db.insertRequestLog(entry)
        }
    }

    // MARK: - Auth & HTTP Helpers

    private func enforceAuthIfRequired(
        request: Request,
        config: RouterConfig,
        format: RouterProtocolFormat
    ) async -> Response? {
        guard Self.requiresAuthentication(config) else { return nil }

        let extractedKey = Self.extractAPIKey(from: request.headers)
        guard let candidate = extractedKey, (try? await validateAPIKey(candidate)) == true else {
            return Self.errorResponse(
                status: .unauthorized,
                message: SwitchboardError.routerAuthRequired.localizedDescription,
                format: format
            )
        }
        return nil
    }

    public static func requiresAuthentication(_ config: RouterConfig) -> Bool {
        config.effectiveRequireAPIKey || !isLoopbackHost(config.effectiveBindHost)
    }

    public static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "127.0.0.1" || lower == "localhost" || lower == "::1" || lower == "[::1]"
    }

    private static func extractAPIKey(from headers: HTTPFields) -> String? {
        if let auth = headers[.authorization] {
            let trimmed = auth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let xKey = headers[xApiKeyHeader]?.trimmingCharacters(in: .whitespacesAndNewlines), !xKey.isEmpty {
            return xKey
        }
        return nil
    }

    private static func buildUpstreamHeaders(endpoint: EngineEndpoint) -> [String: String] {
        var headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        ]
        // Read upstream engine secret ONLY in memory at request time — never log or persist!
        if endpoint.authScheme != .none,
           let hintPath = endpoint.authSecretSourceHint,
           let secret = readSecretInMemory(fromPath: hintPath) {
            switch endpoint.authScheme {
            case .bearerHeader:
                headers["Authorization"] = "Bearer \(secret)"
            case .xApiKeyHeader:
                headers["x-api-key"] = secret
            case .customHeader:
                headers["Authorization"] = "Bearer \(secret)"
            case .none:
                break
            }
        }
        return headers
    }

    private static func readSecretInMemory(fromPath path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: expanded)) else { return nil }
        if expanded.lowercased().hasSuffix(".json") {
            struct KeyBox: Decodable { let api_key: String? }
            if let decoded = try? JSONDecoder().decode(KeyBox.self, from: data),
               let key = decoded.api_key?.trimmingCharacters(in: .whitespacesAndNewlines),
               !key.isEmpty {
                return key
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    private static func resolveEndpointURL(baseURL: URL, path: String) -> URL {
        var baseString = baseURL.absoluteString
        while baseString.hasSuffix("/") {
            baseString.removeLast()
        }
        // Avoid duplicating `/v1/v1/...` when an engine's basePath already ends with `/v1`
        if baseString.hasSuffix("/v1") && path.hasPrefix("/v1/") {
            let suffix = String(path.dropFirst(3))
            return URL(string: baseString + suffix) ?? baseURL.appendingPathComponent(suffix)
        }
        return URL(string: baseString + path) ?? baseURL.appendingPathComponent(path)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: ContinuousClock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return ((seconds + attoseconds) * 1000.0 * 100.0).rounded() / 100.0
    }

    private static func encodeJSONResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
        guard let data = try? JSONEncoder().encode(value) else {
            return errorResponse(status: .internalServerError, message: "Failed to encode response", format: .openAI)
        }
        return jsonResponse(status: status, data: data)
    }

    private static func jsonResponse(status: HTTPResponse.Status = .ok, data: Data) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "application/json; charset=utf-8"
        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
        buffer.writeBytes(data)
        return Response(status: status, headers: headers, body: ResponseBody(byteBuffer: buffer))
    }

    private static func sseResponse(stream: AsyncThrowingStream<String, any Error>) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream; charset=utf-8"
        headers[.cacheControl] = "no-cache"
        headers[.connection] = "keep-alive"

        let byteStream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
            let task = Task {
                let allocator = ByteBufferAllocator()
                do {
                    for try await frame in stream {
                        var buf = allocator.buffer(capacity: frame.utf8.count)
                        buf.writeString(frame)
                        continuation.yield(buf)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Response(status: .ok, headers: headers, body: ResponseBody(asyncSequence: byteStream))
    }

    private static func errorResponse(
        status: HTTPResponse.Status,
        message: String,
        format: RouterProtocolFormat
    ) -> Response {
        let payload: [String: JSONValue]
        switch format {
        case .anthropic:
            let errType: String
            switch status.code {
            case 400: errType = "invalid_request_error"
            case 401: errType = "authentication_error"
            case 404: errType = "not_found_error"
            default: errType = "api_error"
            }
            payload = [
                "type": .string("error"),
                "error": .object([
                    "type": .string(errType),
                    "message": .string(message),
                ]),
            ]
        case .openAI:
            let errType: String
            switch status.code {
            case 400: errType = "invalid_request_error"
            case 401: errType = "authentication_error"
            case 404: errType = "not_found_error"
            default: errType = "server_error"
            }
            payload = [
                "error": .object([
                    "message": .string(message),
                    "type": .string(errType),
                    "code": .int(status.code),
                ]),
            ]
        }
        return jsonResponse(status: status, data: Data(JSONValue.object(payload).toJSONString().utf8))
    }
}

// MARK: - Synthetic In-Process Adapter for Apple Foundation Models

private struct SyntheticAppleAdapter: EngineAdapter {
    let id: EngineID = .appleFoundationModels
    let displayName: String = "Apple Foundation Models"
    let tier: EngineTier = .tier2
    let kind: EngineKind = .llm
    let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: true,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.appleFoundation]
    )

    func detect() async -> EngineDetectionResult {
        EngineDetectionResult(engineID: id, installed: true, managementMode: .managed)
    }

    func status() async -> EngineStatus {
        EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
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
        [
            ModelRef(
                engineID: .appleFoundationModels,
                engineModelID: "foundation",
                namespacedID: "apple/foundation",
                displayName: "Apple Foundation Models",
                format: .appleFoundation,
                contextLength: 4096,
                isLoaded: true
            ),
        ]
    }
}
