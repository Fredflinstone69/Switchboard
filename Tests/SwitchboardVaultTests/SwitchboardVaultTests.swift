import Foundation
import Testing
@testable import SwitchboardCore
@testable import SwitchboardVault

// MARK: - Test Doubles & Helpers

private actor MockEngineRegistry: EngineRegistryProtocol {
    private var adaptersByID: [EngineID: any EngineAdapter] = [:]

    func register(_ adapter: any EngineAdapter) async {
        adaptersByID[adapter.id] = adapter
    }

    func adapter(for id: EngineID) async -> (any EngineAdapter)? {
        adaptersByID[id]
    }

    func adapters(forNamespace namespace: String) async -> [any EngineAdapter] {
        adaptersByID.values.filter { $0.namespace == namespace }
    }

    func allAdapters(includeTier3: Bool) async -> [any EngineAdapter] {
        Array(adaptersByID.values)
    }

    func detectAll(includeTier3: Bool) async -> [EngineDetectionResult] { [] }
    func statusAll(includeTier3: Bool) async -> [EngineStatus] { [] }
    func allModels(includeTier3: Bool) async -> [ModelRef] { [] }
    func allLoadedModels(includeTier3: Bool) async -> [RunningModelInfo] { [] }
}

private actor RecordingCommandRunner: CommandRunnerProtocol {
    struct Call: Sendable {
        let executable: String
        let arguments: [String]
    }
    var calls: [Call] = []
    var nextOutput: CommandOutput = CommandOutput(exitCode: 0, stdout: "ok", stderr: "")

    func setNextOutput(_ output: CommandOutput) {
        self.nextOutput = output
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        currentDirectory: String?,
        timeoutSeconds: Double?
    ) async throws -> CommandOutput {
        calls.append(Call(executable: executable, arguments: arguments))
        return nextOutput
    }

    func recordedCalls() -> [Call] { calls }
}

/// Builds a valid synthetic GGUF v2 or v3 binary buffer for unit tests.
enum SyntheticGGUFBuilder {
    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ value: UInt64, to data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func appendGGUFString(_ string: String, to data: inout Data) {
        let utf8 = Array(string.utf8)
        appendLE(UInt64(utf8.count), to: &data)
        data.append(contentsOf: utf8)
    }

