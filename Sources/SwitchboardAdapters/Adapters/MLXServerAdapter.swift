import Foundation
import SwitchboardCore

/// Supported MLX inference server implementations in the Tier 1 MLX family.
public enum MLXServerVariant: String, CaseIterable, Sendable, Hashable {
    case mlxLM
    case vllmMLX
    case oMLX
    case rapidMLX
    case swama

    public var engineID: EngineID {
        switch self {
        case .mlxLM: return .mlxLM
        case .vllmMLX: return .vllmMLX
        case .oMLX: return .oMLX
        case .rapidMLX: return .rapidMLX
        case .swama: return .swama
        }
    }

    public var displayName: String {
        switch self {
        case .mlxLM: return "mlx_lm.server"
        case .vllmMLX: return "vllm-mlx"
        case .oMLX: return "oMLX"
        case .rapidMLX: return "Rapid-MLX"
        case .swama: return "Swama"
        }
    }

    public var executableNames: [String] {
        switch self {
        case .mlxLM: return ["mlx_lm.server", "mlx_lm"]
        case .vllmMLX: return ["vllm-mlx", "vllm_mlx"]
        case .oMLX: return ["omlx", "oMLX"]
        case .rapidMLX: return ["rapid-mlx", "rapid_mlx"]
        case .swama: return ["swama", "swama-server"]
        }
    }

    public var appBundleNames: [String] {
        switch self {
        case .mlxLM: return []
        case .vllmMLX: return []
        case .oMLX: return ["oMLX"]
        case .rapidMLX: return ["Rapid-MLX", "RapidMLX"]
        case .swama: return ["Swama"]
        }
    }

    public var processMatchers: [String] {
        switch self {
        case .mlxLM: return ["mlx_lm.server", "mlx_lm server"]
        case .vllmMLX: return ["vllm-mlx", "vllm_mlx"]
        case .oMLX: return ["omlx"]
        case .rapidMLX: return ["rapid-mlx", "rapid_mlx"]
        case .swama: return ["swama"]
        }
    }

    public var fallbackPort: Int {
        switch self {
        case .mlxLM: return 8080
        case .vllmMLX: return 8000
        case .oMLX: return 8000
        case .rapidMLX: return 8080
        case .swama: return 28100
        }
    }

    public var portEnvVariable: String {
        switch self {
        case .mlxLM: return "MLX_LM_PORT"
        case .vllmMLX: return "VLLM_MLX_PORT"
        case .oMLX: return "OMLX_PORT"
        case .rapidMLX: return "RAPID_MLX_PORT"
        case .swama: return "SWAMA_PORT"
        }
    }
}

/// Tier 1 adapter for Apple Silicon MLX inference servers (`mlx_lm.server`, `vllm-mlx`, `oMLX`, `Rapid-MLX`, `Swama`).
/// Discovers installed binaries/apps, running processes, and live listening ports via `ProcessInspector`,
/// and probes OpenAI-compatible `GET /v1/models`.
public struct MLXServerAdapter: EngineAdapter, Sendable {
    public typealias DaemonSpawner = @Sendable (_ executable: String, _ arguments: [String]) throws -> Void

    public let variant: MLXServerVariant
    public var id: EngineID { variant.engineID }
    public var displayName: String { variant.displayName }
    public let tier: EngineTier = .tier1
    public let kind: EngineKind = .llm
    public let defaultManagementMode: EngineManagementMode = .managed
    public let capabilities = EngineCapabilities(
        canStartStop: true,
        canLoadUnload: true,
        supportsStreaming: true,
        supportsEmbeddings: false,
        supportsOpenAIAPI: true,
        supportsAnthropicAPI: false,
        supportsTools: true,
        supportsVision: true,
        supportedFormats: [.mlx, .safetensors]
    )

    private let inspector: ProcessInspector
    private let httpClient: any AdapterHTTPClientProtocol
    private let spawnDaemon: DaemonSpawner

