import Foundation

/// Configuration for the local SmartRouter HTTP server (`127.0.0.1:4000` by default).
public struct RouterConfig: Codable, Sendable, Hashable {
    public var host: String
    public var port: UInt16
    /// LAN exposure is OFF by default. Enabling requires API key enforcement.
    public var exposeOnLAN: Bool
    /// Tailscale exposure is OFF by default. Enabling requires API key enforcement.
    public var exposeOnTailscale: Bool
    public var requireAPIKey: Bool
    public var autoStartEnginesOnDemand: Bool
    public var autoLoadModelsOnDemand: Bool
    public var requestTimeoutSeconds: Double
    public var enableRequestLogging: Bool

    public init(
        host: String = SwitchboardConstants.defaultRouterHost,
        port: UInt16 = SwitchboardConstants.defaultRouterPort,
        exposeOnLAN: Bool = false,
        exposeOnTailscale: Bool = false,
        requireAPIKey: Bool = false,
        autoStartEnginesOnDemand: Bool = true,
        autoLoadModelsOnDemand: Bool = true,
        requestTimeoutSeconds: Double = 300,
        enableRequestLogging: Bool = true
    ) {
        self.host = host
        self.port = port
        self.exposeOnLAN = exposeOnLAN
        self.exposeOnTailscale = exposeOnTailscale
        self.requireAPIKey = requireAPIKey
        self.autoStartEnginesOnDemand = autoStartEnginesOnDemand
        self.autoLoadModelsOnDemand = autoLoadModelsOnDemand
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.enableRequestLogging = enableRequestLogging
    }

    /// Safety rule: LAN or Tailscale exposure ALWAYS requires API key auth.
    public var effectiveRequireAPIKey: Bool {
        requireAPIKey || exposeOnLAN || exposeOnTailscale
    }

    public var effectiveBindHost: String {
        if exposeOnLAN { return "0.0.0.0" }
        return host
    }
}

/// Ordered routing destination for an alias or fallback chain.
public struct RouteTarget: Codable, Sendable, Hashable {
    public let engineID: EngineID
    public let modelID: String
    public let namespacedID: String
    public let contextLength: Int?
    public let priority: Int

    public init(
        engineID: EngineID,
        modelID: String,
        namespacedID: String? = nil,
        contextLength: Int? = nil,
        priority: Int = 0
    ) {
        self.engineID = engineID
        self.modelID = modelID
        self.namespacedID = namespacedID ?? "\(engineID.defaultNamespace)/\(modelID)"
        self.contextLength = contextLength
        self.priority = priority
    }
}

/// User-defined alias (e.g. `coder`, `fast`, `big`) mapping to an ordered fallback chain.
public struct ModelAlias: Codable, Sendable, Hashable, Identifiable {
    public var id: String { alias }
    public let alias: String
    public var targets: [RouteTarget]
    public var description: String?
    public var updatedAt: Date

    public init(
        alias: String,
        targets: [RouteTarget],
        description: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.alias = alias
        self.targets = targets
        self.description = description
        self.updatedAt = updatedAt
    }
}

/// Hashed API key record stored in SQLite (`api_keys`). Plaintext keys are NEVER persisted.
public struct APIKeyRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let label: String
    public let keyHash: String
    public let keyPrefix: String
    public let createdAt: Date
    public var lastUsedAt: Date?
    public var isRevoked: Bool

    public init(
        id: String = UUID().uuidString,
        label: String,
        keyHash: String,
        keyPrefix: String,
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        isRevoked: Bool = false
    ) {
        self.id = id
        self.label = label
        self.keyHash = keyHash
        self.keyPrefix = keyPrefix
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.isRevoked = isRevoked
    }
}

/// One-time return payload when creating a new API key (the only time plaintext is returned).
public struct CreatedAPIKey: Codable, Sendable, Hashable {
    public let record: APIKeyRecord
    public let plaintextKey: String

    public init(record: APIKeyRecord, plaintextKey: String) {
        self.record = record
        self.plaintextKey = plaintextKey
    }
}

public enum RouterProtocolFormat: String, Codable, Sendable, Hashable {
    case openAI
    case anthropic
}

/// Persisted request telemetry entry (`request_logs`).
public struct RequestLogEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let endpoint: String
    public let requestedModel: String
    public let resolvedEngineID: EngineID?
    public let resolvedModelID: String?
    public let protocolFormat: RouterProtocolFormat
    public let streamed: Bool
    public let statusCode: Int
    public let promptTokens: Int?
    public let completionTokens: Int?
    public let latencyMs: Double
    public let tokensPerSecond: Double?
    public let fallbackAttempts: Int
    public let errorMessage: String?

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        endpoint: String,
        requestedModel: String,
        resolvedEngineID: EngineID? = nil,
        resolvedModelID: String? = nil,
        protocolFormat: RouterProtocolFormat,
        streamed: Bool,
        statusCode: Int,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        latencyMs: Double,
        tokensPerSecond: Double? = nil,
        fallbackAttempts: Int = 0,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.endpoint = endpoint
        self.requestedModel = requestedModel
        self.resolvedEngineID = resolvedEngineID
        self.resolvedModelID = resolvedModelID
        self.protocolFormat = protocolFormat
        self.streamed = streamed
        self.statusCode = statusCode
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.latencyMs = latencyMs
        self.tokensPerSecond = tokensPerSecond
        self.fallbackAttempts = fallbackAttempts
        self.errorMessage = errorMessage
    }
}

/// Live status of the SmartRouter HTTP server.
public struct RouterStatus: Codable, Sendable, Hashable {
    public let isRunning: Bool
    public let bindHost: String
    public let port: UInt16
    public let exposeOnLAN: Bool
    public let exposeOnTailscale: Bool
    public let requireAPIKey: Bool
    public let activeConnections: Int
    public let totalRequestsServed: Int
    public let startedAt: Date?
    public let lastError: String?

    public init(
        isRunning: Bool,
        bindHost: String = SwitchboardConstants.defaultRouterHost,
        port: UInt16 = SwitchboardConstants.defaultRouterPort,
        exposeOnLAN: Bool = false,
        exposeOnTailscale: Bool = false,
        requireAPIKey: Bool = false,
        activeConnections: Int = 0,
        totalRequestsServed: Int = 0,
        startedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.isRunning = isRunning
        self.bindHost = bindHost
        self.port = port
        self.exposeOnLAN = exposeOnLAN
        self.exposeOnTailscale = exposeOnTailscale
        self.requireAPIKey = requireAPIKey
        self.activeConnections = activeConnections
        self.totalRequestsServed = totalRequestsServed
        self.startedAt = startedAt
        self.lastError = lastError
    }

    public var baseURLString: String {
        "http://\(bindHost):\(port)"
    }
}

/// Parses namespaced model strings like `ollama/qwen3.5:4b`, `lmstudio/qwen2.5-coder`, or alias `coder`.
public struct ParsedModelIdentifier: Sendable, Hashable {
    public let namespace: String?
    public let modelName: String
    public let raw: String

    public init(_ raw: String) {
        self.raw = raw
        if let slashIndex = raw.firstIndex(of: "/") {
            let prefix = String(raw[..<slashIndex]).lowercased()
            let knownNamespaces: Set<String> = [
                "ollama", "lmstudio", "strata", "mlx", "llamacpp", "apple", "jan", "exo"
            ]
            if knownNamespaces.contains(prefix) {
                self.namespace = prefix
                self.modelName = String(raw[raw.index(after: slashIndex)...])
                return
            }
        }
        self.namespace = nil
        self.modelName = raw
    }
}
