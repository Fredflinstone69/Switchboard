import Foundation
import SwitchboardCore

// MARK: - Tier 3 Feature-Flagged Stubs (OFF by default behind `Tier3FeatureFlags`)

/// Helper protocol allowing `EngineRegistry` to gate individual Tier 3 adapters
/// against `Tier3FeatureFlags`.
public protocol Tier3FlagGatedAdapter: EngineAdapter {
    func isEnabled(in flags: Tier3FeatureFlags) -> Bool
}

/// Tier 3 stub adapter for Draw Things (local image generation on macOS).
public struct DrawThingsAdapter: Tier3FlagGatedAdapter, Sendable {
    public let id: EngineID = .drawThings
    public let displayName: String = "Draw Things"
    public let tier: EngineTier = .tier3
    public let kind: EngineKind = .image
    public let defaultManagementMode: EngineManagementMode = .statusOnly
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: false,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.coreML, .safetensors]
    )

    private let inspector: ProcessInspector

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationsDirectories: [String]? = nil
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment,
            applicationsDirectories: applicationsDirectories
        )
    }

    public func isEnabled(in flags: Tier3FeatureFlags) -> Bool {
        flags.enableDrawThings
    }

    public func detect() async -> EngineDetectionResult {
        let appBundle = inspector.findAppBundle(named: "Draw Things")
        let containerDir = inspector.expandPath("~/Library/Containers/com.liuliu.draw-things/Data/Documents/Models")
        let fm = FileManager.default
        let installed = appBundle != nil || fm.fileExists(atPath: containerDir)
        let version = appBundle.flatMap { inspector.appBundleVersion(at: $0) }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            appBundlePath: appBundle,
            dataDirectories: fm.fileExists(atPath: containerDir) ? [containerDir] : [],
            managementMode: .statusOnly,
            notes: ["Tier 3 feature-flagged stub (enableDrawThings)"]
        )
    }

    public func status() async -> EngineStatus {
        let detection = await detect()
        guard detection.installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                state: .notInstalled,
                managementMode: .statusOnly
            )
        }
        let procs = await inspector.listProcesses().filter { $0.commandLine.contains("Draw Things.app") }
        let sockets = await inspector.listeningSockets(forPIDs: Set(procs.map(\.pid)))
        let endpoint = sockets.first.map {
            EngineEndpoint(host: $0.connectableHost, port: $0.port, apiProtocol: .customHTTP)
        }
        let running = !procs.isEmpty
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: detection.version,
            daemonRunning: running,
            apiServing: endpoint != nil,
            state: endpoint != nil ? .running : (running ? .daemonOnly : .stopped),
            endpoint: endpoint,
            pid: procs.first?.pid,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (Tier 3 stub)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (Tier 3 stub)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (Tier 3 stub)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (Tier 3 stub)")
    }

    public func listModels() async throws -> [ModelRef] { [] }
}

/// Tier 3 stub adapter for ComfyUI (node-based local image/video generation).
public struct ComfyUIAdapter: Tier3FlagGatedAdapter, Sendable {
    public let id: EngineID = .comfyUI
    public let displayName: String = "ComfyUI"
    public let tier: EngineTier = .tier3
    public let kind: EngineKind = .image
    public let defaultManagementMode: EngineManagementMode = .statusOnly
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: false,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.safetensors, .gguf]
    )

    private let inspector: ProcessInspector

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationsDirectories: [String]? = nil
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment,
            applicationsDirectories: applicationsDirectories
        )
    }

    public func isEnabled(in flags: Tier3FeatureFlags) -> Bool {
        flags.enableComfyUI
    }

    public func detect() async -> EngineDetectionResult {
        // Homebrew cask `comfyui` / `comfy` installs `/Applications/Comfy Desktop.app`,
        // while older or manual macOS bundles use `/Applications/ComfyUI.app`.
        let appBundle = ["Comfy Desktop", "ComfyUI"]
            .compactMap { inspector.findAppBundle(named: $0) }
            .first
        let binary = await inspector.findExecutable(named: ["comfy"])
        let dir = inspector.expandPath("~/ComfyUI")
        let fm = FileManager.default
        let installed = appBundle != nil || binary != nil || fm.fileExists(atPath: dir)
        var version = appBundle.flatMap { inspector.appBundleVersion(at: $0) }
        if version == nil, let binary,
           let out = try? await inspector.commandRunner.run(executable: binary, arguments: ["--version"], timeoutSeconds: 3),
           out.succeeded {
            version = out.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init)
        }

        return EngineDetectionResult(
            engineID: id,
            installed: installed,
            version: version,
            executablePath: binary,
            appBundlePath: appBundle,
            dataDirectories: fm.fileExists(atPath: dir) ? [dir] : [],
            discoveredEndpoints: installed ? [EngineEndpoint(host: "127.0.0.1", port: 8188, apiProtocol: .customHTTP)] : [],
            managementMode: .statusOnly,
            notes: ["Tier 3 feature-flagged stub (enableComfyUI)"]
        )
    }

    public func status() async -> EngineStatus {
        let detection = await detect()
        guard detection.installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                state: .notInstalled,
                managementMode: .statusOnly
            )
        }
        let procs = await inspector.listProcesses().filter {
            let lower = $0.commandLine.lowercased()
            return lower.contains("comfyui") || lower.contains("comfy desktop")
        }
        let sockets = await inspector.listeningSockets(forPIDs: Set(procs.map(\.pid)))
        let endpoint = sockets.first.map {
            EngineEndpoint(host: $0.connectableHost, port: $0.port, apiProtocol: .customHTTP)
        }
        let running = !procs.isEmpty
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            version: detection.version,
            daemonRunning: running,
            apiServing: endpoint != nil,
            state: endpoint != nil ? .running : (running ? .daemonOnly : .stopped),
            endpoint: endpoint,
            pid: procs.first?.pid,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (Tier 3 stub)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (Tier 3 stub)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (Tier 3 stub)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (Tier 3 stub)")
    }

    public func listModels() async throws -> [ModelRef] { [] }
}

