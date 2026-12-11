import Foundation

public enum MemoryPressureLevel: String, Codable, Sendable, Hashable {
    case nominal
    case warning
    case critical
}

public enum ThermalLevel: String, Codable, Sendable, Hashable {
    case nominal
    case fair
    case serious
    case critical
}

/// Static hardware profile of this Apple Silicon Mac.
public struct HardwareProfile: Codable, Sendable, Hashable {
    public let chipName: String
    public let totalMemoryBytes: UInt64
    public let recommendedMaxWorkingSetBytes: UInt64
    public let cpuPerformanceCores: Int
    public let cpuEfficiencyCores: Int
    public let gpuCores: Int?
    public let macOSVersion: String
    public let supportsFoundationModels: Bool

    public init(
        chipName: String,
        totalMemoryBytes: UInt64,
        recommendedMaxWorkingSetBytes: UInt64,
        cpuPerformanceCores: Int,
        cpuEfficiencyCores: Int,
        gpuCores: Int? = nil,
        macOSVersion: String,
        supportsFoundationModels: Bool = false
    ) {
        self.chipName = chipName
        self.totalMemoryBytes = totalMemoryBytes
        self.recommendedMaxWorkingSetBytes = recommendedMaxWorkingSetBytes
        self.cpuPerformanceCores = cpuPerformanceCores
        self.cpuEfficiencyCores = cpuEfficiencyCores
        self.gpuCores = gpuCores
        self.macOSVersion = macOSVersion
        self.supportsFoundationModels = supportsFoundationModels
    }

    public var totalMemoryGB: Double {
        Double(totalMemoryBytes) / 1_073_741_824.0
    }
}

/// Live no-sudo Apple Silicon unified memory, GPU, and thermal telemetry.
public struct SystemMetrics: Codable, Sendable, Hashable {
    public let timestamp: Date
    public let totalMemoryBytes: UInt64
    public let usedMemoryBytes: UInt64
    public let availableMemoryBytes: UInt64
    public let wiredMemoryBytes: UInt64
    public let compressedMemoryBytes: UInt64
    public let swapUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let memoryPressure: MemoryPressureLevel
    public let gpuUtilizationPercent: Double?
    public let thermalState: ThermalLevel

    public init(
        timestamp: Date = Date(),
        totalMemoryBytes: UInt64,
        usedMemoryBytes: UInt64,
        availableMemoryBytes: UInt64,
        wiredMemoryBytes: UInt64 = 0,
        compressedMemoryBytes: UInt64 = 0,
        swapUsedBytes: UInt64 = 0,
        swapTotalBytes: UInt64 = 0,
        memoryPressure: MemoryPressureLevel = .nominal,
        gpuUtilizationPercent: Double? = nil,
        thermalState: ThermalLevel = .nominal
    ) {
        self.timestamp = timestamp
        self.totalMemoryBytes = totalMemoryBytes
        self.usedMemoryBytes = usedMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.wiredMemoryBytes = wiredMemoryBytes
        self.compressedMemoryBytes = compressedMemoryBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.memoryPressure = memoryPressure
        self.gpuUtilizationPercent = gpuUtilizationPercent
        self.thermalState = thermalState
    }

    public var usedRatio: Double {
        guard totalMemoryBytes > 0 else { return 0 }
        return Double(usedMemoryBytes) / Double(totalMemoryBytes)
    }
}

// MARK: - Memory Governor (Traffic Cop)

public enum MemoryEnforcementMode: String, Codable, Sendable, Hashable, CaseIterable {
    case ask
    case autoUnloadLRU
    case refuse
}

public struct MemoryPolicy: Codable, Sendable, Hashable {
    public var enforcementMode: MemoryEnforcementMode
    /// Minimum unified RAM reserved for macOS and user apps (default 4 GiB).
    public var safetyReserveBytes: UInt64
    /// Maximum fraction of total unified memory allowed for AI models (default 0.75).
    public var maxAIMemoryRatio: Double
    /// Optional idle auto-unload timeout in seconds (`nil` disables automatic idle unload).
    public var idleUnloadTimeoutSeconds: Int?
    /// Never auto-unload observed engines (e.g. Hermes llama-server) unless user explicitly opts in.
    public var respectObservedEngines: Bool

    public init(
        enforcementMode: MemoryEnforcementMode = .ask,
        safetyReserveBytes: UInt64 = 4 * 1_073_741_824,
        maxAIMemoryRatio: Double = 0.75,
        idleUnloadTimeoutSeconds: Int? = 900,
        respectObservedEngines: Bool = true
    ) {
        self.enforcementMode = enforcementMode
        self.safetyReserveBytes = safetyReserveBytes
        self.maxAIMemoryRatio = maxAIMemoryRatio
        self.idleUnloadTimeoutSeconds = idleUnloadTimeoutSeconds
        self.respectObservedEngines = respectObservedEngines
    }
}

public struct MemoryEstimate: Codable, Sendable, Hashable {
    public let weightsBytes: UInt64
    public let kvCacheBytes: UInt64
    public let overheadBytes: UInt64
    public let totalEstimatedBytes: UInt64
    public let contextLength: Int
    public let notes: String

