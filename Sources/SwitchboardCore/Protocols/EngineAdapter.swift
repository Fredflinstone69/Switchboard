import Foundation

/// Core protocol implemented by every local AI engine adapter in `SwitchboardAdapters`.
/// All paths and ports MUST be discovered dynamically at runtime inside `detect()` / `status()`.
public protocol EngineAdapter: Sendable {
    var id: EngineID { get }
    var displayName: String { get }
    var tier: EngineTier { get }
    var kind: EngineKind { get }
    var namespace: String { get }
    var defaultManagementMode: EngineManagementMode { get }
    var capabilities: EngineCapabilities { get }

    /// Runtime detection of binary/app bundle, version, data directories, and endpoints.
    /// Must be strictly read-only and never start/stop the engine.
    func detect() async -> EngineDetectionResult

    /// Live runtime status including explicit `daemonRunning` vs `apiServing` separation
    /// and currently loaded models.
    func status() async -> EngineStatus

    /// Starts the engine (and its serving API if applicable).
    /// Must throw `SwitchboardError.observedEngineControlDenied` for observed engines unless opted in.
    func start() async throws

    /// Stops the engine cleanly.
    /// Must throw `SwitchboardError.observedEngineControlDenied` for observed engines unless opted in.
    func stop() async throws

    /// Loads a model into unified memory.
    func load(model: ModelRef, options: ModelLoadOptions) async throws

    /// Unloads a model from unified memory.
    func unload(model: ModelRef) async throws

    /// Lists models available to this engine.
    func listModels() async throws -> [ModelRef]

    /// Returns whether this engine can run models in the given format.
    func supports(format: ModelFormat) -> Bool
}

public extension EngineAdapter {
    var namespace: String { id.defaultNamespace }
    var defaultManagementMode: EngineManagementMode { .managed }

    func load(model: ModelRef) async throws {
        try await load(model: model, options: ModelLoadOptions())
    }

    func supports(format: ModelFormat) -> Bool {
        capabilities.supportedFormats.contains(format)
    }

    /// Safety invariant check used by ModelVault before touching any file owned by this engine.
    func canMutateFilesSafely() async -> Bool {
        let current = await status()
        return !current.isAnyProcessActive
    }
}

/// Registry coordinating all registered engine adapters.
public protocol EngineRegistryProtocol: Sendable {
    func register(_ adapter: any EngineAdapter) async
    func adapter(for id: EngineID) async -> (any EngineAdapter)?
    func adapters(forNamespace namespace: String) async -> [any EngineAdapter]
    func allAdapters(includeTier3: Bool) async -> [any EngineAdapter]
    func detectAll(includeTier3: Bool) async -> [EngineDetectionResult]
    func statusAll(includeTier3: Bool) async -> [EngineStatus]
    func allModels(includeTier3: Bool) async -> [ModelRef]
    func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo]
}

/// Provides live Apple Silicon telemetry without requiring sudo.
public protocol SystemMonitorProtocol: Sendable {
    func hardwareProfile() async -> HardwareProfile
    func currentMetrics() async -> SystemMetrics
}