/// Tier 3 stub adapter for whisper.cpp (local speech-to-text).
public struct WhisperCppAdapter: Tier3FlagGatedAdapter, Sendable {
    public let id: EngineID = .whisperCpp
    public let displayName: String = "whisper.cpp"
    public let tier: EngineTier = .tier3
    public let kind: EngineKind = .audioSTT
    public let defaultManagementMode: EngineManagementMode = .statusOnly
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: false,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.binary, .gguf]
    )

    private let inspector: ProcessInspector

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationsDirectories: [String]? = nil
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment,
            applicationsDirectories: applicationsDirectories
        )
    }

    public func isEnabled(in flags: Tier3FeatureFlags) -> Bool {
        flags.enableWhisperCpp
    }

    public func detect() async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: ["whisper-server", "whisper-cli", "whisper-cpp"])
        return EngineDetectionResult(
            engineID: id,
            installed: binary != nil,
            executablePath: binary,
            managementMode: .statusOnly,
            notes: ["Tier 3 feature-flagged stub (enableWhisperCpp)"]
        )
    }

    public func status() async -> EngineStatus {
        let detection = await detect()
        guard detection.installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                state: .notInstalled,
                managementMode: .statusOnly
            )
        }
        let procs = await inspector.listProcesses().filter { $0.executableName.contains("whisper") }
        let sockets = await inspector.listeningSockets(forPIDs: Set(procs.map(\.pid)))
        let endpoint = sockets.first.map {
            EngineEndpoint(host: $0.connectableHost, port: $0.port, apiProtocol: .customHTTP)
        }
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            daemonRunning: !procs.isEmpty,
            apiServing: endpoint != nil,
            state: endpoint != nil ? .running : (!procs.isEmpty ? .daemonOnly : .stopped),
            endpoint: endpoint,
            pid: procs.first?.pid,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (Tier 3 stub)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (Tier 3 stub)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (Tier 3 stub)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (Tier 3 stub)")
    }

    public func listModels() async throws -> [ModelRef] { [] }
}

/// Tier 3 stub adapter for local text-to-speech engines (Kokoro, Piper, MLX Audio, Chatterbox).
public struct LocalTTSAdapter: Tier3FlagGatedAdapter, Sendable {
    public let id: EngineID = .localTTS
    public let displayName: String = "Local TTS"
    public let tier: EngineTier = .tier3
    public let kind: EngineKind = .audioTTS
    public let defaultManagementMode: EngineManagementMode = .statusOnly
    public let capabilities = EngineCapabilities(
        canStartStop: false,
        canLoadUnload: false,
        supportsStreaming: false,
        supportsEmbeddings: false,
        supportsOpenAIAPI: false,
        supportsAnthropicAPI: false,
        supportsTools: false,
        supportsVision: false,
        supportedFormats: [.binary, .safetensors]
    )

    private let inspector: ProcessInspector

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationsDirectories: [String]? = nil
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment,
            applicationsDirectories: applicationsDirectories
        )
    }

    public func isEnabled(in flags: Tier3FeatureFlags) -> Bool {
        flags.enableLocalTTS
    }

    public func detect() async -> EngineDetectionResult {
        let binary = await inspector.findExecutable(named: ["kokoro-tts", "piper", "mlx_audio"])
        return EngineDetectionResult(
            engineID: id,
            installed: binary != nil,
            executablePath: binary,
            managementMode: .statusOnly,
            notes: ["Tier 3 feature-flagged stub (enableLocalTTS)"]
        )
    }

    public func status() async -> EngineStatus {
        let detection = await detect()
        guard detection.installed else {
            return EngineStatus(
                engineID: id,
                displayName: displayName,
                tier: tier,
                kind: kind,
                installed: false,
                state: .notInstalled,
                managementMode: .statusOnly
            )
        }
        let procs = await inspector.listProcesses().filter {
            let lower = $0.commandLine.lowercased()
            return lower.contains("kokoro") || lower.contains("piper") || lower.contains("mlx_audio")
        }
        let sockets = await inspector.listeningSockets(forPIDs: Set(procs.map(\.pid)))
        let endpoint = sockets.first.map {
            EngineEndpoint(host: $0.connectableHost, port: $0.port, apiProtocol: .customHTTP)
        }
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: true,
            daemonRunning: !procs.isEmpty,
            apiServing: endpoint != nil,
            state: endpoint != nil ? .running : (!procs.isEmpty ? .daemonOnly : .stopped),
            endpoint: endpoint,
            pid: procs.first?.pid,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (Tier 3 stub)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (Tier 3 stub)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (Tier 3 stub)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (Tier 3 stub)")
    }

    public func listModels() async throws -> [ModelRef] { [] }
}
