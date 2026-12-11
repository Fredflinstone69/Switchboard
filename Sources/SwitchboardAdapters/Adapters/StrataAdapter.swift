import Foundation
import SwitchboardCore

// MARK: - Strata 4-Root Config & Wire Schemas

/// `~/.local/share/strata/app-settings.json` (and `~/.config/strata/settings.json`).
public struct StrataAppSettings: Codable, Sendable, Equatable {
    public let dataDir: String?
    public let dataDirAt: Double?
    public let installs: [String]?

    enum CodingKeys: String, CodingKey {
        case dataDir = "data_dir"
        case dataDirAt = "data_dir_at"
        case installs
    }
}

/// `~/.local/share/strata/shell-prefs.json`.
/// `port == 0` means auto (bind `47831` first, then dynamic free port if busy).
public struct StrataShellPrefs: Codable, Sendable, Equatable {
    public let port: Int
    public let tray: Bool?
    public let language: String?
}

/// `~/.strata/data/native-host.json`.
public struct StrataNativeHostConfig: Codable, Sendable, Equatable {
    public struct LastLoaded: Codable, Sendable, Equatable {
        public let model: String?
        public let vision: String?
    }

    public let repo: String?
    public let lastLoaded: LastLoaded?
    public let ramReserveGiB: Int?
    public let modelPort: Int?
}

/// `~/.strata/data/native-benchmark.json`.
public struct StrataBenchmarkSummary: Codable, Sendable, Equatable {
    public let summary: String?
    public let at: String?
    public let model: String
    public let durationMs: Int?
    public let tokensIn: Int?
    public let tokensOut: Int?
    public let outputTps: Double
    public let promptTps: Double?
    public let source: String?
    public let settings: String?
}

/// Per-model instance descriptor stored in `~/.strata/data/native-instances/<uuid>.json`.
/// Note: `apiKey` is read strictly in memory for `Authorization: Bearer` headers and NEVER logged or exported.
public struct StrataNativeInstanceRecord: Codable, Sendable, Equatable {
    public let id: String?
    public let profile: String?
    public let model: String?
    public let modelId: String?
    public let host: String?
    public let port: Int?
    public let pid: Int32?
    public let apiKey: String?

    enum CodingKeys: String, CodingKey {
        case id
        case profile
        case model
        case modelId = "model_id"
        case host
        case port
        case pid
        case apiKey = "api_key"
    }

    public var resolvedModelID: String? {
        modelId ?? model
    }
}

/// Health payload returned by direct `control/serve/server.py` (`GET /health`).
public struct StrataDirectHealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let maxContext: Int?
    public let model: String?
    public let family: String?
    public let images: Bool?
    public let apiKey: Bool?
    public let loaded: Bool?
    public let service: String?

    enum CodingKeys: String, CodingKey {
        case status
        case maxContext = "max_context"
        case model
        case family
        case images
        case apiKey = "api_key"
        case loaded
        case service
    }
}

/// Resolved 4-root layout for Strata.
public struct StrataLayout: Sendable, Equatable {
    public let appBundlePath: String?
    public let componentsRoot: String
    public let stateHome: String
    public let dataDirectory: String
    public let modelsDirectory: String
    public let packsDirectory: String
    public let dflash2Directory: String
    public let instancesDirectory: String
    public let controlCLIPath: String?
    public let preferredDesktopPort: Int
}

/// Tier 1 adapter for Strata (0.2.x+).
/// - Resolves the 4-root filesystem layout (`Strata.app`, `~/.local/share/strata`, `~/.strata`, `data_dir` -> `~/Documents/Strata`)
/// - Syncs `data_dir` using newest `data_dir_at` across `~/.local/share/strata/app-settings.json` and `~/.config/strata/settings.json`
/// - Detects Desktop Host (`47831` / dynamic) and per-model `control/serve/server.py` instances (`18500–18520` with Bearer auth)
/// - Exposes OpenAI + Anthropic capabilities and parses `native-benchmark.json`
public struct StrataAdapter: EngineAdapter, Sendable {
    public typealias DaemonSpawner = @Sendable (_ executable: String, _ arguments: [String]) throws -> Void

