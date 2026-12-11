import Foundation

/// Strongly-typed identifier for a local AI engine or model source.
/// Supports built-in well-known engines plus dynamically discovered instances (e.g. custom llama.cpp ports).
public struct EngineID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public var description: String { rawValue }

    // MARK: Tier 1
    public static let ollama = EngineID(rawValue: "ollama")
    public static let lmStudio = EngineID(rawValue: "lmstudio")
    public static let strata = EngineID(rawValue: "strata")
    public static let llamaCpp = EngineID(rawValue: "llamacpp")
    public static let llamaCppHermes = EngineID(rawValue: "llamacpp-hermes")
    public static let mlxLM = EngineID(rawValue: "mlx-lm")
    public static let oMLX = EngineID(rawValue: "omlx")
    public static let vllmMLX = EngineID(rawValue: "vllm-mlx")
    public static let rapidMLX = EngineID(rawValue: "rapid-mlx")
    public static let swama = EngineID(rawValue: "swama")

    // MARK: Tier 2
    public static let jan = EngineID(rawValue: "jan")
    public static let appleFoundationModels = EngineID(rawValue: "apple-foundation-models")
    public static let huggingFaceCache = EngineID(rawValue: "huggingface-cache")
    public static let exo = EngineID(rawValue: "exo")

    // MARK: Tier 3 (feature-flagged)
    public static let drawThings = EngineID(rawValue: "draw-things")
    public static let comfyUI = EngineID(rawValue: "comfyui")
    public static let whisperCpp = EngineID(rawValue: "whisper-cpp")
    public static let localTTS = EngineID(rawValue: "local-tts")

    /// Default SmartRouter namespace prefix for this engine.
    public var defaultNamespace: String {
        switch self {
        case .ollama: return "ollama"
        case .lmStudio: return "lmstudio"
        case .strata: return "strata"
        case .llamaCpp, .llamaCppHermes: return "llamacpp"
        case .mlxLM, .oMLX, .vllmMLX, .rapidMLX, .swama: return "mlx"
        case .jan: return "jan"
        case .appleFoundationModels: return "apple"
        case .exo: return "exo"
        default: return rawValue
        }
    }
}

public enum EngineTier: Int, Codable, Sendable, Hashable, CaseIterable, Comparable {
    case tier1 = 1
    case tier2 = 2
    case tier3 = 3

    public static func < (lhs: EngineTier, rhs: EngineTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum EngineKind: String, Codable, Sendable, Hashable, CaseIterable {
    case llm
    case embedding
    case image
    case audioSTT
    case audioTTS
    case modelSource
    case cluster
}

/// Governs whether Switchboard may start/stop/modify an engine or only observe it.
public enum EngineManagementMode: String, Codable, Sendable, Hashable {
    /// Switchboard may start, stop, load, and unload models freely.
    case managed
    /// Externally managed instance (e.g., Hermes `llama-server` on :18434).
    /// Switchboard observes status/models and may route inference, but MUST NOT stop or modify files without explicit user opt-in.
    case observed
    /// Status and inventory only (e.g., Exo in v1, Hugging Face local cache).
    case statusOnly
}

public enum EngineAPIProtocol: String, Codable, Sendable, Hashable {
    case openAI
    case anthropic
    case ollama
    case strataNative
    case appleNative
    case customHTTP
    case none
}

public enum EngineAuthScheme: String, Codable, Sendable, Hashable {
    case none
    case bearerHeader
    case xApiKeyHeader
    case customHeader
}

/// Discovered runtime endpoint for an engine. Never hardcoded; always produced by runtime detection.
public struct EngineEndpoint: Codable, Sendable, Hashable {
    public let scheme: String
    public let host: String
    public let port: Int
    public let basePath: String
    public let apiProtocol: EngineAPIProtocol
    public let authScheme: EngineAuthScheme
    /// Reference to where the runtime auth key is located (e.g. file path) — NEVER the secret value itself!
    public let authSecretSourceHint: String?

    public init(
        scheme: String = "http",
        host: String,
        port: Int,
        basePath: String = "",
        apiProtocol: EngineAPIProtocol,
        authScheme: EngineAuthScheme = .none,
        authSecretSourceHint: String? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.basePath = basePath
        self.apiProtocol = apiProtocol
        self.authScheme = authScheme
        self.authSecretSourceHint = authSecretSourceHint
    }

    public var baseURL: URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = basePath
        return components.url
    }
}

public struct EngineCapabilities: Codable, Sendable, Hashable {
    public let canStartStop: Bool
    public let canLoadUnload: Bool
    public let supportsStreaming: Bool
    public let supportsEmbeddings: Bool
    public let supportsOpenAIAPI: Bool
    public let supportsAnthropicAPI: Bool
    public let supportsTools: Bool
    public let supportsVision: Bool
    public let supportedFormats: Set<ModelFormat>