    public init(
        weightsBytes: UInt64,
        kvCacheBytes: UInt64,
        overheadBytes: UInt64,
        contextLength: Int,
        notes: String = ""
    ) {
        self.weightsBytes = weightsBytes
        self.kvCacheBytes = kvCacheBytes
        self.overheadBytes = overheadBytes
        self.totalEstimatedBytes = weightsBytes &+ kvCacheBytes &+ overheadBytes
        self.contextLength = contextLength
        self.notes = notes
    }
}

public enum TrafficCopDecision: Codable, Sendable, Hashable {
    case allow(estimate: MemoryEstimate)
    case needsUserConfirmation(
        estimate: MemoryEstimate,
        availableBytes: UInt64,
        suggestedUnloads: [RunningModelInfo]
    )
    case willAutoUnload(
        estimate: MemoryEstimate,
        modelsToUnload: [RunningModelInfo]
    )
    case refuse(
        reason: String,
        estimate: MemoryEstimate,
        availableBytes: UInt64
    )
}

public struct PanicFreeReport: Codable, Sendable, Hashable {
    public let unloadedModels: [RunningModelInfo]
    public let skippedObservedModels: [RunningModelInfo]
    public let freedEstimatedBytes: UInt64
    public let errors: [String]

    public init(
        unloadedModels: [RunningModelInfo] = [],
        skippedObservedModels: [RunningModelInfo] = [],
        freedEstimatedBytes: UInt64 = 0,
        errors: [String] = []
    ) {
        self.unloadedModels = unloadedModels
        self.skippedObservedModels = skippedObservedModels
        self.freedEstimatedBytes = freedEstimatedBytes
        self.errors = errors
    }
}

// MARK: - FitAdvisor & Local Benchmarks

public enum FitRating: String, Codable, Sendable, Hashable, CaseIterable {
    case excellent
    case good
    case tight
    case tooLarge
}

public struct FitQuery: Codable, Sendable, Hashable {
    public let modelRef: ModelRef?
    public let huggingFaceURLOrRepo: String?
    public let parameterCountBillions: Double?
    public let quantization: String?
    public let sizeBytes: UInt64?
    public let targetContextLength: Int

    public init(
        modelRef: ModelRef? = nil,
        huggingFaceURLOrRepo: String? = nil,
        parameterCountBillions: Double? = nil,
        quantization: String? = nil,
        sizeBytes: UInt64? = nil,
        targetContextLength: Int = 8192
    ) {
        self.modelRef = modelRef
        self.huggingFaceURLOrRepo = huggingFaceURLOrRepo
        self.parameterCountBillions = parameterCountBillions
        self.quantization = quantization
        self.sizeBytes = sizeBytes
        self.targetContextLength = targetContextLength
    }
}

public struct FitAssessment: Codable, Sendable, Hashable {
    public let queryLabel: String
    public let rating: FitRating
    public let recommendedEngine: EngineID?
    public let recommendedFormat: ModelFormat?
    public let recommendedQuantization: String?
    public let estimatedMemory: MemoryEstimate
    public let recommendedMaxContext: Int
    public let estimatedTokensPerSecond: Double?
    public let reasoning: [String]

    public init(
        queryLabel: String,
        rating: FitRating,
        recommendedEngine: EngineID? = nil,
        recommendedFormat: ModelFormat? = nil,
        recommendedQuantization: String? = nil,
        estimatedMemory: MemoryEstimate,
        recommendedMaxContext: Int,
        estimatedTokensPerSecond: Double? = nil,
        reasoning: [String] = []
    ) {
        self.queryLabel = queryLabel
        self.rating = rating
        self.recommendedEngine = recommendedEngine
        self.recommendedFormat = recommendedFormat
        self.recommendedQuantization = recommendedQuantization
        self.estimatedMemory = estimatedMemory
        self.recommendedMaxContext = recommendedMaxContext
        self.estimatedTokensPerSecond = estimatedTokensPerSecond
        self.reasoning = reasoning
    }
}

public struct BenchmarkRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let engineID: EngineID
    public let modelID: String
    public let format: ModelFormat
    public let quantization: String?
    public let parameterCountBillions: Double?
    public let contextLength: Int
    public let promptTokensPerSecond: Double?
    public let generationTokensPerSecond: Double
    public let peakMemoryBytes: UInt64?
    public let chipName: String

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        engineID: EngineID,
        modelID: String,
        format: ModelFormat,
        quantization: String? = nil,
        parameterCountBillions: Double? = nil,
        contextLength: Int,
        promptTokensPerSecond: Double? = nil,
        generationTokensPerSecond: Double,
        peakMemoryBytes: UInt64? = nil,
        chipName: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.engineID = engineID
        self.modelID = modelID
        self.format = format
        self.quantization = quantization
        self.parameterCountBillions = parameterCountBillions
        self.contextLength = contextLength
        self.promptTokensPerSecond = promptTokensPerSecond
        self.generationTokensPerSecond = generationTokensPerSecond
        self.peakMemoryBytes = peakMemoryBytes
        self.chipName = chipName
    }
}
