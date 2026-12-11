import Foundation
import SwitchboardCore
import SwiftUI

/// Primary Switchboard macOS window built with `NavigationSplitView`.
public struct MainWindowView: View {
    @Bindable private var store: SwitchboardStore

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            VStack(spacing: 0) {
                bannerBar
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 960, minHeight: 620)
        .sheet(item: $store.pendingEvictionPrompt) { prompt in
            EvictionApprovalCard(prompt: prompt) { approve in
                Task { await store.approveEviction(approve: approve) }
            }
            .padding(20)
            .frame(width: 500)
        }
        .task {
            store.startPolling()
        }
    }

    private var sidebar: some View {
        List(SidebarSection.allCases, selection: $store.selectedSection) { section in
            HStack {
                Label(section.rawValue, systemImage: section.systemImage)
                Spacer()
                sidebarBadge(for: section)
            }
            .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            sidebarFooter
        }
    }

    @ViewBuilder
    private func sidebarBadge(for section: SidebarSection) -> some View {
        switch section {
        case .dashboard:
            let active = store.engines.filter(\.apiServing).count
            if active > 0 {
                PillBadge("\(active)", color: .green)
            }
        case .installEngines:
            if store.hasActiveInstallJobs {
                PillBadge("Installing", color: .blue)
            } else if store.uninstalledEngineCount > 0 {
                PillBadge("\(store.uninstalledEngineCount)", color: .secondary)
            }
        case .vault:
            if store.totalReclaimableBytes > 0 {
                PillBadge(SwitchboardFormatters.formatBytes(store.totalReclaimableBytes, decimals: 0), color: .orange)
            }
        case .router:
            StatusDot(color: store.routerStatus.isRunning ? .green : .secondary, size: 7)
        case .trafficCop:
            if store.pendingEvictionPrompt != nil {
                PillBadge("Action", color: .orange)
            }
        case .fitAdvisor, .settings:
            EmptyView()
        }
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                StatusDot(
                    color: store.connectionMode == .xpcHelper ? .green : (store.connectionMode == .inProcessFallback ? .blue : .red),
                    size: 7
                )
                Text(store.connectionMode.label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let metrics = store.systemMetrics {
                Text("RAM \(SwitchboardFormatters.formatBytes(metrics.usedMemoryBytes)) / \(SwitchboardFormatters.formatBytes(metrics.totalMemoryBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var bannerBar: some View {
        if let err = store.lastErrorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                Text(err)
                    .font(.caption)
                    .lineLimit(2)
                Spacer()
                Button("Dismiss") {
                    store.dismissMessages()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.red.opacity(0.12))
            Divider()
        } else if let msg = store.statusBannerMessage {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(msg)
                    .font(.caption)
                    .lineLimit(2)
                Spacer()
                Button("Dismiss") {
                    store.dismissMessages()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.10))
            Divider()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch store.selectedSection {
        case .dashboard:
            DashboardView(store: store)
        case .installEngines:
            EngineInstallerView(store: store)
        case .vault:
            VaultView(store: store)
        case .router:
            RouterView(store: store)
        case .trafficCop:
            TrafficCopView(store: store)
        case .fitAdvisor:
            FitAdvisorView(store: store)
        case .settings:
            SettingsView(store: store)
        }
    }
}
