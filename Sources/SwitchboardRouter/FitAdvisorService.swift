import Foundation
import SwitchboardCore

/// High-level 4-tier fit verdict complementing `SwitchboardCore.FitRating`.
public enum FitVerdict: String, Codable, Sendable, Hashable, CaseIterable {
    case fitsComfortably
    case tightFit
    case requiresStreaming
    case wontFit
}

public extension FitAssessment {
    /// Derives the 4-tier `FitVerdict` directly from `FitAssessment`.
    var verdict: FitVerdict {
        switch rating {
        case .excellent, .good:
            return .fitsComfortably
        case .tight:
            return .tightFit
        case .tooLarge:
            if recommendedEngine == .strata || recommendedFormat == .strataPack {
                return .requiresStreaming
            }
            return .wontFit
        }
    }
}

/// Metadata extracted from Hugging Face Hub API (`/api/models/<repo>`) or offline fallback.
public struct HuggingFaceModelMetadata: Codable, Sendable, Hashable {
    public let repoID: String
    public let parameterCountBillions: Double?
    public let activeParameterCountBillions: Double?
    public let estimatedWeightBytes: UInt64?
    public let detectedFormat: ModelFormat?
    public let detectedQuantization: String?
    public let nativeContextLength: Int?
    public let architectureSpec: ModelArchitectureSpec?
    public let tags: [String]
    public let isMoE: Bool

    public init(
        repoID: String,
        parameterCountBillions: Double? = nil,
        activeParameterCountBillions: Double? = nil,
        estimatedWeightBytes: UInt64? = nil,
        detectedFormat: ModelFormat? = nil,
        detectedQuantization: String? = nil,
        nativeContextLength: Int? = nil,
        architectureSpec: ModelArchitectureSpec? = nil,
        tags: [String] = [],
        isMoE: Bool = false
    ) {
        self.repoID = repoID
        self.parameterCountBillions = parameterCountBillions
        self.activeParameterCountBillions = activeParameterCountBillions
        self.estimatedWeightBytes = estimatedWeightBytes
        self.detectedFormat = detectedFormat
        self.detectedQuantization = detectedQuantization
        self.nativeContextLength = nativeContextLength
        self.architectureSpec = architectureSpec
        self.tags = tags
        self.isMoE = isMoE
    }
}

/// Injectable fetcher for Hugging Face model metadata (makes FitAdvisor offline-safe and deterministic in tests).
public protocol HuggingFaceMetadataFetching: Sendable {
    func fetchMetadata(forRepoID repoID: String) async throws -> HuggingFaceModelMetadata
}

