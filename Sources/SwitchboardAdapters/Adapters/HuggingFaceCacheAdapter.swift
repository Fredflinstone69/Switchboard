import Foundation
import SwitchboardCore

/// Tier 2 read-only model source adapter scanning `~/.cache/huggingface/hub`
/// (or `HF_HUB_CACHE` / `HF_HOME/hub`) for GGUF files and MLX/safetensors snapshots.
public struct HuggingFaceCacheAdapter: EngineAdapter, Sendable {
    public let id: EngineID = .huggingFaceCache
    public let displayName: String = "Hugging Face Cache"
    public let tier: EngineTier = .tier2
    public let kind: EngineKind = .modelSource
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
        supportedFormats: [.gguf, .mlx, .safetensors]
    )

    private let inspector: ProcessInspector

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.inspector = ProcessInspector(
            commandRunner: commandRunner,
            homeDirectory: homeDirectory,
            environment: environment
        )
    }

    /// Resolves the Hugging Face Hub cache directory (`HF_HUB_CACHE` -> `HF_HOME/hub` -> `~/.cache/huggingface/hub`).
    public func resolveHubCacheDirectory() -> String {
        if let hubCache = inspector.env("HF_HUB_CACHE") {
            return inspector.expandPath(hubCache)
        }
        if let hfHome = inspector.env("HF_HOME") {
            return (inspector.expandPath(hfHome) as NSString).appendingPathComponent("hub")
        }
        return inspector.expandPath("~/.cache/huggingface/hub")
    }

    // MARK: - EngineAdapter

    public func detect() async -> EngineDetectionResult {
        let hubDir = resolveHubCacheDirectory()
        let exists = FileManager.default.fileExists(atPath: hubDir)
        return EngineDetectionResult(
            engineID: id,
            installed: exists,
            dataDirectories: exists ? [hubDir] : [],
            managementMode: .statusOnly,
            notes: ["Read-only Hugging Face Hub local cache"]
        )
    }

    public func status() async -> EngineStatus {
        let hubDir = resolveHubCacheDirectory()
        let exists = FileManager.default.fileExists(atPath: hubDir)
        return EngineStatus(
            engineID: id,
            displayName: displayName,
            tier: tier,
            kind: kind,
            installed: exists,
            daemonRunning: false,
            apiServing: false,
            state: exists ? .stopped : .notInstalled,
            managementMode: .statusOnly
        )
    }

    public func start() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "start (read-only model source)")
    }

    public func stop() async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "stop (read-only model source)")
    }

    public func load(model: ModelRef, options: ModelLoadOptions) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "load (read-only model source)")
    }

    public func unload(model: ModelRef) async throws {
        throw SwitchboardError.unsupportedOperation(engineID: id, operation: "unload (read-only model source)")
    }

    public func listModels() async throws -> [ModelRef] {
        Self.scanHubCache(at: resolveHubCacheDirectory())
    }

    // MARK: - Pure Cache Scanner (Unit-Testable)

    /// Scans `models--<org>--<repo>/snapshots/<rev>/` directories inside a Hugging Face Hub cache.
    public static func scanHubCache(at hubDirectory: String) -> [ModelRef] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: hubDirectory),
              let repoDirs = try? fm.contentsOfDirectory(atPath: hubDirectory) else {
            return []
        }

        var results: [ModelRef] = []

        for repoDirName in repoDirs.sorted() where repoDirName.hasPrefix("models--") {
            let repoID = repoDirName
                .dropFirst("models--".count)
                .replacingOccurrences(of: "--", with: "/")

            let snapshotsPath = ((hubDirectory as NSString)
                .appendingPathComponent(repoDirName) as NSString)
                .appendingPathComponent("snapshots")
            guard let revisions = try? fm.contentsOfDirectory(atPath: snapshotsPath), !revisions.isEmpty else {
                continue
            }

            // Pick latest revision (preferring refs/main if present)
            let refsMainPath = (((hubDirectory as NSString)
                .appendingPathComponent(repoDirName) as NSString)
                .appendingPathComponent("refs") as NSString)
                .appendingPathComponent("main")
            let preferredRev = (try? String(contentsOfFile: refsMainPath, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let revision: String
            if let preferredRev, revisions.contains(preferredRev) {
                revision = preferredRev
            } else {
                revision = revisions.sorted().last ?? revisions[0]
            }

            let snapDir = (snapshotsPath as NSString).appendingPathComponent(revision)
            guard let files = try? fm.contentsOfDirectory(atPath: snapDir) else {
                continue
            }

            // 1. Check for GGUF files inside the snapshot
            let ggufFiles = files.filter { $0.lowercased().hasSuffix(".gguf") }.sorted()
            if !ggufFiles.isEmpty {
                for ggufName in ggufFiles {
                    let fullPath = (snapDir as NSString).appendingPathComponent(ggufName)
                    let resolvedURL = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath()
                    let size = fileSizeBytes(at: resolvedURL.path)
                    let sha256 = extractSHA256FromBlobPath(resolvedURL.path)
                    let modelID = "\(repoID):\(ggufName)"
                    results.append(ModelRef(
                        engineID: .huggingFaceCache,
                        engineModelID: modelID,
                        displayName: "\(repoID) (\(ggufName))",
                        format: .gguf,
                        sizeBytes: size,
                        sha256: sha256,
                        primaryPath: resolvedURL.path,
                        cloneability: .cloneable,
                        isLoaded: false,
                        tags: ["huggingface", "gguf"]
                    ))
                }
                continue
            }

            // 2. Check for MLX / safetensors directory snapshots
            let safetensorFiles = files.filter { $0.lowercased().hasSuffix(".safetensors") }
            if !safetensorFiles.isEmpty {
                var totalSize: UInt64 = 0
                for file in safetensorFiles {
                    let fullPath = (snapDir as NSString).appendingPathComponent(file)
                    let resolved = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath()
                    totalSize &+= fileSizeBytes(at: resolved.path)
                }

                let isMLX = repoID.lowercased().contains("mlx")
                    || files.contains("weights.npz")
                    || isMLXConfig(at: (snapDir as NSString).appendingPathComponent("config.json"))
                let format: ModelFormat = isMLX ? .mlx : .safetensors

                results.append(ModelRef(
                    engineID: .huggingFaceCache,
                    engineModelID: repoID,
                    displayName: repoID,
                    format: format,
                    sizeBytes: totalSize,
                    primaryPath: snapDir,
                    cloneability: .nonCloneableMultiFile(
                        reason: "Hugging Face multi-file safetensors snapshot directory."
                    ),
                    isLoaded: false,
                    tags: ["huggingface", format.rawValue]
                ))
            }
        }

        return results.sorted { $0.engineModelID < $1.engineModelID }
    }

    private static func fileSizeBytes(at path: String) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.uint64Value
    }

    /// Hugging Face `blobs/<64-hex>` filenames are the SHA-256 hash for LFS files (like GGUF weights).
    private static func extractSHA256FromBlobPath(_ resolvedPath: String) -> String? {
        let name = URL(fileURLWithPath: resolvedPath).lastPathComponent
        guard name.count == 64, name.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return name.lowercased()
    }

    private static func isMLXConfig(at path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return obj["quantization"] != nil || obj["quantization_config"] != nil
    }
}
