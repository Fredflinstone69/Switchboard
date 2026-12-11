import Foundation
import SwitchboardCore

// MARK: - Ollama Wire & Manifest Schemas

/// Flexible JSON value used to decode arbitrary keys in Ollama's `model_info` dictionary
/// (which mixes strings, ints, doubles, bools, and arrays like `recurrent_layers`).
public enum OllamaJSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([OllamaJSONValue])
    case object([String: OllamaJSONValue])
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([OllamaJSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: OllamaJSONValue].self) {
            self = .object(o)
        } else {
            self = .null
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

public struct OllamaVersionResponse: Codable, Sendable, Equatable {
    public let version: String
}

public struct OllamaTagDetails: Codable, Sendable, Equatable {
    public let parentModel: String?
    public let format: String?
    public let family: String?
    /// Explicitly optional/nullable: Ollama 0.40+ MLX models emit `"families": null` in `/api/tags`.
    public let families: [String]?
    public let parameterSize: String?
    public let quantizationLevel: String?
    /// Absent in `/api/tags` for MLX models; populated in `POST /api/show`.
    public let contextLength: Int?
    public let embeddingLength: Int?
    /// `"llamacpp"` or `"mlx"` in Ollama 0.40+ dual-runner builds.
    public let runner: String?

    enum CodingKeys: String, CodingKey {
        case parentModel = "parent_model"
        case format
        case family
        case families
        case parameterSize = "parameter_size"
        case quantizationLevel = "quantization_level"
        case contextLength = "context_length"
        case embeddingLength = "embedding_length"
        case runner
    }
}

public struct OllamaTagModel: Codable, Sendable, Equatable {
    public let name: String
    public let model: String?
    public let modifiedAt: String?
    public let size: UInt64
    public let digest: String
    public let details: OllamaTagDetails?
    public let capabilities: [String]?

    enum CodingKeys: String, CodingKey {
        case name
        case model
        case modifiedAt = "modified_at"
        case size
        case digest
        case details
        case capabilities
    }
}

public struct OllamaTagsResponse: Codable, Sendable, Equatable {
    public let models: [OllamaTagModel]
}

public struct OllamaPSModel: Codable, Sendable, Equatable {
    public let name: String
    public let model: String?
    public let size: UInt64?
    public let digest: String?
    public let details: OllamaTagDetails?
    public let expiresAt: String?
    public let sizeVRAM: UInt64?
    public let contextLength: Int?

    enum CodingKeys: String, CodingKey {
        case name
        case model
        case size
        case digest
        case details
        case expiresAt = "expires_at"
        case sizeVRAM = "size_vram"
        case contextLength = "context_length"
    }
}

public struct OllamaPSResponse: Codable, Sendable, Equatable {
    public let models: [OllamaPSModel]
}

public struct OllamaShowResponse: Codable, Sendable, Equatable {
    public let modelfile: String?
    public let parameters: String?
    public let template: String?
    public let renderer: String?
    public let parser: String?
    public let templateSource: String?
    public let details: OllamaTagDetails?
    public let modelInfo: [String: OllamaJSONValue]?
    public let capabilities: [String]?
    public let modifiedAt: String?
    public let servingContextLength: Int?

    enum CodingKeys: String, CodingKey {
        case modelfile
        case parameters
        case template
        case renderer
        case parser
        case templateSource = "template_source"
        case details
        case modelInfo = "model_info"
        case capabilities
        case modifiedAt = "modified_at"
        case servingContextLength = "serving_context_length"
    }

    /// Resolves effective context length from `serving_context_length`, `details.context_length`,
    /// or `<arch>.context_length` inside `model_info`.
    public var resolvedContextLength: Int? {
        if let serving = servingContextLength, serving > 0 {
            return serving
        }
        if let detailCtx = details?.contextLength, detailCtx > 0 {
            return detailCtx
        }
        if let modelInfo {
            if let arch = modelInfo["general.architecture"]?.stringValue,
               let archCtx = modelInfo["\(arch).context_length"]?.intValue, archCtx > 0 {
                return archCtx
            }
            for (key, value) in modelInfo where key.hasSuffix(".context_length") {
                if let ctx = value.intValue, ctx > 0 {
                    return ctx
                }
            }
        }
        return nil
    }

    /// Resolves parameter count in billions from `details.parameter_size` or `model_info["general.parameter_count"]`.
    public var resolvedParameterCountBillions: Double? {
        if let parsed = ProcessInspector.parseParameterCountBillions(details?.parameterSize) {
            return parsed
        }
        if let rawCount = modelInfo?["general.parameter_count"]?.doubleValue, rawCount > 0 {
            return rawCount / 1_000_000_000.0
        }
        return nil
    }
}

public struct OllamaManifestLayer: Codable, Sendable, Equatable {
    public let mediaType: String
    public let digest: String
    public let size: UInt64
    public let name: String?
    public let from: String?
}

public struct OllamaManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int?
    public let mediaType: String?
    public let layers: [OllamaManifestLayer]
    public let runner: String?
    public let format: String?

    /// Converts manifest digest (`sha256:<hex>`) into on-disk blob filename (`sha256-<hex>`).
    public static func blobFilename(forDigest digest: String) -> String {
        digest.replacingOccurrences(of: ":", with: "-")
    }

    /// Extracts the raw 64-char hex SHA-256 string from a `"sha256:<hex>"` digest.
    public static func rawSHA256(fromDigest digest: String) -> String {
        if digest.hasPrefix("sha256:") {
            return String(digest.dropFirst("sha256:".count))
        }
        if digest.hasPrefix("sha256-") {
            return String(digest.dropFirst("sha256-".count))
        }
        return digest
    }

    public struct Analysis: Sendable, Equatable {
        public let format: ModelFormat
        public let cloneability: Cloneability
        public let primaryBlobPath: String?
        public let primarySHA256: String?
        public let primaryWeightSizeBytes: UInt64
        public let hasVisionProjector: Bool
        public let tensorLayerCount: Int
    }

    /// Classifies an Ollama manifest according to the dual-runner storage contract:
    /// - Single-blob GGUF (`application/vnd.ollama.image.model`) -> `.gguf`, `.cloneable`
    /// - Multi-blob MLX (`application/vnd.ollama.image.tensor`) -> `.ollamaTensor`, `.nonCloneableEngineInternal`
    public func analyze(blobsDirectory: String?) -> Analysis {
        let tensorLayers = layers.filter { $0.mediaType == "application/vnd.ollama.image.tensor" }
        let isMLX = runner?.lowercased() == "mlx"
            || format?.lowercased() == "safetensors"
            || !tensorLayers.isEmpty

        if isMLX {
            let totalTensorSize = tensorLayers.reduce(0) { $0 &+ $1.size }
            return Analysis(
                format: .ollamaTensor,
                cloneability: .nonCloneableEngineInternal(
                    reason: "Ollama multi-blob MLX tensor format (application/vnd.ollama.image.tensor) cannot be zero-copy shared or deduplicated."
                ),
                primaryBlobPath: nil,
                primarySHA256: nil,
                primaryWeightSizeBytes: totalTensorSize,
                hasVisionProjector: false,
                tensorLayerCount: tensorLayers.count
            )
        }

        let modelLayer = layers.first { $0.mediaType == "application/vnd.ollama.image.model" }
        let hasProjector = layers.contains { $0.mediaType == "application/vnd.ollama.image.projector" }

        if let modelLayer {
            let blobPath = blobsDirectory.map {
                ($0 as NSString).appendingPathComponent(Self.blobFilename(forDigest: modelLayer.digest))
            }
            return Analysis(
                format: .gguf,
                cloneability: .cloneable,
                primaryBlobPath: blobPath,
                primarySHA256: Self.rawSHA256(fromDigest: modelLayer.digest),
                primaryWeightSizeBytes: modelLayer.size,
                hasVisionProjector: hasProjector,
                tensorLayerCount: 0
            )
        }

        return Analysis(
            format: .unknown,
            cloneability: .nonCloneableEngineInternal(reason: "Ollama manifest has no standalone GGUF weight blob."),
            primaryBlobPath: nil,
            primarySHA256: nil,
            primaryWeightSizeBytes: 0,
            hasVisionProjector: hasProjector,
            tensorLayerCount: 0
        )
    }

    /// Resolves a model tag like `qwen3.5:4b` or `robit/qwen4-35b-a3b-obliterated:56b`
    /// to its manifest path under `<modelsDir>/manifests/...`.
    public static func manifestPath(forModelName modelName: String, modelsDirectory: String) -> String {
        let parts = modelName.split(separator: ":", maxSplits: 1).map(String.init)
        let repoPart = parts[0]
        let tag = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "latest"

        let pathComponents = repoPart.split(separator: "/").map(String.init)
        let relativePath: String
        switch pathComponents.count {
        case 1:
            relativePath = "registry.ollama.ai/library/\(pathComponents[0])/\(tag)"
        case 2:
            relativePath = "registry.ollama.ai/\(pathComponents[0])/\(pathComponents[1])/\(tag)"
        default:
            relativePath = (pathComponents + [tag]).joined(separator: "/")
        }
        return ((modelsDirectory as NSString).appendingPathComponent("manifests") as NSString)
            .appendingPathComponent(relativePath)
    }
}

