import Darwin
import Foundation
import SwitchboardCore

/// Configuration for `VaultScanner`, injectable for deterministic tests without touching live `$HOME`.
public struct VaultScannerConfiguration: Sendable {
    public let homeDirectory: URL
    public let volumesDirectory: URL
    public let allowedExtraRoots: [URL]
    public let environment: [String: String]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        volumesDirectory: URL = URL(fileURLWithPath: "/Volumes", isDirectory: true),
        allowedExtraRoots: [URL] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.volumesDirectory = volumesDirectory.standardizedFileURL
        self.allowedExtraRoots = allowedExtraRoots.map { $0.standardizedFileURL }
        self.environment = environment
    }
}

/// Discovered model entry produced by `VaultScanner` prior to hashing/database upsert.
public struct ScannedModelItem: Codable, Sendable, Hashable {
    public let displayName: String
    public let path: String
    public let manifestPath: String?
    public let projectorPath: String?
    public let engineID: EngineID?
    public let sourceKind: VaultSourceKind
    public let format: ModelFormat
    public let sizeBytes: UInt64
    public let allocatedBytes: UInt64?
    public let inode: UInt64?
    public let volumeUUID: String?
    public let fileMtime: Date?
    public let isProtected: Bool
    public let cloneability: Cloneability
    public let knownSHA256: String?
    public let ggufMetadata: GGUFHeaderMetadata?
    public let compatibleEngines: [EngineID]
    public let metadataSummary: [String: String]

    public init(
        displayName: String,
        path: String,
        manifestPath: String? = nil,
        projectorPath: String? = nil,
        engineID: EngineID? = nil,
        sourceKind: VaultSourceKind,
        format: ModelFormat,
        sizeBytes: UInt64,
        allocatedBytes: UInt64? = nil,
        inode: UInt64? = nil,
        volumeUUID: String? = nil,
        fileMtime: Date? = nil,
        isProtected: Bool = false,
        cloneability: Cloneability = .cloneable,
        knownSHA256: String? = nil,
        ggufMetadata: GGUFHeaderMetadata? = nil,
        compatibleEngines: [EngineID] = [],
        metadataSummary: [String: String] = [:]
    ) {
        self.displayName = displayName
        self.path = path
        self.manifestPath = manifestPath
        self.projectorPath = projectorPath
        self.engineID = engineID
        self.sourceKind = sourceKind
        self.format = format
        self.sizeBytes = sizeBytes
        self.allocatedBytes = allocatedBytes
        self.inode = inode
        self.volumeUUID = volumeUUID
        self.fileMtime = fileMtime
        self.isProtected = isProtected
        self.cloneability = cloneability
        self.knownSHA256 = knownSHA256
        self.ggufMetadata = ggufMetadata
        self.compatibleEngines = compatibleEngines
        self.metadataSummary = metadataSummary
    }
}

/// Result of a full or folder-level vault scan.
public struct VaultRawScanOutput: Sendable {
    public let scannedFolders: [VaultFolder]
    public let items: [ScannedModelItem]
    public let incompleteDownloads: [String]
    public let warnings: [String]

    public init(
        scannedFolders: [VaultFolder],
        items: [ScannedModelItem],
        incompleteDownloads: [String] = [],
        warnings: [String] = []
    ) {
        self.scannedFolders = scannedFolders
        self.items = items
        self.incompleteDownloads = incompleteDownloads
        self.warnings = warnings
    }
}

/// Safe multi-engine & user-folder model scanner.
/// Strictly restricts scanning to `$HOME`, mounted `/Volumes/*`, and explicitly allowed roots.
public struct VaultScanner: Sendable {
    public let configuration: VaultScannerConfiguration

    public init(configuration: VaultScannerConfiguration = VaultScannerConfiguration()) {
        self.configuration = configuration
    }

    // MARK: - Path Safety

    /// Returns true if `path` resides within `$HOME`, `/Volumes/*`, or an explicitly allowed root.
    public func isPathAllowedForScanning(_ path: String, userAddedRoots: [String] = []) -> Bool {
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        let forbiddenPrefixes = [
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/private/etc",
            "/etc",
            "/dev",
        ]
        for forbidden in forbiddenPrefixes {
            if candidate == forbidden || candidate.hasPrefix(forbidden + "/") {
                return false
            }
        }

        let homePath = configuration.homeDirectory.path
        if candidate == homePath || candidate.hasPrefix(homePath + "/") {
            return true
        }

        let volumesPath = configuration.volumesDirectory.path
        if candidate.hasPrefix(volumesPath + "/") && candidate.count > volumesPath.count + 1 {
            return true
        }

        for extra in configuration.allowedExtraRoots {
            let root = extra.path
            if candidate == root || candidate.hasPrefix(root + "/") {
                return true
            }
        }

        for userRoot in userAddedRoots {
            let root = URL(fileURLWithPath: userRoot).standardizedFileURL.path
            if candidate == root || candidate.hasPrefix(root + "/") {
                return true
            }
        }

        return false
    }

