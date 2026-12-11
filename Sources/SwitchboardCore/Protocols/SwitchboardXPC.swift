import Foundation

// MARK: - Dashboard Snapshot & IPC Envelopes

/// Consolidated state snapshot transferred from `SwitchboardHelper` to `SwitchboardApp` over XPC.
public struct DashboardSnapshot: Codable, Sendable, Hashable {
    public let generatedAt: Date
    public let hardware: HardwareProfile
    public let systemMetrics: SystemMetrics
    public let engines: [EngineStatus]
    public let routerStatus: RouterStatus
    public let memoryPolicy: MemoryPolicy
    public let totalIndexedAssets: Int
    public let estimatedDuplicateBytes: UInt64

    public init(
        generatedAt: Date = Date(),
        hardware: HardwareProfile,
        systemMetrics: SystemMetrics,
        engines: [EngineStatus],
        routerStatus: RouterStatus,
        memoryPolicy: MemoryPolicy,
        totalIndexedAssets: Int = 0,
        estimatedDuplicateBytes: UInt64 = 0
    ) {
        self.generatedAt = generatedAt
        self.hardware = hardware
        self.systemMetrics = systemMetrics
        self.engines = engines
        self.routerStatus = routerStatus
        self.memoryPolicy = memoryPolicy
        self.totalIndexedAssets = totalIndexedAssets
        self.estimatedDuplicateBytes = estimatedDuplicateBytes
    }
}

public struct HelperPingResponse: Codable, Sendable, Hashable {
    public let helperVersion: String
    public let pid: Int32
    public let uptimeSeconds: Double

    public init(helperVersion: String, pid: Int32, uptimeSeconds: Double) {
        self.helperVersion = helperVersion
        self.pid = pid
        self.uptimeSeconds = uptimeSeconds
    }
}

public enum EngineIPCRequest: Codable, Sendable {
    case detectAll(includeTier3: Bool)
    case statusAll(includeTier3: Bool)
    case listModels(engineID: EngineID)
    case start(engineID: EngineID)
    case stop(engineID: EngineID)
    case load(model: ModelRef, options: ModelLoadOptions)
    case unload(model: ModelRef)
}

public enum EngineIPCResponse: Codable, Sendable {
    case detections([EngineDetectionResult])
    case statuses([EngineStatus])
    case models([ModelRef])
    case ok
}

public enum VaultIPCRequest: Codable, Sendable {
    case scanAll
    case listAssets
    case addFolder(path: String, sourceKind: VaultSourceKind)
    case listFolders
    case findDuplicates
    case buildReclaimPlan(candidateIDs: [String]?)
    case executeReclaimPlan(ReclaimPlan)
    case shareModel(assetID: String, targetEngineID: EngineID, desiredModelName: String?)
    case rollback(batchID: String)
    case listUndoJournal(limit: Int)
}

public enum VaultIPCResponse: Codable, Sendable {
    case scanReport(VaultScanReport)
    case assets([VaultAssetDetail])
    case folder(VaultFolder)
    case folders([VaultFolder])
    case duplicates([DedupCandidate])
    case reclaimPlan(ReclaimPlan)
    case undoEntries([UndoJournalEntry])
    case shareResult(ModelShareResult)
}

public enum RouterIPCRequest: Codable, Sendable {
    case status
    case start
    case stop
    case getConfig
    case updateConfig(RouterConfig)
    case listAliases
    case upsertAlias(ModelAlias)
    case deleteAlias(name: String)
    case createAPIKey(label: String)
    case listAPIKeys
    case revokeAPIKey(id: String)
    case recentLogs(limit: Int)
}

public enum RouterIPCResponse: Codable, Sendable {
    case status(RouterStatus)
    case config(RouterConfig)
    case aliases([ModelAlias])
    case createdAPIKey(CreatedAPIKey)
    case apiKeys([APIKeyRecord])
    case logs([RequestLogEntry])
    case ok
}

