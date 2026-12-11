import Foundation
import SwitchboardCore
import SwiftUI

/// Memory Traffic Cop configuration, per-engine idle timeout sliders, active loaded models,
/// and active eviction confirmation modal.
public struct TrafficCopView: View {
    @Bindable private var store: SwitchboardStore

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(
                    "Memory Traffic Cop",
                    subtitle: "Unified memory budget governance, LRU eviction policy, and idle auto-unload timeouts"
                ) {
                    Button {
                        Task { await store.freeRAMNow(includeObserved: false) }
                    } label: {
                        Label("Free RAM Now", systemImage: "flame.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

                if let metrics = store.systemMetrics {
                    SurfaceCard {
                        MemoryPressureBar(metrics: metrics)
                    }
                }

                if let prompt = store.pendingEvictionPrompt {
                    EvictionApprovalCard(prompt: prompt) { approve in
                        Task { await store.approveEviction(approve: approve) }
                    }
                }

                policyCard
                perEngineIdleTimeoutsCard
                activeModelsCard
            }
            .padding(20)
        }
    }

    private var policyCard: some View {
        let modeBinding = Binding<MemoryEnforcementMode>(
            get: { store.memoryPolicy.enforcementMode },
            set: { newMode in
                var updated = store.memoryPolicy
                updated.enforcementMode = newMode
                Task { await store.updateMemoryPolicy(updated) }
            }
        )
        let reserveGiBBinding = Binding<Double>(
            get: { Double(store.memoryPolicy.safetyReserveBytes) / 1_073_741_824.0 },
            set: { newGiB in
                var updated = store.memoryPolicy
                updated.safetyReserveBytes = UInt64(max(1.0, newGiB) * 1_073_741_824.0)
                store.memoryPolicy = updated
            }
        )
        let maxRatioBinding = Binding<Double>(
            get: { store.memoryPolicy.maxAIMemoryRatio },
            set: { newRatio in
                var updated = store.memoryPolicy
                updated.maxAIMemoryRatio = newRatio
                store.memoryPolicy = updated
            }
        )
        let respectObservedBinding = Binding<Bool>(
            get: { store.memoryPolicy.respectObservedEngines },
            set: { newValue in
                var updated = store.memoryPolicy
                updated.respectObservedEngines = newValue
                Task { await store.updateMemoryPolicy(updated) }
            }
        )
        let globalIdleMinutesBinding = Binding<Double>(
            get: { Double(store.memoryPolicy.idleUnloadTimeoutSeconds ?? 0) / 60.0 },
            set: { minutes in
                var updated = store.memoryPolicy
                let secs = Int((minutes * 60.0).rounded())
                updated.idleUnloadTimeoutSeconds = secs > 0 ? secs : nil
                store.memoryPolicy = updated
            }
        )

        return SurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Enforcement Policy")
                        .font(.headline)
                    Spacer()
                    Button("Save Policy") {
                        Task { await store.updateMemoryPolicy(store.memoryPolicy) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Picker("When Loading Exceeds Budget", selection: modeBinding) {
                    Text("Ask Before Unloading").tag(MemoryEnforcementMode.ask)
                    Text("Auto-Unload LRU").tag(MemoryEnforcementMode.autoUnloadLRU)
                    Text("Refuse Load").tag(MemoryEnforcementMode.refuse)
                }
                .pickerStyle(.segmented)

                Text(policyDescription(store.memoryPolicy.enforcementMode))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("macOS Safety Reserve")
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.1f GB reserved", reserveGiBBinding.wrappedValue))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: reserveGiBBinding, in: 2...16, step: 0.5)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Max Unified RAM for AI Models")
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.0f%%", maxRatioBinding.wrappedValue * 100))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: maxRatioBinding, in: 0.40...0.90, step: 0.05)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Global Idle Auto-Unload Timeout")
                            .font(.subheadline)
                        Spacer()
                        let secs = store.memoryPolicy.idleUnloadTimeoutSeconds ?? 0
                        Text(secs > 0 ? SwitchboardFormatters.formatDuration(seconds: Double(secs)) : "Disabled")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: globalIdleMinutesBinding, in: 0...120, step: 5)
                }

                Toggle("Protect Observed Engines (e.g. Hermes llama-server) from auto-eviction", isOn: respectObservedBinding)
                    .font(.subheadline)
            }
        }
    }

    private var perEngineIdleTimeoutsCard: some View {
        let managedEngines = store.engines.filter { $0.managementMode == .managed && $0.installed }
        return SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Per-Engine Idle Unload Timeouts")
                    .font(.headline)

                if managedEngines.isEmpty {
                    Text("No managed engines detected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(managedEngines) { engine in
                        let timeoutBinding = Binding<Double>(
                            get: { Double(store.idleTimeoutSeconds(for: engine.engineID)) / 60.0 },
                            set: { minutes in
                                store.updateEngineIdleTimeout(
                                    engineID: engine.engineID,
                                    seconds: Int((minutes * 60.0).rounded())
                                )
                            }
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                StatusDot(color: SwitchboardFormatters.engineStateColor(engine), size: 7)
                                Text(engine.displayName)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                let secs = store.idleTimeoutSeconds(for: engine.engineID)
                                Text(secs > 0 ? SwitchboardFormatters.formatDuration(seconds: Double(secs)) : "Never")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: timeoutBinding, in: 0...120, step: 5)
                        }
                    }
                }
            }
        }
    }

    private var activeModelsCard: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Loaded Models in Unified Memory (\(store.allLoadedModels.count))")
                    .font(.headline)

                if store.allLoadedModels.isEmpty {
                    Text("No models are currently loaded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.allLoadedModels) { model in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.namespacedID)
                                    .font(.subheadline.weight(.medium).monospaced())
                                if let lastUsed = model.lastUsedAt {
                                    Text("Last active \(lastUsed, style: .relative) ago")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let ram = model.vramBytes ?? model.sizeBytes {
                                Text(SwitchboardFormatters.formatBytes(ram))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                            }
                            if model.canUnload {
                                Button("Unload") {
                                    Task { await store.unloadRunningModel(model) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(.orange)
                            }
                        }
                    }
                }
            }
        }
    }

    private func policyDescription(_ mode: MemoryEnforcementMode) -> String {
        switch mode {
        case .ask:
            return "Prompts you with an eviction approval sheet listing LRU models to unload whenever a new load would breach your memory budget."
        case .autoUnloadLRU:
            return "Automatically unloads least-recently-used models on managed engines to make room for incoming requests."
        case .refuse:
            return "Strictly refuses new model loads when available unified RAM is below the estimated requirement."
        }
    }
}