    /// Returns compatible engines for a given on-disk `ModelFormat`.
    public static func compatibleEngines(for format: ModelFormat) -> [EngineID] {
        switch format {
        case .gguf:
            return [.ollama, .lmStudio, .strata, .llamaCpp, .jan]
        case .mlx:
            return [.mlxLM, .oMLX, .vllmMLX, .rapidMLX, .swama, .lmStudio]
        case .ollamaTensor:
            return [.ollama]
        case .strataPack:
            return [.strata]
        case .safetensors:
            return [.mlxLM, .vllmMLX, .oMLX]
        case .appleFoundation:
            return [.appleFoundationModels]
        case .coreML:
            return [.drawThings]
        case .binary, .unknown:
            return []
        }
    }

    // MARK: - Runtime Root Discovery

    /// Resolves LM Studio home directory honoring `~/.lmstudio-home-pointer` first.
    public func resolveLMStudioHome() -> URL {
        let pointerURL = configuration.homeDirectory.appendingPathComponent(".lmstudio-home-pointer")
        if let raw = try? String(contentsOf: pointerURL, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let expanded = expandTilde(trimmed)
                return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            }
        }
        return configuration.homeDirectory.appendingPathComponent(".lmstudio", isDirectory: true)
    }

    /// Resolves Strata's `data_dir` following `~/.local/share/strata/app-settings.json`
    /// and `~/.config/strata/settings.json` (newest `data_dir_at` wins, fallback `~/Documents/Strata`).
    public func resolveStrataDataDir() -> URL {
        struct StrataSettingsFile: Decodable {
            let data_dir: String?
            let data_dir_at: Double?
        }

        var bestPath: String?
        var bestTimestamp: Double = -1

        let appSettings = configuration.homeDirectory
            .appendingPathComponent(".local/share/strata/app-settings.json")
        let xdgBase = configuration.environment["XDG_CONFIG_HOME"]
            .map { URL(fileURLWithPath: expandTilde($0), isDirectory: true) }
            ?? configuration.homeDirectory.appendingPathComponent(".config", isDirectory: true)
        let cliSettings = xdgBase.appendingPathComponent("strata/settings.json")

        for candidate in [appSettings, cliSettings] {
            guard let data = try? Data(contentsOf: candidate),
                  let decoded = try? JSONDecoder().decode(StrataSettingsFile.self, from: data),
                  let dir = decoded.data_dir,
                  !dir.isEmpty else {
                continue
            }
            let ts = decoded.data_dir_at ?? 0
            if bestPath == nil || ts >= bestTimestamp {
                bestPath = expandTilde(dir)
                bestTimestamp = ts
            }
        }

        if let bestPath {
            return URL(fileURLWithPath: bestPath, isDirectory: true).standardizedFileURL
        }
        return configuration.homeDirectory.appendingPathComponent("Documents/Strata", isDirectory: true)
    }

    /// Resolves Ollama's models root (`OLLAMA_MODELS` env var if set and safe, otherwise `~/.ollama/models`).
    public func resolveOllamaModelsRoot() -> URL {
        if let envDir = configuration.environment["OLLAMA_MODELS"], !envDir.isEmpty {
            let url = URL(fileURLWithPath: expandTilde(envDir), isDirectory: true).standardizedFileURL
            if isPathAllowedForScanning(url.path) {
                return url
            }
        }
        return configuration.homeDirectory.appendingPathComponent(".ollama/models", isDirectory: true)
    }

    /// Resolves Hugging Face hub cache root (`HF_HUB_CACHE` / `HF_HOME/hub` / `~/.cache/huggingface/hub`).
    public func resolveHuggingFaceHubRoot() -> URL {
        if let hub = configuration.environment["HF_HUB_CACHE"], !hub.isEmpty {
            let url = URL(fileURLWithPath: expandTilde(hub), isDirectory: true).standardizedFileURL
            if isPathAllowedForScanning(url.path) { return url }
        }
        if let hfHome = configuration.environment["HF_HOME"], !hfHome.isEmpty {
            let url = URL(fileURLWithPath: expandTilde(hfHome), isDirectory: true)
                .appendingPathComponent("hub", isDirectory: true)
                .standardizedFileURL
            if isPathAllowedForScanning(url.path) { return url }
        }
        return configuration.homeDirectory.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    /// Detects mounted external volumes under `/Volumes/*` (excluding symlinks to `/`).
    public func detectMountedExternalDrives() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: configuration.volumesDirectory,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var drives: [URL] = []
        for url in entries {
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true {
                // Usually Macintosh HD -> /
                let resolved = url.resolvingSymlinksInPath().path
                if resolved == "/" { continue }
            }
            if values?.isDirectory == true {
                drives.append(url.standardizedFileURL)
            }
        }
        return drives
    }

    /// Discovers all default engine storage roots that exist on disk.
    public func discoverDefaultFolders() -> [VaultFolder] {
        let fm = FileManager.default
        var folders: [VaultFolder] = []
        var seen = Set<String>()

        func appendIfExists(
            _ url: URL,
            kind: VaultSourceKind,
            engineID: EngineID?,
            readOnly: Bool = false
        ) {
            let std = url.standardizedFileURL.path
            guard !seen.contains(std), isPathAllowedForScanning(std), fm.fileExists(atPath: std) else {
                return
            }
            seen.insert(std)
            folders.append(VaultFolder(
                path: std,
                sourceKind: kind,
                engineID: engineID,
                isEnabled: true,
                isReadOnly: readOnly
            ))
        }

        // 1. Ollama
        appendIfExists(resolveOllamaModelsRoot(), kind: .ollama, engineID: .ollama)

        // 2. LM Studio (respecting ~/.lmstudio-home-pointer + bundled models)
        let lmsHome = resolveLMStudioHome()
        appendIfExists(lmsHome.appendingPathComponent("models", isDirectory: true), kind: .lmStudio, engineID: .lmStudio)
        appendIfExists(
            lmsHome.appendingPathComponent(".internal/bundled-models", isDirectory: true),
            kind: .lmStudio,
            engineID: .lmStudio,
            readOnly: true
        )

        // 3. Strata (`data_dir` -> Models/, packs/, dflash2/ + legacy ~/.strata/models)
        let strataDataDir = resolveStrataDataDir()
        appendIfExists(strataDataDir.appendingPathComponent("Models", isDirectory: true), kind: .strata, engineID: .strata)
        appendIfExists(strataDataDir.appendingPathComponent("packs", isDirectory: true), kind: .strata, engineID: .strata)
        appendIfExists(strataDataDir.appendingPathComponent("dflash2", isDirectory: true), kind: .strata, engineID: .strata)
        appendIfExists(
            configuration.homeDirectory.appendingPathComponent(".strata/models", isDirectory: true),
            kind: .strata,
            engineID: .strata
        )

        // 4. Jan
        appendIfExists(configuration.homeDirectory.appendingPathComponent("jan/models", isDirectory: true), kind: .jan, engineID: .jan)
        appendIfExists(
            configuration.homeDirectory.appendingPathComponent("Library/Application Support/Jan/data/models", isDirectory: true),
            kind: .jan,
            engineID: .jan
        )

        // 5. Hugging Face cache
        appendIfExists(resolveHuggingFaceHubRoot(), kind: .huggingFace, engineID: .huggingFaceCache, readOnly: true)

        return folders
    }

    // MARK: - Scanning

    /// Scans a combined set of folders (discovered + user-added), deduplicating roots by standardized path.
    public func scan(folders: [VaultFolder]) -> VaultRawScanOutput {
        var scanned: [VaultFolder] = []
        var items: [ScannedModelItem] = []
        var incompleteDownloads: [String] = []
        var warnings: [String] = []
        var visitedPaths = Set<String>()

        let userRoots = folders
            .filter { $0.sourceKind == .userFolder || $0.sourceKind == .externalDrive }
            .map(\.path)

        for folder in folders where folder.isEnabled {
            let stdPath = URL(fileURLWithPath: folder.path).standardizedFileURL.path
            guard !visitedPaths.contains(stdPath) else { continue }
            visitedPaths.insert(stdPath)

            guard isPathAllowedForScanning(stdPath, userAddedRoots: userRoots) else {
                warnings.append("Skipped disallowed scan root outside home/volumes: \(stdPath)")
                continue
            }

            guard FileManager.default.fileExists(atPath: stdPath) else {
                continue
            }

            scanned.append(folder)

            switch folder.sourceKind {
            case .ollama:
                let result = scanOllamaRoot(at: stdPath)
                items.append(contentsOf: result.items)
                warnings.append(contentsOf: result.warnings)

            case .lmStudio:
                let isBundled = stdPath.contains("/.internal/bundled-models") || folder.isReadOnly
                let result = scanDirectoryModels(
                    rootPath: stdPath,
                    sourceKind: .lmStudio,
                    engineID: .lmStudio,
                    isProtected: isBundled
                )
                items.append(contentsOf: result.items)
                incompleteDownloads.append(contentsOf: result.incomplete)
                warnings.append(contentsOf: result.warnings)

            case .strata:
                let result = scanStrataRoot(at: stdPath)
                items.append(contentsOf: result.items)
                incompleteDownloads.append(contentsOf: result.incomplete)
                warnings.append(contentsOf: result.warnings)

            case .huggingFace:
                let result = scanHuggingFaceHub(at: stdPath)
                items.append(contentsOf: result.items)
                incompleteDownloads.append(contentsOf: result.incomplete)
                warnings.append(contentsOf: result.warnings)

            case .jan:
                let result = scanDirectoryModels(
                    rootPath: stdPath,
                    sourceKind: .jan,
                    engineID: .jan,
                    isProtected: false
                )
                items.append(contentsOf: result.items)
                incompleteDownloads.append(contentsOf: result.incomplete)
                warnings.append(contentsOf: result.warnings)

            case .llamaCpp, .userFolder, .externalDrive:
                let result = scanDirectoryModels(
                    rootPath: stdPath,
                    sourceKind: folder.sourceKind,
                    engineID: folder.engineID,
                    isProtected: folder.isReadOnly
                )
                items.append(contentsOf: result.items)
                incompleteDownloads.append(contentsOf: result.incomplete)
                warnings.append(contentsOf: result.warnings)
            }
        }

        return VaultRawScanOutput(
            scannedFolders: scanned,
            items: items,
            incompleteDownloads: incompleteDownloads,
            warnings: warnings
        )
    }

    // MARK: - Ollama Manifest Scanner

    private struct OllamaManifestDocument: Decodable {
        struct Layer: Decodable {
            let mediaType: String
            let digest: String
            let size: UInt64
            let name: String?
            let from: String?
        }
        let schemaVersion: Int?
        let layers: [Layer]?
        let runner: String?
        let format: String?
    }

    /// Scans an Ollama models root (`~/.ollama/models`) by parsing manifests under `manifests/`.
    public func scanOllamaRoot(at rootPath: String) -> (items: [ScannedModelItem], warnings: [String]) {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let manifestsDir = rootURL.appendingPathComponent("manifests", isDirectory: true)
        let blobsDir = rootURL.appendingPathComponent("blobs", isDirectory: true)

        guard fm.fileExists(atPath: manifestsDir.path) else {
            return ([], [])
        }

        var items: [ScannedModelItem] = []
        var warnings: [String] = []

        guard let enumerator = fm.enumerator(
            at: manifestsDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], ["Unable to enumerate Ollama manifests at \(manifestsDir.path)"])
        }

        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            guard let data = try? Data(contentsOf: fileURL) else {
                warnings.append("Unreadable Ollama manifest: \(fileURL.path)")
                continue
            }
            guard let manifest = try? JSONDecoder().decode(OllamaManifestDocument.self, from: data) else {
                warnings.append("Invalid Ollama manifest JSON: \(fileURL.path)")
                continue
            }

            let modelDisplayName = Self.ollamaModelName(fromManifestURL: fileURL, manifestsRoot: manifestsDir)
            let layers = manifest.layers ?? []

            let ggufModelLayer = layers.first(where: { $0.mediaType == "application/vnd.ollama.image.model" })
            let projectorLayer = layers.first(where: { $0.mediaType == "application/vnd.ollama.image.projector" })
            let tensorLayers = layers.filter { $0.mediaType == "application/vnd.ollama.image.tensor" }

            if let modelLayer = ggufModelLayer {
                // Shareable single-blob GGUF model
                let hexDigest = Self.stripSHA256Prefix(modelLayer.digest)
                let blobURL = blobsDir.appendingPathComponent("sha256-\(hexDigest)")
                let projectorURL = projectorLayer.map {
                    blobsDir.appendingPathComponent("sha256-\(Self.stripSHA256Prefix($0.digest))")
                }

                let blobExists = fm.fileExists(atPath: blobURL.path)
                let statInfo = blobExists ? Self.fileStat(atPath: blobURL.path) : nil
                let ggufMeta = blobExists ? (try? GGUFHeaderParser.parse(fileAt: blobURL.path)) : nil

                var meta: [String: String] = [
                    "ollama_runner": manifest.runner ?? "llamacpp",
                    "ollama_model": modelDisplayName,
                    "ollama_digest": modelLayer.digest,
                ]
                if let projectorURL {
                    meta["ollama_projector_blob"] = projectorURL.path
                    meta["has_vision_projector"] = "true"
                }
                if !blobExists {
                    warnings.append("Ollama manifest '\(modelDisplayName)' references missing blob \(blobURL.lastPathComponent)")
                }

                items.append(ScannedModelItem(
                    displayName: modelDisplayName,
                    path: blobURL.path,
                    manifestPath: fileURL.path,
                    projectorPath: projectorURL?.path,
                    engineID: .ollama,
                    sourceKind: .ollama,
                    format: .gguf,
                    sizeBytes: statInfo?.sizeBytes ?? modelLayer.size,
                    allocatedBytes: statInfo?.allocatedBytes,
                    inode: statInfo?.inode,
                    volumeUUID: statInfo?.volumeUUID,
                    fileMtime: statInfo?.mtime,
                    isProtected: false,
                    cloneability: blobExists
                        ? .cloneable
                        : .nonCloneableEngineInternal(reason: "Referenced Ollama GGUF blob is missing on disk"),
                    knownSHA256: hexDigest,
                    ggufMetadata: ggufMeta,
                    compatibleEngines: Self.compatibleEngines(for: .gguf),
                    metadataSummary: meta
                ))
            } else if !tensorLayers.isEmpty || manifest.runner?.lowercased() == "mlx" || manifest.format?.lowercased() == "safetensors" {
                // Non-cloneable per-tensor Ollama MLX model
                let totalSize = layers.reduce(UInt64(0)) { $0 + $1.size }
                let statInfo = Self.fileStat(atPath: fileURL.path)
                let tensorCount = tensorLayers.count
                let reason = "Ollama multi-blob MLX/safetensors model (\(tensorCount) per-tensor layers); engine-internal and cannot be zero-copy cloned."

                let meta: [String: String] = [
                    "ollama_runner": manifest.runner ?? "mlx",
                    "ollama_format": manifest.format ?? "safetensors",
                    "ollama_model": modelDisplayName,
                    "tensor_layer_count": "\(tensorCount)",
                ]

                items.append(ScannedModelItem(
                    displayName: modelDisplayName,
                    path: fileURL.path,
                    manifestPath: fileURL.path,
                    projectorPath: nil,
                    engineID: .ollama,
                    sourceKind: .ollama,
                    format: .ollamaTensor,
                    sizeBytes: totalSize,
                    allocatedBytes: nil,
                    inode: statInfo?.inode,
                    volumeUUID: statInfo?.volumeUUID,
                    fileMtime: statInfo?.mtime,
                    isProtected: false,
                    cloneability: .nonCloneableEngineInternal(reason: reason),
                    knownSHA256: nil,
                    ggufMetadata: nil,
                    compatibleEngines: Self.compatibleEngines(for: .ollamaTensor),
                    metadataSummary: meta
                ))
            }
        }

        return (items, warnings)
    }

    public static func stripSHA256Prefix(_ digest: String) -> String {
        if digest.hasPrefix("sha256:") {
            return String(digest.dropFirst("sha256:".count))
        }
        if digest.hasPrefix("sha256-") {
            return String(digest.dropFirst("sha256-".count))
        }
        return digest
    }

    private static func ollamaModelName(fromManifestURL fileURL: URL, manifestsRoot: URL) -> String {
        let rootPath = manifestsRoot.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        let rel = filePath.hasPrefix(rootPath + "/")
            ? String(filePath.dropFirst(rootPath.count + 1))
            : fileURL.lastPathComponent
        let parts = rel.split(separator: "/").map(String.init)
        // registry.ollama.ai / library / qwen3.5 / 4b -> qwen3.5:4b
        // registry.ollama.ai / robit / qwen4-35b / 56b -> robit/qwen4-35b:56b
        if parts.count >= 4 {
            let namespace = parts[1]
            let model = parts[2]
            let tag = parts[3]
            if namespace == "library" {
                return "\(model):\(tag)"
            }
            return "\(namespace)/\(model):\(tag)"
        }
        if parts.count == 2 {
            return "\(parts[0]):\(parts[1])"
        }
        return rel
    }

    // MARK: - Strata Scanner

    private func scanStrataRoot(at rootPath: String) -> (items: [ScannedModelItem], incomplete: [String], warnings: [String]) {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        var items: [ScannedModelItem] = []
        var incomplete: [String] = []
        var warnings: [String] = []
        var claimedDirs = Set<String>()

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [], ["Unable to enumerate Strata directory at \(rootPath)"])
        }

        for case let url as URL in enumerator {
            let stdPath = url.standardizedFileURL.path
            if claimedDirs.contains(where: { stdPath.hasPrefix($0 + "/") }) {
                continue
            }

            let name = url.lastPathComponent
            if Self.isIncompleteDownloadName(name) {
                incomplete.append(stdPath)
                warnings.append("Ignored incomplete Strata download: \(name)")
                continue
            }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                if Self.isMLXModelDirectory(url) {
                    claimedDirs.insert(stdPath)
                    enumerator.skipDescendants()
                    if let mlxItem = buildMLXDirectoryItem(
                        at: url,
                        sourceKind: .strata,
                        engineID: .strata,
                        isProtected: false
                    ) {
                        items.append(mlxItem)
                    }
                    continue
                }
                // Check if directory is a Strata pack folder (under packs/ or dflash2/ containing .pack/.bin/manifest)
                let parentName = url.deletingLastPathComponent().lastPathComponent.lowercased()
                if (parentName == "packs" || parentName == "dflash2") && Self.containsStrataPackPayload(url) {
                    claimedDirs.insert(stdPath)
                    enumerator.skipDescendants()
                    let dirSize = Self.directoryTotalBytes(at: url)
                    let statInfo = Self.fileStat(atPath: stdPath)
                    items.append(ScannedModelItem(
                        displayName: url.lastPathComponent,
                        path: stdPath,
                        engineID: .strata,
                        sourceKind: .strata,
                        format: .strataPack,
                        sizeBytes: dirSize,
                        inode: statInfo?.inode,
                        volumeUUID: statInfo?.volumeUUID,
                        fileMtime: statInfo?.mtime,
                        isProtected: false,
                        cloneability: .nonCloneableEngineInternal(reason: "Strata native pack directory"),
                        compatibleEngines: Self.compatibleEngines(for: .strataPack),
                        metadataSummary: ["strata_bucket": parentName]
                    ))
                    continue
                }
            }

            guard values?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if ext == "gguf" {
                if let ggufItem = buildGGUFFileItem(
                    at: url,
                    sourceKind: .strata,
                    engineID: .strata,
                    isProtected: false
                ) {
                    items.append(ggufItem)
                }
            } else if ext == "strata" || ext == "pack" {
                let statInfo = Self.fileStat(atPath: stdPath)
                items.append(ScannedModelItem(
                    displayName: url.deletingPathExtension().lastPathComponent,
                    path: stdPath,
                    engineID: .strata,
                    sourceKind: .strata,
                    format: .strataPack,
                    sizeBytes: statInfo?.sizeBytes ?? 0,
                    allocatedBytes: statInfo?.allocatedBytes,
                    inode: statInfo?.inode,
                    volumeUUID: statInfo?.volumeUUID,
                    fileMtime: statInfo?.mtime,
                    isProtected: false,
                    cloneability: .nonCloneableEngineInternal(reason: "Strata native .\(ext) weight format"),
                    compatibleEngines: Self.compatibleEngines(for: .strataPack),
                    metadataSummary: ["extension": ext]
                ))
            }
        }

        return (items, incomplete, warnings)
    }

    // MARK: - Hugging Face Cache Scanner

    private func scanHuggingFaceHub(at rootPath: String) -> (items: [ScannedModelItem], incomplete: [String], warnings: [String]) {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        var items: [ScannedModelItem] = []
        var incomplete: [String] = []
        let warnings: [String] = []

        guard let repoDirs = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [], [])
        }

        for repoDir in repoDirs {
            let repoName = repoDir.lastPathComponent
            guard repoName.hasPrefix("models--") else { continue }
            let cleanRepoName = repoName
                .dropFirst("models--".count)
                .replacingOccurrences(of: "--", with: "/")

            let snapshotsDir = repoDir.appendingPathComponent("snapshots", isDirectory: true)
            guard let snapshots = try? fm.contentsOfDirectory(
                at: snapshotsDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for snapshotDir in snapshots {
                guard (try? snapshotDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }

                guard let contents = try? fm.contentsOfDirectory(
                    at: snapshotDir,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                var foundGGUF = false
                for fileURL in contents {
                    let name = fileURL.lastPathComponent
                    if Self.isIncompleteDownloadName(name) {
                        incomplete.append(fileURL.path)
                        continue
                    }
                    if fileURL.pathExtension.lowercased() == "gguf" {
                        foundGGUF = true
                        let resolved = fileURL.resolvingSymlinksInPath()
                        if let item = buildGGUFFileItem(
                            at: resolved,
                            displayNameOverride: "\(cleanRepoName)/\(fileURL.deletingPathExtension().lastPathComponent)",
                            sourceKind: .huggingFace,
                            engineID: .huggingFaceCache,
                            isProtected: false,
                            extraMetadata: [
                                "hf_repo": cleanRepoName,
                                "hf_snapshot": snapshotDir.path,
                                "hf_symlink": fileURL.path,
                            ]
                        ) {
                            items.append(item)
                        }
                    }
                }

                if !foundGGUF && Self.isMLXModelDirectory(snapshotDir) {
                    if let mlxItem = buildMLXDirectoryItem(
                        at: snapshotDir,
                        displayNameOverride: cleanRepoName,
                        sourceKind: .huggingFace,
                        engineID: .huggingFaceCache,
                        isProtected: false,
                        extraMetadata: [
                            "hf_repo": cleanRepoName,
                            "hf_revision": snapshotDir.lastPathComponent,
                        ]
                    ) {
                        items.append(mlxItem)
                    }
                }
            }
        }

        return (items, incomplete, warnings)
    }

    // MARK: - Generic Directory Scanner (LM Studio, Jan, User Folders, External Drives)

    private func scanDirectoryModels(
        rootPath: String,
        sourceKind: VaultSourceKind,
        engineID: EngineID?,
        isProtected: Bool
    ) -> (items: [ScannedModelItem], incomplete: [String], warnings: [String]) {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        var items: [ScannedModelItem] = []
        var incomplete: [String] = []
        var warnings: [String] = []
        var claimedDirs = Set<String>()

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [], ["Unable to enumerate directory at \(rootPath)"])
        }

        for case let url as URL in enumerator {
            let stdPath = url.standardizedFileURL.path
            if claimedDirs.contains(where: { stdPath.hasPrefix($0 + "/") }) {
                continue
            }

            let name = url.lastPathComponent
            if Self.isIncompleteDownloadName(name) {
                incomplete.append(stdPath)
                warnings.append("Ignored incomplete download: \(name)")
                continue
            }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                if Self.isMLXModelDirectory(url) {
                    claimedDirs.insert(stdPath)
                    enumerator.skipDescendants()
                    if let mlxItem = buildMLXDirectoryItem(
                        at: url,
                        sourceKind: sourceKind,
                        engineID: engineID,
                        isProtected: isProtected
                    ) {
                        items.append(mlxItem)
                    }
                    continue
                }
            }

            if values?.isRegularFile == true, url.pathExtension.lowercased() == "gguf" {
                if let ggufItem = buildGGUFFileItem(
                    at: url,
                    sourceKind: sourceKind,
                    engineID: engineID,
                    isProtected: isProtected
                ) {
                    items.append(ggufItem)
                }
            }
        }

        return (items, incomplete, warnings)
    }

    // MARK: - Item Builders & Helpers

    private func buildGGUFFileItem(
        at url: URL,
        displayNameOverride: String? = nil,
        sourceKind: VaultSourceKind,
        engineID: EngineID?,
        isProtected: Bool,
        extraMetadata: [String: String] = [:]
    ) -> ScannedModelItem? {
        let stdPath = url.standardizedFileURL.path
        guard let statInfo = Self.fileStat(atPath: stdPath) else { return nil }
        let ggufMeta = try? GGUFHeaderParser.parse(fileAt: stdPath)
        let displayName = displayNameOverride
            ?? ggufMeta?.name
            ?? url.deletingPathExtension().lastPathComponent

        let cloneability: Cloneability
        if isProtected {
            cloneability = .nonCloneableProtected(reason: "Bundled or read-only protected model path")
        } else {
            cloneability = .cloneable
        }

        var meta = extraMetadata
        if let arch = ggufMeta?.architecture { meta["architecture"] = arch }
        if let quant = ggufMeta?.quantizationLabel { meta["quantization"] = quant }
        if ggufMeta?.isProjector == true { meta["is_projector"] = "true" }

        return ScannedModelItem(
            displayName: displayName,
            path: stdPath,
            engineID: engineID,
            sourceKind: sourceKind,
            format: .gguf,
            sizeBytes: statInfo.sizeBytes,
            allocatedBytes: statInfo.allocatedBytes,
            inode: statInfo.inode,
            volumeUUID: statInfo.volumeUUID,
            fileMtime: statInfo.mtime,
            isProtected: isProtected,
            cloneability: cloneability,
            knownSHA256: nil,
            ggufMetadata: ggufMeta,
            compatibleEngines: Self.compatibleEngines(for: .gguf),
            metadataSummary: meta
        )
    }

    private func buildMLXDirectoryItem(
        at dirURL: URL,
        displayNameOverride: String? = nil,
        sourceKind: VaultSourceKind,
        engineID: EngineID?,
        isProtected: Bool,
        extraMetadata: [String: String] = [:]
    ) -> ScannedModelItem? {
        let stdPath = dirURL.standardizedFileURL.path
        let statInfo = Self.fileStat(atPath: stdPath)
        let totalBytes = Self.directoryTotalBytes(at: dirURL)
        let configInfo = Self.parseMLXConfig(in: dirURL)
        let isLikelyMLX = configInfo.isMLX
            || stdPath.lowercased().contains("mlx")
            || sourceKind == .lmStudio

        let format: ModelFormat = isLikelyMLX ? .mlx : .safetensors
        let displayName = displayNameOverride ?? dirURL.lastPathComponent

        let cloneability: Cloneability
        if isProtected {
            cloneability = .nonCloneableProtected(reason: "Protected bundled MLX directory")
        } else if format == .mlx {
            cloneability = .cloneable
        } else {
            cloneability = .nonCloneableMultiFile(reason: "Multi-file safetensors directory")
        }

        var meta = extraMetadata
        if let modelType = configInfo.modelType { meta["architecture"] = modelType }
        if let quant = configInfo.quantization { meta["quantization"] = quant }
        if let ctx = configInfo.maxContext { meta["context_length"] = "\(ctx)" }

        return ScannedModelItem(
            displayName: displayName,
            path: stdPath,
            engineID: engineID,
            sourceKind: sourceKind,
            format: format,
            sizeBytes: totalBytes,
            allocatedBytes: nil,
            inode: statInfo?.inode,
            volumeUUID: statInfo?.volumeUUID,
            fileMtime: statInfo?.mtime,
            isProtected: isProtected,
            cloneability: cloneability,
            knownSHA256: nil,
            ggufMetadata: nil,
            compatibleEngines: Self.compatibleEngines(for: format),
            metadataSummary: meta
        )
    }

    public static func isIncompleteDownloadName(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower.hasSuffix(".part")
            || lower.hasSuffix(".partial")
            || lower.hasSuffix(".part.src")
            || lower.hasSuffix(".part.chunks")
            || lower.hasSuffix(".incomplete")
            || lower.hasSuffix(".download")
    }

    public static func isMLXModelDirectory(_ dirURL: URL) -> Bool {
        let fm = FileManager.default
        let configURL = dirURL.appendingPathComponent("config.json")
        guard fm.fileExists(atPath: configURL.path) else { return false }
        guard let entries = try? fm.contentsOfDirectory(atPath: dirURL.path) else { return false }
        return entries.contains { name in
            name.hasSuffix(".safetensors") || name == "model.safetensors.index.json" || name == "weights.npz"
        }
    }

    private static func containsStrataPackPayload(_ dirURL: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirURL.path) else {
            return false
        }
        return entries.contains { name in
            !isIncompleteDownloadName(name) && (
                name.hasSuffix(".pack")
                    || name.hasSuffix(".strata")
                    || name.hasSuffix(".bin")
                    || name.hasSuffix(".json")
            )
        }
    }

    private struct MLXConfigSummary {
        let isMLX: Bool
        let modelType: String?
        let quantization: String?
        let maxContext: Int?
    }

    private static func parseMLXConfig(in dirURL: URL) -> MLXConfigSummary {
        let configURL = dirURL.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return MLXConfigSummary(isMLX: false, modelType: nil, quantization: nil, maxContext: nil)
        }
        let modelType = obj["model_type"] as? String
        let maxContext = (obj["max_position_embeddings"] as? Int)
            ?? (obj["max_sequence_length"] as? Int)

        var isMLX = false
        var quantLabel: String?
        if let q = obj["quantization"] as? [String: Any] {
            isMLX = true
            if let bits = q["bits"] as? Int {
                quantLabel = "\(bits)-bit MLX"
            }
        } else if let qc = obj["quantization_config"] as? [String: Any] {
            if let bits = qc["bits"] as? Int {
                quantLabel = "\(bits)-bit"
            }
        }
        return MLXConfigSummary(isMLX: isMLX, modelType: modelType, quantization: quantLabel, maxContext: maxContext)
    }

    private static func directoryTotalBytes(at dirURL: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if isIncompleteDownloadName(fileURL.lastPathComponent) { continue }
            let resolved = fileURL.resolvingSymlinksInPath()
            if let stat = fileStat(atPath: resolved.path) {
                total += stat.sizeBytes
            }
        }
        return total
    }

    public struct FileStatInfo: Sendable {
        public let sizeBytes: UInt64
        public let allocatedBytes: UInt64
        public let inode: UInt64
        public let linkCount: UInt32
        public let mtime: Date
        public let volumeUUID: String?
    }

    public static func fileStat(atPath path: String) -> FileStatInfo? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let mtimeSec = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let url = URL(fileURLWithPath: path)
        let volumeUUID = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return FileStatInfo(
            sizeBytes: UInt64(max(0, st.st_size)),
            allocatedBytes: UInt64(max(0, st.st_blocks)) * 512,
            inode: UInt64(st.st_ino),
            linkCount: UInt32(st.st_nlink),
            mtime: Date(timeIntervalSince1970: mtimeSec),
            volumeUUID: volumeUUID
        )
    }

    private func expandTilde(_ raw: String) -> String {
        if raw == "~" {
            return configuration.homeDirectory.path
        }
        if raw.hasPrefix("~/") {
            return configuration.homeDirectory.appendingPathComponent(String(raw.dropFirst(2))).path
        }
        return raw
    }
}
