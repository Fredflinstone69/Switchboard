import Foundation
import Observation
import ServiceManagement
import SwitchboardCore

/// Sidebar navigation destinations in `MainWindowView`.
public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case dashboard = "Dashboard"
    case installEngines = "Install Engines"
    case vault = "Model Vault"
    case router = "Smart Router"
    case trafficCop = "Traffic Cop"
    case fitAdvisor = "Fit Advisor"
    case settings = "Settings"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.67percent"
        case .installEngines: return "arrow.down.circle"
        case .vault: return "internaldrive"
        case .router: return "point.3.connected.trianglepath.dotted"
        case .trafficCop: return "memorychip"
        case .fitAdvisor: return "checkmark.seal"
        case .settings: return "gearshape"
        }
    }
}

/// Active Traffic Cop confirmation request shown when loading a model exceeds available unified RAM.
public struct PendingEvictionPrompt: Identifiable, Sendable, Equatable {
    public let id: String
    public let requestedModel: ModelRef
    public let options: ModelLoadOptions
    public let estimate: MemoryEstimate
    public let availableBytes: UInt64
    public let suggestedUnloads: [RunningModelInfo]

    public init(
        id: String = UUID().uuidString,
        requestedModel: ModelRef,
        options: ModelLoadOptions,
        estimate: MemoryEstimate,
        availableBytes: UInt64,
        suggestedUnloads: [RunningModelInfo]
    ) {
        self.id = id
        self.requestedModel = requestedModel
        self.options = options
        self.estimate = estimate
        self.availableBytes = availableBytes
        self.suggestedUnloads = suggestedUnloads
    }
}

/// Queued format-conversion job tracked in the Model Vault UI.
public struct ConversionJob: Identifiable, Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case queued = "Queued"
        case running = "Converting"
        case completed = "Completed"
        case failed = "Failed"
    }

    public let id: String
    public let sourceAssetID: String
    public let sourceDisplayName: String
    public let targetFormat: ModelFormat
    public let targetQuantization: String
    public let destinationPath: String
    public let createdAt: Date
    public var status: Status

    public init(
        id: String = UUID().uuidString,
        sourceAssetID: String,
        sourceDisplayName: String,
        targetFormat: ModelFormat,
        targetQuantization: String,
        destinationPath: String,
        createdAt: Date = Date(),
        status: Status = .queued
    ) {
        self.id = id
        self.sourceAssetID = sourceAssetID
        self.sourceDisplayName = sourceDisplayName
        self.targetFormat = targetFormat
        self.targetQuantization = targetQuantization
        self.destinationPath = destinationPath
        self.createdAt = createdAt
        self.status = status
    }
}

/// External drive entry discovered under `/Volumes`.
public struct ExternalDriveInfo: Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let availableBytes: UInt64?
    public let totalBytes: UInt64?

    public init(name: String, path: String, availableBytes: UInt64? = nil, totalBytes: UInt64? = nil) {
        self.name = name
        self.path = path
        self.availableBytes = availableBytes
        self.totalBytes = totalBytes
    }
}

/// Central `@MainActor` observable store driving both `MenuBarView` and `MainWindowView`.
/// Communicates exclusively through `SwitchboardIPCTransport` (`SwitchboardIPCClient` over XPC
/// or `InProcessIPCTransport` in tests/previews/dev mode).
@Observable
@MainActor
public final class SwitchboardStore {
    // MARK: - Navigation & Global UI State
    public var selectedSection: SidebarSection = .dashboard
    public var isRefreshing: Bool = false
    public var isRefreshingDetection: Bool = false
    public var isScanningVault: Bool = false
    public var isReclaimingDisk: Bool = false
    public var isEvaluatingFit: Bool = false
    public var lastErrorMessage: String?
    public var statusBannerMessage: String?

    // MARK: - Helper / Connection Telemetry
    public var connectionMode: HelperConnectionMode = .disconnected
    public var helperPing: HelperPingResponse?
    public var smAppServiceStatusDescription: String = "Not Registered"

    // MARK: - Live Snapshot & System Metrics
    public var snapshot: DashboardSnapshot?
    public var engineModels: [EngineID: [ModelRef]] = [:]

    // MARK: - Engine Installer State
    public var installSpecs: [EngineInstallSpec] = EngineInstallCatalog.allSpecs
    public var installJobs: [EngineInstallJob] = []
    public var allEngineDetections: [EngineID: EngineDetectionResult] = [:]
    public var highlightedInstallEngineID: EngineID?

