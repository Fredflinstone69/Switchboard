import Foundation
import SwitchboardCore

/// Summary of an Exo cluster's discovered peers/topology.
public struct ExoClusterInfo: Sendable, Equatable {
    public let peerCount: Int
    public let peerNames: [String]

    public init(peerCount: Int, peerNames: [String]) {
        self.peerCount = peerCount
        self.peerNames = peerNames
    }
}

/// Tier 2 adapter for Exo distributed inference clusters (v1: cluster status detection ONLY).
/// Detects `exo` binary/process, discovers listening port via `lsof` (fallback `52415`),
/// and probes `/v1/models` + `/state` or `/topology` for active peer count.
public struct ExoAdapter: EngineAdapter, Sendable {
    public let id: EngineID = .exo
    public let displayName: String = "Exo Cluster"
    public let tier: EngineTier = .tier2
    public let kind: EngineKind = .cluster
    public let defaultManagementMode: EngineManagementMode = .statusOnly
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: true,
        supportsEmbeddings: false,
        supportsOpenAIAPI: true,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.mlx, .safetensors]
    )

    private let inspector: ProcessInspector
    private let httpClient: any AdapterHTTPClientProtocol

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment
        )
        self.httpClient = httpClient
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: ["exo"])
        let procs = await exoProcesses()
        let installed = binary != nil || !procs.isEmpty
        let endpoint = await resolveEndpoint(processes: procs)

        var notes = ["Cluster status-only detection in v1"]
        if let rootURL = rootURL(from: endpoint),
           let cluster = await probeClusterTopology(rootURL: rootURL) {
            notes.append("peers=\(cluster.peerCount)")
            if !cluster.peerNames.isEmpty {
                notes.append("nodes=\(cluster.peerNames.joined(separator: ","))")
            }
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            executablePath: binary,
            discoveredEndpoints: installed ? [endpoint] : [],
            managementMode: .statusOnly,
            notes: notes
        )
    }

    public func status() async -> EngineStatus {
        let binary = await inspector.findExecutable(named: ["exo"])
        let procs = await exoProcesses()
        let installed = binary != nil || !procs.isEmpty

        guard installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                daemonRunning: false,
                apiServing: false,
                state: .notInstalled,
                managementMode: .statusOnly
            )
        }

        let endpoint = await resolveEndpoint(processes: procs)
        let rss = procs.reduce(UInt64(0)) { $0 &+ $1.rssBytes }

        var apiServing = false
        var loadedModels: [RunningModelInfo] = []
        var peerVersionTag: String?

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
                        canUnload: false
                    )
                }
            }
        }

        if let root = rootURL(from: endpoint),
           let cluster = await probeClusterTopology(rootURL: root) {
            apiServing = true
            peerVersionTag = "\(cluster.peerCount) peer\(cluster.peerCount == 1 ? "" : "s")"
        }

        let daemonRunning = !procs.isEmpty || apiServing
        let state: EngineRunState = apiServing ? .running : (daemonRunning ? .daemonOnly : .stopped)

        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: peerVersionTag,
            daemonRunning: daemonRunning,
            apiServing: apiServing,
            state: state,
            endpoint: endpoint,
            pid: procs.first?.pid,
            loadedModels: loadedModels,
            memoryUsageBytes: rss > 0 ? rss : nil,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (Exo is status-only in v1)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (Exo is status-only in v1)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (Exo is status-only in v1)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (Exo is status-only in v1)")
    }

    public func listModels() async throws -> [ModelRef] {
        let current = await status()
        guard current.apiServing, let baseURL = current.endpoint?.baseURL else {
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
                cloneability: .nonCloneableEngineInternal(reason: "Distributed Exo cluster model."),
                isLoaded: true,
                tags: ["cluster", "exo"]
            )
        }.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Topology Probing

    public func probeClusterTopology(rootURL: URL) async -> ExoClusterInfo? {
        for path in ["topology", "state"] {
            let url = rootURL.appendingPathComponent(path)
            guard let resp = try? await httpClient.get(url: url, timeoutSeconds: 2.0),
                  resp.isSuccess else {
                continue
            }
            if let info = Self.parseTopologyJSON(resp.body) {
                return info
            }
        }
        return nil
    }

    public static func parseTopologyJSON(_ data: Data) -> ExoClusterInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let nodes = obj["nodes"] as? [String: Any] {
            let names = nodes.keys.sorted()
            return ExoClusterInfo(peerCount: names.count, peerNames: names)
        }
        if let peers = obj["peers"] as? [[String: Any]] {
            let names = peers.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }.sorted()
            return ExoClusterInfo(peerCount: peers.count, peerNames: names)
        }
        if let peers = obj["peers"] as? [String] {
            return ExoClusterInfo(peerCount: peers.count, peerNames: peers.sorted())
        }
        return nil
    }

    // MARK: - Private Helpers

    private func exoProcesses() async -> [InspectedProcess] {
        let all = await inspector.listProcesses()
        return all.filter { proc in
            let lower = proc.commandLine.lowercased()
            return proc.executableName == "exo"
                || lower.contains("exo.main")
                || lower.contains("/bin/exo")
        }
    }

    private func resolveEndpoint(processes: [InspectedProcess]) async -> EngineEndpoint {
        if !processes.isEmpty {
            let sockets = await inspector.listeningSockets(forPIDs: Set(processes.map(\.pid)))
            if let sock = sockets.first(where: { $0.port == 52415 }) ?? sockets.first {
                return EngineEndpoint(
                    host: sock.connectableHost,
                    port: sock.port,
                    basePath: "/v1",
                    apiProtocol: .openAI,
                    authScheme: .none
                )
            }
        }
        let port = inspector.env("EXO_PORT").flatMap(Int.init) ?? 52415
        return EngineEndpoint(
            host: "127.0.0.1",
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )
    }

    private func rootURL(from endpoint: EngineEndpoint) -> URL? {
        var components = URLComponents()
        components.scheme = endpoint.scheme
        components.host = endpoint.host
        components.port = endpoint.port
        return components.url
    }
}