public enum MemoryIPCRequest: Codable, Sendable {
    case getPolicy
    case updatePolicy(MemoryPolicy)
    case evaluateLoad(model: ModelRef, options: ModelLoadOptions)
    case freeRAMNow(includeObserved: Bool)
}

public enum MemoryIPCResponse: Codable, Sendable {
    case policy(MemoryPolicy)
    case decision(TrafficCopDecision)
    case panicReport(PanicFreeReport)
    case ok
}

public enum InstallerIPCRequest: Codable, Sendable {
    case fetchCatalog
    case fetchJobs
    case install(engineID: EngineID)
}

public enum InstallerIPCResponse: Codable, Sendable {
    case catalog([EngineInstallSpec])
    case jobs([EngineInstallJob])
    case job(EngineInstallJob)
}

// MARK: - Wire Codec

public enum SwitchboardIPCCodec: Sendable {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            return try encoder.encode(value)
        } catch {
            throw SwitchboardError.ipcEncodingFailed(error.localizedDescription)
        }
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw SwitchboardError.ipcEncodingFailed(error.localizedDescription)
        }
    }

    public static func toNSError(_ error: any Error) -> NSError {
        if let sbError = error as? SwitchboardError,
           let encoded = try? encode(sbError) {
            return NSError(
                domain: "com.switchboard.error",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: sbError.localizedDescription,
                    "switchboardErrorJSON": encoded,
                ]
            )
        }
        return NSError(
            domain: "com.switchboard.error",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
        )
    }

    public static func fromNSError(_ error: NSError) -> SwitchboardError {
        if let data = error.userInfo["switchboardErrorJSON"] as? Data,
           let decoded = try? decode(SwitchboardError.self, from: data) {
            return decoded
        }
        return .ipcConnectionFailed(error.localizedDescription)
    }
}

// MARK: - Objective-C NSXPC Protocol (App <-> SwitchboardHelper)

/// Wire-level XPC interface exposed by `SwitchboardHelper` (`com.switchboard.helper`).
/// Uses ISO-8601 JSON `Data` envelopes to keep Swift 6 `Codable` + `Sendable` types cleanly versioned.
@objc public protocol SwitchboardXPCProtocol {
    func ping(reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func getSnapshot(reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performEngineAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performVaultAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performRouterAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performMemoryAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performFitQuery(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func performInstallerAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void)
}

// MARK: - High-Level Async IPC Transport Protocol

/// Abstraction used by `SwitchboardUI` and tests so callers are decoupled from NSXPCConnection.
public protocol SwitchboardIPCTransport: Sendable {
    func ping() async throws -> HelperPingResponse
    func fetchSnapshot() async throws -> DashboardSnapshot
    func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse
    func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse
    func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse
    func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse
    func assessFit(_ query: FitQuery) async throws -> FitAssessment
    func fetchEngineInstallCatalog() async throws -> [EngineInstallSpec]
    func fetchInstallJobs() async throws -> [EngineInstallJob]
    func installEngine(engineID: EngineID) async throws -> EngineInstallJob
}

/// Server-side handler implemented inside `SwitchboardHelper` (and usable directly via `InProcessIPCTransport`).
public protocol SwitchboardServiceHandler: Sendable {
    func handlePing() async throws -> HelperPingResponse
    func handleGetSnapshot() async throws -> DashboardSnapshot
    func handleEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse
    func handleVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse
    func handleRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse
    func handleMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse
    func handleFitQuery(_ query: FitQuery) async throws -> FitAssessment
    func handleInstaller(_ request: InstallerIPCRequest) async throws -> InstallerIPCResponse
}

/// Direct in-process IPC transport for `swift test` and fallback when LaunchAgent XPC is not registered.
public struct InProcessIPCTransport: SwitchboardIPCTransport, Sendable {
    private let handler: any SwitchboardServiceHandler

    public init(handler: any SwitchboardServiceHandler) {
        self.handler = handler
    }

    public func ping() async throws -> HelperPingResponse {
        try await handler.handlePing()
    }

    public func fetchSnapshot() async throws -> DashboardSnapshot {
        try await handler.handleGetSnapshot()
    }

    public func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        try await handler.handleEngine(request)
    }

    public func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        try await handler.handleVault(request)
    }