    public init(
        canStartStop: Bool = false,
        canLoadUnload: Bool = false,
        supportsStreaming: Bool = true,
        supportsEmbeddings: Bool = false,
        supportsOpenAIAPI: Bool = false,
        supportsAnthropicAPI: Bool = false,
        supportsTools: Bool = false,
        supportsVision: Bool = false,
        supportedFormats: Set<ModelFormat> = []
    ) {
        self.canStartStop = canStartStop
        self.canLoadUnload = canLoadUnload
        self.supportsStreaming = supportsStreaming
        self.supportsEmbeddings = supportsEmbeddings
        self.supportsOpenAIAPI = supportsOpenAIAPI
        self.supportsAnthropicAPI = supportsAnthropicAPI
        self.supportsTools = supportsTools
        self.supportsVision = supportsVision
        self.supportedFormats = supportedFormats
    }
}

public enum EngineRunState: String, Codable, Sendable, Hashable {
    case notInstalled
    case stopped
    /// Background service/daemon is alive, but its HTTP API server is OFF
    /// (e.g. LM Studio `--run-as-service` running while `lms status` reports Server: OFF).
    case daemonOnly
    case starting
    case running
    case degraded
    case error
}

/// Output of `EngineAdapter.detect()` — runtime discovery of installation, paths, and endpoints.
public struct EngineDetectionResult: Codable, Sendable, Hashable {
    public let engineID: EngineID
    public let installed: Bool
    public let version: String?
    public let executablePath: String?
    public let appBundlePath: String?
    public let dataDirectories: [String]
    public let discoveredEndpoints: [EngineEndpoint]
    public let managementMode: EngineManagementMode
    public let notes: [String]

    public init(
        engineID: EngineID,
        installed: Bool,
        version: String? = nil,
        executablePath: String? = nil,
        appBundlePath: String? = nil,
        dataDirectories: [String] = [],
        discoveredEndpoints: [EngineEndpoint] = [],
        managementMode: EngineManagementMode = .managed,
        notes: [String] = []
    ) {
        self.engineID = engineID
        self.installed = installed
        self.version = version
        self.executablePath = executablePath
        self.appBundlePath = appBundlePath
        self.dataDirectories = dataDirectories
        self.discoveredEndpoints = discoveredEndpoints
        self.managementMode = managementMode
        self.notes = notes
    }
}

/// Currently loaded/active model inside an engine.
public struct RunningModelInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(engineID.rawValue)::\(modelID)" }
    public let engineID: EngineID
    public let modelID: String
    public let namespacedID: String
    public let sizeBytes: UInt64?
    public let vramBytes: UInt64?
    public let contextLength: Int?
    public let quantization: String?
    public let format: ModelFormat?
    public let expiresAt: Date?
    public let lastUsedAt: Date?
    public let canUnload: Bool

    public init(
        engineID: EngineID,
        modelID: String,
        namespacedID: String? = nil,
        sizeBytes: UInt64? = nil,
        vramBytes: UInt64? = nil,
        contextLength: Int? = nil,
        quantization: String? = nil,
        format: ModelFormat? = nil,
        expiresAt: Date? = nil,
        lastUsedAt: Date? = nil,
        canUnload: Bool = true
    ) {
        self.engineID = engineID
        self.modelID = modelID
        self.namespacedID = namespacedID ?? "\(engineID.defaultNamespace)/\(modelID)"
        self.sizeBytes = sizeBytes
        self.vramBytes = vramBytes
        self.contextLength = contextLength
        self.quantization = quantization
        self.format = format
        self.expiresAt = expiresAt
        self.lastUsedAt = lastUsedAt
        self.canUnload = canUnload
    }
}

