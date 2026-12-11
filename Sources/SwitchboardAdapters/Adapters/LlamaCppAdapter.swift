import Foundation
import SwitchboardCore

// MARK: - llama.cpp & Hermes Runtime Schemas

/// `~/.hermes/runtimes/llamacpp/server.json`.
/// SECURITY: `apiKey` is held in memory only for `Authorization: Bearer` headers and NEVER logged or persisted.
public struct HermesLlamaServerDescriptor: Codable, Sendable, Equatable {
    public let baseURL: String
    public let apiKey: String?
    public let pid: Int32?
    public let createTime: Double?
    public let startTime: Int64?
    public let executable: String?
    public let ownerPID: Int32?
    public let ownerCreateTime: Double?
    public let ownerStartTime: Int64?

    enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case apiKey = "api_key"
        case pid
        case createTime = "create_time"
        case startTime = "start_time"
        case executable
        case ownerPID = "owner_pid"
        case ownerCreateTime = "owner_create_time"
        case ownerStartTime = "owner_start_time"
    }
}

/// `GET /health` response from `llama-server`.
public struct LlamaServerHealthResponse: Codable, Sendable, Equatable {
    public let status: String
}

/// `GET /props` response from `llama-server` (supports both `"role": "router"` and single-model servers).
public struct LlamaServerPropsResponse: Codable, Sendable, Equatable {
    public struct GenerationSettings: Codable, Sendable, Equatable {
        public let nCtx: Int?

        enum CodingKeys: String, CodingKey {
            case nCtx = "n_ctx"
        }
    }

    public let role: String?
    public let maxInstances: Int?
    public let modelsAutoload: Bool?
    public let modelAlias: String?
    public let modelPath: String?
    public let defaultGenerationSettings: GenerationSettings?
    public let buildInfo: String?
    public let totalSlots: Int?

    enum CodingKeys: String, CodingKey {
        case role
        case maxInstances = "max_instances"
        case modelsAutoload = "models_autoload"
        case modelAlias = "model_alias"
        case modelPath = "model_path"
        case defaultGenerationSettings = "default_generation_settings"
        case buildInfo = "build_info"
        case totalSlots = "total_slots"
    }

    public var isRouterMode: Bool {
        role?.lowercased() == "router"
    }
}

/// Slot object returned by `GET /slots` (or `GET /slots?model=<id>` in router mode).
public struct LlamaServerSlot: Codable, Sendable, Equatable {
    public let id: Int
    public let nCtx: Int?
    public let isProcessing: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case nCtx = "n_ctx"
        case isProcessing = "is_processing"
    }
}

/// Thread-safe opt-in gate for observed engines (like Hermes `llama-server`).
private actor ObservedControlGate {
    private var allowControl: Bool

    init(allowControl: Bool) {
        self.allowControl = allowControl
    }

    func isAllowed() -> Bool {
        allowControl
    }

    func setAllowed(_ allowed: Bool) {
        allowControl = allowed
    }
}

/// Tier 1 adapter supporting BOTH:
/// 1. Standalone `llama-server` (`EngineID.llamaCpp`, `EngineManagementMode.managed`)
/// 2. Hermes-managed router-mode `llama-server` (`EngineID.llamaCppHermes`, `EngineManagementMode.observed`)
///
/// Key contract behaviors:
/// - Reads `~/.hermes/runtimes/llamacpp/server.json` + `.api_key` in memory only (NEVER logs or exposes key)
/// - Handles router mode (`GET /props` -> `"role": "router"`): queries `/slots?model=<id>` and `/metrics?model=<id>`,
///   and NEVER treats HTTP 400 on bare `/slots` as a server failure
/// - Strictly refuses `start()` / `stop()` / `load()` / `unload()` on Hermes observed mode unless `allowControlOfObserved` is enabled
public struct LlamaCppAdapter: EngineAdapter, Sendable {
    public enum Mode: Sendable, Equatable {
        case standalone(defaultPort: Int = 9931, modelsDirectory: String? = nil)
        case hermesObserved
    }

