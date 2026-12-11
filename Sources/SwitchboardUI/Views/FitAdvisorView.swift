import Foundation
import Observation
import SwitchboardCore
import SwiftUI

public enum FitInputMode: String, CaseIterable, Identifiable, Sendable {
    case localModel = "Local Model"
    case huggingFaceURL = "Hugging Face URL"

    public var id: String { rawValue }
}

@Observable
@MainActor
final class FitAdvisorUIState {
    var inputMode: FitInputMode = .localModel
    var selectedLocalModelID: String = ""
    var huggingFaceInput: String = "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF"
    var manualParamsBillions: Double = 14.0
    var useManualParams: Bool = false
    var quantization: String = "Q4_K_M"
    var targetContextLength: Double = 16384
}

/// Fit Advisor: evaluate local models OR Hugging Face URLs against this Apple Silicon Mac's unified RAM,
/// showing fit verdict badge, weights + KV RAM breakdown, max context slider, recommended engine/format, and predicted tok/s.
public struct FitAdvisorView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = FitAdvisorUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(
                    "Fit Advisor",
                    subtitle: hardwareBudgetSubtitle
                )

                inputCard

                if let result = store.fitResult {
                    assessmentResultCard(result)
                }
            }
            .padding(20)
        }
        .task {
            if uiState.selectedLocalModelID.isEmpty, let first = store.allKnownModels.first {
                uiState.selectedLocalModelID = first.id
            }
        }
    }

    private var hardwareBudgetSubtitle: String {
        if let hw = store.hardwareProfile {
            return "\(hw.chipName) • Recommended GPU working set: \(SwitchboardFormatters.formatBytes(hw.recommendedMaxWorkingSetBytes)) of \(SwitchboardFormatters.formatBytes(hw.totalMemoryBytes))"
        }
        return "Estimate unified RAM, KV cache, optimal engine/format, and generation speed on your Mac"
    }

    private var inputCard: some View {
        let localModels = store.allKnownModels
        return SurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                Picker("Model Source", selection: $uiState.inputMode) {
                    ForEach(FitInputMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                switch uiState.inputMode {
                case .localModel:
                    if localModels.isEmpty {
                        Text("No local models indexed yet. Scan your Model Vault or switch to Hugging Face URL mode.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Select Local Model", selection: $uiState.selectedLocalModelID) {
                            ForEach(localModels) { model in
                                Text("\(model.namespacedID) (\(SwitchboardFormatters.formatBytes(model.sizeBytes)))")
                                    .tag(model.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                case .huggingFaceURL:
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Paste Hugging Face URL or repo (e.g. mlx-community/Qwen2.5-32B-Instruct-4bit)", text: $uiState.huggingFaceInput)
                            .textFieldStyle(.roundedBorder)

                        HStack(spacing: 12) {
                            Toggle("Override Parameters (B)", isOn: $uiState.useManualParams)
                                .toggleStyle(.checkbox)
                            if uiState.useManualParams {
                                Slider(value: $uiState.manualParamsBillions, in: 1...120, step: 1)
                                Text("\(Int(uiState.manualParamsBillions))B")
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 44, alignment: .trailing)
                            }
                            Spacer()
                            TextField("Quant", text: $uiState.quantization)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Target Context Length")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(SwitchboardFormatters.formatContextLength(Int(uiState.targetContextLength))) tokens")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    Slider(value: $uiState.targetContextLength, in: 2048...131072, step: 2048)
                }

                HStack {
                    Spacer()
                    Button {
                        runEvaluation()
                    } label: {
                        Label(store.isEvaluatingFit ? "Evaluating…" : "Evaluate Fit", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isEvaluatingFit || !canEvaluate)
                }
            }
        }
    }

    private var canEvaluate: Bool {
        switch uiState.inputMode {
        case .localModel:
            return !store.allKnownModels.isEmpty
        case .huggingFaceURL:
            return !uiState.huggingFaceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func runEvaluation() {
        let contextLen = Int(uiState.targetContextLength)
        let query: FitQuery
        switch uiState.inputMode {
        case .localModel:
            let model = store.allKnownModels.first(where: { $0.id == uiState.selectedLocalModelID })
                ?? store.allKnownModels.first
            query = FitQuery(
                modelRef: model,
                parameterCountBillions: model?.parameterCountBillions,
                quantization: model?.quantization,
                sizeBytes: model?.sizeBytes,
                targetContextLength: contextLen
            )
        case .huggingFaceURL:
            query = FitQuery(
                huggingFaceURLOrRepo: uiState.huggingFaceInput.trimmingCharacters(in: .whitespacesAndNewlines),
                parameterCountBillions: uiState.useManualParams ? uiState.manualParamsBillions : nil,
                quantization: uiState.quantization.isEmpty ? nil : uiState.quantization,
                targetContextLength: contextLen
            )
        }
        Task { await store.evaluateFit(query) }
    }

    private func assessmentResultCard(_ result: FitAssessment) -> some View {
        let ratingColor = SwitchboardFormatters.fitRatingColor(result.rating)
        let maxBudget = store.hardwareProfile?.recommendedMaxWorkingSetBytes
            ?? store.systemMetrics?.totalMemoryBytes
            ?? (24 * 1_073_741_824)

        return SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.queryLabel)
                            .font(.title3.weight(.bold))
                        Text("Estimated total unified memory: \(SwitchboardFormatters.formatBytes(result.estimatedMemory.totalEstimatedBytes)) at \(SwitchboardFormatters.formatContextLength(result.estimatedMemory.contextLength)) ctx")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    PillBadge(SwitchboardFormatters.fitRatingLabel(result.rating), color: ratingColor, icon: "checkmark.seal.fill")
                }

                // Stacked RAM breakdown bar (Weights + KV Cache + Overhead)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Memory Footprint Breakdown vs Working Set (\(SwitchboardFormatters.formatBytes(maxBudget)))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    GeometryReader { geo in
                        let denom = max(Double(maxBudget), Double(result.estimatedMemory.totalEstimatedBytes), 1)
                        let wFrac = Double(result.estimatedMemory.weightsBytes) / denom
                        let kvFrac = Double(result.estimatedMemory.kvCacheBytes) / denom
                        let ovFrac = Double(result.estimatedMemory.overheadBytes) / denom
                        HStack(spacing: 1) {
                            Rectangle()
                                .fill(Color.blue)
                                .frame(width: max(2, geo.size.width * wFrac))
                            Rectangle()
                                .fill(Color.purple)
                                .frame(width: max(2, geo.size.width * kvFrac))
                            Rectangle()
                                .fill(Color.orange)
                                .frame(width: max(2, geo.size.width * ovFrac))
                            Spacer(minLength: 0)
                        }
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                    }
                    .frame(height: 12)

                    HStack(spacing: 16) {
                        legendItem(color: .blue, label: "Weights", value: SwitchboardFormatters.formatBytes(result.estimatedMemory.weightsBytes))
                        legendItem(color: .purple, label: "KV Cache", value: SwitchboardFormatters.formatBytes(result.estimatedMemory.kvCacheBytes))
                        legendItem(color: .orange, label: "Overhead", value: SwitchboardFormatters.formatBytes(result.estimatedMemory.overheadBytes))
                    }
                }

                // Recommendation grid
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ],
                    spacing: 10
                ) {
                    recommendationStat(
                        title: "Recommended Engine",
                        value: result.recommendedEngine.map(SwitchboardFormatters.engineDisplayName) ?? "Any"
                    )
                    recommendationStat(
                        title: "Best Format / Quant",
                        value: [
                            result.recommendedFormat.map(SwitchboardFormatters.formatBadgeTitle),
                            result.recommendedQuantization,
                        ].compactMap { $0 }.joined(separator: " • ")
                    )
                    recommendationStat(
                        title: "Max Safe Context",
                        value: SwitchboardFormatters.formatContextLength(result.recommendedMaxContext)
                    )
                    recommendationStat(
                        title: "Predicted Speed",
                        value: SwitchboardFormatters.formatTokensPerSecond(result.estimatedTokensPerSecond)
                    )
                }

                if !result.reasoning.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Analysis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(result.reasoning, id: \.self) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "sparkle")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                                    .padding(.top, 2)
                                Text(line)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }
        }
    }

    private func legendItem(color: Color, label: String, value: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text("\(label): \(value)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func recommendationStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