    // MARK: - Model Vault State
    public let vaultFilter = VaultFilterState()
    public var vaultAssets: [VaultAssetDetail] = []
    public var vaultFolders: [VaultFolder] = []
    public var duplicateGroups: [DedupCandidate] = []
    public var lastScanReport: VaultScanReport?
    public var reclaimPreviewPlan: ReclaimPlan?
    public var undoJournal: [UndoJournalEntry] = []
    public var conversionJobs: [ConversionJob] = []
    public var lastShareResult: ModelShareResult?
    public var externalDrives: [ExternalDriveInfo] = []

    // MARK: - Smart Router State
    public var routerConfig: RouterConfig = RouterConfig()
    public var aliases: [ModelAlias] = []
    public var apiKeys: [APIKeyRecord] = []
    public var lastCreatedAPIKey: CreatedAPIKey?
    public var recentRequestLogs: [RequestLogEntry] = []

    // MARK: - Memory Traffic Cop State
    public var memoryPolicy: MemoryPolicy = MemoryPolicy()
    public var perEngineIdleTimeouts: [EngineID: Int] = [:]
    public var pendingEvictionPrompt: PendingEvictionPrompt?
    public var lastPanicReport: PanicFreeReport?

    // MARK: - Fit Advisor State
    public var fitResult: FitAssessment?

    // MARK: - App Preferences & Feature Flags
    public var appSettings: AppSettings = AppSettings()

    // MARK: - Transport & Polling
    private let transport: any SwitchboardIPCTransport
    private let ipcClient: SwitchboardIPCClient?
    private var pollingTask: Task<Void, Never>?
    public let pollingIntervalSeconds: Double

    /// Primary initializer using a `SwitchboardIPCClient` (XPC + optional fallback).
    public init(
        client: SwitchboardIPCClient,
        pollingIntervalSeconds: Double = 2.0
    ) {
        self.transport = client
        self.ipcClient = client
        self.pollingIntervalSeconds = pollingIntervalSeconds
        self.externalDrives = Self.discoverExternalDrives()
        self.smAppServiceStatusDescription = Self.readSMAppServiceStatus()
    }

    /// Convenience initializer accepting any `SwitchboardIPCTransport` (ideal for tests and previews).
    public init(
        transport: any SwitchboardIPCTransport,
        pollingIntervalSeconds: Double = 2.0
    ) {
        self.transport = transport
        self.ipcClient = transport as? SwitchboardIPCClient
        self.pollingIntervalSeconds = pollingIntervalSeconds
        self.externalDrives = Self.discoverExternalDrives()
        self.smAppServiceStatusDescription = Self.readSMAppServiceStatus()
    }

    // MARK: - Computed Helpers

    public var systemMetrics: SystemMetrics? {
        snapshot?.systemMetrics
    }

    public var hardwareProfile: HardwareProfile? {
        snapshot?.hardware
    }

    public var engines: [EngineStatus] {
        let all = snapshot?.engines ?? []
        return all.filter { status in
            status.tier != .tier3
                || status.installed
                || appSettings.tier3Flags.isEnabled(for: status.engineID)
        }
    }

    public var routerStatus: RouterStatus {
        snapshot?.routerStatus ?? RouterStatus(isRunning: false)
    }

    public var allLoadedModels: [RunningModelInfo] {
        engines.flatMap(\.loadedModels)
    }

    public var allKnownModels: [ModelRef] {
        let fromEngines = engineModels.values.flatMap { $0 }
        if !fromEngines.isEmpty {
            return fromEngines.sorted { $0.namespacedID < $1.namespacedID }
        }
        // Fallback synthesize from vault assets when per-engine model list hasn't been fetched yet.
        return vaultAssets.flatMap { detail in
            detail.locations.compactMap { loc -> ModelRef? in
                guard let engineID = loc.engineID else { return nil }
                return ModelRef(
                    engineID: engineID,
                    engineModelID: detail.asset.displayName,
                    displayName: detail.asset.displayName,
                    format: detail.asset.format,
                    sizeBytes: detail.asset.sizeBytes,
                    parameterCountBillions: detail.asset.parameterCountBillions,
                    quantization: detail.asset.quantization,
                    contextLength: detail.asset.contextLength,
                    sha256: detail.asset.sha256,
                    primaryPath: loc.path,
                    cloneability: detail.asset.cloneability,
                    isBundled: loc.isProtected
                )
            }
        }
    }