    public init(
        variant: MLXServerVariant,
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        spawnDaemon: DaemonSpawner? = nil
    ) {
        self.variant = variant
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment
        )
        self.httpClient = httpClient
        self.spawnDaemon = spawnDaemon ?? Self.defaultSpawnDaemon
    }

    /// Creates adapters for all five supported MLX server variants.
    public static func allFamilyAdapters(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [MLXServerAdapter] {
        MLXServerVariant.allCases.map { variant in
            MLXServerAdapter(
                variant: variant,
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            )
        }
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: variant.executableNames)
        let appBundle = variant.appBundleNames.compactMap { inspector.findAppBundle(named: $0) }.first
        let matchingProcs = await matchingProcesses()

        let installed = binary != nil || appBundle != nil || !matchingProcs.isEmpty
        let endpoint = await resolveEndpoint(processes: matchingProcs)

        var version: String?
        if let appBundle {
            version = inspector.appBundleVersion(at: appBundle)
        } else if let binary,
                  let out = try? await inspector.commandRunner.run(executable: binary, arguments: ["--version"], timeoutSeconds: 3),
                  out.succeeded {
            version = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first.map(String.init)
        }

        var dataDirs: [String] = []
        let hfCache = inspector.env("HF_HUB_CACHE").map { inspector.expandPath($0) }
            ?? inspector.expandPath("~/.cache/huggingface/hub")
        if FileManager.default.fileExists(atPath: hfCache) {
            dataDirs.append(hfCache)
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: binary,
            appBundlePath: appBundle,
            dataDirectories: dataDirs,
            discoveredEndpoints: installed ? [endpoint] : [],
            managementMode: defaultManagementMode
        )
    }

    public func status() async -> EngineStatus {
        let detection = await detect()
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
                managementMode: defaultManagementMode
            )
        }

        let procs = await matchingProcesses()
        let endpoint = await resolveEndpoint(processes: procs)
        let rss = procs.reduce(UInt64(0)) { $0 &+ $1.rssBytes }

        var apiServing = false
        var loadedModels: [RunningModelInfo] = []

        if let baseURL = endpoint.baseURL {
            let modelsURL = baseURL.appendingPathComponent("models")
            if let resp = try? await httpClient.get(url: modelsURL, timeoutSeconds: 2.5),
               resp.isSuccess,
               let list = try? JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body) {
                apiServing = true
                loadedModels = list.data.map { item in
                    RunningModelInfo(
                        engineID: id,
                        modelID: item.id,
                        format: .mlx,
                        canUnload: true
                    )
                }
            }
        }

        let daemonRunning = !procs.isEmpty || apiServing
        let state: EngineRunState = apiServing ? .running : (daemonRunning ? .daemonOnly : .stopped)

        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: detection.version,
            daemonRunning: daemonRunning,
            apiServing: apiServing,
            state: state,
            endpoint: endpoint,
            pid: procs.first?.pid,
            loadedModels: loadedModels,
            memoryUsageBytes: rss > 0 ? rss : nil,
            managementMode: defaultManagementMode
        )
    }

    public func start() async throws {
        let current = await status()
        if current.apiServing { return }

        let detection = await detect()
        guard detection.installed else {
            throw SwitchboardError.engineNotInstalled(id)
        }

        if let appBundle = detection.appBundlePath {
            _ = try await inspector.commandRunner.run(executable: "/usr/bin/open", arguments: ["-a", appBundle], timeoutSeconds: 10)
            return
        }

        guard let binary = detection.executablePath else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        let port = current.endpoint?.port ?? variant.fallbackPort
        try spawnDaemon(binary, startArguments(binary: binary, port: port, model: nil))
    }

    public func stop() async throws {
        let procs = await matchingProcesses()
        for proc in procs {
            try await inspector.terminateProcess(pid: proc.pid)
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        let detection = await detect()
        guard detection.installed else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        guard let binary = detection.executablePath else {
            throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (CLI binary not found)")
        }

        let current = await status()
        if current.daemonRunning {
            try await stop()
        }
        let port = current.endpoint?.port ?? variant.fallbackPort
        let modelTarget = model.primaryPath ?? model.engineModelID
        try spawnDaemon(binary, startArguments(binary: binary, port: port, model: modelTarget))
    }

    public func unload(model: ModelRef) async throws {
        // Most single-model MLX servers release unified memory when stopped.
        try await stop()
    }

    public func listModels() async throws -> [ModelRef] {
        let current = await status()
        guard current.apiServing, let endpoint = current.endpoint, let baseURL = endpoint.baseURL else {
            return []
        }

        let modelsURL = baseURL.appendingPathComponent("models")
        guard let resp = try? await httpClient.get(url: modelsURL, timeoutSeconds: 3),
              resp.isSuccess else {
            return []
        }
        let list = try JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body)
        return list.data.map { item in
            ModelRef(
                engineID: id,
                engineModelID: item.id,
                displayName: item.id,
                format: .mlx,
                sizeBytes: 0,
                cloneability: .nonCloneableMultiFile(reason: "MLX safetensors directory format."),
                isLoaded: true
            )
        }.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Private Helpers

    private func matchingProcesses() async -> [InspectedProcess] {
        let all = await inspector.listProcesses()
        return all.filter { proc in
            let cmdLower = proc.commandLine.lowercased()
            return variant.processMatchers.contains { matcher in
                cmdLower.contains(matcher.lowercased())
            }
        }
    }

    private func resolveEndpoint(processes: [InspectedProcess]) async -> EngineEndpoint {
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
        let port = inspector.env(variant.portEnvVariable).flatMap(Int.init) ?? variant.fallbackPort
        return EngineEndpoint(
            host: "127.0.0.1",
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )
    }

    private func startArguments(binary: String, port: Int, model: String?) -> [String] {
        let binName = URL(fileURLWithPath: binary).lastPathComponent
        switch variant {
        case .mlxLM:
            var args = binName == "mlx_lm" ? ["server"] : []
            args.append(contentsOf: ["--host", "127.0.0.1", "--port", String(port)])
            if let model { args.append(contentsOf: ["--model", model]) }
            return args
        case .vllmMLX:
            var args = ["serve"]
            if let model { args.append(model) }
            args.append(contentsOf: ["--host", "127.0.0.1", "--port", String(port)])
            return args
        case .oMLX, .rapidMLX, .swama:
            var args = ["serve", "--host", "127.0.0.1", "--port", String(port)]
            if let model { args.append(contentsOf: ["--model", model]) }
            return args
        }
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
