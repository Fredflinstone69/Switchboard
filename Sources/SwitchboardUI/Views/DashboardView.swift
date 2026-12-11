import Foundation
import Observation
import SwitchboardCore
import SwiftUI

/// Observable sheet state for loading a model into a selected engine from `DashboardView`.
@Observable
@MainActor
final class DashboardLoadSheetState {
    var targetEngine: EngineStatus?
    var selectedModelID: String = ""
    var contextLength: Double = 8192
}

/// Main Dashboard displaying live Apple Silicon telemetry and all detected Tier 1/2 (+ optional Tier 3) engines.
public struct DashboardView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var loadSheet = DashboardLoadSheetState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                telemetryStrip
                enginesSection
            }
            .padding(20)
        }
        .sheet(item: $loadSheet.targetEngine) { engine in
            loadModelSheet(for: engine)
        }
    }

    private var headerRow: some View {
        SectionHeader(
            "Dashboard",
            subtitle: hardwareSubtitle
        ) {
            HStack(spacing: 8) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(store.isRefreshing)

                Button {
                    Task { await store.freeRAMNow(includeObserved: false) }
                } label: {
                    Label("Free RAM Now", systemImage: "flame.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
    }

    private var hardwareSubtitle: String {
        if let hw = store.hardwareProfile {
            return "\(hw.chipName) • \(String(format: "%.0f GB", hw.totalMemoryGB)) Unified Memory • macOS \(hw.macOSVersion)"
        }
        return "Local AI Engine Control Center"
    }

    @ViewBuilder
    private var telemetryStrip: some View {
        if let metrics = store.systemMetrics {
            VStack(spacing: 12) {
                SurfaceCard {
                    MemoryPressureBar(metrics: metrics)
                }

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12),
                    ],
                    spacing: 12
                ) {
                    TelemetryMetricTile(
                        title: "Swap Used",
                        value: SwitchboardFormatters.formatBytes(metrics.swapUsedBytes),
                        subtitle: metrics.swapTotalBytes > 0
                            ? "of \(SwitchboardFormatters.formatBytes(metrics.swapTotalBytes)) allocated"
                            : "No swap pressure",
                        icon: "arrow.left.arrow.right.square",
                        tint: metrics.swapUsedBytes > 2 * 1_073_741_824 ? .orange : .green,
                        progress: metrics.swapTotalBytes > 0
                            ? Double(metrics.swapUsedBytes) / Double(metrics.swapTotalBytes)
                            : 0
                    )

                    let gpuPct = metrics.gpuUtilizationPercent
                    TelemetryMetricTile(
                        title: "Apple GPU",
                        value: gpuPct.map { String(format: "%.0f%%", $0) } ?? "Idle",
                        subtitle: "Metal unified compute",
                        icon: "cpu.fill",
                        tint: (gpuPct ?? 0) > 85 ? .orange : .blue,
                        progress: gpuPct.map { $0 / 100.0 }
                    )

                    TelemetryMetricTile(
                        title: "SoC Thermal",
                        value: SwitchboardFormatters.thermalLabel(metrics.thermalState),
                        subtitle: SwitchboardFormatters.thermalApproximateTemp(metrics.thermalState),
                        icon: "thermometer.medium",
                        tint: SwitchboardFormatters.thermalColor(metrics.thermalState)
                    )

                    let loadedCount = store.allLoadedModels.count
                    let loadedRAM = store.allLoadedModels.compactMap { $0.vramBytes ?? $0.sizeBytes }.reduce(0, +)
                    TelemetryMetricTile(
                        title: "Active Models",
                        value: "\(loadedCount)",
                        subtitle: loadedCount > 0
                            ? "\(SwitchboardFormatters.formatBytes(loadedRAM)) estimated RAM"
                            : "All engines idle",
                        icon: "cube.transparent",
                        tint: loadedCount > 0 ? .purple : .secondary
                    )
                }
            }
        } else {
            SurfaceCard {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for live telemetry from SwitchboardHelper…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var enginesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Detected Engines")
                    .font(.headline)
                Spacer()
                if store.appSettings.tier3Flags.anyEnabled {
                    PillBadge("Tier 3 Enabled", color: .purple)
                }
            }

            if store.engines.isEmpty {
                SurfaceCard {
                    VStack(spacing: 8) {
                        Image(systemName: "server.rack")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Engines Discovered")
                            .font(.headline)
                        Text("Install Ollama, LM Studio, Strata, llama.cpp, or mlx-lm and click Refresh.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 340), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(store.engines) { engine in
                        engineCard(engine)
                    }
                }
            }
        }
    }

    private func engineCard(_ engine: EngineStatus) -> some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    StatusDot(color: SwitchboardFormatters.engineStateColor(engine), size: 10)
                        .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(engine.displayName)
                                .font(.headline)
                            if let version = engine.version {
                                Text("v\(version)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 6) {
                            PillBadge(
                                SwitchboardFormatters.engineStateLabel(engine),
                                color: SwitchboardFormatters.engineStateColor(engine)
                            )
                            PillBadge("Tier \(engine.tier.rawValue)", color: .secondary)
                            if engine.managementMode == .observed {
                                PillBadge("Observed", color: .indigo, icon: "eye")
                            } else if engine.managementMode == .statusOnly {
                                PillBadge("Status Only", color: .secondary)
                            }
                        }
                    }

                    Spacer()

                    engineControlButtons(engine)
                }

                // Daemon vs API Serving explicit status row
                HStack(spacing: 12) {
                    Label(
                        engine.daemonRunning ? "Daemon: ON" : "Daemon: OFF",
                        systemImage: engine.daemonRunning ? "checkmark.circle.fill" : "circle"
                    )
                    .font(.caption)
                    .foregroundStyle(engine.daemonRunning ? .green : .secondary)

                    Label(
                        engine.apiServing ? "API: Serving" : "API: Off",
                        systemImage: engine.apiServing ? "network" : "network.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(engine.apiServing ? .green : (engine.daemonRunning ? .orange : .secondary))

                    if let endpointLabel = SwitchboardFormatters.formatEngineEndpoint(engine.endpoint, engineID: engine.engineID) {
                        Text(endpointLabel)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if let errorMsg = engine.errorMessage {
                    Text(errorMsg)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }

                Divider()

                // Loaded models section
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Loaded Models (\(engine.loadedModels.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if engine.managementMode == .managed && engine.installed {
                            Button {
                                openLoadSheet(for: engine)
                            } label: {
                                Label("Load Model…", systemImage: "plus.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    if engine.loadedModels.isEmpty {
                        Text("No models loaded in unified memory")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(engine.loadedModels) { model in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(model.modelID)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        if let format = model.format {
                                            Text(SwitchboardFormatters.formatBadgeTitle(format))
                                        }
                                        if let quant = model.quantization {
                                            Text(quant)
                                        }
                                        if let ctx = model.contextLength {
                                            Text("ctx \(SwitchboardFormatters.formatContextLength(ctx))")
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let ram = model.vramBytes ?? model.sizeBytes {
                                    Text(SwitchboardFormatters.formatBytes(ram))
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                }
                                if model.canUnload && engine.managementMode == .managed {
                                    Button("Unload") {
                                        Task { await store.unloadRunningModel(model) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .tint(.orange)
                                }
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func engineControlButtons(_ engine: EngineStatus) -> some View {
        if !engine.installed || engine.state == .notInstalled {
            Button {
                store.openInstaller(for: engine.engineID)
            } label: {
                Label("Install…", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if engine.managementMode == .managed && engine.installed {
            HStack(spacing: 6) {
                if engine.apiServing {
                    Button("Stop") {
                        Task { await store.stopEngine(engine.engineID) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(engine.state == .daemonOnly ? "Start API" : "Start") {
                        Task { await store.startEngine(engine.engineID) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }

    private func openLoadSheet(for engine: EngineStatus) {
        let models = store.engineModels[engine.engineID] ?? []
        loadSheet.selectedModelID = models.first?.engineModelID ?? ""
        loadSheet.contextLength = Double(models.first?.contextLength ?? 8192)
        loadSheet.targetEngine = engine
    }

    private func loadModelSheet(for engine: EngineStatus) -> some View {
        let available = store.engineModels[engine.engineID] ?? []
        return VStack(alignment: .leading, spacing: 14) {
            Text("Load Model in \(engine.displayName)")
                .font(.headline)

            if available.isEmpty {
                TextField("Model identifier (e.g. qwen3.5:4b)", text: $loadSheet.selectedModelID)
                    .textFieldStyle(.roundedBorder)
            } else {
                Picker("Model", selection: $loadSheet.selectedModelID) {
                    ForEach(available) { ref in
                        Text("\(ref.displayName) (\(SwitchboardFormatters.formatBytes(ref.sizeBytes)))")
                            .tag(ref.engineModelID)
                    }
                }
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Context Window")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(SwitchboardFormatters.formatContextLength(Int(loadSheet.contextLength)))
                        .font(.caption.monospacedDigit())
                }
                Slider(value: $loadSheet.contextLength, in: 2048...131072, step: 2048)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    loadSheet.targetEngine = nil
                }
                Button("Load") {
                    let chosen = available.first(where: { $0.engineModelID == loadSheet.selectedModelID })
                        ?? ModelRef(engineID: engine.engineID, engineModelID: loadSheet.selectedModelID)
                    let opts = ModelLoadOptions(contextLength: Int(loadSheet.contextLength))
                    loadSheet.targetEngine = nil
                    Task { await store.loadModel(chosen, options: opts) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(loadSheet.selectedModelID.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