/// Live `URLSession` implementation querying Hugging Face Hub `/api/models/<repoID>?blobs=true`.
public struct URLSessionHuggingFaceFetcher: HuggingFaceMetadataFetching, Sendable {
    private let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 5.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func fetchMetadata(forRepoID repoID: String) async throws -> HuggingFaceModelMetadata {
        let encodedPath = repoID
            .split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        guard let url = URL(string: "https://huggingface.co/api/models/\(encodedPath)?blobs=true") else {
            throw SwitchboardError.invalidConfiguration("Invalid Hugging Face repo ID: \(repoID)")
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.setValue("Switchboard/0.1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode
            throw SwitchboardError.upstreamError(
                engineID: .huggingFaceCache,
                statusCode: status,
                message: "Hugging Face API returned non-200 for \(repoID)"
            )
        }

        return try Self.parseHubResponse(data: data, repoID: repoID)
    }

    public static func parseHubResponse(data: Data, repoID: String) throws -> HuggingFaceModelMetadata {
        struct HubSibling: Decodable {
            let rfilename: String
            let size: UInt64?
            let lfs: LFSInfo?
            struct LFSInfo: Decodable { let size: UInt64? }
        }
        struct HubSafetensors: Decodable {
            let total: Double?
        }
        struct HubConfig: Decodable {
            let numHiddenLayers: Int?
            let numKeyValueHeads: Int?
            let numAttentionHeads: Int?
            let hiddenSize: Int?
            let maxPositionEmbeddings: Int?
            let numLocalExperts: Int?
            let numExperts: Int?
            let numExpertsPerTok: Int?

            enum CodingKeys: String, CodingKey {
                case numHiddenLayers = "num_hidden_layers"
                case numKeyValueHeads = "num_key_value_heads"
                case numAttentionHeads = "num_attention_heads"
                case hiddenSize = "hidden_size"
                case maxPositionEmbeddings = "max_position_embeddings"
                case numLocalExperts = "num_local_experts"
                case numExperts = "num_experts"
                case numExpertsPerTok = "num_experts_per_tok"
            }
        }
        struct HubModelResponse: Decodable {
            let id: String?
            let tags: [String]?
            let siblings: [HubSibling]?
            let safetensors: HubSafetensors?
            let config: HubConfig?
        }

        let decoded = try JSONDecoder().decode(HubModelResponse.self, from: data)
        let tags = decoded.tags ?? []
        let lowerTags = Set(tags.map { $0.lowercased() })
        let lowerRepo = repoID.lowercased()

        let paramsB: Double?
        if let totalParams = decoded.safetensors?.total, totalParams > 0 {
            paramsB = totalParams / 1_000_000_000.0
        } else {
            paramsB = ModelArchitectureSpec.parseParametersBillions(from: repoID)
        }

        let siblings = decoded.siblings ?? []
        let safetensorBytes = siblings
            .filter { $0.rfilename.lowercased().hasSuffix(".safetensors") }
            .reduce(UInt64(0)) { $0 &+ ($1.size ?? $1.lfs?.size ?? 0) }
        let ggufFiles = siblings
            .filter { $0.rfilename.lowercased().hasSuffix(".gguf") && !$0.rfilename.lowercased().contains("mmproj") }

        let detectedFormat: ModelFormat?
        let weightBytes: UInt64?
        if lowerTags.contains("mlx") || lowerRepo.contains("mlx") {
            detectedFormat = .mlx
            weightBytes = safetensorBytes > 0 ? safetensorBytes : nil
        } else if !ggufFiles.isEmpty || lowerTags.contains("gguf") || lowerRepo.contains("gguf") {
            detectedFormat = .gguf
            // Prefer Q4_K_M if multiple quant variants are in one GGUF repo
            let preferred = ggufFiles.first(where: { $0.rfilename.lowercased().contains("q4_k_m") })
                ?? ggufFiles.first
            weightBytes = preferred.flatMap { $0.size ?? $0.lfs?.size }
        } else if safetensorBytes > 0 {
            detectedFormat = .safetensors
            weightBytes = safetensorBytes
        } else {
            detectedFormat = nil
            weightBytes = nil
        }

        var spec: ModelArchitectureSpec?
        if let cfg = decoded.config, let layers = cfg.numHiddenLayers {
            let attnHeads = cfg.numAttentionHeads ?? 32
            let kvHeads = cfg.numKeyValueHeads ?? max(4, attnHeads / 4)
            let headDim: Int
            if let hidden = cfg.hiddenSize, attnHeads > 0 {
                headDim = max(64, hidden / attnHeads)
            } else {
                headDim = 128
            }
            spec = ModelArchitectureSpec(numLayers: layers, numKVHeads: kvHeads, headDim: headDim)
        }

        let expertCount = decoded.config?.numLocalExperts ?? decoded.config?.numExperts ?? 0
        let activeExperts = decoded.config?.numExpertsPerTok ?? 0
        let parsedActive = FitAdvisorService.parseMoEActiveBillions(from: repoID)
        let isMoE = expertCount > 1 || parsedActive != nil || lowerRepo.contains("moe") || lowerRepo.contains("8x7b") || lowerRepo.contains("8x22b")
        let activeB: Double?
        if let parsedActive {
            activeB = parsedActive
        } else if isMoE, let total = paramsB, expertCount > 1, activeExperts > 0 {
            activeB = total * (Double(activeExperts) / Double(expertCount)) * 1.15
        } else {
            activeB = nil
        }

        return HuggingFaceModelMetadata(
            repoID: decoded.id ?? repoID,
            parameterCountBillions: paramsB,
            activeParameterCountBillions: activeB,
            estimatedWeightBytes: weightBytes,
            detectedFormat: detectedFormat,
            detectedQuantization: FitAdvisorService.parseQuantization(from: repoID),
            nativeContextLength: decoded.config?.maxPositionEmbeddings,
            architectureSpec: spec,
            tags: tags,
            isMoE: isMoE
        )
    }
}

/// Evaluates whether local models or Hugging Face URLs/repo IDs fit this Mac's chip and unified RAM,
/// recommends best format/engine/context, and predicts generation tok/s from GRDB benchmarks or
/// Apple Silicon memory bandwidth physics.
public actor FitAdvisorService: FitAdvisorProtocol {
    private let database: DatabaseManager
    private let systemMonitor: any SystemMonitorProtocol
    private let metadataFetcher: any HuggingFaceMetadataFetching

    public init(
        database: DatabaseManager,
        systemMonitor: any SystemMonitorProtocol,
        metadataFetcher: (any HuggingFaceMetadataFetching)? = nil
    ) {
        self.database = database
        self.systemMonitor = systemMonitor
        self.metadataFetcher = metadataFetcher ?? URLSessionHuggingFaceFetcher()
    }

    public func assess(_ query: FitQuery) async throws -> FitAssessment {
        let hw = await systemMonitor.hardwareProfile()
        let benchmarks = (try? await database.fetchBenchmarks(limit: 200)) ?? []

        // 1. Resolve model metadata from local ModelRef, Hugging Face API, or offline name heuristics
        var label = query.modelRef?.displayName ?? query.huggingFaceURLOrRepo ?? "Custom Model"
        var paramsB = query.parameterCountBillions ?? query.modelRef?.parameterCountBillions
        var activeParamsB: Double?
        var quantization = query.quantization ?? query.modelRef?.quantization
        var sizeBytes = query.sizeBytes ?? query.modelRef?.sizeBytes
        var format = query.modelRef?.format
        var nativeContext = query.modelRef?.contextLength
        var archSpec: ModelArchitectureSpec?
        var isMoE = false
        var reasoning: [String] = []

        if let rawHF = query.huggingFaceURLOrRepo?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHF.isEmpty {
            let repoID = Self.extractHuggingFaceRepoID(from: rawHF)
            label = repoID
            do {
                let hf = try await metadataFetcher.fetchMetadata(forRepoID: repoID)
                paramsB = paramsB ?? hf.parameterCountBillions
                activeParamsB = hf.activeParameterCountBillions
                quantization = quantization ?? hf.detectedQuantization
                if sizeBytes == nil || sizeBytes == 0 {
                    sizeBytes = hf.estimatedWeightBytes
                }
                format = format ?? hf.detectedFormat
                nativeContext = nativeContext ?? hf.nativeContextLength
                archSpec = hf.architectureSpec
                isMoE = hf.isMoE
                reasoning.append("Fetched metadata from Hugging Face (\(hf.repoID)).")
            } catch {
                // Graceful offline fallback
                paramsB = paramsB ?? ModelArchitectureSpec.parseParametersBillions(from: rawHF)
                activeParamsB = Self.parseMoEActiveBillions(from: rawHF)
                quantization = quantization ?? Self.parseQuantization(from: rawHF)
                format = format ?? Self.parseFormat(from: rawHF)
                isMoE = activeParamsB != nil || Self.looksLikeMoE(rawHF)
                reasoning.append("Offline metadata fallback estimated from identifier '\(repoID)'.")
            }
        } else if let ref = query.modelRef {
            let combinedName = "\(ref.displayName) \(ref.engineModelID)"
            paramsB = paramsB ?? ModelArchitectureSpec.parseParametersBillions(from: combinedName)
            activeParamsB = Self.parseMoEActiveBillions(from: combinedName)
            quantization = quantization ?? Self.parseQuantization(from: combinedName)
            isMoE = activeParamsB != nil || Self.looksLikeMoE(combinedName)
        }

        // Fill missing parameter/size cross-estimates
        let resolvedQuant = quantization ?? "4-bit"
        let bpp = ModelArchitectureSpec.bytesPerParameter(for: resolvedQuant)
        let resolvedParamsB: Double
        if let p = paramsB, p > 0 {
            resolvedParamsB = p
        } else if let s = sizeBytes, s > 0 {
            resolvedParamsB = max(0.5, Double(s) / (1_000_000_000.0 * bpp))
        } else {
            resolvedParamsB = 7.0
        }

        let resolvedWeightsBytes: UInt64
        if let s = sizeBytes, s > 0 {
            resolvedWeightsBytes = s
        } else {
            resolvedWeightsBytes = UInt64((resolvedParamsB * 1_000_000_000.0 * bpp).rounded(.up))
        }

        // 2. Estimate memory at requested target context
        let targetCtx = max(512, query.targetContextLength)
        let spec = archSpec ?? ModelArchitectureSpec.inferred(
            parameterCountBillions: resolvedParamsB,
            sizeBytes: resolvedWeightsBytes,
            quantization: resolvedQuant,
            modelName: label
        )
        let kvBytes = spec.kvCacheBytes(contextLength: targetCtx)
        let overheadBytes = min(
            UInt64(2 * 1_073_741_824),
            max(UInt64(384 * 1_048_576), resolvedWeightsBytes / 10)
        )
        let estimate = MemoryEstimate(
            weightsBytes: resolvedWeightsBytes,
            kvCacheBytes: kvBytes,
            overheadBytes: overheadBytes,
            contextLength: targetCtx,
            notes: "Weights + KV (\(spec.numLayers)L×\(spec.numKVHeads)H×\(spec.headDim)D @ \(targetCtx) ctx) + Metal overhead"
        )

        // 3. Evaluate fit against this Mac's unified RAM budget
        // Safe usable AI budget: keep at least 4 GiB (or 20%) for macOS & apps
        let osReserve = max(UInt64(4 * 1_073_741_824), UInt64(Double(hw.totalMemoryBytes) * 0.18))
        let safeAIBudget = min(
            hw.recommendedMaxWorkingSetBytes,
            hw.totalMemoryBytes > osReserve ? (hw.totalMemoryBytes - osReserve) : hw.totalMemoryBytes / 2
        )
        let totalRequired = estimate.totalEstimatedBytes
        let ratio = safeAIBudget > 0 ? Double(totalRequired) / Double(safeAIBudget) : 10.0

        // Compute recommended max context that fits inside safeAIBudget
        let recommendedMaxContext = computeRecommendedMaxContext(
            weightsBytes: resolvedWeightsBytes,
            overheadBytes: overheadBytes,
            budgetBytes: safeAIBudget,
            spec: spec,
            nativeMaxContext: nativeContext,
            requestedContext: targetCtx
        )

        // 4. Determine rating, recommended format, engine, and actionable reasoning
        let rating: FitRating
        let recommendedEngine: EngineID
        let recommendedFormat: ModelFormat
        let recommendedQuant: String

        let totalGBStr = String(format: "%.0f", hw.totalMemoryGB)
        let reqGBStr = String(format: "%.1f", Double(totalRequired) / 1_073_741_824.0)
        let budgetGBStr = String(format: "%.1f", Double(safeAIBudget) / 1_073_741_824.0)

        // Check whether a 4-bit quantization would fit if user queried FP16/Q8
        let q4WeightsBytes = UInt64((resolvedParamsB * 1_000_000_000.0 * 0.56).rounded(.up))
        let fitsAtQ4 = (q4WeightsBytes &+ kvBytes &+ overheadBytes) <= safeAIBudget

        if ratio <= 0.55 {
            rating = .excellent
            recommendedFormat = (format == .gguf) ? .mlx : (format ?? .mlx)
            recommendedEngine = preferredEngineForFormat(recommendedFormat, existingEngine: query.modelRef?.engineID)
            recommendedQuant = (bpp > 0.7) ? resolvedQuant : "4-bit"
            reasoning.append("Fits comfortably on \(hw.chipName) (\(totalGBStr) GB unified RAM): needs ~\(reqGBStr) GB vs \(budgetGBStr) GB AI budget.")
            reasoning.append("MLX 4-bit is ~25–35% faster on Apple Silicon unified memory than GGUF.")
        } else if ratio <= 0.85 {
            rating = .good
            recommendedFormat = (format == .gguf) ? .mlx : (format ?? .mlx)
            recommendedEngine = preferredEngineForFormat(recommendedFormat, existingEngine: query.modelRef?.engineID)
            recommendedQuant = "4-bit"
            reasoning.append("Good fit on \(hw.chipName) (\(totalGBStr) GB): needs ~\(reqGBStr) GB within \(budgetGBStr) GB AI budget.")
            reasoning.append("MLX 4-bit is ~25–35% faster on Apple Silicon; keep context at or below \(recommendedMaxContext) tokens.")
        } else if ratio <= 1.05 {
            rating = .tight
            recommendedFormat = .mlx
            recommendedEngine = preferredEngineForFormat(.mlx, existingEngine: query.modelRef?.engineID)
            recommendedQuant = "Q4_K_M / 4-bit"
            reasoning.append("Tight fit on \(hw.chipName) (\(totalGBStr) GB): needs ~\(reqGBStr) GB against \(budgetGBStr) GB safe AI budget.")
            reasoning.append("Close other loaded models and cap context at \(recommendedMaxContext) tokens (or use Q4 KV cache) to avoid swap thrashing.")
        } else {
            rating = .tooLarge
            // Determine whether Strata SSD expert streaming is viable vs truly too large
            let maxStreamableBytes = hw.totalMemoryBytes &* 4 // Up to ~4x RAM via NVMe SSD streaming (e.g. up to ~128 GB weights on 32 GB Mac)
            if resolvedWeightsBytes <= maxStreamableBytes || isMoE {
                recommendedEngine = .strata
                recommendedFormat = .strataPack
                recommendedQuant = "4-bit (Strata Pack)"
                reasoning.append("Too big for \(totalGBStr) GB unified RAM (needs ~\(reqGBStr) GB) — use Strata SSD expert streaming.")
                if isMoE {
                    let activeStr = activeParamsB.map { String(format: "%.1fB active", $0) } ?? "sparse active experts"
                    reasoning.append("MoE architecture (\(activeStr)) pairs especially well with Strata's SSD streaming & Metal offloaded active experts.")
                }
                if fitsAtQ4 && bpp > 0.7 {
                    reasoning.append("Alternatively, a 4-bit quant (~\(String(format: "%.1f", Double(q4WeightsBytes) / 1_073_741_824.0)) GB weights) would fit directly in unified RAM.")
                }
            } else {
                recommendedEngine = .strata
                recommendedFormat = .gguf
                recommendedQuant = "IQ2_XXS / remote cluster"
                reasoning.append("Exceeds \(totalGBStr) GB unified RAM by a wide margin (~\(reqGBStr) GB required); even SSD streaming will be heavily I/O bound.")
            }
        }

        if let gpuCores = hw.gpuCores {
            reasoning.append("Hardware profile: \(hw.chipName) (\(gpuCores)-core GPU, \(totalGBStr) GB unified memory).")
        }

        // 5. Predict generation tok/s using GRDB benchmark history -> fallback to Apple Silicon bandwidth model
        let (predictedTPS, tpsExplanation) = predictTokensPerSecond(
            hardware: hw,
            benchmarks: benchmarks,
            engineID: recommendedEngine,
            format: recommendedFormat,
            totalParamsB: resolvedParamsB,
            activeParamsB: activeParamsB,
            weightsBytes: resolvedWeightsBytes,
            isStreaming: rating == .tooLarge && recommendedFormat == .strataPack
        )
        if let tpsExplanation {
            reasoning.append(tpsExplanation)
        }

        return FitAssessment(
            queryLabel: label,
            rating: rating,
            recommendedEngine: recommendedEngine,
            recommendedFormat: recommendedFormat,
            recommendedQuantization: recommendedQuant,
            estimatedMemory: estimate,
            recommendedMaxContext: recommendedMaxContext,
            estimatedTokensPerSecond: predictedTPS,
            reasoning: reasoning
        )
    }

    public func recordBenchmark(_ record: BenchmarkRecord) async throws {
        try await database.insertBenchmark(record)
    }

    public func recentBenchmarks(limit: Int = 100) async throws -> [BenchmarkRecord] {
        try await database.fetchBenchmarks(limit: limit)
    }

    // MARK: - Context & Throughput Estimation

    private func computeRecommendedMaxContext(
        weightsBytes: UInt64,
        overheadBytes: UInt64,
        budgetBytes: UInt64,
        spec: ModelArchitectureSpec,
        nativeMaxContext: Int?,
        requestedContext: Int
    ) -> Int {
        let baseFootprint = weightsBytes &+ overheadBytes
        guard budgetBytes > baseFootprint else {
            // Model requires streaming or quantization; suggest conservative 4096 context
            return min(nativeMaxContext ?? 4096, 4096)
        }
        let kvBudget = budgetBytes - baseFootprint
        let bytesPerToken = max(1, spec.kvCacheBytes(contextLength: 1))
        let rawMaxTokens = Int(min(UInt64(Int.max), kvBudget / bytesPerToken))

        let standardBuckets = [2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144]
        var chosen = 2048
        for bucket in standardBuckets where bucket <= rawMaxTokens {
            chosen = bucket
        }
        if let nativeMaxContext, nativeMaxContext > 0 {
            chosen = min(chosen, nativeMaxContext)
        }
        return max(2048, min(chosen, max(requestedContext, 131072)))
    }

    private func preferredEngineForFormat(_ format: ModelFormat, existingEngine: EngineID?) -> EngineID {
        if let existing = existingEngine, existing != .huggingFaceCache {
            return existing
        }
        switch format {
        case .mlx, .ollamaTensor:
            return .mlxLM
        case .strataPack:
            return .strata
        case .gguf:
            return .llamaCpp
        case .appleFoundation:
            return .appleFoundationModels
        default:
            return .ollama
        }
    }

    private func predictTokensPerSecond(
        hardware: HardwareProfile,
        benchmarks: [BenchmarkRecord],
        engineID: EngineID,
        format: ModelFormat,
        totalParamsB: Double,
        activeParamsB: Double?,
        weightsBytes: UInt64,
        isStreaming: Bool
    ) -> (Double, String?) {
        let effectiveParamsB = activeParamsB ?? totalParamsB

        // 1. Try local GRDB benchmark history on matching chip & format/engine first
        let sameChip = benchmarks.filter {
            $0.chipName.localizedCaseInsensitiveContains(hardware.chipName)
                || hardware.chipName.localizedCaseInsensitiveContains($0.chipName)
        }
        let formatMatches = sameChip.filter { $0.format == format || $0.engineID == engineID }
        let pool = formatMatches.isEmpty ? sameChip : formatMatches

        if let best = pool.min(by: { lhs, rhs in
            let lp = lhs.parameterCountBillions ?? totalParamsB
            let rp = rhs.parameterCountBillions ?? totalParamsB
            return abs(lp - effectiveParamsB) < abs(rp - effectiveParamsB)
        }), best.generationTokensPerSecond > 0 {
            let benchParams = max(0.5, best.parameterCountBillions ?? effectiveParamsB)
            let scale = benchParams / max(0.5, effectiveParamsB)
            let clampedScale = min(4.0, max(0.2, scale))
            let predicted = ((best.generationTokensPerSecond * clampedScale) * 10.0).rounded() / 10.0
            return (
                max(0.5, predicted),
                "Predicted ~\(String(format: "%.1f", predicted)) tok/s calibrated from local \(best.modelID) benchmark (\(String(format: "%.1f", best.generationTokensPerSecond)) tok/s)."
            )
        }

        // 2. Fallback: Apple Silicon memory-bandwidth model
        let bandwidthGBs = Self.estimatedMemoryBandwidthGBs(chipName: hardware.chipName)
        let activeFraction = (activeParamsB != nil && totalParamsB > 0)
            ? min(1.0, max(0.05, (activeParamsB! / totalParamsB) * 1.15))
            : 1.0
        let activeWeightsGB = max(0.25, (Double(weightsBytes) / 1_000_000_000.0) * activeFraction)

        let efficiency: Double
        if isStreaming {
            // SSD streaming bounded by NVMe read speed (~5-7 GB/s on Apple Silicon) + RAM resident hot experts
            let ssdEffectiveGBs = activeParamsB != nil ? min(bandwidthGBs * 0.22, 42.0) : 14.0
            let tps = max(1.0, ((ssdEffectiveGBs / activeWeightsGB) * 10.0).rounded() / 10.0)
            return (
                tps,
                "Estimated ~\(String(format: "%.1f", tps)) tok/s with Strata SSD expert streaming on \(hardware.chipName)."
            )
        } else {
            switch format {
            case .mlx, .ollamaTensor:
                efficiency = 0.78
            case .gguf:
                efficiency = 0.62
            default:
                efficiency = 0.65
            }
        }

        let rawTPS = (bandwidthGBs * efficiency) / activeWeightsGB
        let clampedTPS = max(1.0, min(350.0, (rawTPS * 10.0).rounded() / 10.0))
        return (
            clampedTPS,
            "Estimated ~\(String(format: "%.1f", clampedTPS)) tok/s from \(hardware.chipName) memory bandwidth (~\(Int(bandwidthGBs)) GB/s)."
        )
    }

    /// Approximate unified memory bandwidth (GB/s) for Apple Silicon SoCs.
    public static func estimatedMemoryBandwidthGBs(chipName: String) -> Double {
        let lower = chipName.lowercased()
        if lower.contains("m4 ultra") { return 819 }
        if lower.contains("m4 max") { return 546 }
        if lower.contains("m4 pro") { return 273 }
        if lower.contains("m4") { return 120 }

        if lower.contains("m3 ultra") { return 800 }
        if lower.contains("m3 max") { return 400 }
        if lower.contains("m3 pro") { return 150 }
        if lower.contains("m3") { return 100 }

        if lower.contains("m2 ultra") { return 800 }
        if lower.contains("m2 max") { return 400 }
        if lower.contains("m2 pro") { return 200 }
        if lower.contains("m2") { return 100 }

        if lower.contains("m1 ultra") { return 800 }
        if lower.contains("m1 max") { return 400 }
        if lower.contains("m1 pro") { return 200 }
        if lower.contains("m1") { return 68 }

        return 200 // Sensible Apple Silicon Pro baseline
    }

    // MARK: - URL & Identifier Parsing Helpers

    public static func extractHuggingFaceRepoID(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed),
           let host = url.host?.lowercased(),
           host.contains("huggingface.co") || host == "hf.co" {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if parts.count >= 2 {
                return "\(parts[0])/\(parts[1])"
            }
            if let first = parts.first {
                return first
            }
        }
        return trimmed
    }

