import AppKit
import Foundation
import SwitchboardCore
import SwiftUI

/// Compact Menu Bar Extra popover displaying live Apple Silicon gauges, per-engine quick rows,
/// Smart Router status with Copy URL, prominent "Free RAM Now" panic button, and Open/Quit controls.
public struct MenuBarView: View {
    @Bindable private var store: SwitchboardStore
    @Environment(\.openWindow) private var openWindow
    private let mainWindowID: String

    public init(store: SwitchboardStore, mainWindowID: String = "main") {
        self.store = store
        self.mainWindowID = mainWindowID
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            Divider()
            telemetrySection
            Divider()
            enginesSection
            Divider()
            routerSection
            Divider()
            panicButtonSection
            if let message = store.statusBannerMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let error = store.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            Divider()
            footerActions
        }
        .padding(12)
        .frame(width: 340)
        .task {
            store.startPolling()
        }
    }

    private var headerSection: some View {
        HStack {
            Label("Switchboard", systemImage: "cpu")
                .font(.headline)
            Spacer()
            PillBadge(
                store.connectionMode == .xpcHelper ? "Helper XPC" : (store.connectionMode == .inProcessFallback ? "Local" : "Offline"),
                color: store.connectionMode == .xpcHelper ? .green : (store.connectionMode == .inProcessFallback ? .blue : .orange)
            )
            Button {
                Task { await store.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh now")
        }
    }

    @ViewBuilder
    private var telemetrySection: some View {
        if let metrics = store.systemMetrics {
            VStack(alignment: .leading, spacing: 8) {
                MemoryPressureBar(metrics: metrics)

                HStack(spacing: 8) {
                    compactGaugePill(
                        label: "Swap",
                        value: SwitchboardFormatters.formatBytes(metrics.swapUsedBytes),
                        color: metrics.swapUsedBytes > 2 * 1_073_741_824 ? .orange : .secondary
                    )
                    compactGaugePill(
                        label: "GPU",
                        value: metrics.gpuUtilizationPercent.map { String(format: "%.0f%%", $0) } ?? "—",
                        color: (metrics.gpuUtilizationPercent ?? 0) > 85 ? .orange : .blue
                    )
                    compactGaugePill(
                        label: "SoC",
                        value: SwitchboardFormatters.thermalLabel(metrics.thermalState),
                        color: SwitchboardFormatters.thermalColor(metrics.thermalState)
                    )
                }
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text("Reading Apple Silicon telemetry…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func compactGaugePill(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                StatusDot(color: color, size: 6)
                Text(value)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var enginesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Engines")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                let activeCount = store.engines.filter { $0.apiServing || $0.daemonRunning }.count
                Text("\(activeCount)/\(store.engines.count) active")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if store.engines.isEmpty {
                Text("No local AI engines detected yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(store.engines) { engine in
                            engineQuickRow(engine)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private func engineQuickRow(_ engine: EngineStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatusDot(color: SwitchboardFormatters.engineStateColor(engine), size: 8)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(engine.displayName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        if engine.managementMode == .observed {
                            PillBadge("Observed", color: .secondary)
                        } else if engine.state == .daemonOnly {
                            PillBadge("Daemon Only", color: .orange)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(SwitchboardFormatters.engineStateLabel(engine))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let portBadge = SwitchboardFormatters.formatEndpointPortBadge(engine.endpoint, engineID: engine.engineID) {
                            Text(portBadge)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if engine.managementMode == .managed && engine.installed {
                    if engine.apiServing {
                        Button("Stop") {
                            Task { await store.stopEngine(engine.engineID) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    } else {
                        Button("Start") {
                            Task { await store.startEngine(engine.engineID) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
            }

            if !engine.loadedModels.isEmpty {
                ForEach(engine.loadedModels) { model in
                    HStack(spacing: 6) {
                        Image(systemName: "cube.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(model.modelID)
                            .font(.caption2)
                            .lineLimit(1)
                        Spacer()
                        if let ram = model.vramBytes ?? model.sizeBytes {
                            Text(SwitchboardFormatters.formatBytes(ram))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if model.canUnload && engine.managementMode == .managed {
                            Button("Unload") {
                                Task { await store.unloadRunningModel(model) }
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                        }
                    }
                    .padding(.leading, 14)
                }
            }
        }
        .padding(7)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var routerSection: some View {
        let status = store.routerStatus
        return HStack(spacing: 8) {
            StatusDot(color: status.isRunning ? .green : .secondary, size: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Smart Router")
                    .font(.caption.weight(.semibold))
                Text(status.baseURLString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                SwitchboardFormatters.copyToPasteboard(status.baseURLString)
                store.statusBannerMessage = "Copied \(status.baseURLString)"
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }

    private var panicButtonSection: some View {
        Button {
            Task { await store.freeRAMNow(includeObserved: false) }
        } label: {
            HStack {
                Image(systemName: "flame.fill")
                Text("Free RAM Now")
                    .fontWeight(.semibold)
                Spacer()
                let loadedCount = store.allLoadedModels.count
                if loadedCount > 0 {
                    Text("\(loadedCount) loaded")
                        .font(.caption2)
                        .opacity(0.9)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .controlSize(.regular)
    }

    private var footerActions: some View {
        HStack {
            Button {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: mainWindowID)
            } label: {
                Label("Open Switchboard", systemImage: "macwindow")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Quits the Switchboard UI app. SwitchboardHelper continues running in the background if installed as a LaunchAgent.")
        }
    }
}