    public var totalReclaimableBytes: UInt64 {
        if !duplicateGroups.isEmpty {
            return duplicateGroups.reduce(0) { $0 + $1.reclaimableBytes }
        }
        return snapshot?.estimatedDuplicateBytes ?? 0
    }

    public var duplicateCountsByAssetID: [String: Int] {
        var counts: [String: Int] = [:]
        for dup in duplicateGroups {
            counts[dup.asset.id] = dup.duplicateLocations.count
        }
        return counts
    }

    public var filteredVaultAssets: [VaultAssetDetail] {
        vaultFilter.filteredAssets(
            from: vaultAssets,
            duplicateCountsByAssetID: duplicateCountsByAssetID
        )
    }

    public var hasActiveInstallJobs: Bool {
        installJobs.contains { $0.status.isActive }
    }

    public var uninstalledEngineCount: Int {
        installSpecs.filter { !isEngineInstalled($0.engineID) }.count
    }

    public func isEngineInstalled(_ engineID: EngineID) -> Bool {
        if let detection = allEngineDetections[engineID] {
            return detection.installed
        }
        if let status = snapshot?.engines.first(where: { $0.engineID == engineID }) {
            return status.installed
        }
        return false
    }

    public func detectedVersion(for engineID: EngineID) -> String? {
        if let detection = allEngineDetections[engineID], let version = detection.version {
            return version
        }
        return snapshot?.engines.first(where: { $0.engineID == engineID })?.version
    }

    public func latestInstallJob(for engineID: EngineID) -> EngineInstallJob? {
        installJobs.first { $0.engineID == engineID }
    }

    // MARK: - Polling Lifecycle

