import Foundation
import Observation
import SwitchboardCore
import SwiftUI

public enum VaultSubTab: String, CaseIterable, Identifiable, Sendable {
    case catalog = "Model Catalog"
    case reclaim = "Reclaim Disk"

    public var id: String { rawValue }
}

@Observable
@MainActor
final class VaultUIState {
    var activeTab: VaultSubTab = .catalog
    var shareTargetAsset: VaultAssetDetail?
    var shareTargetEngineID: EngineID = .lmStudio
    var shareDesiredName: String = ""

    var convertTargetAsset: VaultAssetDetail?
    var convertTargetFormat: ModelFormat = .mlx
    var convertTargetQuant: String = "4-bit"
    var convertDestinationPath: String = "~/Models/Converted"
}

/// Unified Model Vault with searchable/filterable table, zero-copy "Share to Engine…" sheet,
/// "Convert…" job queue sheet, and integrated `ReclaimDiskView`.
public struct VaultView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = VaultUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            Divider()
            switch uiState.activeTab {
            case .catalog:
                catalogBody
            case .reclaim:
                ReclaimDiskView(store: store)
            }
        }
        .sheet(item: $uiState.shareTargetAsset) { detail in
            shareSheet(for: detail)
        }
        .sheet(item: $uiState.convertTargetAsset) { detail in
            convertSheet(for: detail)
        }
        .task {
            await store.refreshVault()
        }
    }

    private var topHeaderBar: some View {
        VStack(spacing: 12) {
            SectionHeader(
                "Model Vault",
                subtitle: "\(store.vaultAssets.count) logical models • \(SwitchboardFormatters.formatBytes(store.totalReclaimableBytes)) reclaimable duplicates"
            ) {
                HStack(spacing: 8) {
                    Picker("", selection: $uiState.activeTab) {
                        ForEach(VaultSubTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)

                    Button {
                        Task { await store.scanVault() }
                    } label: {
                        Label(store.isScanningVault ? "Scanning…" : "Scan Vault", systemImage: "magnifyingglass.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isScanningVault)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var catalogBody: some View {
        let filter = store.vaultFilter
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                filterBar(filter: filter)
                if !store.conversionJobs.isEmpty {
                    conversionQueueBanner
                }
                modelTable
            }
            .padding(20)
        }
    }

    private func filterBar(filter: VaultFilterState) -> some View {
        @Bindable var bindableFilter = filter
        return SurfaceCard(padding: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search name, family, quantization, or engine…", text: $bindableFilter.searchText)
                            .textFieldStyle(.plain)
                        if !bindableFilter.searchText.isEmpty {
                            Button {
                                bindableFilter.searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Picker("Sort", selection: $bindableFilter.sortOrder) {
                        ForEach(VaultSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .frame(width: 170)

                    Toggle("Duplicates Only", isOn: $bindableFilter.duplicatesOnly)
                        .toggleStyle(.checkbox)

                    if filter.hasActiveFilters {
                        Button("Reset") {
                            filter.reset()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                // Format filter pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        formatFilterButton(title: "All Formats", format: nil, filter: filter)
                        formatFilterButton(title: "GGUF", format: .gguf, filter: filter)
                        formatFilterButton(title: "MLX", format: .mlx, filter: filter)
                        formatFilterButton(title: "Strata", format: .strataPack, filter: filter)
                        formatFilterButton(title: "Ollama MLX", format: .ollamaTensor, filter: filter)
                        formatFilterButton(title: "Safetensors", format: .safetensors, filter: filter)
                    }
                }
            }
        }
    }

    private func formatFilterButton(title: String, format: ModelFormat?, filter: VaultFilterState) -> some View {
        let isSelected = filter.selectedFormat == format
        return Button(title) {
            filter.selectedFormat = format
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(isSelected ? .accentColor : .secondary)
    }

    private var conversionQueueBanner: some View {
        SurfaceCard(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Queued Format Conversions (\(store.conversionJobs.count))", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption.weight(.semibold))
                ForEach(store.conversionJobs) { job in
                    HStack(spacing: 8) {
                        Text(job.sourceDisplayName)
                            .font(.caption.weight(.medium))
                        Image(systemName: "arrow.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        PillBadge(SwitchboardFormatters.formatBadgeTitle(job.targetFormat), color: .purple)
                        Text(job.targetQuantization)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        PillBadge(job.status.rawValue, color: .blue)
                    }
                }
            }
        }
    }

    private var modelTable: some View {
        let items = store.filteredVaultAssets
        return VStack(alignment: .leading, spacing: 8) {
            if items.isEmpty {
                SurfaceCard {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(store.vaultAssets.isEmpty ? "No Models Indexed Yet" : "No Models Match Current Filters")
                            .font(.headline)
                        Text(store.vaultAssets.isEmpty ? "Click Scan Vault to discover models across Ollama, LM Studio, Strata, Hugging Face, and custom folders." : "Try clearing your search or format filter.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                // Header row
                HStack(spacing: 8) {
                    Text("Model / Family").frame(minWidth: 210, maxWidth: .infinity, alignment: .leading)
                    Text("Params / Quant").frame(width: 110, alignment: .leading)
                    Text("Format").frame(width: 90, alignment: .leading)
                    Text("Size").frame(width: 78, alignment: .trailing)
                    Text("Installed / Compatible").frame(width: 190, alignment: .leading)
                    Text("Actions").frame(width: 155, alignment: .trailing)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)

                ForEach(items) { detail in
                    modelRow(detail)
                }
            }
        }
    }

    private func modelRow(_ detail: VaultAssetDetail) -> some View {
        let asset = detail.asset
        let family = SwitchboardFormatters.inferModelFamily(name: asset.displayName, metadataJSON: asset.metadataJSON)
        let dupCount = store.duplicateCountsByAssetID[asset.id]
            ?? max(0, detail.locations.filter { !$0.isCloneOrLink }.count - 1)
        let installedEngines = Array(Set(detail.locations.compactMap(\.engineID))).sorted { $0.rawValue < $1.rawValue }
        let compatible = SwitchboardFormatters.compatibleEngines(for: asset.format, cloneability: asset.cloneability)
        let hasProtected = detail.locations.contains(where: \.isProtected)

        return SurfaceCard(padding: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(asset.displayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if dupCount > 0 {
                            Button {
                                uiState.activeTab = .reclaim
                            } label: {
                                PillBadge("\(dupCount) dup\(dupCount == 1 ? "" : "s")", color: .orange, icon: "doc.on.doc")
                            }
                            .buttonStyle(.plain)
                        }
                        if hasProtected {
                            PillBadge("Bundled", color: .secondary, icon: "lock.fill")
                        }
                    }
                    HStack(spacing: 6) {
                        Text(family)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if !asset.cloneability.isCloneable {
                            Label(asset.cloneability.reason ?? "Non-cloneable", systemImage: "info.circle")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(minWidth: 210, maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    Text(SwitchboardFormatters.formatParameterCount(asset.parameterCountBillions))
                        .font(.caption.weight(.medium).monospacedDigit())
                    Text(asset.quantization ?? "—")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 110, alignment: .leading)

                PillBadge(
                    SwitchboardFormatters.formatBadgeTitle(asset.format),
                    color: SwitchboardFormatters.formatBadgeColor(asset.format)
                )
                .frame(width: 90, alignment: .leading)

                Text(SwitchboardFormatters.formatBytes(asset.sizeBytes))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(width: 78, alignment: .trailing)

                VStack(alignment: .leading, spacing: 3) {
                    Text(installedEngines.isEmpty ? "Folder only" : installedEngines.map(SwitchboardFormatters.engineDisplayName).joined(separator: ", "))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                    Text("Fits: \(compatible.map(SwitchboardFormatters.engineDisplayName).joined(separator: ", "))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 190, alignment: .leading)

                HStack(spacing: 6) {
                    Button("Share…") {
                        uiState.shareDesiredName = asset.displayName
                        uiState.shareTargetEngineID = compatible.first(where: { !installedEngines.contains($0) }) ?? .lmStudio
                        uiState.shareTargetAsset = detail
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!asset.cloneability.isCloneable)
                    .help(asset.cloneability.isCloneable ? "Zero-copy share via APFS clonefile" : (asset.cloneability.reason ?? "Non-cloneable asset"))

                    Button("Convert…") {
                        uiState.convertTargetFormat = asset.format == .gguf ? .mlx : .gguf
                        uiState.convertTargetQuant = asset.format == .gguf ? "4-bit MLX" : "Q4_K_M"
                        uiState.convertTargetAsset = detail
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(width: 155, alignment: .trailing)
            }
        }
    }

    private func shareSheet(for detail: VaultAssetDetail) -> some View {
        let targetEngineStatus = store.engines.first(where: { $0.engineID == uiState.shareTargetEngineID })
        let engineBusy = targetEngineStatus?.isAnyProcessActive == true
        let candidates: [EngineID] = [.ollama, .lmStudio, .llamaCpp, .jan]

        return VStack(alignment: .leading, spacing: 14) {
            Text("Share Model (Zero-Copy)")
                .font(.headline)

            Text("\(detail.asset.displayName) • \(SwitchboardFormatters.formatBytes(detail.asset.sizeBytes))")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Picker("Target Engine", selection: $uiState.shareTargetEngineID) {
                ForEach(candidates, id: \.self) { id in
                    Text(SwitchboardFormatters.engineDisplayName(id)).tag(id)
                }
            }
            .pickerStyle(.menu)

            TextField("Model Name in Target Engine", text: $uiState.shareDesiredName)
                .textFieldStyle(.roundedBorder)

            Label("Uses APFS clonefile(2) (instant, 0 extra bytes on same APFS volume) with automatic hardlink/symlink fallback and SQLite Undo Journal entry.", systemImage: "bolt.shield")
                .font(.caption)
                .foregroundStyle(.secondary)

            if engineBusy {
                Label("\(SwitchboardFormatters.engineDisplayName(uiState.shareTargetEngineID)) is currently active. Stop it before mutating its storage directory to avoid corruption.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.shareTargetAsset = nil
                }
                Button("Share Zero-Copy") {
                    let assetID = detail.asset.id
                    let target = uiState.shareTargetEngineID
                    let name = uiState.shareDesiredName
                    uiState.shareTargetAsset = nil
                    Task { await store.shareModel(assetID: assetID, to: target, desiredModelName: name) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 450)
    }

    private func convertSheet(for detail: VaultAssetDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Queue Format Conversion")
                .font(.headline)

            Text("Source: \(detail.asset.displayName) (\(SwitchboardFormatters.formatBadgeTitle(detail.asset.format)))")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Picker("Target Format", selection: $uiState.convertTargetFormat) {
                Text("MLX (Apple Silicon)").tag(ModelFormat.mlx)
                Text("GGUF (Universal)").tag(ModelFormat.gguf)
                Text("Strata Pack").tag(ModelFormat.strataPack)
            }

            TextField("Quantization (e.g. 4-bit MLX, Q4_K_M, Q8_0)", text: $uiState.convertTargetQuant)
                .textFieldStyle(.roundedBorder)

            TextField("Output Directory", text: $uiState.convertDestinationPath)
                .textFieldStyle(.roundedBorder)

            Text("Conversion jobs run in the background without modifying the source model.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.convertTargetAsset = nil
                }
                Button("Queue Conversion") {
                    store.queueConversionJob(
                        asset: detail.asset,
                        targetFormat: uiState.convertTargetFormat,
                        targetQuantization: uiState.convertTargetQuant,
                        destinationPath: uiState.convertDestinationPath
                    )
                    uiState.convertTargetAsset = nil
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
