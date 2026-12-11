import Foundation
import SwitchboardCore

// MARK: - LM Studio Config & CLI Wire Schemas

/// Parsed `<LMS_HOME>/.internal/http-server-config.json` (user-facing OpenAI API server config).
/// NEVER read `<LMS_HOME>/.internal/http-server.json` (internal daemon RPC, e.g. :41343) as the API port!
public struct LMStudioHTTPServerConfig: Codable, Sendable, Equatable {
    public let autoStartOnLaunch: Bool?
    public let port: Int
    public let cors: Bool?
    public let networkInterface: String?
    public let justInTimeModelLoading: Bool?
}

/// Parsed `lms server status --json` (`{"running": false, "port": 1234}`).
public struct LMStudioServerStatusJSON: Codable, Sendable, Equatable {
    public let running: Bool
    public let port: Int?
}

/// Parsed `lms daemon status` plain-text output (`LM Studio v0.4.30+2 is running (PID: 53233)`).
public struct LMStudioDaemonStatus: Sendable, Equatable {
    public let running: Bool
    public let version: String?
    public let pid: Int32?

    public static func parse(_ text: String) -> LMStudioDaemonStatus {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let isRunning = lower.contains("is running") && !lower.contains("not running")

        var version: String?
        if let regex = try? NSRegularExpression(pattern: #"v([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?)"#),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            version = String(trimmed[range])
        }

        var pid: Int32?
        if let regex = try? NSRegularExpression(pattern: #"PID:\s*(\d+)"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            pid = Int32(trimmed[range])
        }

        return LMStudioDaemonStatus(running: isRunning, version: version, pid: pid)
    }
}

public struct LMStudioQuantization: Codable, Sendable, Equatable {
    public let name: String?
    public let bits: Int?
}

/// Item returned by `lms ls --json`.
public struct LMStudioModelItem: Codable, Sendable, Equatable {
    public let type: String?
    public let modelKey: String
    public let format: String?
    public let displayName: String?
    public let publisher: String?
    public let path: String?
    public let sizeBytes: UInt64?
    public let indexedModelIdentifier: String?
    public let deviceIdentifier: String?
    public let architecture: String?
    public let quantization: LMStudioQuantization?
    public let maxContextLength: Int?
}

/// Item returned by `lms ps --json`. Decoded defensively since fields vary across LM Studio versions.
public struct LMStudioLoadedModelItem: Codable, Sendable, Equatable {
    public let identifier: String?
    public let modelKey: String?
    public let path: String?
    public let sizeBytes: UInt64?
    public let contextLength: Int?
    public let type: String?
    public let format: String?
    public let status: String?
    public let ttl: Int?
    public let deviceIdentifier: String?
}

/// Tier 1 adapter for LM Studio (0.4.x+).
/// - Respects `~/.lmstudio-home-pointer`
/// - Explicitly distinguishes `daemonRunning` (`lms daemon status`) vs `apiServing` (`lms server status --json`)
/// - Reads user API port from `.internal/http-server-config.json` (NEVER `.internal/http-server.json`)
/// - Resolves relative model paths across `<LMS_HOME>/models/` and `<LMS_HOME>/.internal/bundled-models/`
/// - Uses non-interactive `lms load <key> -y` and `lms unload <id>` / `lms unload --all`
public struct LMStudioAdapter: EngineAdapter, Sendable {
    public let id: EngineID = .lmStudio
    public let displayName: String = "LM Studio"
    public let tier: EngineTier = .tier1
    public let kind: EngineKind = .llm
    public let defaultManagementMode: EngineManagementMode = .managed
    public let capabilities = EngineCapabilities(
        canStartStop: true,
        canLoadUnload: true,
        supportsStreaming: true,
        supportsEmbeddings: true,
        supportsOpenAIAPI: true,
        supportsAnthropicAPI: false,
        supportsTools: true,
        supportsVision: true,
        supportedFormats: [.gguf, .mlx]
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

    // MARK: - Home & Path Resolution

    /// Resolves `<LMS_HOME>` by reading `~/.lmstudio-home-pointer` first, falling back to `~/.lmstudio`.
    public func resolveHomeDirectory() -> String {
        let pointerFile = inspector.expandPath("~/.lmstudio-home-pointer")
        if let raw = try? String(contentsOfFile: pointerFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return inspector.expandPath(trimmed)
            }
        }
        return inspector.expandPath("~/.lmstudio")
    }

    /// Reads user-facing API config from `<LMS_HOME>/.internal/http-server-config.json`.
    /// Deliberately ignores `.internal/http-server.json` (which is the internal daemon IPC port).
    public func readUserAPIConfig(lmsHome: String) -> LMStudioHTTPServerConfig? {
        let configPath = ((lmsHome as NSString)
            .appendingPathComponent(".internal") as NSString)
            .appendingPathComponent("http-server-config.json")
        guard let data = FileManager.default.contents(atPath: configPath) else {
            return nil
        }
        return try? JSONDecoder().decode(LMStudioHTTPServerConfig.self, from: data)
    }