    public static func parseMoEActiveBillions(from text: String) -> Double? {
        let lower = text.lowercased()
        // Matches patterns like "35B-A3B", "30B-A3B", "235B-A22B", "A17B"
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^a-z0-9])a(\d+(?:\.\d+)?)\s*b(?=$|[^a-z0-9])"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r1 = Range(match.range(at: 1), in: lower),
           let value = Double(lower[r1]),
           value >= 0.5 && value <= 200 {
            return value
        }
        // Mixtral 8x7B -> ~12.9B active
        if lower.contains("8x7b") { return 12.9 }
        if lower.contains("8x22b") { return 39.0 }
        return nil
    }

    public static func looksLikeMoE(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("moe")
            || lower.contains("mixtral")
            || lower.contains("8x7b")
            || lower.contains("8x22b")
            || parseMoEActiveBillions(from: lower) != nil
    }

    public static func parseQuantization(from text: String) -> String? {
        let upper = text.uppercased()
        let patterns = [
            "Q4_K_M", "Q4_K_S", "Q4_0", "Q5_K_M", "Q5_K_S", "Q6_K", "Q8_0",
            "Q3_K_M", "Q3_K_L", "Q2_K", "IQ4_XS", "IQ3_XXS", "IQ2_XXS",
            "NVFP4", "MXFP4", "FP16", "BF16", "FP8", "AWQ", "GPTQ",
            "4BIT", "4-BIT", "6BIT", "6-BIT", "8BIT", "8-BIT", "3BIT", "3-BIT", "2BIT", "2-BIT",
        ]
        for token in patterns where upper.contains(token) {
            return token
        }
        return nil
    }

    public static func parseFormat(from text: String) -> ModelFormat? {
        let lower = text.lowercased()
        if lower.contains("mlx") { return .mlx }
        if lower.contains("gguf") { return .gguf }
        if lower.contains("strata") || lower.contains(".pack") { return .strataPack }
        return nil
    }
}