    public let id: EngineID = .strata
    public let displayName: String = "Strata"
    public let tier: EngineTier = .tier1
    public let kind: EngineKind = .llm
    public let defaultManagementMode: EngineManagementMode = .managed
    public let capabilities = EngineCapabilities(
        canStartStop: true,
        canLoadUnload: true,
        supportsStreaming: true,
        supportsEmbeddings: false,
        supportsOpenAIAPI: true,
        supportsAnthropicAPI: true,
        supportsTools: true,
        supportsVision: true,
        supportedFormats: [.gguf, .strataPack]
    )

    private let inspector: ProcessInspector
    private let httpClient: any AdapterHTTPClientProtocol
    private let spawnDaemon: DaemonSpawner

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        spawnDaemon: DaemonSpawner? = nil
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment
        )
        self.httpClient = httpClient
        self.spawnDaemon = spawnDaemon ?? Self.defaultSpawnDaemon
    }

    // MARK: - 4-Root Resolution

    public func resolveLayout() -> StrataLayout {
        let fm = FileManager.default
        let appBundle = inspector.findAppBundle(named: "Strata")

        // Root 2: ~/.local/share/strata (or STRATA_COMPONENTS_DIR's parent)
        let componentsRoot: String
        if let compEnv = inspector.env("STRATA_COMPONENTS_DIR") {
            let expanded = inspector.expandPath(compEnv)
            componentsRoot = (expanded as NSString).deletingLastPathComponent
        } else {
            componentsRoot = inspector.expandPath("~/.local/share/strata")
        }

        // Root 3: STRATA_HOME or ~/.strata
        let stateHome = inspector.env("STRATA_HOME").map { inspector.expandPath($0) }
            ?? inspector.expandPath("~/.strata")

        // Root 4: data_dir resolution (newest data_dir_at between app-settings.json & XDG settings.json)
        let appSettingsPath = (componentsRoot as NSString).appendingPathComponent("app-settings.json")
        let xdgConfigBase = inspector.env("XDG_CONFIG_HOME").map { inspector.expandPath($0) }
            ?? inspector.expandPath("~/.config")
        let cliSettingsPath = ((xdgConfigBase as NSString).appendingPathComponent("strata") as NSString)
            .appendingPathComponent("settings.json")

        let appSettings = Self.decodeJSON(StrataAppSettings.self, at: appSettingsPath)
        let cliSettings = Self.decodeJSON(StrataAppSettings.self, at: cliSettingsPath)

        var chosenDataDir: String?
        switch (appSettings?.dataDir, cliSettings?.dataDir) {
        case (let appDir?, let cliDir?):
            let appAt = appSettings?.dataDirAt ?? 0
            let cliAt = cliSettings?.dataDirAt ?? 0
            chosenDataDir = cliAt > appAt ? cliDir : appDir
        case (let appDir?, nil):
            chosenDataDir = appDir
        case (nil, let cliDir?):
            chosenDataDir = cliDir
        case (nil, nil):
            chosenDataDir = nil
        }

        // Fallback to state.json modelsDir -> legacy ~/.strata/models -> ~/Documents/Strata
        let stateDataDir = (stateHome as NSString).appendingPathComponent("data")
        let resolvedDataDir: String
        let resolvedModelsDir: String

        if let dir = chosenDataDir, !dir.isEmpty {
            resolvedDataDir = inspector.expandPath(dir)
            let upper = (resolvedDataDir as NSString).appendingPathComponent("Models")
            let lower = (resolvedDataDir as NSString).appendingPathComponent("models")
            resolvedModelsDir = fm.fileExists(atPath: upper) ? upper : (fm.fileExists(atPath: lower) ? lower : upper)
        } else if let stateModels = Self.readStateModelsDir(at: (stateDataDir as NSString).appendingPathComponent("state.json")) {
            resolvedModelsDir = inspector.expandPath(stateModels)
            resolvedDataDir = (resolvedModelsDir as NSString).deletingLastPathComponent
        } else {
            let legacyModels = (stateHome as NSString).appendingPathComponent("models")
            if Self.directoryContainsWeights(legacyModels) {
                resolvedModelsDir = legacyModels
                resolvedDataDir = stateHome
            } else {
                resolvedDataDir = inspector.expandPath("~/Documents/Strata")
                resolvedModelsDir = (resolvedDataDir as NSString).appendingPathComponent("Models")
            }
        }

        let packsDir = (resolvedDataDir as NSString).appendingPathComponent("packs")
        let dflash2Dir = (resolvedDataDir as NSString).appendingPathComponent("dflash2")
        let instancesDir = (stateDataDir as NSString).appendingPathComponent("native-instances")

        // Preferred desktop port from shell-prefs.json (0 -> 47831 default)
        let shellPrefsPath = (componentsRoot as NSString).appendingPathComponent("shell-prefs.json")
        let shellPrefs = Self.decodeJSON(StrataShellPrefs.self, at: shellPrefsPath)
        let preferredDesktopPort: Int
        if let configuredPort = shellPrefs?.port, configuredPort >= 1024, configuredPort <= 65535 {
            preferredDesktopPort = configuredPort
        } else if let envPort = inspector.env("STRATA_PORT"), let parsed = Int(envPort), parsed > 0 {
            preferredDesktopPort = parsed
        } else {
            preferredDesktopPort = 47831
        }

        // Bundled Python control CLI inside Strata.app
        var controlCLI: String?
        if let appBundle {
            let bundledCLI = (appBundle as NSString).appendingPathComponent("Contents/Resources/control/bin/strata")
            if fm.isExecutableFile(atPath: bundledCLI) {
                controlCLI = bundledCLI
            }
        }

        return StrataLayout(
            appBundlePath: appBundle,
            componentsRoot: componentsRoot,
            stateHome: stateHome,
            dataDirectory: resolvedDataDir,
            modelsDirectory: resolvedModelsDir,
            packsDirectory: packsDir,
            dflash2Directory: dflash2Dir,
            instancesDirectory: instancesDir,
            controlCLIPath: controlCLI,
            preferredDesktopPort: preferredDesktopPort
        )
    }

    /// Reads `~/.strata/data/native-host.json`.
    public func readNativeHostConfig() -> StrataNativeHostConfig? {
        let layout = resolveLayout()
        let path = ((layout.stateHome as NSString).appendingPathComponent("data") as NSString)
            .appendingPathComponent("native-host.json")
        return Self.decodeJSON(StrataNativeHostConfig.self, at: path)
    }

    /// Reads `~/.strata/data/native-benchmark.json`.
    public func readLatestBenchmark() -> StrataBenchmarkSummary? {
        let layout = resolveLayout()
        let path = ((layout.stateHome as NSString).appendingPathComponent("data") as NSString)
            .appendingPathComponent("native-benchmark.json")
        return Self.decodeJSON(StrataBenchmarkSummary.self, at: path)
    }

    /// Reads all instance JSON descriptors from `~/.strata/data/native-instances/`.
    public func readNativeInstances() -> [(filePath: String, record: StrataNativeInstanceRecord)] {
        let layout = resolveLayout()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: layout.instancesDirectory) else {
            return []
        }
        var results: [(String, StrataNativeInstanceRecord)] = []
        for entry in entries.sorted() where entry.hasSuffix(".json") {
            let full = (layout.instancesDirectory as NSString).appendingPathComponent(entry)
            if let record = Self.decodeJSON(StrataNativeInstanceRecord.self, at: full) {
                results.append((full, record))
            }
        }
        return results
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let layout = resolveLayout()
        let fm = FileManager.default
        let cliBinary = await inspector.findExecutable(named: ["strata"]) ?? layout.controlCLIPath

        let installed = layout.appBundlePath != nil
            || cliBinary != nil
            || fm.fileExists(atPath: layout.componentsRoot)
            || fm.fileExists(atPath: layout.stateHome)

        var dataDirs: [String] = []
        for candidate in [layout.modelsDirectory, layout.packsDirectory, layout.dflash2Directory] {
            if fm.fileExists(atPath: candidate) {
                dataDirs.append(candidate)
            }
        }
        if dataDirs.isEmpty && fm.fileExists(atPath: layout.dataDirectory) {
            dataDirs.append(layout.dataDirectory)
        }

        let version = layout.appBundlePath.flatMap { inspector.appBundleVersion(at: $0) }
        let endpoints = await discoverEndpoints(layout: layout)

        var notes: [String] = [
            "data_dir=\(layout.dataDirectory)",
            "desktop_port=\(layout.preferredDesktopPort)",
        ]
        if let bench = readLatestBenchmark() {
            notes.append("last_benchmark=\(bench.model) @ \(bench.outputTps) tok/s")
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: cliBinary,
            appBundlePath: layout.appBundlePath,
            dataDirectories: dataDirs,
            discoveredEndpoints: installed ? endpoints : [],
            managementMode: defaultManagementMode,
            notes: notes
        )
    }

    public func status() async -> EngineStatus {
        let layout = resolveLayout()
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

        let processes = await inspector.listProcesses()
        let strataProcs = processes.filter { proc in
            proc.commandLine.contains("Strata.app")
                || proc.commandLine.contains("host/server/index.mjs")
                || proc.commandLine.contains("serve/server.py")
                || proc.commandLine.contains("--engine strata")
                || proc.executableName == "strata"
        }
        let pids = Set(strataProcs.map(\.pid))
        let sockets = await inspector.listeningSockets(forPIDs: pids)

        // Probe desktop host (discovered via lsof or preferredDesktopPort)
        let hostBind = inspector.env("STRATA_BIND") ?? "127.0.0.1"
        let hostSocket = sockets.first(where: { $0.port == layout.preferredDesktopPort })
            ?? sockets.first(where: { !(18500...18520).contains($0.port) && $0.port != 8095 })
        let desktopPort = hostSocket?.port ?? layout.preferredDesktopPort
        let desktopEndpoint = EngineEndpoint(
            host: hostSocket?.connectableHost ?? hostBind,
            port: desktopPort,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )

        let desktopReachable = await probeDesktopHost(host: desktopEndpoint.host, port: desktopEndpoint.port)

        // Probe per-model serve/server.py instances (18500-18520 + native-instances/*.json)
        let instanceRecords = readNativeInstances()
        var loadedModels: [RunningModelInfo] = []
        var activeInstanceEndpoint: EngineEndpoint?

        for (filePath, record) in instanceRecords {
            guard let port = record.port else { continue }
            let host = record.host ?? "127.0.0.1"
            if let health = await probeDirectInstance(host: host, port: port, apiKey: record.apiKey) {
                let modelID = health.model ?? record.resolvedModelID ?? "strata-model"
                if health.loaded ?? true {
                    loadedModels.append(RunningModelInfo(
                        engineID: id,
                        modelID: modelID,
                        contextLength: health.maxContext,
                        format: .strataPack,
                        canUnload: true
                    ))
                }
                if activeInstanceEndpoint == nil {
                    activeInstanceEndpoint = EngineEndpoint(
                        host: host,
                        port: port,
                        basePath: "/v1",
                        apiProtocol: .openAI,
                        authScheme: (record.apiKey?.isEmpty == false) ? .bearerHeader : .none,
                        // Store ONLY file path hint — NEVER the secret key itself!
                        authSecretSourceHint: (record.apiKey?.isEmpty == false) ? filePath : nil
                    )
                }
            }
        }

        // Also check any listening serve/server.py sockets in 18500..18520 not recorded in native-instances
        let knownPorts = Set(instanceRecords.compactMap(\.record.port))
        for sock in sockets where ((18500...18520).contains(sock.port) || sock.port == 8095) && !knownPorts.contains(sock.port) {
            if let health = await probeDirectInstance(host: sock.connectableHost, port: sock.port, apiKey: nil) {
                let modelID = health.model ?? "strata-\(sock.port)"
                if health.loaded ?? true {
                    loadedModels.append(RunningModelInfo(
                        engineID: id,
                        modelID: modelID,
                        contextLength: health.maxContext,
                        format: .strataPack,
                        canUnload: true
                    ))
                }
                if activeInstanceEndpoint == nil {
                    activeInstanceEndpoint = EngineEndpoint(
                        host: sock.connectableHost,
                        port: sock.port,
                        basePath: "/v1",
                        apiProtocol: .openAI,
                        authScheme: .none
                    )
                }
            }
        }

        let apiServing = desktopReachable || activeInstanceEndpoint != nil
        let daemonRunning = !strataProcs.isEmpty || apiServing
        let state: EngineRunState = apiServing ? .running : (daemonRunning ? .daemonOnly : .stopped)
        let primaryEndpoint = desktopReachable ? desktopEndpoint : (activeInstanceEndpoint ?? desktopEndpoint)
        let rss = strataProcs.reduce(UInt64(0)) { $0 &+ $1.rssBytes }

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
            endpoint: primaryEndpoint,
            pid: hostSocket?.pid ?? strataProcs.first?.pid,
            loadedModels: loadedModels,
            memoryUsageBytes: rss > 0 ? rss : nil,
            managementMode: defaultManagementMode
        )
    }

    public func start() async throws {
        let current = await status()
        if current.apiServing {
            return
        }
        let layout = resolveLayout()
        if let appBundle = layout.appBundlePath {
            let out = try await inspector.commandRunner.run(
                executable: "/usr/bin/open",
                arguments: ["-a", appBundle],
                timeoutSeconds: 15
            )
            if !out.succeeded {
                throw SwitchboardError.commandFailed(
                    executable: "/usr/bin/open",
                    exitCode: out.exitCode,
                    stderr: out.stderr
                )
            }
            return
        }
        if let cli = await inspector.findExecutable(named: ["strata"]) ?? layout.controlCLIPath {
            try spawnDaemon(cli, ["serve", "--port", String(layout.preferredDesktopPort)])
            return
        }
        throw SwitchboardError.engineNotInstalled(id)
    }

    public func stop() async throws {
        let layout = resolveLayout()
        let instances = readNativeInstances()
        let cli = await inspector.findExecutable(named: ["strata"]) ?? layout.controlCLIPath

        // Gracefully stop managed Control profiles first
        if let cli {
            for (_, rec) in instances {
                if let profile = rec.profile, !profile.isEmpty {
                    _ = try? await inspector.commandRunner.run(
                        executable: cli,
                        arguments: ["runtime", "stop", "--profile", profile, "--wait", "30", "--output", "json"],
                        timeoutSeconds: 35
                    )
                }
            }
        }

        let processes = await inspector.listProcesses()
        let strataProcs = processes.filter { proc in
            proc.commandLine.contains("Strata.app")
                || proc.commandLine.contains("host/server/index.mjs")
                || proc.commandLine.contains("serve/server.py")
        }
        for proc in strataProcs {
            try await inspector.terminateProcess(pid: proc.pid)
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        let layout = resolveLayout()
        let host = inspector.env("STRATA_BIND") ?? "127.0.0.1"
        if await probeDesktopHost(host: host, port: layout.preferredDesktopPort),
           let url = URL(string: "http://\(host):\(layout.preferredDesktopPort)/api/native/operations") {
            struct OpPayload: Encodable {
                let kind: String
                let args: [String: String]
            }
            var args = ["model": model.engineModelID]
            if let ctx = options.contextLength {
                args["context_length"] = String(ctx)
            }
            let resp = try await httpClient.postJSON(
                url: url,
                body: OpPayload(kind: "load", args: args),
                timeoutSeconds: 30
            )
            guard resp.isSuccess else {
                throw SwitchboardError.upstreamError(engineID: id, statusCode: resp.statusCode, message: resp.bodyString)
            }
            return
        }

        // Fallback to direct serve/server.py /v1/load if an instance is running
        for (_, rec) in readNativeInstances() {
            guard let port = rec.port else { continue }
            let instHost = rec.host ?? "127.0.0.1"
            if let url = URL(string: "http://\(instHost):\(port)/v1/load") {
                var headers: [String: String] = [:]
                if let key = rec.apiKey, !key.isEmpty {
                    headers["Authorization"] = "Bearer \(key)"
                }
                let resp = try await httpClient.send(
                    method: "POST",
                    url: url,
                    headers: headers,
                    body: Data("{}".utf8),
                    timeoutSeconds: 60
                )
                if resp.isSuccess { return }
            }
        }

        throw SwitchboardError.engineNotRunning(id)
    }

    public func unload(model: ModelRef) async throws {
        let layout = resolveLayout()
        let instances = readNativeInstances()
        let matching = instances.filter { _, rec in
            rec.resolvedModelID == model.engineModelID || rec.id == model.engineModelID
        }
        let targets = matching.isEmpty ? instances : matching

        let cli = await inspector.findExecutable(named: ["strata"]) ?? layout.controlCLIPath
        for (_, rec) in targets {
            // Try direct serve/server.py /v1/unload first (releases VRAM in-process)
            if let port = rec.port,
               let url = URL(string: "http://\(rec.host ?? "127.0.0.1"):\(port)/v1/unload") {
                var headers: [String: String] = [:]
                if let key = rec.apiKey, !key.isEmpty {
                    headers["Authorization"] = "Bearer \(key)"
                }
                if let resp = try? await httpClient.send(
                    method: "POST",
                    url: url,
                    headers: headers,
                    body: Data("{}".utf8),
                    timeoutSeconds: 30
                ), resp.isSuccess {
                    continue
                }
            }
            // Fallback to Control profile stop
            if let cli, let profile = rec.profile, !profile.isEmpty {
                _ = try await inspector.commandRunner.run(
                    executable: cli,
                    arguments: ["runtime", "stop", "--profile", profile, "--wait", "120", "--output", "json"],
                    timeoutSeconds: 125
                )
            }
        }
    }

    public func listModels() async throws -> [ModelRef] {
        let layout = resolveLayout()
        let currentStatus = await status()
        let loadedIDs = Set(currentStatus.loadedModels.map(\.modelID))

        var modelsByID: [String: ModelRef] = [:]

        // 1. Scan Models/, packs/, dflash2/ on disk (ignoring .part / .partial / .part.src / .part.chunks)
        for ref in Self.scanLocalModels(layout: layout, loadedIDs: loadedIDs) {
            modelsByID[ref.engineModelID] = ref
        }

        // 2. Merge any live models reported by running OpenAI /v1/models endpoint
        if currentStatus.apiServing, let endpoint = currentStatus.endpoint, let baseURL = endpoint.baseURL {
            var headers: [String: String] = [:]
            if let hint = endpoint.authSecretSourceHint,
               let record = Self.decodeJSON(StrataNativeInstanceRecord.self, at: hint),
               let key = record.apiKey, !key.isEmpty {
                headers["Authorization"] = "Bearer \(key)"
            }
            let modelsURL = baseURL.appendingPathComponent("models")
            if let resp = try? await httpClient.get(url: modelsURL, headers: headers, timeoutSeconds: 4),
               resp.isSuccess,
               let list = try? JSONDecoder().decode(OpenAIModelListResponse.self, from: resp.body) {
                for item in list.data where modelsByID[item.id] == nil {
                    modelsByID[item.id] = ModelRef(
                        engineID: id,
                        engineModelID: item.id,
                        displayName: item.id,
                        format: .strataPack,
                        sizeBytes: 0,
                        cloneability: .nonCloneableEngineInternal(reason: "Strata runtime-reported model."),
                        isLoaded: loadedIDs.contains(item.id)
                    )
                }
            }
        }

        return modelsByID.values.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Pure Scanning & Parsing Helpers

    public static func isIncompleteDownload(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower.hasSuffix(".part")
            || lower.hasSuffix(".partial")
            || lower.hasSuffix(".part.src")
            || lower.hasSuffix(".part.chunks")
    }

    public static func scanLocalModels(layout: StrataLayout, loadedIDs: Set<String> = []) -> [ModelRef] {
        let fm = FileManager.default
        var results: [ModelRef] = []

        func scanDir(_ root: String, extraTag: String?) {
            guard fm.fileExists(atPath: root),
                  let enumerator = fm.enumerator(
                      at: URL(fileURLWithPath: root),
                      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                return
            }

            while let url = enumerator.nextObject() as? URL {
                let name = url.lastPathComponent
                if isIncompleteDownload(name) { continue }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true else {
                    continue
                }
                let ext = url.pathExtension.lowercased()
                guard ext == "gguf" || ext == "strata" || ext == "pack" else {
                    continue
                }
                // Skip standalone mmproj projectors as primary chat models (tagged separately)
                if name.lowercased().hasPrefix("mmproj-") {
                    continue
                }

                let size = UInt64(max(0, values.fileSize ?? 0))
                let modelID = url.deletingPathExtension().lastPathComponent
                let format: ModelFormat = (ext == "gguf") ? .gguf : .strataPack
                let cloneability: Cloneability = (ext == "gguf")
                    ? .cloneable
                    : .nonCloneableEngineInternal(reason: "Strata native .\(ext) format is Strata-specific.")

                var tags: [String] = []
                if let extraTag { tags.append(extraTag) }

                results.append(ModelRef(
                    engineID: .strata,
                    engineModelID: modelID,
                    displayName: modelID,
                    format: format,
                    sizeBytes: size,
                    primaryPath: url.path,
                    cloneability: cloneability,
                    isLoaded: loadedIDs.contains(modelID),
                    tags: tags
                ))
            }
        }

        scanDir(layout.modelsDirectory, extraTag: nil)
        scanDir(layout.packsDirectory, extraTag: "pack")
        scanDir(layout.dflash2Directory, extraTag: "dflash2")

        return results
    }

    // MARK: - Private Network & File Helpers

    private func discoverEndpoints(layout: StrataLayout) async -> [EngineEndpoint] {
        var endpoints: [EngineEndpoint] = [
            EngineEndpoint(
                host: inspector.env("STRATA_BIND") ?? "127.0.0.1",
                port: layout.preferredDesktopPort,
                basePath: "/v1",
                apiProtocol: .openAI,
                authScheme: .none
            )
        ]

        for (filePath, record) in readNativeInstances() {
            if let port = record.port {
                endpoints.append(EngineEndpoint(
                    host: record.host ?? "127.0.0.1",
                    port: port,
                    basePath: "/v1",
                    apiProtocol: .openAI,
                    authScheme: (record.apiKey?.isEmpty == false) ? .bearerHeader : .none,
                    authSecretSourceHint: (record.apiKey?.isEmpty == false) ? filePath : nil
                ))
            }
        }
        return endpoints
    }

    private func probeDesktopHost(host: String, port: Int) async -> Bool {
        guard let url = URL(string: "http://\(host):\(port)/api/native") else { return false }
        // Native Swift client omits Origin & Sec-Fetch-Site headers (accepted by Strata request-guard.mjs)
        guard let resp = try? await httpClient.get(url: url, headers: [:], timeoutSeconds: 2.0) else {
            return false
        }
        return resp.isSuccess
    }

    private func probeDirectInstance(host: String, port: Int, apiKey: String?) async -> StrataDirectHealthResponse? {
        guard let url = URL(string: "http://\(host):\(port)/health") else { return nil }
        var headers: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        guard let resp = try? await httpClient.get(url: url, headers: headers, timeoutSeconds: 2.0),
              resp.isSuccess,
              let decoded = try? JSONDecoder().decode(StrataDirectHealthResponse.self, from: resp.body) else {
            return nil
        }
        return decoded
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, at path: String) -> T? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func readStateModelsDir(at path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modelsDir = dict["modelsDir"] as? String,
              !modelsDir.isEmpty else {
            return nil
        }
        return modelsDir
    }

    private static func directoryContainsWeights(_ path: String) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return false
        }
        return items.contains { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".gguf") || lower.hasSuffix(".strata")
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

/// Shared OpenAI `/v1/models` response schema used across OpenAI-compatible adapters.
public struct OpenAIModelListResponse: Codable, Sendable, Equatable {
    public struct ModelItem: Codable, Sendable, Equatable {
        public struct RouterStatus: Codable, Sendable, Equatable {
            public let value: String?
        }

        public let id: String
        public let object: String?
        public let ownedBy: String?
        public let status: RouterStatus?

        enum CodingKeys: String, CodingKey {
            case id
            case object
            case ownedBy = "owned_by"
            case status
        }
    }

    public let object: String?
    public let data: [ModelItem]
}