    public func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        try await handler.handleRouter(request)
    }

    public func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        try await handler.handleMemory(request)
    }

    public func assessFit(_ query: FitQuery) async throws -> FitAssessment {
        try await handler.handleFitQuery(query)
    }

    public func fetchEngineInstallCatalog() async throws -> [EngineInstallSpec] {
        if case .catalog(let specs) = try await handler.handleInstaller(.fetchCatalog) {
            return specs
        }
        return EngineInstallCatalog.allSpecs
    }

    public func fetchInstallJobs() async throws -> [EngineInstallJob] {
        if case .jobs(let jobs) = try await handler.handleInstaller(.fetchJobs) {
            return jobs
        }
        return []
    }

    public func installEngine(engineID: EngineID) async throws -> EngineInstallJob {
        if case .job(let job) = try await handler.handleInstaller(.install(engineID: engineID)) {
            return job
        }
        throw SwitchboardError.internalError("Unexpected response for installEngine(\(engineID.rawValue))")
    }
}

/// Concrete XPC client connecting `SwitchboardApp` to the bundled `SwitchboardHelper` LaunchAgent.
public final class XPCIPCTransport: SwitchboardIPCTransport, @unchecked Sendable {
    private let machServiceName: String
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    public init(machServiceName: String = SwitchboardConstants.helperMachServiceName) {
        self.machServiceName = machServiceName
    }

    deinit {
        lock.lock()
        connection?.invalidate()
        connection = nil
        lock.unlock()
    }