    static func makeGGUF(
        version: UInt32 = 3,
        architecture: String = "qwen2",
        name: String = "Qwen2.5-7B-Instruct",
        fileType: UInt32 = 15, // Q4_K_M
        sizeLabel: String? = "7B",
        contextLength: UInt32 = 32768,
        blockCount: UInt32 = 28,
        embeddingLength: UInt32 = 3584,
        includeLargeTokenArray: Bool = true,
        trailingPayloadBytes: Int = 4096,
        fillByte: UInt8 = 0xAB
    ) -> Data {
        var data = Data()
        data.append(contentsOf: GGUFHeaderParser.magicBytes) // "GGUF"
        appendLE(version, to: &data)
        appendLE(UInt64(42), to: &data) // tensor_count

        var kvEntries: [Data] = []

        func addStringKV(_ key: String, _ value: String) {
            var entry = Data()
            appendGGUFString(key, to: &entry)
            appendLE(UInt32(8), to: &entry) // GGUF_TYPE_STRING
            appendGGUFString(value, to: &entry)
            kvEntries.append(entry)
        }

        func addUInt32KV(_ key: String, _ value: UInt32) {
            var entry = Data()
            appendGGUFString(key, to: &entry)
            appendLE(UInt32(4), to: &entry) // GGUF_TYPE_UINT32
            appendLE(value, to: &entry)
            kvEntries.append(entry)
        }

        addStringKV("general.architecture", architecture)
        addStringKV("general.name", name)
        addUInt32KV("general.file_type", fileType)
        if let sizeLabel {
            addStringKV("general.size_label", sizeLabel)
        }
        addUInt32KV("\(architecture).context_length", contextLength)
        addUInt32KV("\(architecture).block_count", blockCount)
        addUInt32KV("\(architecture).embedding_length", embeddingLength)

        if includeLargeTokenArray {
            var entry = Data()
            appendGGUFString("tokenizer.ggml.tokens", to: &entry)
            appendLE(UInt32(9), to: &entry) // GGUF_TYPE_ARRAY
            appendLE(UInt32(8), to: &entry) // element type = STRING
            appendLE(UInt64(64), to: &entry)
            for i in 0..<64 {
                appendGGUFString("tok_\(i)", to: &entry)
            }
            kvEntries.append(entry)
        }

        appendLE(UInt64(kvEntries.count), to: &data)
        for entry in kvEntries {
            data.append(entry)
        }

        if trailingPayloadBytes > 0 {
            data.append(Data(repeating: fillByte, count: trailingPayloadBytes))
        }
        return data
    }
}

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("switchboard-vault-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func repoFixturesURL() -> URL {
    // Tests/SwitchboardVaultTests/SwitchboardVaultTests.swift -> repo root / Fixtures
    let fileURL = URL(fileURLWithPath: #filePath)
    return fileURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
}

// MARK: - Test Suite

@Suite("SwitchboardVault Unit Tests")
struct SwitchboardVaultTests {

    // MARK: 1. GGUF Header Parsing

    @Test("GGUFHeaderParser parses v3 metadata without reading trailing weights")
    func parseSyntheticGGUFv3() throws {
        let tmp = try makeTempDir("gguf")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("qwen2.5-7b-q4_k_m.gguf")
        let trailingSize = 2 * 1024 * 1024 // 2 MiB fake weights
        let bytes = SyntheticGGUFBuilder.makeGGUF(
            version: 3,
            architecture: "qwen2",
            name: "Qwen2.5-7B-Instruct",
            fileType: 15,
            sizeLabel: "7.6B",
            contextLength: 131_072,
            blockCount: 28,
            embeddingLength: 3584,
            includeLargeTokenArray: true,
            trailingPayloadBytes: trailingSize
        )
        try bytes.write(to: fileURL)

        #expect(GGUFHeaderParser.isGGUFFile(atPath: fileURL.path) == true)

        let meta = try GGUFHeaderParser.parse(fileAt: fileURL.path)
        #expect(meta.version == 3)
        #expect(meta.tensorCount == 42)
        #expect(meta.architecture == "qwen2")
        #expect(meta.name == "Qwen2.5-7B-Instruct")
        #expect(meta.fileType == 15)
        #expect(meta.quantizationLabel == "Q4_K_M")
        #expect(meta.parameterCountBillions == 7.6)
        #expect(meta.contextLength == 131_072)
        #expect(meta.blockCount == 28)
        #expect(meta.embeddingLength == 3584)
        #expect(meta.isProjector == false)
        // Must have read ONLY the tiny header, far less than the 2 MiB trailing weights!
        #expect(meta.headerBytesRead < 16_384)
    }

    @Test("GGUFHeaderParser parses v2 and estimates parameters from architecture when size_label is absent")
    func parseSyntheticGGUFv2AndRejectBadMagic() throws {
        let v2Data = SyntheticGGUFBuilder.makeGGUF(
            version: 2,
            architecture: "llama",
            name: "Llama-3-8B",
            fileType: 14, // Q4_K_S
            sizeLabel: nil,
            contextLength: 8192,
            blockCount: 32,
            embeddingLength: 4096,
            includeLargeTokenArray: false,
            trailingPayloadBytes: 128
        )
        let meta = try GGUFHeaderParser.parse(data: v2Data)
        #expect(meta.version == 2)
        #expect(meta.architecture == "llama")
        #expect(meta.quantizationLabel == "Q4_K_S")
        #expect(meta.contextLength == 8192)
        #expect((meta.parameterCountBillions ?? 0) > 5.0)

        #expect(throws: GGUFParseError.invalidMagic) {
            _ = try GGUFHeaderParser.parse(data: Data("NOT_GGUF_DATA".utf8))
        }
    }

    // MARK: 2. Ollama Fixture Scanning (GGUF vs MLX Multi-Blob)

    @Test("VaultScanner distinguishes shareable Ollama GGUF (+projector) vs non-cloneable MLX tensors using Fixtures/ollama")
    func scanOllamaFixtures() throws {
        let tmp = try makeTempDir("ollama-fixtures")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixturesOllama = repoFixturesURL().appendingPathComponent("ollama", isDirectory: true)
        let ollamaRoot = tmp.appendingPathComponent(".ollama/models", isDirectory: true)
        let manifestsBase = ollamaRoot.appendingPathComponent("manifests/registry.ollama.ai", isDirectory: true)
        let blobsDir = ollamaRoot.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)

        // 1. Copy GGUF manifest + create its blob
        let ggufManifestDst = manifestsBase.appendingPathComponent("orcarouter/orcasaq-2/mix-15.7g")
        try FileManager.default.createDirectory(at: ggufManifestDst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: fixturesOllama.appendingPathComponent("manifest-gguf.json"),
            to: ggufManifestDst
        )
        let ggufBlob = blobsDir.appendingPathComponent("sha256-4ab6bdf8a9008869abf1630fb92d04b5439805f96b56692962fa240b1d439977")
        try SyntheticGGUFBuilder.makeGGUF(architecture: "qwen2", name: "OrcaSAQ-2-27B", fileType: 15, sizeLabel: "27B")
            .write(to: ggufBlob)

        // 2. Copy Vision GGUF manifest (with projector) + create model & projector blobs
        let visionManifestDst = manifestsBase.appendingPathComponent("robit/qwen4-35b-a3b-obliterated/56b")
        try FileManager.default.createDirectory(at: visionManifestDst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: fixturesOllama.appendingPathComponent("manifest-gguf-vision.json"),
            to: visionManifestDst
        )
        let visionBlob = blobsDir.appendingPathComponent("sha256-7042868b036a29983e2ef19dcf3c9d1c498c3be3c53fed5c815bce09e1edb061")
        try SyntheticGGUFBuilder.makeGGUF(architecture: "qwen3moe", name: "Qwen4-35B-A3B", fileType: 15, sizeLabel: "35B-A3B")
            .write(to: visionBlob)
        let projBlob = blobsDir.appendingPathComponent("sha256-4915454cd841312a141f91fa34275ec50ead95007fe0f9851920a4d01ffea077")
        try SyntheticGGUFBuilder.makeGGUF(architecture: "clip", name: "mmproj", fileType: 1, sizeLabel: nil)
            .write(to: projBlob)

        // 3. Copy MLX per-tensor manifest
        let mlxManifestDst = manifestsBase.appendingPathComponent("library/qwen3.5/4b")
        try FileManager.default.createDirectory(at: mlxManifestDst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: fixturesOllama.appendingPathComponent("manifest-mlx.json"),
            to: mlxManifestDst
        )

        let scanner = VaultScanner(configuration: VaultScannerConfiguration(homeDirectory: tmp))
        let result = scanner.scanOllamaRoot(at: ollamaRoot.path)

        #expect(result.items.count == 3)

        let ggufItem = try #require(result.items.first(where: { $0.displayName == "orcarouter/orcasaq-2:mix-15.7g" }))
        #expect(ggufItem.format == .gguf)
        #expect(ggufItem.cloneability.isCloneable == true)
        #expect(ggufItem.path == ggufBlob.path)
        #expect(ggufItem.knownSHA256 == "4ab6bdf8a9008869abf1630fb92d04b5439805f96b56692962fa240b1d439977")
        #expect(ggufItem.compatibleEngines.contains(.lmStudio))
        #expect(ggufItem.compatibleEngines.contains(.llamaCpp))

        let visionItem = try #require(result.items.first(where: { $0.displayName == "robit/qwen4-35b-a3b-obliterated:56b" }))
        #expect(visionItem.format == .gguf)
        #expect(visionItem.cloneability.isCloneable == true)
        #expect(visionItem.projectorPath == projBlob.path)

        let mlxItem = try #require(result.items.first(where: { $0.displayName == "library/qwen3.5:4b" || $0.displayName == "qwen3.5:4b" }))
        #expect(mlxItem.format == .ollamaTensor)
        #expect(mlxItem.cloneability.isCloneable == false)
        #expect(mlxItem.cloneability.kindCode == "engine_internal")
        #expect(mlxItem.compatibleEngines == [.ollama])
    }

    // MARK: 3. LM Studio Home Pointer, Bundled Protection, Strata data_dir & .part Exclusion

    @Test("VaultScanner respects LM Studio home pointer, protects bundled models, and skips Strata .part downloads")
    func scanLMStudioAndStrataRoots() throws {
        let tmp = try makeTempDir("roots")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // LM Studio custom home via ~/.lmstudio-home-pointer
        let customLMS = tmp.appendingPathComponent("CustomLMStudio", isDirectory: true)
        try customLMS.path.write(
            to: tmp.appendingPathComponent(".lmstudio-home-pointer"),
            atomically: true,
            encoding: .utf8
        )
        let lmsModels = customLMS.appendingPathComponent("models/pub/repo", isDirectory: true)
        let lmsBundled = customLMS.appendingPathComponent(".internal/bundled-models/nomic-ai/nomic", isDirectory: true)
        try FileManager.default.createDirectory(at: lmsModels, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lmsBundled, withIntermediateDirectories: true)

        try SyntheticGGUFBuilder.makeGGUF(name: "UserModel-Q4").write(to: lmsModels.appendingPathComponent("user.gguf"))
        try SyntheticGGUFBuilder.makeGGUF(name: "Nomic-Bundled").write(to: lmsBundled.appendingPathComponent("nomic.gguf"))

        // Strata app-settings.json pointing to Documents/Strata
        let strataData = tmp.appendingPathComponent("Documents/Strata", isDirectory: true)
        let strataModels = strataData.appendingPathComponent("Models", isDirectory: true)
        let strataPacks = strataData.appendingPathComponent("packs/my-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: strataModels, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: strataPacks, withIntermediateDirectories: true)

        let strataSettingsDir = tmp.appendingPathComponent(".local/share/strata", isDirectory: true)
        try FileManager.default.createDirectory(at: strataSettingsDir, withIntermediateDirectories: true)
        let appSettingsJSON = """
        {"data_dir": "\(strataData.path)", "data_dir_at": 1796358967.869}
        """
        try Data(appSettingsJSON.utf8).write(to: strataSettingsDir.appendingPathComponent("app-settings.json"))

        // Ready GGUF + incomplete .part file + Strata pack
        try SyntheticGGUFBuilder.makeGGUF(name: "StrataReady").write(to: strataModels.appendingPathComponent("ready.gguf"))
        try Data("partial bytes".utf8).write(to: strataModels.appendingPathComponent("downloading.gguf.part"))
        try Data("pack bytes".utf8).write(to: strataPacks.appendingPathComponent("weights.pack"))

        let scanner = VaultScanner(configuration: VaultScannerConfiguration(homeDirectory: tmp))
        #expect(scanner.resolveLMStudioHome().path == customLMS.path)
        #expect(scanner.resolveStrataDataDir().path == strataData.path)

        let folders = scanner.discoverDefaultFolders()
        let output = scanner.scan(folders: folders)

        // Bundled model must be marked isProtected = true and nonCloneableProtected
        let bundled = try #require(output.items.first(where: { $0.displayName == "Nomic-Bundled" }))
        #expect(bundled.isProtected == true)
        #expect(bundled.cloneability.isCloneable == false)
        #expect(bundled.cloneability.kindCode == "protected")

        // User model in LM Studio must be cloneable
        let userModel = try #require(output.items.first(where: { $0.displayName == "UserModel-Q4" }))
        #expect(userModel.isProtected == false)
        #expect(userModel.cloneability.isCloneable == true)

        // Strata ready GGUF & pack discovered, .part file flagged as incomplete and NOT indexed
        #expect(output.items.contains(where: { $0.displayName == "StrataReady" && $0.format == .gguf }))
        #expect(output.items.contains(where: { $0.displayName == "my-pack" && $0.format == .strataPack }))
        #expect(!output.items.contains(where: { $0.path.hasSuffix(".part") }))
        #expect(output.incompleteDownloads.count == 1)
    }

    // MARK: 4. Streaming SHA-256 Hasher, Cache & Duplicate Grouping

    @Test("BackgroundHasher computes streaming SHA-256, caches by mtime+size, and groups duplicates")
    func hasherCachingAndDuplicateGrouping() async throws {
        let tmp = try makeTempDir("hasher")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let hasher = BackgroundHasher(database: db, chunkSize: 65_536)

        let dirA = tmp.appendingPathComponent("folderA", isDirectory: true)
        let dirB = tmp.appendingPathComponent("folderB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let payload = SyntheticGGUFBuilder.makeGGUF(name: "DupModel", trailingPayloadBytes: 256 * 1024, fillByte: 0x5A)
        let fileA = dirA.appendingPathComponent("dup.gguf")
        let fileB = dirB.appendingPathComponent("dup-copy.gguf")
        try payload.write(to: fileA)
        try payload.write(to: fileB)

        let shaA1 = try await hasher.sha256(forFileAt: fileA.path)
        let shaA2 = try await hasher.sha256(forFileAt: fileA.path) // cache hit
        let shaB = try await hasher.sha256(forFileAt: fileB.path)

        #expect(shaA1.count == 64)
        #expect(shaA1 == shaA2)
        #expect(shaA1 == shaB)

        let cached = try await db.fetchHashCache(forPath: fileA.path)
        #expect(cached?.sha256 == shaA1)

        // Scan through ModelVaultService and verify duplicate grouping
        let vault = ModelVaultService(
            database: db,
            registry: MockEngineRegistry(),
            scannerConfiguration: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )
        _ = try await vault.addVaultFolder(path: dirA.path, sourceKind: .userFolder)
        _ = try await vault.addVaultFolder(path: dirB.path, sourceKind: .userFolder)

        let report = try await vault.scanAll()
        #expect(report.discoveredAssets == 1)
        #expect(report.discoveredLocations == 2)
        #expect(report.estimatedDuplicateBytes == UInt64(payload.count))

        let dups = try await vault.findDuplicateGroups()
        #expect(dups.count == 1)
        #expect(dups[0].sha256 == shaA1)
        #expect(dups[0].duplicateLocations.count == 1)
        #expect(dups[0].reclaimableBytes == UInt64(payload.count))
    }

    // MARK: 5. Real APFS clonefile Zero-Copy Test

    @Test("ZeroCopyLinker creates real APFS clonefile sharing physical extents with zero extra disk usage")
    func realAPFSClonefileZeroCopy() async throws {
        let tmp = try makeTempDir("apfs-clone")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let hasher = BackgroundHasher(database: db)
        let linker = ZeroCopyLinker(
            database: db,
            hasher: hasher,
            scannerConfig: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )

        // Write a 2 MiB file so it definitely allocates real APFS extents (not inline inode data).
        let srcURL = tmp.appendingPathComponent("source.gguf")
        let dstURL = tmp.appendingPathComponent("cloned.gguf")
        let data = SyntheticGGUFBuilder.makeGGUF(name: "CloneTest", trailingPayloadBytes: 2 * 1024 * 1024, fillByte: 0x3C)
        try data.write(to: srcURL)

        let isAPFS = ZeroCopyLinker.isAPFSVolume(forPath: tmp.path)
        let result = try await linker.shareGGUF(
            from: srcURL.path,
            to: dstURL.path,
            targetEngineID: .lmStudio
        )

        if isAPFS {
            #expect(result.strategyUsed == .apfsClonefile)
            #expect(result.bytesSavedByZeroCopy == UInt64(data.count))

            let srcStats = try #require(ZeroCopyLinker.fileBlockStats(atPath: srcURL.path))
            let dstStats = try #require(ZeroCopyLinker.fileBlockStats(atPath: dstURL.path))

            // APFS clonefile gives distinct inodes (CoW independence) while sharing identical physical extents!
            #expect(srcStats.inode != dstStats.inode)
            #expect(srcStats.blocks512 > 0)
            #expect(srcStats.blocks512 == dstStats.blocks512)
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: srcURL.path, pathB: dstURL.path) == true)
        }

        // Verify byte-for-byte identity
        let shaSrc = try await hasher.sha256(forFileAt: srcURL.path)
        let shaDst = try await hasher.sha256(forFileAt: dstURL.path)
        #expect(shaSrc == shaDst)

        // Verify undo journal recorded committed entry
        let journal = try await db.fetchUndoEntries(batchID: result.batchID)
        #expect(journal.count == 1)
        #expect(journal[0].status == .committed)
        #expect(journal[0].operation == .clonefile)
    }

    // MARK: 6. Reclaim Disk Dry-Run -> Execute -> Undo Rollback

    @Test("ReclaimDiskService dry-run, APFS clone execution, and undo rollback restore independent files")
    func reclaimDiskDryRunExecuteAndUndoRollback() async throws {
        let tmp = try makeTempDir("reclaim")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let dir1 = tmp.appendingPathComponent(".lmstudio/models/pub/repo", isDirectory: true)
        let dir2 = tmp.appendingPathComponent("Documents/Strata/Models", isDirectory: true)
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)

        let bytes = SyntheticGGUFBuilder.makeGGUF(name: "ReclaimModel", trailingPayloadBytes: 1 * 1024 * 1024, fillByte: 0x7E)
        let file1 = dir1.appendingPathComponent("model.gguf")
        let file2 = dir2.appendingPathComponent("model-dup.gguf")
        try bytes.write(to: file1)
        try bytes.write(to: file2)

        // Before reclaim: two independent files on APFS have DIFFERENT physical extents!
        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: file1.path, pathB: file2.path) == false)
        }

        let vault = ModelVaultService(
            database: db,
            registry: MockEngineRegistry(),
            scannerConfiguration: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )

        _ = try await vault.scanAll()

        // 1. Dry-run plan (must NOT mutate disk)
        let plan = try await vault.buildReclaimPlan(candidateIDs: nil)
        #expect(plan.actions.count == 1)
        #expect(plan.estimatedBytesSaved == UInt64(bytes.count))
        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            #expect(plan.actions[0].kind == .replaceWithAPFSClone)
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: file1.path, pathB: file2.path) == false)
        }

        // 2. Execute plan
        let entries = try await vault.executeReclaimPlan(plan)
        #expect(entries.count == 1)
        #expect(entries[0].status == .committed)

        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            // After reclaim: both files now share the EXACT same physical APFS extents!
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: file1.path, pathB: file2.path) == true)
        }

        // Duplicate list is now empty since the duplicate is a zero-copy clone!
        let dupsAfter = try await vault.findDuplicates()
        #expect(dupsAfter.isEmpty)

        // 3. Undo rollback restores an independent copy with identical SHA-256
        let rolledBack = try await vault.rollback(batchID: plan.id)
        #expect(rolledBack.count == 1)
        #expect(rolledBack[0].status == .rolledBack)

        let sha1 = try await vault.hashFile(atPath: file1.path)
        let sha2 = try await vault.hashFile(atPath: file2.path)
        #expect(sha1 == sha2)

        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            // Restored file is once again an independent physical copy!
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: file1.path, pathB: file2.path) == false)
        }
    }

    // MARK: 7. Safety Guard Tests

    @Test("Safety guards refuse mutating a running engine, deleting the last copy, or touching protected paths")
    func safetyGuardsEnforced() async throws {
        let tmp = try makeTempDir("safety")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let lmsDir = tmp.appendingPathComponent(".lmstudio/models/pub/repo", isDirectory: true)
        try FileManager.default.createDirectory(at: lmsDir, withIntermediateDirectories: true)

        let soleFile = lmsDir.appendingPathComponent("only-copy.gguf")
        let bytes = SyntheticGGUFBuilder.makeGGUF(name: "OnlyCopy", trailingPayloadBytes: 64 * 1024)
        try bytes.write(to: soleFile)

        // A. Running engine guard: LM Studio is running -> shareGGUF & Reclaim must refuse!
        let vaultRunning = ModelVaultService(
            database: db,
            registry: MockEngineRegistry(),
            scannerConfiguration: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { engineID in engineID == .lmStudio }
        )

        _ = try await vaultRunning.scanAll()
        let assets = try await vaultRunning.listAssets()
        let soleAsset = try #require(assets.first)
        let soleSHA = try #require(soleAsset.asset.sha256)

        await #expect(throws: SwitchboardError.engineBusyCannotMutateFiles(.lmStudio)) {
            _ = try await vaultRunning.shareModel(assetID: soleAsset.asset.id, toEngine: .lmStudio, desiredModelName: "dup")
        }

        // B. Last-copy protection: even when engine is stopped, deleting the last verified copy throws!
        let vaultStopped = ModelVaultService(
            database: db,
            registry: MockEngineRegistry(),
            scannerConfiguration: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )

        await #expect(throws: SwitchboardError.lastCopyProtectionTriggered(sha256: soleSHA, path: soleFile.path)) {
            _ = try await vaultStopped.deleteDuplicateLocation(
                path: soleFile.path,
                sha256: soleSHA,
                engineID: .lmStudio,
                allowTrueDelete: false
            )
        }
        #expect(FileManager.default.fileExists(atPath: soleFile.path) == true)

        // With allowTrueDelete: true, deletion succeeds AND undo(journalID:) restores the file!
        let deletedEntry = try await vaultStopped.deleteDuplicateLocation(
            path: soleFile.path,
            sha256: soleSHA,
            engineID: .lmStudio,
            allowTrueDelete: true
        )
        #expect(deletedEntry.status == .committed)
        #expect(FileManager.default.fileExists(atPath: soleFile.path) == false)

        let restored = try await vaultStopped.undo(journalID: deletedEntry.id)
        #expect(restored.status == .rolledBack)
        #expect(FileManager.default.fileExists(atPath: soleFile.path) == true)

        // C. Protected path guard: adding /System or mutating /.internal/bundled-models fails!
        await #expect(throws: SwitchboardError.self) {
            _ = try await vaultStopped.addVaultFolder(path: "/System/Library", sourceKind: .userFolder)
        }
    }

    // MARK: 8. Ollama Registration & MLX Sharing + Conversion Queue

    @Test("ZeroCopyLinker registers GGUF into Ollama and shares HF MLX snapshots; ConversionJobQueue enforces disk checks")
    func ollamaRegistrationMLXSharingAndConversionQueue() async throws {
        let tmp = try makeTempDir("ollama-mlx-conv")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let hasher = BackgroundHasher(database: db)
        let mockRunner = RecordingCommandRunner()
        let linker = ZeroCopyLinker(
            database: db,
            hasher: hasher,
            commandRunner: mockRunner,
            scannerConfig: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )

        // 1. Register GGUF directly into Ollama (zero-copy blob + Modelfile + manifest)
        let ggufURL = tmp.appendingPathComponent("local-model.gguf")
        try SyntheticGGUFBuilder.makeGGUF(name: "LocalQwen", trailingPayloadBytes: 512 * 1024).write(to: ggufURL)
        let ollamaRoot = tmp.appendingPathComponent(".ollama/models", isDirectory: true)

        let reg = try await linker.registerWithOllama(
            ggufPath: ggufURL.path,
            modelName: "local-qwen:q4",
            ollamaModelsRoot: ollamaRoot
        )
        #expect(FileManager.default.fileExists(atPath: reg.blobPath))
        #expect(FileManager.default.fileExists(atPath: reg.manifestPath))
        #expect(FileManager.default.fileExists(atPath: reg.modelfilePath))
        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            #expect(ZeroCopyLinker.sharesPhysicalExtents(pathA: ggufURL.path, pathB: reg.blobPath) == true)
        }

        // Scanner immediately discovers the newly registered Ollama model!
        let scanner = VaultScanner(configuration: VaultScannerConfiguration(homeDirectory: tmp))
        let scanned = scanner.scanOllamaRoot(at: ollamaRoot.path)
        #expect(scanned.items.contains(where: { $0.displayName == "local-qwen:q4" && $0.format == .gguf && $0.cloneability.isCloneable }))

        // 2. MLX HF-snapshot sharing (with symlink into blobs/)
        let hfRepo = tmp.appendingPathComponent(".cache/huggingface/hub/models--mlx-community--test-4bit", isDirectory: true)
        let hfBlobs = hfRepo.appendingPathComponent("blobs", isDirectory: true)
        let hfSnap = hfRepo.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: hfBlobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hfSnap, withIntermediateDirectories: true)

        let realWeights = hfBlobs.appendingPathComponent("weights-blob")
        try Data(repeating: 0x42, count: 256 * 1024).write(to: realWeights)
        try Data(#"{"model_type":"qwen2","quantization":{"bits":4}}"#.utf8).write(to: hfSnap.appendingPathComponent("config.json"))
        try FileManager.default.createSymbolicLink(
            atPath: hfSnap.appendingPathComponent("model.safetensors").path,
            withDestinationPath: "../../blobs/weights-blob"
        )

        let lmsMLXDst = tmp.appendingPathComponent(".lmstudio/models/mlx-community/test-4bit", isDirectory: true)
        let mlxShare = try await linker.shareMLXDirectory(
            from: hfSnap.path,
            to: lmsMLXDst.path,
            targetEngineID: .lmStudio
        )
        #expect(FileManager.default.fileExists(atPath: lmsMLXDst.appendingPathComponent("model.safetensors").path))
        if ZeroCopyLinker.isAPFSVolume(forPath: tmp.path) {
            #expect(ZeroCopyLinker.sharesPhysicalExtents(
                pathA: realWeights.path,
                pathB: lmsMLXDst.appendingPathComponent("model.safetensors").path
            ) == true)
        }
        #expect(mlxShare.bytesSavedByZeroCopy >= 256 * 1024)

        // 3. ConversionJobQueue disk check & mocked sequential run
        let lowDiskQueue = ConversionJobQueue(
            commandRunner: mockRunner,
            freeSpaceProvider: { _ in 1024 } // tiny free space
        )
        let req = ConversionRequest(
            kind: .quantizeGGUF,
            sourcePath: ggufURL.path,
            destinationPath: tmp.appendingPathComponent("out-q4.gguf").path,
            targetQuantization: "Q4_K_M"
        )
        await #expect(throws: SwitchboardError.self) {
            _ = try await lowDiskQueue.enqueue(req)
        }

        let okQueue = ConversionJobQueue(
            commandRunner: mockRunner,
            freeSpaceProvider: { _ in 50 * 1024 * 1024 * 1024 }
        )
        let job = try await okQueue.enqueue(req, autoStart: false)
        #expect(job.status == .queued)
        #expect(job.estimate.hasSufficientDiskSpace == true)
        let finished = try #require(await okQueue.processNextJob())
        #expect(finished.status == .completed)
        let calls = await mockRunner.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls[0].arguments.contains("Q4_K_M"))
    }

    // MARK: 9. Non-Cloneable Sharing Refusal, Running-Engine Reclaim Blocking & Ollama Blob Verification

    @Test("ModelVaultService refuses sharing Ollama MLX tensor models and blocks reclaiming duplicates of a running engine")
    func nonCloneableShareRefusalAndRunningEngineReclaimBlock() async throws {
        let tmp = try makeTempDir("extra-guards")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixturesOllama = repoFixturesURL().appendingPathComponent("ollama", isDirectory: true)
        let ollamaManifest = tmp.appendingPathComponent(".ollama/models/manifests/registry.ollama.ai/library/qwen3.5/4b")
        try FileManager.default.createDirectory(at: ollamaManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: fixturesOllama.appendingPathComponent("manifest-mlx.json"),
            to: ollamaManifest
        )

        // Two duplicate GGUFs: one in LM Studio, one in Jan
        let lmsDir = tmp.appendingPathComponent(".lmstudio/models/pub/repo", isDirectory: true)
        let janDir = tmp.appendingPathComponent("jan/models/my-model", isDirectory: true)
        try FileManager.default.createDirectory(at: lmsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: janDir, withIntermediateDirectories: true)
        let dupPayload = SyntheticGGUFBuilder.makeGGUF(name: "SharedGGUF", trailingPayloadBytes: 128 * 1024)
        try dupPayload.write(to: lmsDir.appendingPathComponent("shared.gguf"))
        try dupPayload.write(to: janDir.appendingPathComponent("shared.gguf"))

        // Also test Ollama blob hash verification (valid vs tampered)
        let db = try DatabaseManager(inMemory: true)
        let hasher = BackgroundHasher(database: db)
        let blobsDir = tmp.appendingPathComponent(".ollama/models/blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        let validDigest = try BackgroundHasher.computeStreamingSHA256(atPath: lmsDir.appendingPathComponent("shared.gguf").path)
        let validBlob = blobsDir.appendingPathComponent("sha256-\(validDigest)")
        try dupPayload.write(to: validBlob)
        #expect(try await hasher.verifyOllamaBlob(atPath: validBlob.path) == true)

        let tamperedBlob = blobsDir.appendingPathComponent("sha256-\(String(repeating: "a", count: 64))")
        try dupPayload.write(to: tamperedBlob)
        #expect(try await hasher.verifyOllamaBlob(atPath: tamperedBlob.path) == false)

        // Mark Jan & LM Studio as running -> ReclaimPlan must block reclaiming their duplicates!
        let vault = ModelVaultService(
            database: db,
            registry: MockEngineRegistry(),
            scannerConfiguration: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { engineID in engineID == .jan || engineID == .lmStudio }
        )

        _ = try await vault.scanAll()
        let assets = try await vault.listAssets()

        // Non-cloneable Ollama MLX tensor asset must refuse shareModel!
        let mlxAsset = try #require(assets.first(where: { $0.asset.format == .ollamaTensor }))
        await #expect(throws: SwitchboardError.self) {
            _ = try await vault.shareModel(assetID: mlxAsset.asset.id, toEngine: .lmStudio, desiredModelName: "bad")
        }

        // Dry-run ReclaimPlan must block the duplicate whose engine is currently running!
        let plan = try await vault.buildReclaimPlan(candidateIDs: nil)
        #expect(plan.actions.isEmpty)
        #expect(!plan.blockedItems.isEmpty)
    }

    // MARK: 10. Ollama Projector Boundary Validation & Undo Journal Logging

    @Test("ZeroCopyLinker enforces path boundary and logs undo journal entry for Ollama projector blobs")
    func ollamaProjectorBoundaryAndUndoJournal() async throws {
        let tmp = try makeTempDir("ollama-projector-safety")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try DatabaseManager(inMemory: true)
        let hasher = BackgroundHasher(database: db)
        let linker = ZeroCopyLinker(
            database: db,
            hasher: hasher,
            scannerConfig: VaultScannerConfiguration(homeDirectory: tmp),
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )

        let ggufURL = tmp.appendingPathComponent("vision-model.gguf")
        let projURL = tmp.appendingPathComponent("mmproj-f16.gguf")
        try SyntheticGGUFBuilder.makeGGUF(name: "VisionModel", trailingPayloadBytes: 256 * 1024).write(to: ggufURL)
        try SyntheticGGUFBuilder.makeGGUF(architecture: "clip", name: "mmproj", fileType: 1, sizeLabel: nil, trailingPayloadBytes: 128 * 1024).write(to: projURL)

        let ollamaRoot = tmp.appendingPathComponent(".ollama/models", isDirectory: true)

        // 1. Disallowed projectorPath outside $HOME must throw protectedPathViolation before any mutation!
        await #expect(throws: SwitchboardError.self) {
            _ = try await linker.registerWithOllama(
                ggufPath: ggufURL.path,
                modelName: "bad-vision:latest",
                ollamaModelsRoot: ollamaRoot,
                projectorPath: "/etc/hosts"
            )
        }
        #expect(!FileManager.default.fileExists(atPath: ollamaRoot.appendingPathComponent("blobs").path))

        // 2. Valid projectorPath clones projector blob and records committed undo_journal entry!
        let reg = try await linker.registerWithOllama(
            ggufPath: ggufURL.path,
            modelName: "good-vision:latest",
            ollamaModelsRoot: ollamaRoot,
            projectorPath: projURL.path
        )

        let journalEntries = try await db.fetchUndoEntries(batchID: reg.batchID)
        let projJournal = try #require(journalEntries.first(where: { $0.sourcePath == projURL.path }))
        #expect(projJournal.status == .committed)
        #expect(projJournal.operation == .ollamaImport)
        #expect(projJournal.metadataJSON?.contains("ollama_projector_blob") == true)
        #expect(FileManager.default.fileExists(atPath: projJournal.destinationPath))

        // 3. Rollback removes the cloned projector blob and marks the journal entry rolledBack!
        let reclaim = ReclaimDiskService(
            database: db,
            hasher: hasher,
            linker: linker,
            backupsDirectory: tmp.appendingPathComponent("Backups", isDirectory: true),
            engineRunningChecker: { _ in false }
        )
        let rolledBack = try await reclaim.rollback(batchID: reg.batchID)
        #expect(rolledBack.contains(where: { $0.id == projJournal.id && $0.status == .rolledBack }))
        #expect(!FileManager.default.fileExists(atPath: projJournal.destinationPath))
        // Original projector source file remains intact!
        #expect(FileManager.default.fileExists(atPath: projURL.path))
    }
}
