import Foundation
import Observation
import SwitchboardCore
import SwiftUI

@Observable
@MainActor
final class RouterUIState {
    var editingAlias: ModelAlias?
    var isCreatingNewAlias: Bool = false
    var draftAliasName: String = ""
    var draftAliasDescription: String = ""
    var draftTargets: [RouteTarget] = []
    var newTargetEngineID: EngineID = .ollama
    var newTargetModelID: String = ""

    var newAPIKeyLabel: String = ""
    var snippetModel: String = "coder"
}

/// Smart Router view: live HTTP router status, OpenAI & Anthropic endpoint cards with copyable curl commands,
/// namespaced model catalog, Alias & Fallback Chain editor, LAN/Tailscale exposure toggles + API keys, and request logs.
public struct RouterView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = RouterUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                routerStatusCard
                endpointSnippetsSection
                aliasesSection
                networkExposureAndKeysSection
                namespacedCatalogSection
                recentLogsSection
            }
            .padding(20)
        }
        .sheet(isPresented: $uiState.isCreatingNewAlias) {
            aliasEditorSheet
        }
        .task {
            await store.refreshRouter()
        }
    }

    private var headerRow: some View {
        let status = store.routerStatus
        return SectionHeader(
            "Smart Router",
            subtitle: "Unified OpenAI & Anthropic local gateway with aliases, fallback chains, and on-demand loading"
        ) {
            HStack(spacing: 8) {
                Button {
                    Task { await store.refreshRouter() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }

                if status.isRunning {
                    Button("Stop Router") {
                        Task { await store.stopRouter() }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Start Router") {
                        Task { await store.startRouter() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var routerStatusCard: some View {
        let status = store.routerStatus
        return SurfaceCard {
            HStack(spacing: 16) {
                StatusDot(color: status.isRunning ? .green : .secondary, size: 12)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(status.isRunning ? "Listening on \(status.baseURLString)" : "Router Stopped (\(status.baseURLString))")
                            .font(.headline.monospaced())
                        if status.requireAPIKey {
                            PillBadge("API Key Required", color: .orange, icon: "key.fill")
                        } else {
                            PillBadge("Localhost Only", color: .green, icon: "lock.fill")
                        }
                    }
                    HStack(spacing: 14) {
                        Text("Active Connections: \(status.activeConnections)")
                        Text("Requests Served: \(status.totalRequestsServed)")
                        if let started = status.startedAt {
                            Text("Uptime: \(SwitchboardFormatters.formatDuration(seconds: Date().timeIntervalSince(started)))")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    SwitchboardFormatters.copyToPasteboard(status.baseURLString)
                    store.statusBannerMessage = "Copied \(status.baseURLString)"
                } label: {
                    Label("Copy Base URL", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var endpointSnippetsSection: some View {
        let status = store.routerStatus
        let keyHint = store.lastCreatedAPIKey?.plaintextKey ?? "sb_live_YOUR_API_KEY"
        let openAICurl = SwitchboardFormatters.openAICurlSnippet(
            baseURL: status.baseURLString,
            model: uiState.snippetModel,
            requireAPIKey: status.requireAPIKey,
            apiKeyPlaceholder: keyHint
        )
        let anthropicCurl = SwitchboardFormatters.anthropicCurlSnippet(
            baseURL: status.baseURLString,
            model: uiState.snippetModel,
            requireAPIKey: status.requireAPIKey,
            apiKeyPlaceholder: keyHint
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("API Endpoints")
                    .font(.headline)
                Spacer()
                HStack(spacing: 6) {
                    Text("Example model:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("coder", text: $uiState.snippetModel)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                SurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            PillBadge("OpenAI Compatible", color: .blue)
                            Text("/v1/chat/completions • /v1/models • /v1/embeddings")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        CopyableCodeBox(title: "cURL (OpenAI SSE)", code: openAICurl) {
                            store.statusBannerMessage = "Copied OpenAI curl snippet"
                        }
                    }
                }

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            PillBadge("Anthropic Messages", color: .purple)
                            Text("/v1/messages (SSE Translation)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        CopyableCodeBox(title: "cURL (Anthropic Messages)", code: anthropicCurl) {
                            store.statusBannerMessage = "Copied Anthropic curl snippet"
                        }
                    }
                }
            }
        }
    }

    private var aliasesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Aliases & Fallback Chains")
                    .font(.headline)
                Spacer()
                Button {
                    openNewAliasSheet()
                } label: {
                    Label("Add Alias", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            if store.aliases.isEmpty {
                SurfaceCard {
                    Text("No aliases configured. Create aliases like `coder`, `fast`, or `big` with ordered engine fallbacks.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(store.aliases) { alias in
                    SurfaceCard(padding: 12) {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(alias.alias)
                                        .font(.subheadline.weight(.bold).monospaced())
                                    if let desc = alias.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                HStack(spacing: 6) {
                                    ForEach(Array(alias.targets.enumerated()), id: \.offset) { idx, target in
                                        if idx > 0 {
                                            Image(systemName: "arrow.right")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        PillBadge(target.namespacedID, color: idx == 0 ? .blue : .secondary)
                                    }
                                }
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                Button("Edit") {
                                    openEditAliasSheet(alias)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button(role: .destructive) {
                                    Task { await store.deleteAlias(name: alias.alias) }
                                } label: {
                                    Image(systemName: "trash")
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

    private var networkExposureAndKeysSection: some View {
        let lanBinding = Binding<Bool>(
            get: { store.routerConfig.exposeOnLAN },
            set: { newValue in
                Task { await store.toggleNetworkAccess(lan: newValue, tailscale: store.routerConfig.exposeOnTailscale) }
            }
        )
        let tailscaleBinding = Binding<Bool>(
            get: { store.routerConfig.exposeOnTailscale },
            set: { newValue in
                Task { await store.toggleNetworkAccess(lan: store.routerConfig.exposeOnLAN, tailscale: newValue) }
            }
        )

        return SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Network Exposure & API Keys")
                        .font(.headline)
                    Spacer()
                    PillBadge(
                        store.routerConfig.effectiveRequireAPIKey ? "Auth Enforced" : "Localhost Default",
                        color: store.routerConfig.effectiveRequireAPIKey ? .orange : .green
                    )
                }

                HStack(spacing: 24) {
                    Toggle("Expose on LAN (0.0.0.0)", isOn: lanBinding)
                    Toggle("Expose on Tailscale", isOn: tailscaleBinding)
                }

                Text("LAN and Tailscale exposure are OFF by default. Enabling either automatically enforces Bearer / x-api-key authentication validated against SHA-256 hashes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let created = store.lastCreatedAPIKey {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("New API Key Created (shown once — save it now!)", systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        HStack {
                            Text(created.plaintextKey)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                SwitchboardFormatters.copyToPasteboard(created.plaintextKey)
                                store.statusBannerMessage = "Copied API key to clipboard"
                            } label: {
                                Label("Copy Key", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    TextField("API Key Label (e.g. Cursor, iPad)", text: $uiState.newAPIKeyLabel)
                        .textFieldStyle(.roundedBorder)
                    Button("Generate API Key") {
                        let label = uiState.newAPIKeyLabel
                        uiState.newAPIKeyLabel = ""
                        Task { await store.createAPIKey(label: label) }
                    }
                    .buttonStyle(.borderedProminent)
                }

                if !store.apiKeys.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(store.apiKeys) { key in
                            HStack {
                                Text(key.label)
                                    .font(.caption.weight(.semibold))
                                Text("\(key.keyPrefix)…")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if key.isRevoked {
                                    PillBadge("Revoked", color: .red)
                                } else {
                                    Button("Revoke") {
                                        Task { await store.revokeAPIKey(id: key.id) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var namespacedCatalogSection: some View {
        let models = store.allKnownModels
        return VStack(alignment: .leading, spacing: 10) {
            Text("Namespaced Model Catalog (\(models.count))")
                .font(.headline)

            if models.isEmpty {
                SurfaceCard {
                    Text("No namespaced models discovered yet. Start an engine or scan the Model Vault.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                SurfaceCard(padding: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(models.prefix(20)) { ref in
                            HStack {
                                Text(ref.namespacedID)
                                    .font(.caption.monospaced())
                                PillBadge(
                                    SwitchboardFormatters.formatBadgeTitle(ref.format),
                                    color: SwitchboardFormatters.formatBadgeColor(ref.format)
                                )
                                Spacer()
                                Button {
                                    SwitchboardFormatters.copyToPasteboard(ref.namespacedID)
                                    uiState.snippetModel = ref.namespacedID
                                    store.statusBannerMessage = "Copied \(ref.namespacedID)"
                                } label: {
                                    Label("Copy ID", systemImage: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
        }
    }

    private var recentLogsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recent Router Requests (\(store.recentRequestLogs.count))")
                .font(.headline)

            if store.recentRequestLogs.isEmpty {
                SurfaceCard {
                    Text("No requests routed yet. Send a request to \(store.routerStatus.baseURLString)/v1/chat/completions or /v1/messages.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                SurfaceCard(padding: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(store.recentRequestLogs.prefix(15)) { entry in
                            HStack(spacing: 8) {
                                PillBadge("\(entry.statusCode)", color: entry.statusCode < 400 ? .green : .red)
                                PillBadge(entry.protocolFormat.rawValue.uppercased(), color: .blue)
                                Text(entry.requestedModel)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                if let tps = entry.tokensPerSecond {
                                    Text(SwitchboardFormatters.formatTokensPerSecond(tps))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text(SwitchboardFormatters.formatLatencyMs(entry.latencyMs))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Alias Editor Sheet

    private func openNewAliasSheet() {
        uiState.editingAlias = nil
        uiState.draftAliasName = ""
        uiState.draftAliasDescription = ""
        uiState.draftTargets = []
        uiState.newTargetEngineID = .ollama
        uiState.newTargetModelID = ""
        uiState.isCreatingNewAlias = true
    }

    private func openEditAliasSheet(_ alias: ModelAlias) {
        uiState.editingAlias = alias
        uiState.draftAliasName = alias.alias
        uiState.draftAliasDescription = alias.description ?? ""
        uiState.draftTargets = alias.targets
        uiState.newTargetEngineID = .ollama
        uiState.newTargetModelID = ""
        uiState.isCreatingNewAlias = true
    }

    private var aliasEditorSheet: some View {
        let engineChoices: [EngineID] = [.ollama, .lmStudio, .strata, .llamaCpp, .llamaCppHermes, .mlxLM, .appleFoundationModels]
        return VStack(alignment: .leading, spacing: 14) {
            Text(uiState.editingAlias == nil ? "New Router Alias" : "Edit Alias '\(uiState.draftAliasName)'")
                .font(.headline)

            TextField("Alias Name (e.g. coder, fast, big)", text: $uiState.draftAliasName)
                .textFieldStyle(.roundedBorder)
                .disabled(uiState.editingAlias != nil)

            TextField("Description (optional)", text: $uiState.draftAliasDescription)
                .textFieldStyle(.roundedBorder)

            Divider()

            Text("Ordered Fallback Chain")
                .font(.subheadline.weight(.semibold))

            if uiState.draftTargets.isEmpty {
                Text("Add at least one target engine and model below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(uiState.draftTargets.enumerated()), id: \.offset) { idx, target in
                    HStack {
                        Text("\(idx + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(target.namespacedID)
                            .font(.caption.monospaced())
                        Spacer()
                        Button(role: .destructive) {
                            uiState.draftTargets.remove(at: idx)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            HStack(spacing: 8) {
                Picker("Engine", selection: $uiState.newTargetEngineID) {
                    ForEach(engineChoices, id: \.self) { id in
                        Text(SwitchboardFormatters.engineDisplayName(id)).tag(id)
                    }
                }
                .labelsHidden()
                .frame(width: 140)

                TextField("Model ID (e.g. qwen3.5:4b)", text: $uiState.newTargetModelID)
                    .textFieldStyle(.roundedBorder)

                Button("Add") {
                    let trimmed = uiState.newTargetModelID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    let target = RouteTarget(
                        engineID: uiState.newTargetEngineID,
                        modelID: trimmed,
                        priority: uiState.draftTargets.count
                    )
                    uiState.draftTargets.append(target)
                    uiState.newTargetModelID = ""
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.isCreatingNewAlias = false
                }
                Button("Save Alias") {
                    let name = uiState.draftAliasName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let reindexed = uiState.draftTargets.enumerated().map { idx, target in
                        RouteTarget(engineID: target.engineID, modelID: target.modelID, contextLength: target.contextLength, priority: idx)
                    }
                    let alias = ModelAlias(
                        alias: name,
                        targets: reindexed,
                        description: uiState.draftAliasDescription.isEmpty ? nil : uiState.draftAliasDescription
                    )
                    uiState.isCreatingNewAlias = false
                    Task { await store.saveAlias(alias) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(uiState.draftAliasName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || uiState.draftTargets.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