/// Live runtime status of an engine.
/// Explicitly separates `daemonRunning` from `apiServing` (critical for LM Studio & Strata).
public struct EngineStatus: Codable, Sendable, Hashable, Identifiable {
    public var id: EngineID { engineID }
    public let engineID: EngineID
    public let displayName: String
    public let tier: EngineTier
    public let kind: EngineKind
    public let installed: Bool
    public let version: String?
    public let daemonRunning: Bool
    public let apiServing: Bool
    public let state: EngineRunState
    public let endpoint: EngineEndpoint?
    public let pid: Int32?
    public let loadedModels: [RunningModelInfo]
    public let memoryUsageBytes: UInt64?
    public let managementMode: EngineManagementMode
    public let lastCheckedAt: Date
    public let errorMessage: String?

    public init(
        engineID: EngineID,
        displayName: String,
        tier: EngineTier = .tier1,
        kind: EngineKind = .llm,
        installed: Bool,
        version: String? = nil,
        daemonRunning: Bool = false,
        apiServing: Bool = false,
        state: EngineRunState,
        endpoint: EngineEndpoint? = nil,
        pid: Int32? = nil,
        loadedModels: [RunningModelInfo] = [],
        memoryUsageBytes: UInt64? = nil,
        managementMode: EngineManagementMode = .managed,
        lastCheckedAt: Date = Date(),
        errorMessage: String? = nil
    ) {
        self.engineID = engineID
        self.displayName = displayName
        self.tier = tier
        self.kind = kind
        self.installed = installed
        self.version = version
        self.daemonRunning = daemonRunning
        self.apiServing = apiServing
        self.state = state
        self.endpoint = endpoint
        self.pid = pid
        self.loadedModels = loadedModels
        self.memoryUsageBytes = memoryUsageBytes
        self.managementMode = managementMode
        self.lastCheckedAt = lastCheckedAt
        self.errorMessage = errorMessage
    }

    /// True if ANY process of this engine is active — used by ModelVault to enforce
    /// the safety invariant "never mutate an engine's files while it is running".
    public var isAnyProcessActive: Bool {
        daemonRunning || apiServing || state == .running || state == .daemonOnly || state == .starting
    }
}

/// Options passed when loading a model into an engine.
public struct ModelLoadOptions: Codable, Sendable, Hashable {
    public let contextLength: Int?
    public let gpuLayers: Int?
    public let keepAliveSeconds: Int?
    public let kvCacheQuantization: String?
    public let extraParameters: [String: String]

    public init(
        contextLength: Int? = nil,
        gpuLayers: Int? = nil,
        keepAliveSeconds: Int? = nil,
        kvCacheQuantization: String? = nil,
        extraParameters: [String: String] = [:]
    ) {
        self.contextLength = contextLength
        self.gpuLayers = gpuLayers
        self.keepAliveSeconds = keepAliveSeconds
        self.kvCacheQuantization = kvCacheQuantization
        self.extraParameters = extraParameters
    }
}

/// Per-engine persisted user configuration override.
public struct EngineConfigRecord: Codable, Sendable, Hashable, Identifiable {
    public var id: EngineID { engineID }
    public let engineID: EngineID
    public var isEnabled: Bool
    public var allowControlOfObserved: Bool
    public var customEndpointURL: String?
    public var customDataDir: String?
    public var updatedAt: Date

    public init(
        engineID: EngineID,
        isEnabled: Bool = true,
        allowControlOfObserved: Bool = false,
        customEndpointURL: String? = nil,
        customDataDir: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.engineID = engineID
        self.isEnabled = isEnabled
        self.allowControlOfObserved = allowControlOfObserved
        self.customEndpointURL = customEndpointURL
        self.customDataDir = customDataDir
        self.updatedAt = updatedAt
    }
}
