import CryptoKit
import Darwin
import Foundation
import SwitchboardCore

/// Summary of a group of physical files sharing an identical SHA-256 digest.
public struct DuplicateGroup: Codable, Sendable, Hashable, Identifiable {
    public var id: String { sha256 }
    public let sha256: String
    public let asset: ModelAsset
    public let canonicalLocation: ModelLocation
    public let duplicateLocations: [ModelLocation]
    public let reclaimableBytes: UInt64
    public let affectedEngines: [EngineID]
    public let blockedReasons: [String]

    public init(
        sha256: String,
        asset: ModelAsset,
        canonicalLocation: ModelLocation,
        duplicateLocations: [ModelLocation],
        reclaimableBytes: UInt64,
        affectedEngines: [EngineID],
        blockedReasons: [String] = []
    ) {
        self.sha256 = sha256
        self.asset = asset
        self.canonicalLocation = canonicalLocation
        self.duplicateLocations = duplicateLocations
        self.reclaimableBytes = reclaimableBytes
        self.affectedEngines = affectedEngines
        self.blockedReasons = blockedReasons
    }

    public func toDedupCandidate() -> DedupCandidate {
        DedupCandidate(
            sha256: sha256,
            asset: asset,
            canonicalLocation: canonicalLocation,
            duplicateLocations: duplicateLocations,
            reclaimableBytes: reclaimableBytes,
            blockedReasons: blockedReasons
        )
    }
}