/// Thread-safe lazy cache for `POST /api/show` responses keyed by model digest.
private actor OllamaShowCache {
    private var cache: [String: OllamaShowResponse] = [:]

    func get(digest: String) -> OllamaShowResponse? {
        cache[digest]
    }

    func set(digest: String, response: OllamaShowResponse) {
        cache[digest] = response
    }
}

/// Tier 1 adapter for Ollama (supports dual-runner GGUF `llamacpp` and per-tensor `mlx` safetensors).
public struct OllamaAdapter: EngineAdapter, Sendable {
    public typealias DaemonSpawner = @Sendable (_ executable: String, _ arguments: [String]) throws -> Void

    public let id: EngineID = .ollama
    public let displayName: String = "Ollama"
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
        supportedFormats: [.gguf, .ollamaTensor]
    )

    private let inspector: ProcessInspector
    private let httpClient: any AdapterHTTPClientProtocol
    private let spawnDaemon: DaemonSpawner
    private let showCache = OllamaShowCache()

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

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: ["ollama"])
        let appBundle = inspector.findAppBundle(named: "Ollama")
        let modelsDir = resolveModelsDirectory()
        let baseDir = inspector.expandPath("~/.ollama")

        var dataDirs: [String] = []
        let fm = FileManager.default
        if fm.fileExists(atPath: modelsDir) {
            dataDirs.append(modelsDir)
        } else if fm.fileExists(atPath: baseDir) {
            dataDirs.append(baseDir)
        }

        let endpoint = await resolveEndpoint()
        let installed = binary != nil || appBundle != nil || fm.fileExists(atPath: modelsDir)

        var version: String?
        if let baseURL = endpoint.baseURL,
           let versionResp = await fetchVersion(baseURL: baseURL) {
            version = versionResp.version
        } else if let binary,
                  let out = try? await inspector.commandRunner.run(
                      executable: binary,
                      arguments: ["--version"],
                      timeoutSeconds: 3
                  ), out.succeeded {
            version = Self.parseCLIVersion(out.stdout + "\n" + out.stderr)
        } else if let appBundle {
            version = inspector.appBundleVersion(at: appBundle)
        }

        var notes: [String] = []
        if let hostEnv = inspector.env("OLLAMA_HOST") {
            notes.append("OLLAMA_HOST=\(hostEnv)")
        }
        if let modelsEnv = inspector.env("OLLAMA_MODELS") {
            notes.append("OLLAMA_MODELS=\(modelsEnv)")
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: binary,
            appBundlePath: appBundle,
            dataDirectories: dataDirs,
            discoveredEndpoints: installed ? [endpoint] : [],
            managementMode: defaultManagementMode,
            notes: notes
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

        let processes = await inspector.listProcesses()
        let ollamaProcs = processes.filter { proc in
            let name = proc.executableName
            return name == "ollama" || proc.commandLine.contains("Ollama.app/Contents/MacOS")
        }
        let pid = ollamaProcs.first(where: { $0.commandLine.contains("serve") })?.pid ?? ollamaProcs.first?.pid
        let rss = ollamaProcs.reduce(UInt64(0)) { $0 &+ $1.rssBytes }

        let endpoint = await resolveEndpoint(processes: ollamaProcs)
        guard let baseURL = endpoint.baseURL else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                version: detection.version,
                daemonRunning: !ollamaProcs.isEmpty,
                apiServing: false,
                state: ollamaProcs.isEmpty ? .stopped : .daemonOnly,
                pid: pid,
                memoryUsageBytes: rss > 0 ? rss : nil,
                managementMode: defaultManagementMode
            )
        }

        if let versionResp = await fetchVersion(baseURL: baseURL) {
            let loaded = await fetchLoadedModels(baseURL: baseURL)
            let totalVRAM = loaded.compactMap(\.vramBytes).reduce(0, +)
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: true,
                version: versionResp.version,
                daemonRunning: true,
                apiServing: true,
                state: .running,
                endpoint: endpoint,
                pid: pid,
                loadedModels: loaded,
                memoryUsageBytes: totalVRAM > 0 ? totalVRAM : (rss > 0 ? rss : nil),
                managementMode: defaultManagementMode
            )
        }

        let daemonAlive = !ollamaProcs.isEmpty
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: detection.version,
            daemonRunning: daemonAlive,
            apiServing: false,
            state: daemonAlive ? .daemonOnly : .stopped,
            endpoint: endpoint,
            pid: pid,
            memoryUsageBytes: rss > 0 ? rss : nil,
            managementMode: defaultManagementMode
        )
    }

    public func start() async throws {
        let current = await status()
        if current.apiServing {
            return
        }
        let detection = await detect()
        guard detection.installed else {
            throw SwitchboardError.engineNotInstalled(id)
        }

        if let binary = detection.executablePath {
            try spawnDaemon(binary, ["serve"])
        } else if let appBundle = detection.appBundlePath {
            _ = try await inspector.commandRunner.run(
                executable: "/usr/bin/open",
                arguments: ["-a", appBundle],
                timeoutSeconds: 10
            )
        } else {
            throw SwitchboardError.engineNotInstalled(id)
        }
    }

    public func stop() async throws {
        let processes = await inspector.listProcesses()
        let ollamaProcs = processes.filter { proc in
            proc.executableName == "ollama" || proc.commandLine.contains("Ollama.app/Contents/MacOS")
        }
        guard !ollamaProcs.isEmpty else {
            return
        }
        for proc in ollamaProcs {
            try await inspector.terminateProcess(pid: proc.pid)
        }
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        let endpoint = await resolveEndpoint()
        guard let baseURL = endpoint.baseURL else {
            throw SwitchboardError.engineNotRunning(id)
        }

        struct GenerateLoadPayload: Encodable {
            let model: String
            let prompt: String
            let stream: Bool
            let keep_alive: KeepAliveValue
            let options: [String: Int]?

            enum KeepAliveValue: Encodable {
                case seconds(Int)
                case string(String)

                func encode(to encoder: any Encoder) throws {
                    var container = encoder.singleValueContainer()
                    switch self {
                    case .seconds(let s): try container.encode(s)
                    case .string(let str): try container.encode(str)
                    }
                }
            }
        }

        let keepAlive: GenerateLoadPayload.KeepAliveValue
        if let seconds = options.keepAliveSeconds {
            keepAlive = seconds < 0 ? .seconds(-1) : .string("\(seconds)s")
        } else {
            keepAlive = .string("10m")
        }

        var genOptions: [String: Int]?
        if let ctx = options.contextLength {
            genOptions = ["num_ctx": ctx]
        }

        let payload = GenerateLoadPayload(
            model: model.engineModelID,
            prompt: "",
            stream: false,
            keep_alive: keepAlive,
            options: genOptions
        )

        let url = baseURL.appendingPathComponent("api/generate")
        let response = try await httpClient.postJSON(url: url, body: payload, timeoutSeconds: 120)
        guard response.isSuccess else {
            throw SwitchboardError.upstreamError(
                engineID: id,
                statusCode: response.statusCode,
                message: response.bodyString
            )
        }
    }

    public func unload(model: ModelRef) async throws {
        let endpoint = await resolveEndpoint()
        guard let baseURL = endpoint.baseURL else {
            throw SwitchboardError.engineNotRunning(id)
        }

        struct UnloadPayload: Encodable {
            let model: String
            let keep_alive: Int
        }

        let url = baseURL.appendingPathComponent("api/generate")
        let response = try await httpClient.postJSON(
            url: url,
            body: UnloadPayload(model: model.engineModelID, keep_alive: 0),
            timeoutSeconds: 30
        )
        guard response.isSuccess else {
            throw SwitchboardError.upstreamError(
                engineID: id,
                statusCode: response.statusCode,
                message: response.bodyString
            )
        }
    }

    public func listModels() async throws -> [ModelRef] {
        let endpoint = await resolveEndpoint()
        guard let baseURL = endpoint.baseURL else {
            return []
        }

        let tagsURL = baseURL.appendingPathComponent("api/tags")
        let tagsResponse: AdapterHTTPResponse
        do {
            tagsResponse = try await httpClient.get(url: tagsURL, timeoutSeconds: 5)
        } catch {
            return []
        }
        guard tagsResponse.isSuccess else {
            throw SwitchboardError.upstreamError(
                engineID: id,
                statusCode: tagsResponse.statusCode,
                message: tagsResponse.bodyString
            )
        }

        let decoded = try JSONDecoder().decode(OllamaTagsResponse.self, from: tagsResponse.body)
        let loaded = await fetchLoadedModels(baseURL: baseURL)
        let loadedNames = Set(loaded.map(\.modelID))

        let modelsDir = resolveModelsDirectory()
        let blobsDir = (modelsDir as NSString).appendingPathComponent("blobs")

        var results: [ModelRef] = []
        for tagModel in decoded.models {
            let details = tagModel.details
            let isMLXTag = details?.runner?.lowercased() == "mlx"
                || details?.format?.lowercased() == "safetensors"

            // Fallback to POST /api/show when parameter_size or context_length is missing (e.g. MLX models in /api/tags).
            var showInfo: OllamaShowResponse?
            let needsShowFallback = isMLXTag
                || (details?.contextLength == nil)
                || (details?.parameterSize?.isEmpty ?? true)
            if needsShowFallback {
                showInfo = await fetchShowMetadata(baseURL: baseURL, modelName: tagModel.name, digest: tagModel.digest)
            }

            // Inspect on-disk manifest if present to verify single-blob GGUF vs multi-blob tensor layers.
            let manifestPath = OllamaManifest.manifestPath(forModelName: tagModel.name, modelsDirectory: modelsDir)
            let manifestAnalysis: OllamaManifest.Analysis?
            if let manifestData = FileManager.default.contents(atPath: manifestPath),
               let manifest = try? JSONDecoder().decode(OllamaManifest.self, from: manifestData) {
                manifestAnalysis = manifest.analyze(blobsDirectory: blobsDir)
            } else {
                manifestAnalysis = nil
            }

            let ref = Self.buildModelRef(
                tagModel: tagModel,
                showInfo: showInfo,
                manifestAnalysis: manifestAnalysis,
                isLoaded: loadedNames.contains(tagModel.name)
            )
            results.append(ref)
        }

        return results.sorted { $0.engineModelID < $1.engineModelID }
    }

    // MARK: - Pure Conversion Helpers (Unit-Testable)

    public static func buildModelRef(
        tagModel: OllamaTagModel,
        showInfo: OllamaShowResponse? = nil,
        manifestAnalysis: OllamaManifest.Analysis? = nil,
        isLoaded: Bool = false
    ) -> ModelRef {
        let details = tagModel.details
        let isMLX = manifestAnalysis?.format == .ollamaTensor
            || details?.runner?.lowercased() == "mlx"
            || details?.format?.lowercased() == "safetensors"
            || showInfo?.details?.runner?.lowercased() == "mlx"

        let format: ModelFormat
        let cloneability: Cloneability
        if let manifestAnalysis {
            format = manifestAnalysis.format
            cloneability = manifestAnalysis.cloneability
        } else if isMLX {
            format = .ollamaTensor
            cloneability = .nonCloneableEngineInternal(
                reason: "Ollama multi-blob MLX tensor format (application/vnd.ollama.image.tensor) cannot be zero-copy shared."
            )
        } else if details?.format?.lowercased() == "gguf" || details?.runner?.lowercased() == "llamacpp" {
            format = .gguf
            cloneability = .cloneable
        } else {
            format = .unknown
            cloneability = .nonCloneableEngineInternal(reason: "Unknown Ollama storage format.")
        }

        let paramCountB = ProcessInspector.parseParameterCountBillions(details?.parameterSize)
            ?? showInfo?.resolvedParameterCountBillions

        let contextLength = details?.contextLength ?? showInfo?.resolvedContextLength

        let rawQuant = details?.quantizationLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let showQuant = showInfo?.details?.quantizationLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let quantization = (rawQuant?.isEmpty == false ? rawQuant : nil)
            ?? (showQuant?.isEmpty == false ? showQuant : nil)

        var tags = Set(tagModel.capabilities ?? [])
        if let showCaps = showInfo?.capabilities {
            tags.formUnion(showCaps)
        }
        if let runner = details?.runner ?? showInfo?.details?.runner, !runner.isEmpty {
            tags.insert("runner:\(runner)")
        }
        if let family = details?.family, !family.isEmpty {
            tags.insert("family:\(family)")
        } else if let showFamily = showInfo?.details?.family, !showFamily.isEmpty {
            tags.insert("family:\(showFamily)")
        }

        return ModelRef(
            engineID: .ollama,
            engineModelID: tagModel.name,
            displayName: tagModel.name,
            format: format,
            sizeBytes: tagModel.size,
            parameterCountBillions: paramCountB,
            quantization: quantization,
            contextLength: contextLength,
            sha256: manifestAnalysis?.primarySHA256 ?? OllamaManifest.rawSHA256(fromDigest: tagModel.digest),
            primaryPath: manifestAnalysis?.primaryBlobPath,
            cloneability: cloneability,
            isBundled: false,
            isLoaded: isLoaded,
            tags: tags.sorted()
        )
    }

    public static func parseLoadedModels(from data: Data) throws -> [RunningModelInfo] {
        let decoded = try JSONDecoder().decode(OllamaPSResponse.self, from: data)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()

        return decoded.models.map { item in
            let expires: Date?
            if let expiresRaw = item.expiresAt {
                expires = iso.date(from: expiresRaw) ?? isoFallback.date(from: expiresRaw)
            } else {
                expires = nil
            }
            let format: ModelFormat?
            if item.details?.runner?.lowercased() == "mlx" || item.details?.format?.lowercased() == "safetensors" {
                format = .ollamaTensor
            } else if item.details?.format?.lowercased() == "gguf" {
                format = .gguf
            } else {
                format = nil
            }
            let quant = item.details?.quantizationLevel
            return RunningModelInfo(
                engineID: .ollama,
                modelID: item.name,
                sizeBytes: item.size,
                vramBytes: item.sizeVRAM,
                contextLength: item.contextLength ?? item.details?.contextLength,
                quantization: (quant?.isEmpty == false) ? quant : nil,
                format: format,
                expiresAt: expires,
                canUnload: true
            )
        }
    }

    public static func parseCLIVersion(_ text: String) -> String? {
        // e.g. "ollama version is 0.40.21"
        let pattern = #"\b(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    // MARK: - Private Runtime Resolution

    private func resolveModelsDirectory() -> String {
        if let custom = inspector.env("OLLAMA_MODELS") {
            return inspector.expandPath(custom)
        }
        return inspector.expandPath("~/.ollama/models")
    }

    private func resolveEndpoint(processes: [InspectedProcess]? = nil) async -> EngineEndpoint {
        let procs: [InspectedProcess]
        if let processes {
            procs = processes
        } else {
            procs = await inspector.listProcesses().filter {
                $0.executableName == "ollama" || $0.commandLine.contains("Ollama.app/Contents/MacOS")
            }
        }

        if !procs.isEmpty {
            let pids = Set(procs.map(\.pid))
            let sockets = await inspector.listeningSockets(forPIDs: pids)
            if let preferred = sockets.first(where: { $0.port == 11434 }) ?? sockets.first {
                return EngineEndpoint(
                    host: preferred.connectableHost,
                    port: preferred.port,
                    apiProtocol: .ollama,
                    authScheme: .none
                )
            }
        }

        if let envHost = inspector.env("OLLAMA_HOST"),
           let parsed = ProcessInspector.parseHostPort(envHost, defaultPort: 11434) {
            return EngineEndpoint(
                host: parsed.host,
                port: parsed.port,
                apiProtocol: .ollama,
                authScheme: .none
            )
        }

        return EngineEndpoint(
            host: "127.0.0.1",
            port: 11434,
            apiProtocol: .ollama,
            authScheme: .none
        )
    }

    private func fetchVersion(baseURL: URL) async -> OllamaVersionResponse? {
        let url = baseURL.appendingPathComponent("api/version")
        guard let response = try? await httpClient.get(url: url, timeoutSeconds: 2.5),
              response.isSuccess,
              let decoded = try? JSONDecoder().decode(OllamaVersionResponse.self, from: response.body) else {
            return nil
        }
        return decoded
    }

    private func fetchLoadedModels(baseURL: URL) async -> [RunningModelInfo] {
        let url = baseURL.appendingPathComponent("api/ps")
        guard let response = try? await httpClient.get(url: url, timeoutSeconds: 3.0),
              response.isSuccess,
              let loaded = try? Self.parseLoadedModels(from: response.body) else {
            return []
        }
        return loaded
    }

    private func fetchShowMetadata(baseURL: URL, modelName: String, digest: String) async -> OllamaShowResponse? {
        if let cached = await showCache.get(digest: digest) {
            return cached
        }
        struct ShowPayload: Encodable { let model: String }
        let url = baseURL.appendingPathComponent("api/show")
        guard let response = try? await httpClient.postJSON(
            url: url,
            body: ShowPayload(model: modelName),
            timeoutSeconds: 5.0
        ),
        response.isSuccess,
        let decoded = try? JSONDecoder().decode(OllamaShowResponse.self, from: response.body) else {
            return nil
        }
        await showCache.set(digest: digest, response: decoded)
        return decoded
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
