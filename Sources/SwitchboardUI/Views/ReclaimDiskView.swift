import Foundation
import Observation
import SwitchboardCore
import SwiftUI

@Observable
@MainActor
final class ReclaimDiskUIState {
    var selectedCandidateIDs: Set<String> = []
    var showingConfirmSheet: Bool = false
}

/// Reclaim Disk workflow: duplicate discovery -> dry-run preview with exact GB recoverable
/// -> explicit confirmation -> execute -> SQLite Undo Journal history with one-click Undo.
public struct ReclaimDiskView: View {
    @Bindable private var store: SwitchboardStore
    @Bindable private var uiState = ReclaimDiskUIState()

    public init(store: SwitchboardStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryBanner
                duplicateGroupsSection
                if let plan = store.reclaimPreviewPlan {
                    dryRunPlanSection(plan)
                }
                undoJournalSection
            }
            .padding(20)
        }
        .sheet(isPresented: $uiState.showingConfirmSheet) {
            if let plan = store.reclaimPreviewPlan {
                confirmExecuteSheet(plan)
            }
        }
        .task {
            await store.refreshVault()
            await store.refreshUndoJournal()
        }
    }

    private var summaryBanner: some View {
        SurfaceCard {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recoverable Disk Space")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(SwitchboardFormatters.formatBytes(store.totalReclaimableBytes))
                        .font(.title.weight(.bold).monospacedDigit())
                        .foregroundStyle(store.totalReclaimableBytes > 0 ? .green : .primary)
                    Text("\(store.duplicateGroups.count) duplicate group\(store.duplicateGroups.count == 1 ? "" : "s") • Safety invariants active (never deletes last copy, skips running engines & bundled models)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    let ids = uiState.selectedCandidateIDs.isEmpty ? nil : Array(uiState.selectedCandidateIDs)
                    Task { await store.previewReclaimDisk(candidateIDs: ids) }
                } label: {
                    Label("Preview Dry Run", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.duplicateGroups.isEmpty || store.isReclaimingDisk)
            }
        }
    }

    private var duplicateGroupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Duplicate Model Groups")
                    .font(.headline)
                Spacer()
                if !store.duplicateGroups.isEmpty {
                    Button(uiState.selectedCandidateIDs.count == store.duplicateGroups.count ? "Deselect All" : "Select All") {
                        if uiState.selectedCandidateIDs.count == store.duplicateGroups.count {
                            uiState.selectedCandidateIDs.removeAll()
                        } else {
                            uiState.selectedCandidateIDs = Set(store.duplicateGroups.map(\.id))
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            if store.duplicateGroups.isEmpty {
                SurfaceCard {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.title2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No Duplicate Model Copies Found")
                                .font(.subheadline.weight(.semibold))
                            Text("All cloneable model files are already deduplicated or unique across your scanned folders.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(store.duplicateGroups) { group in
                    duplicateGroupCard(group)
                }
            }
        }
    }

    private func duplicateGroupCard(_ group: DedupCandidate) -> some View {
        let isSelected = uiState.selectedCandidateIDs.contains(group.id)
        return SurfaceCard(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    Toggle(isOn: Binding(
                        get: { isSelected },
                        set: { checked in
                            if checked {
                                uiState.selectedCandidateIDs.insert(group.id)
                            } else {
                                uiState.selectedCandidateIDs.remove(group.id)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(group.asset.displayName)
                                    .font(.subheadline.weight(.semibold))
                                PillBadge(
                                    SwitchboardFormatters.formatBadgeTitle(group.asset.format),
                                    color: SwitchboardFormatters.formatBadgeColor(group.asset.format)
                                )
                                Text("SHA-256 \(group.sha256.prefix(12))…")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text("Canonical: \(group.canonicalLocation.path)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .toggleStyle(.checkbox)

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Save \(SwitchboardFormatters.formatBytes(group.reclaimableBytes))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.green)
                        Text("\(group.duplicateLocations.count) duplicate\(group.duplicateLocations.count == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(group.duplicateLocations) { loc in
                    HStack(spacing: 6) {
                        Image(systemName: loc.isProtected ? "lock.shield" : "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(loc.isProtected ? .orange : .secondary)
                        if let engineID = loc.engineID {
                            PillBadge(SwitchboardFormatters.engineDisplayName(engineID), color: .secondary)
                        }
                        Text(loc.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(SwitchboardFormatters.formatBytes(loc.sizeBytes))
                            .font(.caption2.monospacedDigit())
                    }
                    .padding(.leading, 22)
                }

                if !group.blockedReasons.isEmpty {
                    ForEach(group.blockedReasons, id: \.self) { reason in
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func dryRunPlanSection(_ plan: ReclaimPlan) -> some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Dry-Run Preview Plan")
                            .font(.headline)
                        Text("Exact recoverable space: \(SwitchboardFormatters.formatBytes(plan.estimatedBytesSaved)) across \(plan.actions.count) action\(plan.actions.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button("Dismiss") {
                        store.reclaimPreviewPlan = nil
                    }
                    .buttonStyle(.bordered)
                    Button {
                        uiState.showingConfirmSheet = true
                    } label: {
                        Label("Confirm & Reclaim \(SwitchboardFormatters.formatBytes(plan.estimatedBytesSaved))", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(plan.actions.isEmpty || store.isReclaimingDisk)
                }

                if !plan.warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if !plan.blockedItems.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Skipped by Safety Invariants")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        ForEach(plan.blockedItems, id: \.self) { item in
                            Label(item, systemImage: "shield.lefthalf.filled")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                ForEach(plan.actions) { action in
                    HStack(spacing: 8) {
                        PillBadge(actionKindLabel(action.kind), color: .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(action.targetPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Text("← \(action.canonicalPath)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text("+\(SwitchboardFormatters.formatBytes(action.estimatedBytesSaved))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
            }
        }
    }

    private func confirmExecuteSheet(_ plan: ReclaimPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Confirm Disk Reclaim", systemImage: "externaldrive.badge.checkmark")
                .font(.headline)

            Text("Switchboard will execute \(plan.actions.count) zero-copy deduplication action\(plan.actions.count == 1 ? "" : "s") to recover approximately **\(SwitchboardFormatters.formatBytes(plan.estimatedBytesSaved))**.")
                .font(.subheadline)

            Text("Every file mutation is logged atomically in the SQLite Undo Journal with safe staging backups so you can roll back with one click.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.showingConfirmSheet = false
                }
                Button("Execute Reclaim") {
                    uiState.showingConfirmSheet = false
                    Task { await store.executeReclaimDisk(plan) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var undoJournalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Undo Journal History")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await store.refreshUndoJournal() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            if store.undoJournal.isEmpty {
                SurfaceCard {
                    Text("No filesystem mutations recorded yet. Every zero-copy share and disk reclaim operation appears here for one-click rollback.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(store.undoJournal) { entry in
                    SurfaceCard(padding: 10) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    PillBadge(entry.operation.rawValue.uppercased(), color: .blue)
                                    PillBadge(entry.status.rawValue, color: undoStatusColor(entry.status))
                                    Text(entry.timestamp, style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text("Batch \(entry.batchID.prefix(8))")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                                Text(entry.destinationPath)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Text("Source: \(entry.sourcePath)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let err = entry.errorMessage {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(SwitchboardFormatters.formatBytes(entry.bytesAffected))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if entry.status == .committed {
                                    Button("Undo") {
                                        Task { await store.undoJournalEntry(entry) }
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
    }

    private func actionKindLabel(_ kind: ReclaimActionKind) -> String {
        switch kind {
        case .replaceWithAPFSClone: return "APFS Clone"
        case .replaceWithHardlink: return "Hardlink"
        case .replaceWithSymlink: return "Symlink"
        case .deleteDuplicate: return "Delete Dup"
        }
    }

    private func undoStatusColor(_ status: UndoEntryStatus) -> Color {
        switch status {
        case .committed: return .green
        case .rolledBack: return .blue
        case .pending: return .orange
        case .failed: return .red
        }
    }
}