    /// Resolves a relative model path from `lms ls --json` across `<LMS_HOME>/models/` first,
    /// then `<LMS_HOME>/.internal/bundled-models/`.
    public static func resolveModelPath(
        relativePath: String,
        lmsHome: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> (absolutePath: String, isBundled: Bool)? {
        if relativePath.hasPrefix("/") {
            let isBundled = relativePath.contains("/.internal/bundled-models/")
            return (relativePath, isBundled)
        }
        let userPath = ((lmsHome as NSString)
            .appendingPathComponent("models") as NSString)
            .appendingPathComponent(relativePath)
        if fileExists(userPath) {
            return (userPath, false)
        }
        let bundledPath = (((lmsHome as NSString)
            .appendingPathComponent(".internal") as NSString)
            .appendingPathComponent("bundled-models") as NSString)
            .appendingPathComponent(relativePath)
        if fileExists(bundledPath) {
            return (bundledPath, true)
        }
        return nil
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let lmsHome = resolveHomeDirectory()
        let lmsBin = await findLMSBinary(lmsHome: lmsHome)
        let appBundle = findAppBundle(lmsHome: lmsHome)
        let fm = FileManager.default

        var dataDirs: [String] = []
        let userModelsDir = (lmsHome as NSString).appendingPathComponent("models")
        let bundledDir = ((lmsHome as NSString).appendingPathComponent(".internal") as NSString)
            .appendingPathComponent("bundled-models")
        if fm.fileExists(atPath: userModelsDir) { dataDirs.append(userModelsDir) }
        if fm.fileExists(atPath: bundledDir) { dataDirs.append(bundledDir) }
        if dataDirs.isEmpty && fm.fileExists(atPath: lmsHome) { dataDirs.append(lmsHome) }

        let installed = lmsBin != nil || appBundle != nil || fm.fileExists(atPath: lmsHome)
        let config = readUserAPIConfig(lmsHome: lmsHome)
        let host = normalizeBindHost(config?.networkInterface ?? "127.0.0.1")
        let port = config?.port ?? 1234

        var version: String?
        if let lmsBin,
           let out = try? await inspector.commandRunner.run(
               executable: lmsBin,
               arguments: ["daemon", "status"],
               timeoutSeconds: 5
           ) {
            let parsed = LMStudioDaemonStatus.parse(out.stdout + "\n" + out.stderr)
            version = parsed.version
        }
        if version == nil, let appBundle {
            version = inspector.appBundleVersion(at: appBundle)
        }

        let endpoint = EngineEndpoint(
            host: host,
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )

        var notes: [String] = ["LMS_HOME=\(lmsHome)"]
        if let config {
            notes.append("http-server-config port=\(config.port) bind=\(config.networkInterface ?? "127.0.0.1")")
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: lmsBin,
            appBundlePath: appBundle,
            dataDirectories: dataDirs,
            discoveredEndpoints: installed ? [endpoint] : [],
            managementMode: defaultManagementMode,
            notes: notes
        )
    }

    public func status() async -> EngineStatus {
        let lmsHome = resolveHomeDirectory()
        let lmsBin = await findLMSBinary(lmsHome: lmsHome)
        let appBundle = findAppBundle(lmsHome: lmsHome)
        let installed = lmsBin != nil || appBundle != nil || FileManager.default.fileExists(atPath: lmsHome)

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
                managementMode: defaultManagementMode
            )
        }

        let config = readUserAPIConfig(lmsHome: lmsHome)
        let host = normalizeBindHost(config?.networkInterface ?? "127.0.0.1")
        var port = config?.port ?? 1234

        var daemonRunning = false
        var apiServing = false
        var version: String?
        var pid: Int32?
        var loadedModels: [RunningModelInfo] = []

        if let lmsBin {
            if let daemonOut = try? await inspector.commandRunner.run(
                executable: lmsBin,
                arguments: ["daemon", "status"],
                timeoutSeconds: 5
            ) {
                let parsed = LMStudioDaemonStatus.parse(daemonOut.stdout + "\n" + daemonOut.stderr)
                daemonRunning = parsed.running
                version = parsed.version
                pid = parsed.pid
            }

            if let serverOut = try? await inspector.commandRunner.run(
                executable: lmsBin,
                arguments: ["server", "status", "--json"],
                timeoutSeconds: 5
            ),
            let data = serverOut.stdout.data(using: .utf8),
            let serverStatus = try? JSONDecoder().decode(LMStudioServerStatusJSON.self, from: data) {
                apiServing = serverStatus.running
                if let reportedPort = serverStatus.port, reportedPort > 0 {
                    port = reportedPort
                }
            }

            if daemonRunning || apiServing {
                loadedModels = await fetchLoadedModels(lmsBin: lmsBin)
            }
        }

