import Foundation
import Observation
import SwitchboardCore

/// Sort order for the unified Model Vault table.
public enum VaultSortOrder: String, CaseIterable, Sendable, Identifiable {
    case nameAscending = "Name (A–Z)"
    case sizeDescending = "Size (Largest)"
    case duplicatesFirst = "Duplicates First"
    case format = "Format"

    public var id: String { rawValue }
}

/// Observable search, filter, and sort state for `VaultView`.
@Observable
@MainActor
public final class VaultFilterState {
    public var searchText: String = ""
    public var selectedFormat: ModelFormat? = nil
    public var selectedEngineID: EngineID? = nil
    public var duplicatesOnly: Bool = false
    public var cloneableOnly: Bool = false
    public var sortOrder: VaultSortOrder = .sizeDescending

    public init() {}

    public func reset() {
        searchText = ""
        selectedFormat = nil
        selectedEngineID = nil
        duplicatesOnly = false
        cloneableOnly = false
        sortOrder = .sizeDescending
    }

    public var hasActiveFilters: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedFormat != nil
            || selectedEngineID != nil
            || duplicatesOnly
            || cloneableOnly
    }

    /// Pure filtering and sorting helper (easily unit-tested without SwiftUI views).
    public func filteredAssets(
        from assets: [VaultAssetDetail],
        duplicateCountsByAssetID: [String: Int] = [:]
    ) -> [VaultAssetDetail] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = assets.filter { detail in
            if let format = selectedFormat, detail.asset.format != format {
                return false
            }
            if let engineID = selectedEngineID {
                let matchesEngine = detail.locations.contains { $0.engineID == engineID }
                if !matchesEngine { return false }
            }
            if duplicatesOnly {
                let dupCount = duplicateCountsByAssetID[detail.asset.id]
                    ?? max(0, detail.locations.filter { !$0.isCloneOrLink }.count - 1)
                if dupCount == 0 { return false }
            }
            if cloneableOnly && !detail.asset.cloneability.isCloneable {
                return false
            }
            if !query.isEmpty {
                let family = SwitchboardFormatters.inferModelFamily(
                    name: detail.asset.displayName,
                    metadataJSON: detail.asset.metadataJSON
                ).lowercased()
                let quant = (detail.asset.quantization ?? "").lowercased()
                let formatLabel = SwitchboardFormatters.formatBadgeTitle(detail.asset.format).lowercased()
                let engineNames = detail.locations
                    .compactMap(\.engineID)
                    .map { SwitchboardFormatters.engineDisplayName($0).lowercased() }
                    .joined(separator: " ")

                let matches = detail.asset.displayName.lowercased().contains(query)
                    || family.contains(query)
                    || quant.contains(query)
                    || formatLabel.contains(query)
                    || engineNames.contains(query)
                if !matches { return false }
            }
            return true
        }

        return filtered.sorted { lhs, rhs in
            switch sortOrder {
            case .nameAscending:
                return lhs.asset.displayName.localizedCaseInsensitiveCompare(rhs.asset.displayName) == .orderedAscending
            case .sizeDescending:
                if lhs.asset.sizeBytes != rhs.asset.sizeBytes {
                    return lhs.asset.sizeBytes > rhs.asset.sizeBytes
                }
                return lhs.asset.displayName.localizedCaseInsensitiveCompare(rhs.asset.displayName) == .orderedAscending
            case .duplicatesFirst:
                let lDups = duplicateCountsByAssetID[lhs.asset.id] ?? max(0, lhs.locations.filter { !$0.isCloneOrLink }.count - 1)
                let rDups = duplicateCountsByAssetID[rhs.asset.id] ?? max(0, rhs.locations.filter { !$0.isCloneOrLink }.count - 1)
                if lDups != rDups { return lDups > rDups }
                return lhs.asset.sizeBytes > rhs.asset.sizeBytes
            case .format:
                if lhs.asset.format.rawValue != rhs.asset.format.rawValue {
                    return lhs.asset.format.rawValue < rhs.asset.format.rawValue
                }
                return lhs.asset.displayName.localizedCaseInsensitiveCompare(rhs.asset.displayName) == .orderedAscending
            }
        }
    }
}