    public typealias DaemonSpawner = @Sendable (_ executable: String, _ arguments: [String]) throws -> Void

    public let mode: Mode
    public var id: EngineID {
        switch mode {
        case .standalone: return .llamaCpp
        case .hermesObserved: return .llamaCppHermes
        }
    }

    public var displayName: String {
        switch mode {
        case .standalone: return "llama.cpp Server"
        case .hermesObserved: return "llama.cpp (Hermes)"
        }
    }

    public let tier: EngineTier = .tier1
    public let kind: EngineKind = .llm
    public var defaultManagementMode: EngineManagementMode {
        switch mode {
        case .standalone: return .managed
        case .hermesObserved: return .observed
        }
    }

    public var capabilities: EngineCapabilities {
        switch mode {
        case .standalone:
            return EngineCapabilities(
                canStartStop: true,
                canLoadUnload: true,
                supportsStreaming: true,
                supportsEmbeddings: true,
                supportsOpenAIAPI: true,
                supportsAnthropicAPI: false,
                supportsTools: true,
                supportsVision: true,
                supportedFormats: [.gguf]
            )
        case .hermesObserved:
            return EngineCapabilities(
                canStartStop: false,
                canLoadUnload: false,
                supportsStreaming: true,
                supportsEmbeddings: true,
                supportsOpenAIAPI: true,
                supportsAnthropicAPI: false,
                supportsTools: true,
                supportsVision: true,
                supportedFormats: [.gguf]
            )
        }
    }

    private let inspector: ProcessInspector
    private let httpClient: any AdapterHTTPClientProtocol
    private let spawnDaemon: DaemonSpawner
    private let observedGate: ObservedControlGate

