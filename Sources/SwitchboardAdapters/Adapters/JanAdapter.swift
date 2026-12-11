import Foundation
import SwitchboardCore

/// Tier 2 adapter for Jan desktop app (`/Applications/Jan.app`, `~/jan`, `~/Library/Application Support/Jan`).
/// Discovers Jan's data directory, local OpenAI-compatible API server, and local GGUF model library.
public struct JanAdapter: EngineAdapter, Sendable {
    public let id: EngineID = .jan
    public let displayName: String = "Jan"
    public let tier: EngineTier = .tier2
    public let kind: EngineKind = .llm
    public let defaultManagementMode: EngineManagementMode = .managed
    public let capabilities = EngineCapabilities(
        canStartStop: true,
        canLoadUnload: false,
        supportsStreaming: true,
        supportsEmbeddings: true,
        supportsOpenAIAPI: true,
        supportsAnthropicAPI: false,
        supportsTools: true,
        supportsVision: true,
        supportedFormats: [.gguf]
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

    // MARK: - Path & Settings Resolution

    public func resolveDataDirectory() -> String {
        let fm = FileManager.default
        let appSupportDir = inspector.expandPath("~/Library/Application Support/Jan")
        let settingsCandidates = [
            (appSupportDir as NSString).appendingPathComponent("settings.json"),
            inspector.expandPath("~/jan/settings.json"),
        ]
        for path in settingsCandidates {
            if let data = fm.contents(atPath: path),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let folder = obj["data_folder"] as? String, !folder.isEmpty {
                return inspector.expandPath(folder)
            }
        }
        let defaultJan = inspector.expandPath("~/jan")
        if fm.fileExists(atPath: defaultJan) {
            return defaultJan
        }
        return (appSupportDir as NSString).appendingPathComponent("data")
    }

    public func readConfiguredAPIPort(dataDir: String) -> Int? {
        let candidates = [
            (dataDir as NSString).appendingPathComponent("settings/@janhq/server-extension/settings.json"),
            inspector.expandPath("~/Library/Application Support/Jan/settings.json"),
            (dataDir as NSString).appendingPathComponent("settings.json"),
        ]
        for path in candidates {
            guard let data = FileManager.default.contents(atPath: path),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let port = obj["port"] as? Int, port > 0 { return port }
            if let apiPort = obj["api_server_port"] as? Int, apiPort > 0 { return apiPort }
        }
        return nil
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let appBundle = inspector.findAppBundle(named: "Jan")
        let dataDir = resolveDataDirectory()
        let appSupport = inspector.expandPath("~/Library/Application Support/Jan")
        let fm = FileManager.default

        var dataDirs: [String] = []
        let modelsDir = (dataDir as NSString).appendingPathComponent("models")
        if fm.fileExists(atPath: modelsDir) {
            dataDirs.append(modelsDir)
        } else if fm.fileExists(atPath: dataDir) {
            dataDirs.append(dataDir)
        }
        if fm.fileExists(atPath: appSupport) && !dataDirs.contains(appSupport) {
            dataDirs.append(appSupport)
        }

        let installed = appBundle != nil || fm.fileExists(atPath: dataDir) || fm.fileExists(atPath: appSupport)
        let version = appBundle.flatMap { inspector.appBundleVersion(at: $0) }
        let endpoint = await resolveEndpoint(dataDir: dataDir, processes: nil)

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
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

        let dataDir = resolveDataDirectory()
        let procs = await janProcesses()
        let endpoint = await resolveEndpoint(dataDir: dataDir, processes: procs)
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
                        format: .gguf,
                        canUnload: false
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
        let detection = await detect()
        guard let appBundle = detection.appBundlePath else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        let out = try await inspector.commandRunner.run(
            executable: "/usr/bin/open",
            arguments: ["-a", appBundle],
            timeoutSeconds: 10
        )
        if !out.succeeded {
            throw SwitchboardError.commandFailed(executable: "/usr/bin/open", exitCode: out.exitCode, stderr: out.stderr)
        }
    }

    public func stop() async throws {
        let procs = await janProcesses()
        for proc in procs {
            try await inspector.terminateProcess(pid: proc.pid)
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload")
    }

    public func listModels() async throws -> [ModelRef] {
        let dataDir = resolveDataDirectory()
        let modelsDir = (dataDir as NSString).appendingPathComponent("models")
        let current = await status()
        let loadedIDs = Set(current.loadedModels.map(\.modelID))

        var byID: [String: ModelRef] = [:]
        for ref in Self.scanGGUFLibrary(modelsDirectory: modelsDir, loadedIDs: loadedIDs) {
            byID[ref.engineModelID] = ref
        }

        if current.apiServing, let baseURL = current.endpoint?.baseURL {
            let modelsURL = baseURL.appendingPathComponent("models")
            if let resp = try? await httpClient.get(url: modelsURL, timeoutSeconds: 3),
               resp.isSuccess,
               let list = try? JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body) {
                for item in list.data where byID[item.id] == nil {
                    byID[item.id] = ModelRef(
                        engineID: id,
                        engineModelID: item.id,
                        displayName: item.id,
                        format: .gguf,
                        sizeBytes: 0,
                        cloneability: .nonCloneableEngineInternal(reason: "Jan API-reported model without local path."),
                        isLoaded: true
                    )
                }
            }
        }

        return byID.values.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Helpers

    public static func scanGGUFLibrary(modelsDirectory: String, loadedIDs: Set<String> = []) -> [ModelRef] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelsDirectory),
              let enumerator = fm.enumerator(
                  at: URL(fileURLWithPath: modelsDirectory),
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var results: [ModelRef] = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension.lowercased() == "gguf",
                  let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else {
                continue
            }
            let modelID = url.deletingPathExtension().lastPathComponent
            let size = UInt64(max(0, vals.fileSize ?? 0))
            results.append(ModelRef(
                engineID: .jan,
                engineModelID: modelID,
                displayName: modelID,
                format: .gguf,
                sizeBytes: size,
                primaryPath: url.path,
                cloneability: .cloneable,
                isLoaded: loadedIDs.contains(modelID)
            ))
        }
        return results.sorted { $0.engineModelID < $1.engineModelID }
    }

    private func janProcesses() async -> [InspectedProcess] {
        let all = await inspector.listProcesses()
        return all.filter { proc in
            proc.commandLine.contains("Jan.app/Contents/MacOS")
                || proc.executableName == "cortex-server"
        }
    }

    private func resolveEndpoint(dataDir: String, processes: [InspectedProcess]?) async -> EngineEndpoint {
        let procs: [InspectedProcess]
        if let processes {
            procs = processes
        } else {
            procs = await janProcesses()
        }
        if !procs.isEmpty {
            let sockets = await inspector.listeningSockets(forPIDs: Set(procs.map(\.pid)))
            if let sock = sockets.first(where: { $0.port == 1337 }) ?? sockets.first {
                return EngineEndpoint(
                    host: sock.connectableHost,
                    port: sock.port,
                    basePath: "/v1",
                    apiProtocol: .openAI,
                    authScheme: .none
                )
            }
        }
        let port = readConfiguredAPIPort(dataDir: dataDir) ?? 1337
        return EngineEndpoint(
            host: "127.0.0.1",
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )
    }
}