/// Streaming SHA-256 hasher using a fixed 4 MiB chunk buffer (constant low RAM footprint)
/// with mtime + size + inode caching backed by GRDB (`DatabaseManager`).
public actor BackgroundHasher: ModelHasherProtocol {
    public static let defaultChunkSize: Int = 4 * 1024 * 1024 // 4 MiB

    private let database: DatabaseManager
    private let chunkSize: Int
    private let trustOllamaBlobFilenames: Bool
    private var inFlightTasks: [String: Task<String, any Error>] = [:]

    public init(
        database: DatabaseManager,
        chunkSize: Int = BackgroundHasher.defaultChunkSize,
        trustOllamaBlobFilenames: Bool = true
    ) {
        self.database = database
        self.chunkSize = max(65_536, chunkSize)
        self.trustOllamaBlobFilenames = trustOllamaBlobFilenames
    }

    /// Returns cached SHA-256 if path + size + mtime match, otherwise streams the file in 4 MiB chunks
    /// and stores the digest in SQLite `hash_cache`.
    public func sha256(forFileAt path: String) async throws -> String {
        try await sha256(forFileAt: path, forceVerify: false)
    }

    /// Computes or retrieves SHA-256 for `path`. Pass `forceVerify: true` to bypass both cache
    /// and Ollama filename fast-indexing and cryptographically hash all bytes on disk.
    public func sha256(forFileAt path: String, forceVerify: Bool) async throws -> String {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let statInfo = VaultScanner.fileStat(atPath: stdPath) else {
            throw SwitchboardError.modelNotFound(stdPath)
        }

        // 1. Check GRDB mtime+size cache unless forceVerify is set.
        if !forceVerify, let cached = try await database.fetchHashCache(forPath: stdPath) {
            let mtimeMatches = abs(cached.fileMtime.timeIntervalSince(statInfo.mtime)) < 0.001
            let sizeMatches = cached.sizeBytes == statInfo.sizeBytes
            let inodeMatches = cached.inode == nil || cached.inode == statInfo.inode
            if mtimeMatches && sizeMatches && inodeMatches {
                return cached.sha256
            }
        }

        // 2. Fast-index Ollama content-addressed blobs (`.../blobs/sha256-<64-hex>`) if enabled.
        if !forceVerify && trustOllamaBlobFilenames,
           let fastDigest = Self.extractOllamaBlobDigest(fromPath: stdPath) {
            let entry = HashCacheEntry(
                path: stdPath,
                sizeBytes: statInfo.sizeBytes,
                fileMtime: statInfo.mtime,
                inode: statInfo.inode,
                sha256: fastDigest,
                hashedAt: Date()
            )
            try await database.upsertHashCache(entry)
            return fastDigest
        }

        // 3. Coalesce concurrent requests for the same path.
        if !forceVerify, let existingTask = inFlightTasks[stdPath] {
            return try await existingTask.value
        }

        let chunkLen = self.chunkSize
        let task = Task.detached(priority: .utility) { () throws -> String in
            try Self.computeStreamingSHA256(atPath: stdPath, chunkSize: chunkLen)
        }
        inFlightTasks[stdPath] = task
        defer { inFlightTasks.removeValue(forKey: stdPath) }

        let digest = try await task.value
        let entry = HashCacheEntry(
            path: stdPath,
            sizeBytes: statInfo.sizeBytes,
            fileMtime: statInfo.mtime,
            inode: statInfo.inode,
            sha256: digest,
            hashedAt: Date()
        )
        try await database.upsertHashCache(entry)
        return digest
    }

    /// Verifies that an Ollama blob's actual bytes match the digest encoded in its filename `sha256-<hex>`.
    public func verifyOllamaBlob(atPath path: String) async throws -> Bool {
        guard let expected = Self.extractOllamaBlobDigest(fromPath: path) else {
            return false
        }
        let actual = try await sha256(forFileAt: path, forceVerify: true)
        return actual.lowercased() == expected.lowercased()
    }

    /// Computes SHA-256 digests for multiple paths sequentially with cooperative cancellation checks.
    public func hashBatch(paths: [String]) async throws -> [String: String] {
        var results: [String: String] = [:]
        for path in paths {
            try Task.checkCancellation()
            results[path] = try await sha256(forFileAt: path)
        }
        return results
    }

    /// Computes duplicate groups across indexed assets & locations.
    /// Locations that already share an inode (hardlinks) or are marked `isCloneOrLink == true`
    /// are excluded from reclaimable byte estimates.
    public nonisolated func computeDuplicateGroups(
        from details: [VaultAssetDetail]
    ) -> [DuplicateGroup] {
        var groups: [DuplicateGroup] = []

        for detail in details {
            guard let sha256 = detail.asset.sha256, !sha256.isEmpty else {
                continue
            }
            guard detail.locations.count >= 2 else {
                continue
            }

            // Pick canonical location: prefer protected -> primary -> Ollama blob -> earliest path.
            let sorted = detail.locations.sorted { lhs, rhs in
                if lhs.isProtected != rhs.isProtected { return lhs.isProtected }
                if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
                if (lhs.sourceKind == .ollama) != (rhs.sourceKind == .ollama) {
                    return lhs.sourceKind == .ollama
                }
                if lhs.isCloneOrLink != rhs.isCloneOrLink { return !lhs.isCloneOrLink }
                return lhs.path < rhs.path
            }

            guard let canonical = sorted.first else { continue }
            let others = Array(sorted.dropFirst())

            var blockedReasons: [String] = []
            if !detail.asset.cloneability.isCloneable {
                blockedReasons.append(detail.asset.cloneability.reason ?? "Asset is non-cloneable.")
            }

            var eligibleDuplicates: [ModelLocation] = []
            var reclaimableBytes: UInt64 = 0
            var seenInodes = Set<String>()
            if let canonInode = canonical.inode {
                seenInodes.insert("\(canonical.volumeUUID ?? ""):\(canonInode)")
            }

            for loc in others {
                if loc.isProtected {
                    blockedReasons.append("Protected path skipped: \(loc.path)")
                    continue
                }
                if loc.isCloneOrLink {
                    continue
                }
                if let inode = loc.inode {
                    let key = "\(loc.volumeUUID ?? ""):\(inode)"
                    if seenInodes.contains(key) {
                        // Already hardlinked to the canonical copy
                        continue
                    }
                    seenInodes.insert(key)
                }
                eligibleDuplicates.append(loc)
                reclaimableBytes += loc.sizeBytes
            }

            guard !eligibleDuplicates.isEmpty || !blockedReasons.isEmpty else {
                continue
            }
            guard !eligibleDuplicates.isEmpty else {
                // Only include non-cloneable/protected groups if there are genuine un-cloned copies
                continue
            }

            var engines: [EngineID] = []
            var seenEngines = Set<EngineID>()
            for loc in [canonical] + eligibleDuplicates {
                if let eng = loc.engineID, !seenEngines.contains(eng) {
                    seenEngines.insert(eng)
                    engines.append(eng)
                }
            }

            groups.append(DuplicateGroup(
                sha256: sha256,
                asset: detail.asset,
                canonicalLocation: canonical,
                duplicateLocations: eligibleDuplicates,
                reclaimableBytes: detail.asset.cloneability.isCloneable ? reclaimableBytes : 0,
                affectedEngines: engines,
                blockedReasons: blockedReasons
            ))
        }

        return groups.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
    }

    // MARK: - Low-Level Helpers

    /// Extracts `<64-hex>` if `path` is inside an Ollama `blobs/` folder with filename `sha256-<64-hex>`.
    public static func extractOllamaBlobDigest(fromPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().lastPathComponent
        guard parent == "blobs" else { return nil }
        let filename = url.lastPathComponent
        guard filename.hasPrefix("sha256-") else { return nil }
        let hex = String(filename.dropFirst("sha256-".count))
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex.lowercased()
    }

    /// Streams a file from disk in `chunkSize` chunks and computes its lowercase hex SHA-256 digest.
    public static func computeStreamingSHA256(atPath path: String, chunkSize: Int = defaultChunkSize) throws -> String {
        let url = URL(fileURLWithPath: path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let data = chunk, !data.isEmpty else {
                break
            }
            hasher.update(data: data)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
