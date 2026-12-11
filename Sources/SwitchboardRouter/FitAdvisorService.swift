import Foundation
import SwitchboardCore

/// Scaffold for FitAdvisor owned by the `router` worker.
public actor FitAdvisorService: FitAdvisorProtocol {
    private let database: DatabaseManager
    private let systemMonitor: any SystemMonitorProtocol

    public init(database: DatabaseManager, systemMonitor: any SystemMonitorProtocol) {
        self.database = database
        self.systemMonitor = systemMonitor
    }

    public func assess(_ query: FitQuery) async throws -> FitAssessment {
        let hw = await systemMonitor.hardwareProfile()
        let weights = query.sizeBytes ?? query.modelRef?.sizeBytes ?? 0
        let kvBytes = UInt64(query.targetContextLength) * 131_072
        let estimate = MemoryEstimate(
            weightsBytes: weights,
            kvCacheBytes: kvBytes,
            overheadBytes: 512 * 1_048_576,
            contextLength: query.targetContextLength
        )
        let budget = hw.recommendedMaxWorkingSetBytes
        let rating: FitRating
        if estimate.totalEstimatedBytes <= budget / 2 {
            rating = .excellent
        } else if estimate.totalEstimatedBytes <= UInt64(Double(budget) * 0.85) {
            rating = .good
        } else if estimate.totalEstimatedBytes <= budget {
            rating = .tight
        } else {
            rating = .tooLarge
        }
        return FitAssessment(
            queryLabel: query.modelRef?.displayName ?? query.huggingFaceURLOrRepo ?? "Custom Model",
            rating: rating,
            recommendedEngine: .ollama,
            recommendedFormat: query.modelRef?.format ?? .mlx,
            recommendedQuantization: query.quantization ?? "4-bit",
            estimatedMemory: estimate,
            recommendedMaxContext: query.targetContextLength,
            estimatedTokensPerSecond: nil,
            reasoning: ["Evaluated against \(String(format: "%.0f", hw.totalMemoryGB)) GB unified memory."]
        )
    }

    public func recordBenchmark(_ record: BenchmarkRecord) async throws {
        try await database.insertBenchmark(record)
    }

    public func recentBenchmarks(limit: Int = 100) async throws -> [BenchmarkRecord] {
        try await database.fetchBenchmarks(limit: limit)
    }
}