/// Reusable modal/card presented when Traffic Cop requires user approval to evict loaded models.
public struct EvictionApprovalCard: View {
    public let prompt: PendingEvictionPrompt
    public let onDecision: (Bool) -> Void

    public init(prompt: PendingEvictionPrompt, onDecision: @escaping (Bool) -> Void) {
        self.prompt = prompt
        self.onDecision = onDecision
    }

    public var body: some View {
        SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Traffic Cop: Memory Budget Approval Required")
                            .font(.headline)
                        Text("Loading \(prompt.requestedModel.displayName) requires \(SwitchboardFormatters.formatBytes(prompt.estimate.totalEstimatedBytes)), but only \(SwitchboardFormatters.formatBytes(prompt.availableBytes)) is free.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 14) {
                    Text("Weights: \(SwitchboardFormatters.formatBytes(prompt.estimate.weightsBytes))")
                    Text("KV Cache: \(SwitchboardFormatters.formatBytes(prompt.estimate.kvCacheBytes))")
                    Text("Overhead: \(SwitchboardFormatters.formatBytes(prompt.estimate.overheadBytes))")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

                if !prompt.suggestedUnloads.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Suggested LRU Models to Unload:")
                            .font(.caption.weight(.semibold))
                        ForEach(prompt.suggestedUnloads) { candidate in
                            HStack {
                                Text("• \(candidate.namespacedID)")
                                    .font(.caption.monospaced())
                                Spacer()
                                if let bytes = candidate.vramBytes ?? candidate.sizeBytes {
                                    Text("Frees ~\(SwitchboardFormatters.formatBytes(bytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                HStack {
                    Spacer()
                    Button("Cancel Load") {
                        onDecision(false)
                    }
                    .buttonStyle(.bordered)
                    Button("Approve Eviction & Load") {
                        onDecision(true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
            }
        }
    }
}