    private func activeConnection() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let existing = connection {
            return existing
        }
        let conn = NSXPCConnection(machServiceName: machServiceName, options: [])
        conn.remoteObjectInterface = NSXPCInterface(with: (any SwitchboardXPCProtocol).self)
        conn.invalidationHandler = { [weak self] in
            self?.lock.lock()
            self?.connection = nil
            self?.lock.unlock()
        }
        conn.resume()
        connection = conn
        return conn
    }

    private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, any Error>?

        init(_ continuation: CheckedContinuation<T, any Error>) {
            self.continuation = continuation
        }

        func resume(with result: Result<T, any Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }
    }

    private func invoke<Response: Decodable & Sendable>(
        _ responseType: Response.Type,
        call: @escaping @Sendable (any SwitchboardXPCProtocol, @escaping @Sendable (Data?, NSError?) -> Void) -> Void
    ) async throws -> Response {
        let conn = activeConnection()
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)

            let proxy = conn.remoteObjectProxyWithErrorHandler { error in
                once.resume(with: .failure(SwitchboardError.ipcConnectionFailed(error.localizedDescription)))
            } as? any SwitchboardXPCProtocol

            guard let proxy else {
                once.resume(with: .failure(SwitchboardError.ipcConnectionFailed("Unable to obtain SwitchboardXPCProtocol proxy")))
                return
            }

            call(proxy) { data, nsError in
                if let nsError {
                    once.resume(with: .failure(SwitchboardIPCCodec.fromNSError(nsError)))
                } else if let data {
                    once.resume(with: .success(data))
                } else {
                    once.resume(with: .failure(SwitchboardError.ipcConnectionFailed("Empty XPC reply")))
                }
            }
        }
        return try SwitchboardIPCCodec.decode(responseType, from: data)
    }

    public func ping() async throws -> HelperPingResponse {
        try await invoke(HelperPingResponse.self) { proxy, reply in
            proxy.ping(reply: reply)
        }
    }

    public func fetchSnapshot() async throws -> DashboardSnapshot {
        try await invoke(DashboardSnapshot.self) { proxy, reply in
            proxy.getSnapshot(reply: reply)
        }
    }

    public func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse {
        let payload = try SwitchboardIPCCodec.encode(request)
        return try await invoke(EngineIPCResponse.self) { proxy, reply in
            proxy.performEngineAction(payload, reply: reply)
        }
    }

    public func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse {
        let payload = try SwitchboardIPCCodec.encode(request)
        return try await invoke(VaultIPCResponse.self) { proxy, reply in
            proxy.performVaultAction(payload, reply: reply)
        }
    }

    public func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse {
        let payload = try SwitchboardIPCCodec.encode(request)
        return try await invoke(RouterIPCResponse.self) { proxy, reply in
            proxy.performRouterAction(payload, reply: reply)
        }
    }

    public func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse {
        let payload = try SwitchboardIPCCodec.encode(request)
        return try await invoke(MemoryIPCResponse.self) { proxy, reply in
            proxy.performMemoryAction(payload, reply: reply)
        }
    }

    public func assessFit(_ query: FitQuery) async throws -> FitAssessment {
        let payload = try SwitchboardIPCCodec.encode(query)
        return try await invoke(FitAssessment.self) { proxy, reply in
            proxy.performFitQuery(payload, reply: reply)
        }
    }

    private func sendInstaller(_ request: InstallerIPCRequest) async throws -> InstallerIPCResponse {
        let payload = try SwitchboardIPCCodec.encode(request)
        return try await invoke(InstallerIPCResponse.self) { proxy, reply in
            proxy.performInstallerAction(payload, reply: reply)
        }
    }

    public func fetchEngineInstallCatalog() async throws -> [EngineInstallSpec] {
        if case .catalog(let specs) = try await sendInstaller(.fetchCatalog) {
            return specs
        }
        return EngineInstallCatalog.allSpecs
    }

    public func fetchInstallJobs() async throws -> [EngineInstallJob] {
        if case .jobs(let jobs) = try await sendInstaller(.fetchJobs) {
            return jobs
        }
        return []
    }

    public func installEngine(engineID: EngineID) async throws -> EngineInstallJob {
        if case .job(let job) = try await sendInstaller(.install(engineID: engineID)) {
            return job
        }
        throw SwitchboardError.internalError("Unexpected response for installEngine(\(engineID.rawValue))")
    }
}

/// Bridges an `NSXPCListener` exported object inside `SwitchboardHelper` to `SwitchboardServiceHandler`.
public final class XPCServiceBridge: NSObject, SwitchboardXPCProtocol, @unchecked Sendable {
    private let handler: any SwitchboardServiceHandler

    public init(handler: any SwitchboardServiceHandler) {
        self.handler = handler
    }

    public func ping(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let res = try await handler.handlePing()
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func getSnapshot(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let res = try await handler.handleGetSnapshot()
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performEngineAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let req = try SwitchboardIPCCodec.decode(EngineIPCRequest.self, from: requestData)
                let res = try await handler.handleEngine(req)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performVaultAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let req = try SwitchboardIPCCodec.decode(VaultIPCRequest.self, from: requestData)
                let res = try await handler.handleVault(req)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performRouterAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let req = try SwitchboardIPCCodec.decode(RouterIPCRequest.self, from: requestData)
                let res = try await handler.handleRouter(req)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performMemoryAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let req = try SwitchboardIPCCodec.decode(MemoryIPCRequest.self, from: requestData)
                let res = try await handler.handleMemory(req)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performFitQuery(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let query = try SwitchboardIPCCodec.decode(FitQuery.self, from: requestData)
                let res = try await handler.handleFitQuery(query)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }

    public func performInstallerAction(_ requestData: Data, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        let handler = self.handler
        Task {
            do {
                let req = try SwitchboardIPCCodec.decode(InstallerIPCRequest.self, from: requestData)
                let res = try await handler.handleInstaller(req)
                reply(try SwitchboardIPCCodec.encode(res), nil)
            } catch {
                reply(nil, SwitchboardIPCCodec.toNSError(error))
            }
        }
    }
}