    public func startPolling() {
        guard pollingTask == nil else { return }
        let interval = max(0.5, pollingIntervalSeconds)
        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.bootstrap()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                if Task.isCancelled { break }
                await self.refreshLiveMetrics()
            }
        }
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    /// Initial load fetching snapshot, helper ping, installer catalog/detections, vault, router, and memory state.
    public func bootstrap() async {
        await pingHelper()
        await refresh()
        await refreshInstallCatalogAndJobs()
        await refreshVault()
        await refreshRouter()
        await refreshUndoJournal()
    }

    /// Fast 2-second poll refreshing `DashboardSnapshot` (SystemMetrics, engines, router status, policy)
    /// and live engine install job progress while installs are active or viewing the installer tab.
    public func refreshLiveMetrics() async {
        do {
            let latest = try await transport.fetchSnapshot()
            snapshot = latest
            memoryPolicy = latest.memoryPolicy
            syncInstalledTier3Flags()
            lastErrorMessage = nil
            await syncConnectionMode()
            if hasActiveInstallJobs || selectedSection == .installEngines {
                await refreshInstallJobs()
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            await syncConnectionMode()
        }
    }

    /// Full manual refresh of snapshot and engine models.
    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let latest = try await transport.fetchSnapshot()
            snapshot = latest
            memoryPolicy = latest.memoryPolicy
            syncInstalledTier3Flags()
            lastErrorMessage = nil
            await syncConnectionMode()
            await refreshEngineModels(for: latest.engines)
        } catch {
            lastErrorMessage = error.localizedDescription
            await syncConnectionMode()
        }
    }

    public func pingHelper() async {
        do {
            helperPing = try await transport.ping()
            await syncConnectionMode()
        } catch {
            helperPing = nil
            await syncConnectionMode()
        }
        smAppServiceStatusDescription = Self.readSMAppServiceStatus()
    }

    public func reconnectHelper() async {
        if let ipcClient {
            do {
                helperPing = try await ipcClient.reconnectPrimary()
                statusBannerMessage = "Connected to SwitchboardHelper (PID \(helperPing?.pid ?? 0))"
                lastErrorMessage = nil
            } catch {
                lastErrorMessage = error.localizedDescription
            }
            await syncConnectionMode()
        } else {
            await pingHelper()
        }
        await refresh()
    }

    private func syncConnectionMode() async {
        if let ipcClient {
            connectionMode = await ipcClient.connectionMode()
        } else {
            connectionMode = snapshot != nil ? .inProcessFallback : .disconnected
        }
    }

    private func refreshEngineModels(for engineStatuses: [EngineStatus]) async {
        for status in engineStatuses where status.installed {
            if case .models(let models) = try? await transport.sendEngine(.listModels(engineID: status.engineID)) {
                engineModels[status.engineID] = models
            }
        }
    }

    // MARK: - Engine Actions

    public func startEngine(_ engineID: EngineID) async {
        do {
            _ = try await transport.sendEngine(.start(engineID: engineID))
            statusBannerMessage = "Started \(SwitchboardFormatters.engineDisplayName(engineID))"
            lastErrorMessage = nil
            await refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func stopEngine(_ engineID: EngineID) async {
        do {
            _ = try await transport.sendEngine(.stop(engineID: engineID))
            statusBannerMessage = "Stopped \(SwitchboardFormatters.engineDisplayName(engineID))"
            lastErrorMessage = nil
            await refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Engine Installer Actions

    public func openInstaller(for engineID: EngineID) {
        highlightedInstallEngineID = engineID
        selectedSection = .installEngines
    }

    public func refreshInstallCatalogAndJobs() async {
        do {
            let specs = try await transport.fetchEngineInstallCatalog()
            if !specs.isEmpty {
                installSpecs = specs
            }
            installJobs = try await transport.fetchInstallJobs()
            if case .detections(let detections) = try await transport.sendEngine(.detectAll(includeTier3: true)) {
                var map: [EngineID: EngineDetectionResult] = [:]
                for item in detections {
                    map[item.engineID] = item
                }
                allEngineDetections = map
                syncInstalledTier3Flags()
            }
        } catch {
            // Keep static catalog fallback if helper is unavailable
            if installSpecs.isEmpty {
                installSpecs = EngineInstallCatalog.allSpecs
            }
        }
    }

    public func refreshInstallJobs() async {
        let previouslyActiveIDs = Set(installJobs.filter { $0.status.isActive }.map(\.id))
        do {
            let updatedJobs = try await transport.fetchInstallJobs()
            installJobs = updatedJobs

            let completedJob = updatedJobs.first { job in
                previouslyActiveIDs.contains(job.id) && !job.status.isActive
            }
            if let completedJob {
                let name = SwitchboardFormatters.engineDisplayName(completedJob.engineID)
                if completedJob.status == .succeeded {
                    statusBannerMessage = "Installed \(name) successfully"
                    lastErrorMessage = nil
                } else if completedJob.status == .failed {
                    lastErrorMessage = "Failed to install \(name): \(completedJob.errorMessage ?? "See install log for details")"
                }
                await refreshEngineDetection()
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func refreshEngineDetection() async {
        isRefreshingDetection = true
        defer { isRefreshingDetection = false }
        do {
            if case .detections(let detections) = try await transport.sendEngine(.detectAll(includeTier3: true)) {
                var map: [EngineID: EngineDetectionResult] = [:]
                for item in detections {
                    map[item.engineID] = item
                }
                allEngineDetections = map
                syncInstalledTier3Flags()
            }
            await refresh()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func installEngine(_ engineID: EngineID) async {
        do {
            let job = try await transport.installEngine(engineID: engineID)
            if let idx = installJobs.firstIndex(where: { $0.id == job.id }) {
                installJobs[idx] = job
            } else {
                installJobs.insert(job, at: 0)
            }
            let name = SwitchboardFormatters.engineDisplayName(engineID)
            if job.status == .succeeded {
                statusBannerMessage = "Installed \(name) successfully"
                await refreshEngineDetection()
            } else if job.status == .failed {
                lastErrorMessage = "Failed to install \(name): \(job.errorMessage ?? "See install log")"
            } else {
                statusBannerMessage = "Installing \(name)…"
            }
            lastErrorMessage = job.status == .failed ? lastErrorMessage : nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Evaluates memory budget via Traffic Cop before loading a model.
    /// Surfaces `pendingEvictionPrompt` when policy is `.ask` and RAM is tight.
    public func loadModel(_ model: ModelRef, options: ModelLoadOptions = ModelLoadOptions()) async {
        do {
            let evalResponse = try await transport.sendMemory(.evaluateLoad(model: model, options: options))
            if case .decision(let decision) = evalResponse {
                switch decision {
                case .allow:
                    try await performLoad(model: model, options: options)
                case .needsUserConfirmation(let estimate, let availableBytes, let suggestedUnloads):
                    pendingEvictionPrompt = PendingEvictionPrompt(
                        requestedModel: model,
                        options: options,
                        estimate: estimate,
                        availableBytes: availableBytes,
                        suggestedUnloads: suggestedUnloads
                    )
                case .willAutoUnload(_, let modelsToUnload):
                    for candidate in modelsToUnload {
                        let ref = ModelRef(engineID: candidate.engineID, engineModelID: candidate.modelID)
                        _ = try? await transport.sendEngine(.unload(model: ref))
                    }
                    try await performLoad(model: model, options: options)
                case .refuse(let reason, _, _):
                    lastErrorMessage = "Traffic Cop refused load: \(reason)"
                }
            } else {
                try await performLoad(model: model, options: options)
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func performLoad(model: ModelRef, options: ModelLoadOptions) async throws {
        _ = try await transport.sendEngine(.load(model: model, options: options))
        statusBannerMessage = "Loaded \(model.displayName)"
        lastErrorMessage = nil
        await refresh()
    }

    public func unloadModel(_ model: ModelRef) async {
        do {
            _ = try await transport.sendEngine(.unload(model: model))
            statusBannerMessage = "Unloaded \(model.displayName)"
            lastErrorMessage = nil
            await refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func unloadRunningModel(_ running: RunningModelInfo) async {
        let ref = ModelRef(
            engineID: running.engineID,
            engineModelID: running.modelID,
            namespacedID: running.namespacedID,
            displayName: running.modelID,
            format: running.format ?? .unknown,
            sizeBytes: running.sizeBytes ?? 0
        )
        await unloadModel(ref)
    }

    /// Resolves an active Traffic Cop eviction confirmation prompt.
    public func approveEviction(approve: Bool) async {
        guard let prompt = pendingEvictionPrompt else { return }
        pendingEvictionPrompt = nil

        guard approve else {
            statusBannerMessage = "Cancelled loading \(prompt.requestedModel.displayName)"
            return
        }

        do {
            for candidate in prompt.suggestedUnloads {
                let ref = ModelRef(engineID: candidate.engineID, engineModelID: candidate.modelID)
                _ = try await transport.sendEngine(.unload(model: ref))
            }
            try await performLoad(model: prompt.requestedModel, options: prompt.options)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func freeRAMNow(includeObserved: Bool = false) async {
        do {
            let response = try await transport.sendMemory(.freeRAMNow(includeObserved: includeObserved))
            if case .panicReport(let report) = response {
                lastPanicReport = report
                let freed = SwitchboardFormatters.formatBytes(report.freedEstimatedBytes)
                let count = report.unloadedModels.count
                statusBannerMessage = count > 0
                    ? "Freed \(freed) across \(count) model\(count == 1 ? "" : "s")"
                    : "No eligible loaded models to unload"
            }
            lastErrorMessage = nil
            await refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Model Vault Actions

    public func refreshVault() async {
        do {
            if case .assets(let assets) = try await transport.sendVault(.listAssets) {
                vaultAssets = assets
            }
            if case .folders(let folders) = try await transport.sendVault(.listFolders) {
                vaultFolders = folders
            }
            if case .duplicates(let dups) = try await transport.sendVault(.findDuplicates) {
                duplicateGroups = dups
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func scanVault() async {
        isScanningVault = true
        defer { isScanningVault = false }
        do {
            if case .scanReport(let report) = try await transport.sendVault(.scanAll) {
                lastScanReport = report
                statusBannerMessage = "Scanned \(report.scannedFolders) folders • \(report.discoveredAssets) models found"
            }
            await refreshVault()
            await refreshLiveMetrics()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func addVaultFolder(path: String, sourceKind: VaultSourceKind = .userFolder) async {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            if case .folder(let folder) = try await transport.sendVault(.addFolder(path: trimmed, sourceKind: sourceKind)) {
                if !vaultFolders.contains(where: { $0.path == folder.path }) {
                    vaultFolders.append(folder)
                }
                statusBannerMessage = "Added scan folder: \(folder.path)"
                lastErrorMessage = nil
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func shareModel(
        assetID: String,
        to targetEngineID: EngineID,
        desiredModelName: String? = nil
    ) async {
        do {
            let response = try await transport.sendVault(
                .shareModel(
                    assetID: assetID,
                    targetEngineID: targetEngineID,
                    desiredModelName: desiredModelName?.isEmpty == true ? nil : desiredModelName
                )
            )
            if case .shareResult(let result) = response {
                lastShareResult = result
                let saved = SwitchboardFormatters.formatBytes(result.bytesSavedByZeroCopy)
                statusBannerMessage = "Shared via \(result.strategyUsed.rawValue) to \(SwitchboardFormatters.engineDisplayName(targetEngineID)) (\(saved) zero-copy)"
            }
            lastErrorMessage = nil
            await refreshVault()
            await refreshUndoJournal()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func queueConversionJob(
        asset: ModelAsset,
        targetFormat: ModelFormat,
        targetQuantization: String,
        destinationPath: String
    ) {
        let job = ConversionJob(
            sourceAssetID: asset.id,
            sourceDisplayName: asset.displayName,
            targetFormat: targetFormat,
            targetQuantization: targetQuantization,
            destinationPath: destinationPath,
            status: .queued
        )
        conversionJobs.insert(job, at: 0)
        statusBannerMessage = "Queued conversion of \(asset.displayName) → \(SwitchboardFormatters.formatBadgeTitle(targetFormat)) (\(targetQuantization))"
    }

    public func previewReclaimDisk(candidateIDs: [String]? = nil) async {
        isReclaimingDisk = true
        defer { isReclaimingDisk = false }
        do {
            if case .reclaimPlan(let plan) = try await transport.sendVault(.buildReclaimPlan(candidateIDs: candidateIDs)) {
                reclaimPreviewPlan = plan
                lastErrorMessage = nil
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func executeReclaimDisk(_ plan: ReclaimPlan) async {
        isReclaimingDisk = true
        defer { isReclaimingDisk = false }
        do {
            if case .undoEntries(let entries) = try await transport.sendVault(.executeReclaimPlan(plan)) {
                let saved = SwitchboardFormatters.formatBytes(plan.estimatedBytesSaved)
                statusBannerMessage = "Reclaimed \(saved) across \(entries.count) operation\(entries.count == 1 ? "" : "s")"
                reclaimPreviewPlan = nil
            }
            lastErrorMessage = nil
            await refreshVault()
            await refreshUndoJournal()
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func refreshUndoJournal(limit: Int = 50) async {
        do {
            if case .undoEntries(let entries) = try await transport.sendVault(.listUndoJournal(limit: limit)) {
                undoJournal = entries
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func undoJournalEntry(batchID: String) async {
        do {
            if case .undoEntries(let rolled) = try await transport.sendVault(.rollback(batchID: batchID)) {
                statusBannerMessage = "Rolled back \(rolled.count) operation\(rolled.count == 1 ? "" : "s") from batch \(batchID.prefix(8))"
            }
            lastErrorMessage = nil
            await refreshVault()
            await refreshUndoJournal()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func undoJournalEntry(_ entry: UndoJournalEntry) async {
        await undoJournalEntry(batchID: entry.batchID)
    }

    // MARK: - Smart Router Actions

    public func refreshRouter() async {
        do {
            if case .config(let config) = try await transport.sendRouter(.getConfig) {
                routerConfig = config
            }
            if case .aliases(let loadedAliases) = try await transport.sendRouter(.listAliases) {
                aliases = loadedAliases
            }
            if case .apiKeys(let keys) = try await transport.sendRouter(.listAPIKeys) {
                apiKeys = keys
            }
            if case .logs(let logs) = try await transport.sendRouter(.recentLogs(limit: 50)) {
                recentRequestLogs = logs
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func startRouter() async {
        do {
            _ = try await transport.sendRouter(.start)
            statusBannerMessage = "Smart Router started on \(routerConfig.effectiveBindHost):\(routerConfig.port)"
            lastErrorMessage = nil
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func stopRouter() async {
        do {
            _ = try await transport.sendRouter(.stop)
            statusBannerMessage = "Smart Router stopped"
            lastErrorMessage = nil
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func saveAlias(_ alias: ModelAlias) async {
        do {
            _ = try await transport.sendRouter(.upsertAlias(alias))
            statusBannerMessage = "Saved alias '\(alias.alias)'"
            lastErrorMessage = nil
            await refreshRouter()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func deleteAlias(name: String) async {
        do {
            _ = try await transport.sendRouter(.deleteAlias(name: name))
            statusBannerMessage = "Deleted alias '\(name)'"
            lastErrorMessage = nil
            await refreshRouter()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Toggles LAN / Tailscale exposure. Enforces mandatory API key auth whenever network exposure is enabled,
    /// and automatically generates an initial API key if none exist.
    public func toggleNetworkAccess(lan: Bool, tailscale: Bool) async {
        var updated = routerConfig
        updated.exposeOnLAN = lan
        updated.exposeOnTailscale = tailscale
        if lan || tailscale {
            updated.requireAPIKey = true
        }
        do {
            _ = try await transport.sendRouter(.updateConfig(updated))
            routerConfig = updated
            if (lan || tailscale) && apiKeys.filter({ !$0.isRevoked }).isEmpty {
                await createAPIKey(label: lan ? "LAN Access Key" : "Tailscale Access Key")
            }
            statusBannerMessage = (lan || tailscale)
                ? "Network exposure enabled with mandatory API key authentication"
                : "Smart Router locked to localhost (127.0.0.1)"
            lastErrorMessage = nil
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func updateRouterConfig(_ config: RouterConfig) async {
        do {
            _ = try await transport.sendRouter(.updateConfig(config))
            routerConfig = config
            lastErrorMessage = nil
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func createAPIKey(label: String) async {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if case .createdAPIKey(let created) = try await transport.sendRouter(.createAPIKey(label: cleanLabel.isEmpty ? "Switchboard Key" : cleanLabel)) {
                lastCreatedAPIKey = created
                statusBannerMessage = "Generated API key '\(created.record.label)' — copy it now"
            }
            lastErrorMessage = nil
            await refreshRouter()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func revokeAPIKey(id: String) async {
        do {
            _ = try await transport.sendRouter(.revokeAPIKey(id: id))
            statusBannerMessage = "Revoked API key"
            lastErrorMessage = nil
            await refreshRouter()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Memory Policy Actions

    public func updateMemoryPolicy(_ policy: MemoryPolicy) async {
        do {
            _ = try await transport.sendMemory(.updatePolicy(policy))
            memoryPolicy = policy
            statusBannerMessage = "Updated Traffic Cop policy (\(policy.enforcementMode.rawValue))"
            lastErrorMessage = nil
            await refreshLiveMetrics()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func updateEngineIdleTimeout(engineID: EngineID, seconds: Int) {
        perEngineIdleTimeouts[engineID] = max(0, seconds)
    }

    public func idleTimeoutSeconds(for engineID: EngineID) -> Int {
        perEngineIdleTimeouts[engineID] ?? (memoryPolicy.idleUnloadTimeoutSeconds ?? 900)
    }

    // MARK: - Fit Advisor

    public func evaluateFit(_ query: FitQuery) async {
        isEvaluatingFit = true
        defer { isEvaluatingFit = false }
        do {
            fitResult = try await transport.assessFit(query)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Settings & External Drives

    public func refreshExternalDrives() {
        externalDrives = Self.discoverExternalDrives()
    }

    public func updateTier3Flags(_ flags: Tier3FeatureFlags) {
        appSettings.tier3Flags = flags
    }

    private func syncInstalledTier3Flags() {
        var flags = appSettings.tier3Flags
        var changed = false
        for (engineID, detection) in allEngineDetections where detection.installed {
            if flags.enable(for: engineID) {
                changed = true
            }
        }
        for status in snapshot?.engines ?? [] where status.tier == .tier3 && status.installed {
            if flags.enable(for: status.engineID) {
                changed = true
            }
        }
        if changed {
            appSettings.tier3Flags = flags
        }
    }

    public func dismissMessages() {
        lastErrorMessage = nil
        statusBannerMessage = nil
    }

    private static func discoverExternalDrives() -> [ExternalDriveInfo] {
        let volumesURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: volumesURL,
            includingPropertiesForKeys: [.volumeIsInternalKey, .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            if values?.volumeIsInternal == true {
                return nil
            }
            let avail = values?.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
            let total = values?.volumeTotalCapacity.map { UInt64(max(0, $0)) }
            return ExternalDriveInfo(name: url.lastPathComponent, path: url.path, availableBytes: avail, totalBytes: total)
        }
    }

    private static func readSMAppServiceStatus() -> String {
        let service = SMAppService.agent(plistName: SwitchboardConstants.helperLaunchAgentPlistName)
        switch service.status {
        case .enabled: return "Enabled (SMAppService)"
        case .requiresApproval: return "Requires Login Items Approval"
        case .notRegistered: return "Not Registered via SMAppService (use LaunchAgent script for CLT builds)"
        case .notFound: return "Bundled LaunchAgent plist not found (dev / standalone mode)"
        @unknown default: return "Unknown"
        }
    }
}