    public init(
        mode: Mode = .standalone(),
        allowControlOfObserved: Bool = false,
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        spawnDaemon: DaemonSpawner? = nil
    ) {
        self.mode = mode
        self.observedGate = ObservedControlGate(allowControl: allowControlOfObserved)
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment
        )
        self.httpClient = httpClient
        self.spawnDaemon = spawnDaemon ?? Self.defaultSpawnDaemon
    }

    /// Updates opt-in control permission for observed mode (`EngineConfigRecord.allowControlOfObserved`).
    public func setAllowControlOfObserved(_ allowed: Bool) async {
        await observedGate.setAllowed(allowed)
    }

    // MARK: - Hermes Descriptor Helpers

    public var hermesRuntimeDirectory: String {
        inspector.expandPath("~/.hermes/runtimes/llamacpp")
    }

    public var hermesServerJSONPath: String {
        (hermesRuntimeDirectory as NSString).appendingPathComponent("server.json")
    }

    public var hermesAPIKeyPath: String {
        (hermesRuntimeDirectory as NSString).appendingPathComponent(".api_key")
    }

    /// Reads `~/.hermes/runtimes/llamacpp/server.json` if present.
    public func readHermesDescriptor() -> HermesLlamaServerDescriptor? {
        guard let data = FileManager.default.contents(atPath: hermesServerJSONPath) else {
            return nil
        }
        return try? JSONDecoder().decode(HermesLlamaServerDescriptor.self, from: data)
    }

    /// Reads the Hermes bearer key into memory ONLY (from `server.json` or `.api_key`).
    private func readHermesBearerKey(descriptor: HermesLlamaServerDescriptor?) -> String? {
        if let key = descriptor?.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            return key
        }
        if let raw = try? String(contentsOfFile: hermesAPIKeyPath, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        switch mode {
        case .hermesObserved:
            return await detectHermes()
        case .standalone(let defaultPort, let modelsDir):
            return await detectStandalone(defaultPort: defaultPort, modelsDir: modelsDir)
        }
    }

    public func status() async -> EngineStatus {
        switch mode {
        case .hermesObserved:
            return await statusHermes()
        case .standalone(let defaultPort, let modelsDir):
            return await statusStandalone(defaultPort: defaultPort, modelsDir: modelsDir)
        }
    }

    public func start() async throws {
        if case .hermesObserved = mode {
            guard await observedGate.isAllowed() else {
                throw SwitchboardError.observedEngineControlDenied(id)
            }
            // Even when opted in, Hermes owns launching its runtime descriptor; do not overwrite Hermes files.
            throw SwitchboardError.unsupportedOperation(
                engineID: id,
                operation: "start (Hermes manages lifecycle of ~/.hermes/runtimes/llamacpp)"
            )
        }

        let current = await status()
        if current.apiServing { return }

        guard let binary = await inspector.findExecutable(named: ["llama-server"]) else {
            throw SwitchboardError.engineNotInstalled(id)
        }

        guard case .standalone(let defaultPort, let modelsDir) = mode else { return }
        let port = inspector.env("LLAMA_ARG_PORT").flatMap(Int.init) ?? defaultPort
        let host = inspector.env("LLAMA_ARG_HOST") ?? "127.0.0.1"

        var args = [
            "--host", host,
            "--port", String(port),
            "--metrics",
            "--slots",
            "--no-ui",
            "--jinja",
        ]
        if let modelsDir = modelsDir ?? inspector.env("LLAMA_ARG_MODELS_DIR"), !modelsDir.isEmpty {
            args.append(contentsOf: ["--models-dir", inspector.expandPath(modelsDir), "--models-autoload"])
        } else if let modelFile = inspector.env("LLAMA_ARG_MODEL"), !modelFile.isEmpty {
            args.append(contentsOf: ["-m", inspector.expandPath(modelFile)])
        }

        try spawnDaemon(binary, args)
    }

    public func stop() async throws {
        if case .hermesObserved = mode {
            guard await observedGate.isAllowed() else {
                throw SwitchboardError.observedEngineControlDenied(id)
            }
            if let desc = readHermesDescriptor(), let pid = desc.pid {
                try await inspector.terminateProcess(pid: pid)
            }
            return
        }

        let hermesPID = readHermesDescriptor()?.pid
        let procs = await standaloneLlamaProcesses(excludingPID: hermesPID)
        for proc in procs {
            try await inspector.terminateProcess(pid: proc.pid)
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        if case .hermesObserved = mode {
            guard await observedGate.isAllowed() else {
                throw SwitchboardError.observedEngineControlDenied(id)
            }
        }

        let current = await status()
        if current.apiServing, let endpoint = current.endpoint {
            let rootURL = serverRootURL(from: endpoint)
            let headers = authHeadersForCurrentMode()
            if let rootURL,
               let props = await fetchProps(rootURL: rootURL, headers: headers),
               props.isRouterMode {
                // Router mode supports POST /models/load {"model": "<id>"}
                struct LoadReq: Encodable { let model: String }
                let resp = try await httpClient.postJSON(
                    url: rootURL.appendingPathComponent("models/load"),
                    body: LoadReq(model: model.engineModelID),
                    headers: headers,
                    timeoutSeconds: 120
                )
                guard resp.isSuccess else {
                    throw SwitchboardError.upstreamError(engineID: id, statusCode: resp.statusCode, message: resp.bodyString)
                }
                return
            }
        }

        // Standalone single-model mode: spawn llama-server with -m <primaryPath>
        guard case .standalone(let defaultPort, _) = mode else {
            throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load")
        }
        guard let binary = await inspector.findExecutable(named: ["llama-server"]) else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        guard let modelPath = model.primaryPath, !modelPath.isEmpty else {
            throw SwitchboardError.modelNotFound(model.engineModelID)
        }

        if current.daemonRunning {
            try await stop()
        }

        let port = current.endpoint?.port ?? defaultPort
        var args = [
            "--host", "127.0.0.1",
            "--port", String(port),
            "-m", modelPath,
            "--metrics",
            "--slots",
            "--no-ui",
            "--jinja",
        ]
        if let ctx = options.contextLength {
            args.append(contentsOf: ["-c", String(ctx)])
        }
        if let ngl = options.gpuLayers {
            args.append(contentsOf: ["-ngl", String(ngl)])
        }
        try spawnDaemon(binary, args)
    }

    public func unload(model: ModelRef) async throws {
        if case .hermesObserved = mode {
            guard await observedGate.isAllowed() else {
                throw SwitchboardError.observedEngineControlDenied(id)
            }
        }

        let current = await status()
        guard current.apiServing, let endpoint = current.endpoint,
              let rootURL = serverRootURL(from: endpoint) else {
            return
        }

        let headers = authHeadersForCurrentMode()
        if let props = await fetchProps(rootURL: rootURL, headers: headers), props.isRouterMode {
            struct UnloadReq: Encodable { let model: String }
            let resp = try await httpClient.postJSON(
                url: rootURL.appendingPathComponent("models/unload"),
                body: UnloadReq(model: model.engineModelID),
                headers: headers,
                timeoutSeconds: 30
            )
            guard resp.isSuccess else {
                throw SwitchboardError.upstreamError(engineID: id, statusCode: resp.statusCode, message: resp.bodyString)
            }
            return
        }

        // Single-model standalone server: stopping frees the loaded weights
        if case .standalone = mode {
            try await stop()
        }
    }

    public func listModels() async throws -> [ModelRef] {
        let current = await status()
        guard current.apiServing, let endpoint = current.endpoint,
              let rootURL = serverRootURL(from: endpoint) else {
            return []
        }

        let headers = authHeadersForCurrentMode()
        let props = await fetchProps(rootURL: rootURL, headers: headers)
        let modelsURL = rootURL.appendingPathComponent("v1/models")

        guard let resp = try? await httpClient.get(url: modelsURL, headers: headers, timeoutSeconds: 4),
              resp.isSuccess else {
            return []
        }

        let list = try JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body)
        return list.data.map { item in
            let isLoaded: Bool
            if props?.isRouterMode == true {
                isLoaded = item.status?.value?.lowercased() == "loaded"
            } else {
                isLoaded = true
            }
            let ctx = props?.defaultGenerationSettings?.nCtx
            let modelPath = (props?.modelPath != nil && props?.modelPath != "none") ? props?.modelPath : nil

            var tags: [String] = []
            if props?.isRouterMode == true { tags.append("router-mode") }
            if let statusVal = item.status?.value { tags.append("status:\(statusVal)") }

            return ModelRef(
                engineID: id,
                engineModelID: item.id,
                displayName: item.id,
                format: .gguf,
                sizeBytes: 0,
                contextLength: (ctx ?? 0) > 0 ? ctx : nil,
                primaryPath: modelPath,
                cloneability: modelPath != nil ? .cloneable : .nonCloneableEngineInternal(reason: "Remote/router-reported model path unknown."),
                isLoaded: isLoaded,
                tags: tags
            )
        }.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Router-Mode Aware Slot & Metrics Probing

    /// Queries `/slots` safely for both single-model and router-mode servers.
    /// In router mode (`props.isRouterMode == true`), requires `modelID` (`?model=<id>`)
    /// and returns `nil` cleanly on HTTP 400 rather than throwing an error.
    public func fetchSlots(
        rootURL: URL,
        props: LlamaServerPropsResponse?,
        modelID: String?,
        headers: [String: String]
    ) async -> [LlamaServerSlot]? {
        var components = URLComponents(url: rootURL.appendingPathComponent("slots"), resolvingAgainstBaseURL: false)
        if props?.isRouterMode == true {
            guard let modelID, !modelID.isEmpty else {
                return nil
            }
            components?.queryItems = [URLQueryItem(name: "model", value: modelID)]
        }
        guard let url = components?.url,
              let resp = try? await httpClient.get(url: url, headers: headers, timeoutSeconds: 3) else {
            return nil
        }
        if resp.statusCode == 400 {
            // Expected in router mode when model name is missing or unloaded — NOT a broken server.
            return nil
        }
        guard resp.isSuccess else { return nil }
        return try? JSONDecoder().decode([LlamaServerSlot].self, from: resp.body)
    }

    /// Queries `/metrics` safely, appending `?model=<id>` in router mode.
    public func fetchMetricsText(
        rootURL: URL,
        props: LlamaServerPropsResponse?,
        modelID: String?,
        headers: [String: String]
    ) async -> String? {
        var components = URLComponents(url: rootURL.appendingPathComponent("metrics"), resolvingAgainstBaseURL: false)
        if props?.isRouterMode == true {
            guard let modelID, !modelID.isEmpty else { return nil }
            components?.queryItems = [URLQueryItem(name: "model", value: modelID)]
        }
        guard let url = components?.url,
              let resp = try? await httpClient.get(url: url, headers: headers, timeoutSeconds: 3),
              resp.isSuccess else {
            return nil
        }
        return resp.bodyString
    }

    // MARK: - Hermes vs Standalone Implementation

    private func detectHermes() async -> EngineDetectionResult {
        guard let desc = readHermesDescriptor() else {
            return EngineDetectionResult(
                engineID: id,
                installed: false,
                managementMode: .observed
            )
        }

        let parsed = ProcessInspector.parseHostPort(desc.baseURL, defaultPort: 18434)
        let host = parsed?.host ?? "127.0.0.1"
        let port = parsed?.port ?? 18434
        let hasKey = readHermesBearerKey(descriptor: desc) != nil

        let endpoint = EngineEndpoint(
            host: host,
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: hasKey ? .bearerHeader : .none,
            // NEVER store secret value — store path hint only!
            authSecretSourceHint: hasKey ? hermesAPIKeyPath : nil
        )

        var version: String?
        if let rootURL = serverRootURL(from: endpoint) {
            let headers = authHeaders(bearerKey: readHermesBearerKey(descriptor: desc))
            if let props = await fetchProps(rootURL: rootURL, headers: headers) {
                version = props.buildInfo
            }
        }

        var notes = ["Observed Hermes-managed llama-server (read-only unless opted in)"]
        if let ownerPID = desc.ownerPID {
            notes.append("owner_pid=\(ownerPID)")
        }

        return EngineDetectionResult(
            engineID: id,
            installed: true,
            version: version,
            executablePath: desc.executable,
            dataDirectories: [hermesRuntimeDirectory],
            discoveredEndpoints: [endpoint],
            managementMode: .observed,
            notes: notes
        )
    }

    private func statusHermes() async -> EngineStatus {
        guard let desc = readHermesDescriptor() else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                daemonRunning: false,
                apiServing: false,
                state: .notInstalled,
                managementMode: .observed
            )
        }

        let parsed = ProcessInspector.parseHostPort(desc.baseURL, defaultPort: 18434)
        let host = parsed?.host ?? "127.0.0.1"
        let port = parsed?.port ?? 18434
        let bearerKey = readHermesBearerKey(descriptor: desc)
        let endpoint = EngineEndpoint(
            host: host,
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: bearerKey != nil ? .bearerHeader : .none,
            authSecretSourceHint: bearerKey != nil ? hermesAPIKeyPath : nil
        )

        let pidAlive: Bool
        if let pid = desc.pid {
            pidAlive = await inspector.isProcessAlive(pid: pid)
        } else {
            pidAlive = false
        }

        guard let rootURL = serverRootURL(from: endpoint) else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                daemonRunning: pidAlive,
                apiServing: false,
                state: pidAlive ? .daemonOnly : .stopped,
                endpoint: endpoint,
                pid: desc.pid,
                managementMode: .observed
            )
        }

        // GET /health is unauthenticated
        let healthy = await checkHealth(rootURL: rootURL)
        let headers = authHeaders(bearerKey: bearerKey)
        let props = healthy ? await fetchProps(rootURL: rootURL, headers: headers) : nil
        let loaded = healthy ? await fetchLoadedModels(rootURL: rootURL, props: props, headers: headers, canUnload: await observedGate.isAllowed()) : []

        let state: EngineRunState = healthy ? .running : (pidAlive ? .daemonOnly : .stopped)
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: props?.buildInfo,
            daemonRunning: pidAlive || healthy,
            apiServing: healthy,
            state: state,
            endpoint: endpoint,
            pid: desc.pid,
            loadedModels: loaded,
            managementMode: .observed
        )
    }

    private func detectStandalone(defaultPort: Int, modelsDir: String?) async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: ["llama-server"])
        let hermesPID = readHermesDescriptor()?.pid
        let procs = await standaloneLlamaProcesses(excludingPID: hermesPID)

        let installed = binary != nil || !procs.isEmpty
        let endpoint = await resolveStandaloneEndpoint(processes: procs, defaultPort: defaultPort)

        var version: String?
        if let rootURL = serverRootURL(from: endpoint),
           let props = await fetchProps(rootURL: rootURL, headers: [:]) {
            version = props.buildInfo
        } else if let binary,
                  let out = try? await inspector.commandRunner.run(executable: binary, arguments: ["--version"], timeoutSeconds: 3) {
            version = Self.parseBuildVersion(out.stdout + "\n" + out.stderr)
        }

        var dataDirs: [String] = []
        if let modelsDir = modelsDir ?? inspector.env("LLAMA_ARG_MODELS_DIR") {
            let expanded = inspector.expandPath(modelsDir)
            if FileManager.default.fileExists(atPath: expanded) {
                dataDirs.append(expanded)
            }
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: binary,
            dataDirectories: dataDirs,
            discoveredEndpoints: installed ? [endpoint] : [],
            managementMode: .managed
        )
    }

    private func statusStandalone(defaultPort: Int, modelsDir: String?) async -> EngineStatus {
        let detection = await detectStandalone(defaultPort: defaultPort, modelsDir: modelsDir)
        guard detection.installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                daemonRunning: false,
                apiServing: false,
                state: .notInstalled,
                managementMode: .managed
            )
        }

        let hermesPID = readHermesDescriptor()?.pid
        let procs = await standaloneLlamaProcesses(excludingPID: hermesPID)
        let endpoint = await resolveStandaloneEndpoint(processes: procs, defaultPort: defaultPort)
        let rss = procs.reduce(UInt64(0)) { $0 &+ $1.rssBytes }

        guard let rootURL = serverRootURL(from: endpoint) else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                version: detection.version,
                daemonRunning: !procs.isEmpty,
                apiServing: false,
                state: procs.isEmpty ? .stopped : .daemonOnly,
                pid: procs.first?.pid,
                memoryUsageBytes: rss > 0 ? rss : nil,
                managementMode: .managed
            )
        }

        let healthy = await checkHealth(rootURL: rootURL)
        let props = healthy ? await fetchProps(rootURL: rootURL, headers: [:]) : nil
        let loaded = healthy ? await fetchLoadedModels(rootURL: rootURL, props: props, headers: [:], canUnload: true) : []

        let state: EngineRunState = healthy ? .running : (!procs.isEmpty ? .daemonOnly : .stopped)
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: props?.buildInfo ?? detection.version,
            daemonRunning: !procs.isEmpty || healthy,
            apiServing: healthy,
            state: state,
            endpoint: endpoint,
            pid: procs.first?.pid,
            loadedModels: loaded,
            memoryUsageBytes: rss > 0 ? rss : nil,
            managementMode: .managed
        )
    }

    // MARK: - Private Probe Helpers

    private func standaloneLlamaProcesses(excludingPID: Int32?) async -> [InspectedProcess] {
        let all = await inspector.listProcesses()
        return all.filter { proc in
            guard proc.executableName == "llama-server" else { return false }
            if let excludingPID, proc.pid == excludingPID { return false }
            if proc.commandLine.contains(".hermes/runtimes/llamacpp") { return false }
            return true
        }
    }

    private func resolveStandaloneEndpoint(processes: [InspectedProcess], defaultPort: Int) async -> EngineEndpoint {
        if !processes.isEmpty {
            let sockets = await inspector.listeningSockets(forPIDs: Set(processes.map(\.pid)))
            if let sock = sockets.first {
                return EngineEndpoint(
                    host: sock.connectableHost,
                    port: sock.port,
                    basePath: "/v1",
                    apiProtocol: .openAI,
                    authScheme: .none
                )
            }
        }
        let host = inspector.env("LLAMA_ARG_HOST") ?? "127.0.0.1"
        let port = inspector.env("LLAMA_ARG_PORT").flatMap(Int.init) ?? defaultPort
        return EngineEndpoint(
            host: host,
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )
    }

    private func serverRootURL(from endpoint: EngineEndpoint) -> URL? {
        var components = URLComponents()
        components.scheme = endpoint.scheme
        components.host = endpoint.host
        components.port = endpoint.port
        return components.url
    }

    private func authHeadersForCurrentMode() -> [String: String] {
        guard case .hermesObserved = mode else { return [:] }
        return authHeaders(bearerKey: readHermesBearerKey(descriptor: readHermesDescriptor()))
    }

    private func authHeaders(bearerKey: String?) -> [String: String] {
        guard let bearerKey, !bearerKey.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(bearerKey)"]
    }

    private func checkHealth(rootURL: URL) async -> Bool {
        let url = rootURL.appendingPathComponent("health")
        guard let resp = try? await httpClient.get(url: url, headers: [:], timeoutSeconds: 2.5),
              resp.isSuccess,
              let decoded = try? JSONDecoder().decode(LlamaServerHealthResponse.self, from: resp.body) else {
            return false
        }
        return decoded.status.lowercased() == "ok"
    }

    private func fetchProps(rootURL: URL, headers: [String: String]) async -> LlamaServerPropsResponse? {
        let url = rootURL.appendingPathComponent("props")
        guard let resp = try? await httpClient.get(url: url, headers: headers, timeoutSeconds: 2.5),
              resp.isSuccess else {
            return nil
        }
        return try? JSONDecoder().decode(LlamaServerPropsResponse.self, from: resp.body)
    }

    private func fetchLoadedModels(
        rootURL: URL,
        props: LlamaServerPropsResponse?,
        headers: [String: String],
        canUnload: Bool
    ) async -> [RunningModelInfo] {
        let modelsURL = rootURL.appendingPathComponent("v1/models")
        guard let resp = try? await httpClient.get(url: modelsURL, headers: headers, timeoutSeconds: 3),
              resp.isSuccess,
              let list = try? JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body) else {
            return []
        }

        let isRouter = props?.isRouterMode == true
        var running: [RunningModelInfo] = []
        for item in list.data {
            if isRouter {
                if let val = item.status?.value?.lowercased(), val != "loaded" {
                    continue
                }
            }
            var ctx = props?.defaultGenerationSettings?.nCtx
            if let slots = await fetchSlots(rootURL: rootURL, props: props, modelID: item.id, headers: headers),
               let slotCtx = slots.first?.nCtx, slotCtx > 0 {
                ctx = slotCtx
            }
            running.append(RunningModelInfo(
                engineID: id,
                modelID: item.id,
                contextLength: (ctx ?? 0) > 0 ? ctx : nil,
                format: .gguf,
                canUnload: canUnload
            ))
        }
        return running
    }

    public static func parseBuildVersion(_ text: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: #"version:\s*(\d+)\s*\(([0-9a-fA-F]+)\)"#),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(match.range(at: 1), in: text),
           let r2 = Range(match.range(at: 2), in: text) {
            return "b\(text[r1])-\(text[r2])"
        }
        if let regex = try? NSRegularExpression(pattern: #"\b(b\d+-[0-9a-fA-F]+)\b"#),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(match.range(at: 1), in: text) {
            return String(text[r])
        }
        return nil
    }

    private static func defaultSpawnDaemon(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
