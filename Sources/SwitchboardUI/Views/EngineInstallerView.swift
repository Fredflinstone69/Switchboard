import AppKit
import Foundation
import Observation
import SwitchboardCore
import SwiftUI

public enum EngineInstallStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case notInstalled = "Not Installed"
    case all = "All"
    case installed = "Installed"

    public var id: String { rawValue }
}

public enum EngineInstallTierFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All Tiers"
    case tier1 = "Tier 1"
    case tier2 = "Tier 2"
    case tier3 = "Tier 3"

    public var id: String { rawValue }

    public var matchingTier: EngineTier? {
        switch self {
        case .all: return nil
        case .tier1: return .tier1
        case .tier2: return .tier2
        case .tier3: return .tier3
        }
    }
}

/// Observable view state for `EngineInstallerView` (strict Swift 6 / CLT-compatible without `@State`).
@Observable
@MainActor
final class EngineInstallerUIState {
    var statusFilter: EngineInstallStatusFilter = .notInstalled
    var tierFilter: EngineInstallTierFilter = .all
    var searchText: String = ""
    var expandedLogEngineIDs: Set<EngineID> = []
    var expandedJobIDs: Set<String> = []
}

/// Dedicated sidebar tab for downloading, installing, and verifying local AI engines on macOS Apple Silicon.
public struct EngineInstallerView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = EngineInstallerUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                filterBar
                catalogSection
                if !store.installJobs.isEmpty {
                    recentJobsSection
                }
            }
            .padding(20)
        }
        .task {
            await store.refreshInstallCatalogAndJobs()
            applyHighlightFilterIfNeeded()
        }
        .onChange(of: store.highlightedInstallEngineID) { _, _ in
            applyHighlightFilterIfNeeded()
        }
    }

    // MARK: - Filtering

    private func applyHighlightFilterIfNeeded() {
        guard let target = store.highlightedInstallEngineID else { return }
        uiState.tierFilter = .all
        uiState.searchText = ""
        if store.isEngineInstalled(target) {
            uiState.statusFilter = .all
        } else {
            uiState.statusFilter = .notInstalled
        }
    }

    private var filteredSpecs: [EngineInstallSpec] {
        let query = uiState.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return store.installSpecs.filter { spec in
            let installed = store.isEngineInstalled(spec.engineID)
            switch uiState.statusFilter {
            case .notInstalled:
                if installed { return false }
            case .installed:
                if !installed { return false }
            case .all:
                break
            }

            if let requiredTier = uiState.tierFilter.matchingTier, spec.tier != requiredTier {
                return false
            }

            if !query.isEmpty {
                let formatMatches = spec.supportedFormats.contains {
                    SwitchboardFormatters.formatBadgeTitle($0).lowercased().contains(query)
                }
                let haystack = [
                    spec.displayName,
                    spec.engineID.rawValue,
                    spec.summary,
                    spec.commandPreview ?? "",
                    spec.installMethod.badgeLabel,
                ].joined(separator: " ").lowercased()
                if !haystack.contains(query) && !formatMatches {
                    return false
                }
            }

            return true
        }
    }

    // MARK: - Header & Filter Bar

    private var headerRow: some View {
        let installedCount = store.installSpecs.count - store.uninstalledEngineCount
        return SectionHeader(
            "Install Engines",
            subtitle: "\(installedCount) of \(store.installSpecs.count) local AI engines detected • One-click Homebrew, uv, and guided macOS setup (no sudo)"
        ) {
            HStack(spacing: 8) {
                if store.hasActiveInstallJobs {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Install Running…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.blue)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                }

                Button {
                    Task { await store.refreshEngineDetection() }
                } label: {
                    Label("Refresh Detection", systemImage: "arrow.clockwise")
                }
                .disabled(store.isRefreshingDetection || store.isRefreshing)
            }
        }
    }

    private var filterBar: some View {
        SurfaceCard(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("Status", selection: $uiState.statusFilter) {
                        ForEach(EngineInstallStatusFilter.allCases) { option in
                            Text(statusPickerTitle(for: option)).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 340)

                    Picker("Tier", selection: $uiState.tierFilter) {
                        ForEach(EngineInstallTierFilter.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 300)

                    Spacer()
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search engines, formats (GGUF, MLX), or brew/uv commands…", text: $uiState.searchText)
                        .textFieldStyle(.plain)
                    if !uiState.searchText.isEmpty {
                        Button {
                            uiState.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func statusPickerTitle(for filter: EngineInstallStatusFilter) -> String {
        switch filter {
        case .notInstalled:
            return "Not Installed (\(store.uninstalledEngineCount))"
        case .installed:
            return "Installed (\(store.installSpecs.count - store.uninstalledEngineCount))"
        case .all:
            return "All (\(store.installSpecs.count))"
        }
    }

    // MARK: - Engine Catalog Cards

    private var catalogSection: some View {
        let specs = filteredSpecs
        return VStack(alignment: .leading, spacing: 12) {
            if specs.isEmpty {
                SurfaceCard {
                    VStack(spacing: 8) {
                        Image(systemName: uiState.statusFilter == .notInstalled && uiState.searchText.isEmpty ? "checkmark.seal.fill" : "magnifyingglass")
                            .font(.largeTitle)
                            .foregroundStyle(uiState.statusFilter == .notInstalled && uiState.searchText.isEmpty ? .green : .secondary)
                        Text(uiState.statusFilter == .notInstalled && uiState.searchText.isEmpty ? "All Matching Engines Installed" : "No Engines Match Your Filter")
                            .font(.headline)
                        Text("Adjust the status, tier, or search filters above to browse all \(store.installSpecs.count) supported engines.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if uiState.statusFilter != .all || uiState.tierFilter != .all || !uiState.searchText.isEmpty {
                            Button("Show All Engines") {
                                uiState.statusFilter = .all
                                uiState.tierFilter = .all
                                uiState.searchText = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                }
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 380), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(specs) { spec in
                        engineSpecCard(spec)
                    }
                }
            }
        }
    }

    private func engineSpecCard(_ spec: EngineInstallSpec) -> some View {
        let isInstalled = store.isEngineInstalled(spec.engineID)
        let version = store.detectedVersion(for: spec.engineID)
        let latestJob = store.latestInstallJob(for: spec.engineID)
        let isInstalling = latestJob?.status.isActive == true
        let isHighlighted = store.highlightedInstallEngineID == spec.engineID

        return SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                // Header row
                HStack(alignment: .top, spacing: 8) {
                    StatusDot(
                        color: isInstalling ? .blue : (isInstalled ? .green : .secondary),
                        size: 10
                    )
                    .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(spec.displayName)
                                .font(.headline)
                            if isInstalled, let version, !version.isEmpty {
                                Text("v\(version)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 6) {
                            if isInstalling {
                                PillBadge("Installing…", color: .blue, icon: "arrow.down.circle")
                            } else if isInstalled {
                                PillBadge("Installed", color: .green, icon: "checkmark.circle.fill")
                            } else {
                                PillBadge("Not Installed", color: .secondary)
                            }
                            PillBadge("Tier \(spec.tier.rawValue)", color: tierBadgeColor(spec.tier))
                            PillBadge(spec.installMethod.badgeLabel, color: methodBadgeColor(spec.installMethod))
                        }
                    }

                    Spacer()

                    primaryActionControl(for: spec, isInstalled: isInstalled, isInstalling: isInstalling)
                }

                // Description
                Text(spec.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if case .manualDownload(_, let instructions) = spec.installMethod {
                    Text(instructions)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if case .shellSetup(_, let description) = spec.installMethod {
                    Text(description)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Format tags
                if !spec.supportedFormats.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(spec.supportedFormats, id: \.self) { fmt in
                            PillBadge(
                                SwitchboardFormatters.formatBadgeTitle(fmt),
                                color: SwitchboardFormatters.formatBadgeColor(fmt)
                            )
                        }
                        Spacer()
                        Button {
                            openExternalURL(spec.downloadURL)
                        } label: {
                            Label("Docs", systemImage: "safari")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }

                // Command preview strip
                if let command = spec.commandPreview, !command.isEmpty {
                    HStack(spacing: 8) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(command)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                        }
                        Button {
                            SwitchboardFormatters.copyToPasteboard(command)
                            store.statusBannerMessage = "Copied install command for \(spec.displayName)"
                        } label: {
                            Label("Copy Command", systemImage: "doc.on.doc")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                // Inline live install log drawer for this engine
                if let job = latestJob {
                    inlineJobDrawer(job: job, engineID: spec.engineID)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isHighlighted ? Color.accentColor.opacity(0.85) : Color.clear, lineWidth: 2)
        )
    }

    @ViewBuilder
    private func primaryActionControl(
        for spec: EngineInstallSpec,
        isInstalled: Bool,
        isInstalling: Bool
    ) -> some View {
        if isInstalling {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Installing")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.blue)
            }
        } else if isInstalled {
            Button {
                openExternalURL(spec.downloadURL)
            } label: {
                Label("Website", systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if spec.supportsAutomatedInstall {
            Button {
                uiState.expandedLogEngineIDs.insert(spec.engineID)
                store.highlightedInstallEngineID = nil
                Task { await store.installEngine(spec.engineID) }
            } label: {
                Label("Install", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        } else if spec.installMethod == .builtInMacOS {
            Button {
                openExternalURL(spec.downloadURL)
            } label: {
                Label("macOS Built-in", systemImage: "apple.logo")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
            Button {
                openExternalURL(spec.downloadURL)
            } label: {
                Label("Open Download", systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
            .controlSize(.small)
        }
    }

    private func inlineJobDrawer(job: EngineInstallJob, engineID: EngineID) -> some View {
        let isExpanded = uiState.expandedLogEngineIDs.contains(engineID) || job.status.isActive
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 8) {
                jobStatusBadge(job.status)
                if let err = job.errorMessage, job.status == .failed {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if job.status == .succeeded {
                    Text("Completed cleanly")
                        .font(.caption2)
                        .foregroundStyle(.green)
                } else if job.status.isActive {
                    Text("Streaming installer output…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    SwitchboardFormatters.copyToPasteboard(job.outputLog)
                    store.statusBannerMessage = "Copied install log"
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("Copy install output")

                Button {
                    if uiState.expandedLogEngineIDs.contains(engineID) {
                        uiState.expandedLogEngineIDs.remove(engineID)
                    } else {
                        uiState.expandedLogEngineIDs.insert(engineID)
                    }
                } label: {
                    Label(isExpanded ? "Hide Log" : "Show Log", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }

            if isExpanded {
                ScrollView {
                    Text(job.outputLog.isEmpty ? "Waiting for output…" : job.outputLog)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 160)
                .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    // MARK: - Recent Install Jobs Log Section

    private var recentJobsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recent Install Jobs (\(store.installJobs.count))")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await store.refreshInstallJobs() }
                } label: {
                    Label("Refresh Logs", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(store.installJobs.prefix(10)) { job in
                    let expanded = uiState.expandedJobIDs.contains(job.id) || job.status.isActive
                    SurfaceCard(padding: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                jobStatusBadge(job.status)
                                Text(SwitchboardFormatters.engineDisplayName(job.engineID))
                                    .font(.subheadline.weight(.semibold))
                                Text(job.command)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if let finished = job.finishedAt {
                                    Text(SwitchboardFormatters.formatDuration(seconds: finished.timeIntervalSince(job.startedAt)))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    ProgressView().controlSize(.mini)
                                }
                                Button {
                                    if uiState.expandedJobIDs.contains(job.id) {
                                        uiState.expandedJobIDs.remove(job.id)
                                    } else {
                                        uiState.expandedJobIDs.insert(job.id)
                                    }
                                } label: {
                                    Label(expanded ? "Hide" : "Inspect", systemImage: expanded ? "chevron.up" : "chevron.down")
                                        .font(.caption2)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            if let err = job.errorMessage {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }

                            if expanded {
                                ScrollView {
                                    Text(job.outputLog.isEmpty ? "Waiting for output…" : job.outputLog)
                                        .font(.system(.caption2, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(8)
                                }
                                .frame(maxHeight: 200)
                                .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func jobStatusBadge(_ status: EngineInstallJobStatus) -> some View {
        switch status {
        case .queued:
            return PillBadge("Queued", color: .secondary, icon: "clock")
        case .running:
            return PillBadge("Running", color: .blue, icon: "arrow.down.circle")
        case .succeeded:
            return PillBadge("Succeeded", color: .green, icon: "checkmark.circle.fill")
        case .failed:
            return PillBadge("Failed", color: .red, icon: "xmark.octagon.fill")
        }
    }

    private func tierBadgeColor(_ tier: EngineTier) -> Color {
        switch tier {
        case .tier1: return .blue
        case .tier2: return .teal
        case .tier3: return .purple
        }
    }

    private func methodBadgeColor(_ method: EngineInstallMethod) -> Color {
        switch method {
        case .homebrewFormula, .homebrewTapFormula, .homebrewCask: return .orange
        case .uvTool: return .indigo
        case .shellSetup: return .mint
        case .manualDownload: return .secondary
        case .builtInMacOS: return .pink
        }
    }

    private func openExternalURL(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        NSWorkspace.shared.open(url)
    }
}
