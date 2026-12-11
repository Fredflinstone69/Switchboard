import AppKit
import Foundation
import Observation
import SwitchboardCore
import SwiftUI

@Observable
@MainActor
final class SettingsUIState {
    var manualFolderPath: String = ""
}

/// Settings view: scan roots manager (custom folders + detected external drives),
/// Tier 3 feature flags, and Background Helper (`launchd`/XPC) connection & install instructions.
public struct SettingsView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = SettingsUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(
                    "Settings",
                    subtitle: "Model Vault scan folders, external drives, Tier 3 feature flags, and SwitchboardHelper daemon"
                )

                scanRootsSection
                externalDrivesSection
                tier3FlagsSection
                backgroundHelperSection
            }
            .padding(20)
        }
        .task {
            store.refreshExternalDrives()
            await store.pingHelper()
        }
    }

    // MARK: - Scan Roots Manager

    private var scanRootsSection: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Model Vault Scan Roots")
                        .font(.headline)
                    Spacer()
                    Button {
                        chooseFolderWithPanel()
                    } label: {
                        Label("Choose Folder…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    TextField("Or enter folder path (e.g. /Volumes/SSD/Models)", text: $uiState.manualFolderPath)
                        .textFieldStyle(.roundedBorder)
                    Button("Add Path") {
                        let path = uiState.manualFolderPath
                        uiState.manualFolderPath = ""
                        Task { await store.addVaultFolder(path: path, sourceKind: .userFolder) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(uiState.manualFolderPath.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if store.vaultFolders.isEmpty {
                    Text("No scan roots loaded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.vaultFolders) { folder in
                        HStack(spacing: 8) {
                            Image(systemName: folder.sourceKind == .externalDrive ? "externaldrive" : "folder")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.path)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    PillBadge(folder.sourceKind.rawValue, color: .blue)
                                    if folder.isReadOnly {
                                        PillBadge("Read-Only", color: .secondary)
                                    }
                                    if let last = folder.lastScannedAt {
                                        Text("Scanned \(last, style: .relative) ago")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer()
                            PillBadge(folder.isEnabled ? "Enabled" : "Paused", color: folder.isEnabled ? .green : .secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func chooseFolderWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Scan Root"
        if panel.runModal() == .OK, let url = panel.url {
            let isExternal = url.path.hasPrefix("/Volumes/")
            Task {
                await store.addVaultFolder(
                    path: url.path,
                    sourceKind: isExternal ? .externalDrive : .userFolder
                )
            }
        }
    }

    // MARK: - Detected External Drives

    private var externalDrivesSection: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Detected External Drives")
                        .font(.headline)
                    Spacer()
                    Button {
                        store.refreshExternalDrives()
                    } label: {
                        Label("Rescan Drives", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }

                if store.externalDrives.isEmpty {
                    Text("No external drives mounted under /Volumes. Connect an external SSD to index or store large models.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.externalDrives) { drive in
                        let alreadyAdded = store.vaultFolders.contains(where: { $0.path == drive.path })
                        HStack {
                            Image(systemName: "externaldrive.fill")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(drive.name)
                                    .font(.subheadline.weight(.medium))
                                Text(drive.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let avail = drive.availableBytes {
                                Text("\(SwitchboardFormatters.formatBytes(avail)) free")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if alreadyAdded {
                                PillBadge("In Vault", color: .green)
                            } else {
                                Button("Add to Vault") {
                                    Task { await store.addVaultFolder(path: drive.path, sourceKind: .externalDrive) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tier 3 Feature Flags

    private var tier3FlagsSection: some View {
        let drawThingsBinding = Binding<Bool>(
            get: { store.appSettings.tier3Flags.enableDrawThings },
            set: { val in
                var flags = store.appSettings.tier3Flags
                flags.enableDrawThings = val
                store.updateTier3Flags(flags)
            }
        )
        let comfyUIBinding = Binding<Bool>(
            get: { store.appSettings.tier3Flags.enableComfyUI },
            set: { val in
                var flags = store.appSettings.tier3Flags
                flags.enableComfyUI = val
                store.updateTier3Flags(flags)
            }
        )
        let whisperBinding = Binding<Bool>(
            get: { store.appSettings.tier3Flags.enableWhisperCpp },
            set: { val in
                var flags = store.appSettings.tier3Flags
                flags.enableWhisperCpp = val
                store.updateTier3Flags(flags)
            }
        )
        let ttsBinding = Binding<Bool>(
            get: { store.appSettings.tier3Flags.enableLocalTTS },
            set: { val in
                var flags = store.appSettings.tier3Flags
                flags.enableLocalTTS = val
                store.updateTier3Flags(flags)
            }
        )

        return SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Tier 3 Engine Feature Flags")
                        .font(.headline)
                    PillBadge("Opt-In", color: .purple)
                }
                Text("Non-LLM creative and audio engines are disabled by default to keep your Dashboard focused.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Draw Things (local Apple Silicon image generation)", isOn: drawThingsBinding)
                Toggle("ComfyUI (node-based diffusion workflows)", isOn: comfyUIBinding)
                Toggle("whisper.cpp (local speech-to-text transcription)", isOn: whisperBinding)
                Toggle("Local TTS (Kokoro / Piper / Chatterbox speech synthesis)", isOn: ttsBinding)
            }
        }
    }

    // MARK: - Background Helper (launchd / XPC)

    private var backgroundHelperSection: some View {
        let installCmd = "./scripts/bundle-app.sh release && ./scripts/install-launchagent.sh"
        let restartCmd = "launchctl kickstart -k gui/$(id -u)/\(SwitchboardConstants.helperMachServiceName)"

        return SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Background Helper (launchd / XPC)")
                            .font(.headline)
                        Text("Mach service: \(SwitchboardConstants.helperMachServiceName)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    PillBadge(
                        store.connectionMode.label,
                        color: store.connectionMode == .xpcHelper ? .green : (store.connectionMode == .inProcessFallback ? .blue : .red)
                    )
                    Button("Reconnect XPC") {
                        Task { await store.reconnectHelper() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let ping = store.helperPing {
                    HStack(spacing: 16) {
                        Text("Version: \(ping.helperVersion)")
                        Text("PID: \(String(ping.pid))")
                        Text("Uptime: \(SwitchboardFormatters.formatDuration(seconds: ping.uptimeSeconds))")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Text("SMAppService Status: \(store.smAppServiceStatusDescription)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Closing the Switchboard window keeps the Menu Bar icon and SwitchboardHelper running so Smart Router (:4000) and idle unloads continue uninterrupted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                CopyableCodeBox(title: "Install / Register LaunchAgent (CLT-Native)", code: installCmd) {
                    store.statusBannerMessage = "Copied LaunchAgent install command"
                }

                CopyableCodeBox(title: "Restart SwitchboardHelper", code: restartCmd) {
                    store.statusBannerMessage = "Copied helper restart command"
                }
            }
        }
    }
}