        if version == nil, let appBundle {
            version = inspector.appBundleVersion(at: appBundle)
        }

        // Cross-check process table if CLI did not report daemon status
        if !daemonRunning {
            let procs = await inspector.listProcesses()
            if let lmProc = procs.first(where: {
                $0.commandLine.contains("LM Studio.app") || $0.commandLine.contains("llmster")
            }) {
                daemonRunning = true
                pid = pid ?? lmProc.pid
            }
        }

        let state: EngineRunState
        if apiServing {
            state = .running
        } else if daemonRunning {
            state = .daemonOnly
        } else {
            state = .stopped
        }

        let endpoint = EngineEndpoint(
            host: host,
            port: port,
            basePath: "/v1",
            apiProtocol: .openAI,
            authScheme: .none
        )

        let totalLoadedBytes = loadedModels.compactMap(\.sizeBytes).reduce(0, +)

        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: version,
            daemonRunning: daemonRunning,
            apiServing: apiServing,
            state: state,
            endpoint: endpoint,
            pid: pid,
            loadedModels: loadedModels,
            memoryUsageBytes: totalLoadedBytes > 0 ? totalLoadedBytes : nil,
            managementMode: defaultManagementMode
        )
    }

    public func start() async throws {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            throw SwitchboardError.engineNotInstalled(id)
        }

        let current = await status()
        if current.apiServing {
            return
        }

        if !current.daemonRunning {
            let upOut = try await inspector.commandRunner.run(
                executable: lmsBin,
                arguments: ["daemon", "up"],
                timeoutSeconds: 30
            )
            if !upOut.succeeded {
                throw SwitchboardError.commandFailed(
                    executable: lmsBin,
                    exitCode: upOut.exitCode,
                    stderr: upOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }

        var args = ["server", "start"]
        if let config = readUserAPIConfig(lmsHome: lmsHome) {
            args.append(contentsOf: ["--port", String(config.port)])
            if let iface = config.networkInterface, !iface.isEmpty {
                args.append(contentsOf: ["--bind", iface])
            }
        }
        let startOut = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: args,
            timeoutSeconds: 30
        )
        if !startOut.succeeded {
            throw SwitchboardError.commandFailed(
                executable: lmsBin,
                exitCode: startOut.exitCode,
                stderr: startOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    public func stop() async throws {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        let out = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: ["server", "stop"],
            timeoutSeconds: 20
        )
        if !out.succeeded {
            throw SwitchboardError.commandFailed(
                executable: lmsBin,
                exitCode: out.exitCode,
                stderr: out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        // Always pass `-y` so `lms load` never blocks on TTY confirmation!
        var args = ["load", model.engineModelID, "-y"]
        if let ctx = options.contextLength {
            args.append(contentsOf: ["-c", String(ctx)])
        }
        if let gpuLayers = options.gpuLayers {
            if gpuLayers <= 0 {
                args.append(contentsOf: ["--gpu", "off"])
            } else {
                args.append(contentsOf: ["--gpu", "max"])
            }
        }
        if let ttl = options.keepAliveSeconds, ttl > 0 {
            args.append(contentsOf: ["--ttl", String(ttl)])
        }
        let out = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: args,
            timeoutSeconds: 180
        )
        if !out.succeeded {
            throw SwitchboardError.commandFailed(
                executable: lmsBin,
                exitCode: out.exitCode,
                stderr: out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    public func unload(model: ModelRef) async throws {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        let identifier = model.engineModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            throw SwitchboardError.modelNotFound(model.engineModelID)
        }
        let out = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: ["unload", identifier],
            timeoutSeconds: 30
        )
        if !out.succeeded {
            throw SwitchboardError.commandFailed(
                executable: lmsBin,
                exitCode: out.exitCode,
                stderr: out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// Unloads all resident LM Studio models non-interactively via `lms unload --all`.
    public func unloadAll() async throws {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            throw SwitchboardError.engineNotInstalled(id)
        }
        let out = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: ["unload", "--all"],
            timeoutSeconds: 30
        )
        if !out.succeeded {
            throw SwitchboardError.commandFailed(
                executable: lmsBin,
                exitCode: out.exitCode,
                stderr: out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    public func listModels() async throws -> [ModelRef] {
        let lmsHome = resolveHomeDirectory()
        guard let lmsBin = await findLMSBinary(lmsHome: lmsHome) else {
            return []
        }

        let lsOut = try await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: ["ls", "--json"],
            timeoutSeconds: 15
        )
        guard lsOut.succeeded, let data = lsOut.stdout.data(using: .utf8) else {
            return []
        }

        let loaded = await fetchLoadedModels(lmsBin: lmsBin)
        let loadedKeys = Set(loaded.map(\.modelID))

        return try Self.parseModels(
            from: data,
            lmsHome: lmsHome,
            loadedIdentifiers: loadedKeys
        )
    }

    // MARK: - Pure Parsers (Unit-Testable)

    public static func parseModels(
        from data: Data,
        lmsHome: String,
        loadedIdentifiers: Set<String> = [],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws -> [ModelRef] {
        let items = try JSONDecoder().decode([LMStudioModelItem].self, from: data)
        return items.map { item in
            let format: ModelFormat
            switch item.format?.lowercased() {
            case "gguf": format = .gguf
            case "mlx": format = .mlx
            case "safetensors": format = .safetensors
            default: format = .unknown
            }

            let resolved = item.path.flatMap {
                resolveModelPath(relativePath: $0, lmsHome: lmsHome, fileExists: fileExists)
            }
            let isBundled = resolved?.isBundled ?? false

            let cloneability: Cloneability
            if isBundled {
                cloneability = .nonCloneableProtected(
                    reason: "LM Studio bundled model under .internal/bundled-models/ is protected."
                )
            } else if format == .gguf {
                cloneability = .cloneable
            } else if format == .mlx || format == .safetensors {
                cloneability = .nonCloneableMultiFile(
                    reason: "Multi-file MLX/safetensors directory is not single-file cloneable."
                )
            } else {
                cloneability = .nonCloneableEngineInternal(reason: "Unsupported LM Studio model format.")
            }

            var tags: [String] = []
            if let type = item.type, !type.isEmpty { tags.append(type) }
            if let arch = item.architecture, !arch.isEmpty { tags.append("arch:\(arch)") }
            if let publisher = item.publisher, !publisher.isEmpty { tags.append("publisher:\(publisher)") }
            if isBundled { tags.append("bundled") }

            let isLoaded = loadedIdentifiers.contains(item.modelKey)
                || (item.indexedModelIdentifier.map { loadedIdentifiers.contains($0) } ?? false)

            return ModelRef(
                engineID: .lmStudio,
                engineModelID: item.modelKey,
                displayName: item.displayName ?? item.modelKey,
                format: format,
                sizeBytes: item.sizeBytes ?? 0,
                quantization: item.quantization?.name,
                contextLength: item.maxContextLength,
                primaryPath: resolved?.absolutePath,
                cloneability: cloneability,
                isBundled: isBundled,
                isLoaded: isLoaded,
                tags: tags.sorted()
            )
        }.sorted { $0.engineModelID < $1.engineModelID }
    }

    public static func parseLoadedModels(from data: Data) throws -> [RunningModelInfo] {
        let items = try JSONDecoder().decode([LMStudioLoadedModelItem].self, from: data)
        return items.compactMap { item in
            guard let modelID = item.identifier ?? item.modelKey, !modelID.isEmpty else {
                return nil
            }
            let format: ModelFormat?
            switch item.format?.lowercased() {
            case "gguf": format = .gguf
            case "mlx": format = .mlx
            default: format = nil
            }
            return RunningModelInfo(
                engineID: .lmStudio,
                modelID: modelID,
                sizeBytes: item.sizeBytes,
                contextLength: item.contextLength,
                format: format,
                canUnload: true
            )
        }
    }

    // MARK: - Private Helpers

    private func findLMSBinary(lmsHome: String) async -> String? {
        let binDir = (lmsHome as NSString).appendingPathComponent("bin")
        return await inspector.findExecutable(named: ["lms"], extraSearchDirectories: [binDir])
    }

    private func findAppBundle(lmsHome: String) -> String? {
        let installLocPath = ((lmsHome as NSString)
            .appendingPathComponent(".internal") as NSString)
            .appendingPathComponent("app-install-location.json")
        var additional: [String] = []
        if let data = FileManager.default.contents(atPath: installLocPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = obj["path"] as? String {
            // path may point to .../LM Studio.app/Contents/MacOS/LM Studio or .../LM Studio.app
            if let range = path.range(of: ".app") {
                additional.append(String(path[..<range.upperBound]))
            }
        }
        return inspector.findAppBundle(named: "LM Studio", additionalPaths: additional)
    }

    private func fetchLoadedModels(lmsBin: String) async -> [RunningModelInfo] {
        guard let psOut = try? await inspector.commandRunner.run(
            executable: lmsBin,
            arguments: ["ps", "--json"],
            timeoutSeconds: 10
        ),
        psOut.succeeded,
        let data = psOut.stdout.data(using: .utf8),
        let parsed = try? Self.parseLoadedModels(from: data) else {
            return []
        }
        return parsed
    }

    private func normalizeBindHost(_ host: String) -> String {
        switch host.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "", "0.0.0.0", "*", "::": return "127.0.0.1"
        default: return host
        }
    }
}
