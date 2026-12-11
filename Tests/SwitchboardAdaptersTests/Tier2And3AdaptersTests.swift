import Foundation
import Testing
@testable import SwitchboardAdapters
@testable import SwitchboardCore

@Suite("Tier 2 & Tier 3 Adapters Tests")
struct Tier2And3AdaptersTests {

    // MARK: - Jan (Tier 2)

    @Test("JanAdapter discovers ~/jan GGUF models, settings data_folder, and local OpenAI API")
    func janDiscoveryAndGGUFLibrary() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "jan-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let janData = tempHome.appendingPathComponent("custom-jan-data")
        let modelsDir = janData.appendingPathComponent("models/mistral-7b")
        let appSupport = tempHome.appendingPathComponent("Library/Application Support/Jan")
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let settingsJSON = "{\"data_folder\":\"\(janData.path)\",\"api_server_port\":1338}"
        try Data(settingsJSON.utf8).write(to: appSupport.appendingPathComponent("settings.json"))
        try Data("gguf-weights".utf8).write(to: modelsDir.appendingPathComponent("mistral-7b-q4.gguf"))

        let http = MockHTTPClient { _, url, _, _ in
            if url.absoluteString == "http://127.0.0.1:1338/v1/models" {
                return AdapterHTTPResponse(
                    statusCode: 200,
                    body: Data("{\"object\":\"list\",\"data\":[{\"id\":\"mistral-7b-q4\"}]}".utf8)
                )
            }
            return AdapterHTTPResponse(statusCode: 404)
        }

        let adapter = JanAdapter(
            commandRunner: MockCommandRunner(),
            httpClient: http,
            homeDirectory: tempHome.path
        )

        #expect(adapter.resolveDataDirectory() == janData.path)
        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.endpoint?.port == 1338)

        let models = try await adapter.listModels()
        #expect(models.count == 1)
        #expect(models[0].engineModelID == "mistral-7b-q4")
        #expect(models[0].format == .gguf)
        #expect(models[0].cloneability == .cloneable)
        #expect(models[0].isLoaded == true)
    }

    // MARK: - Apple Foundation Models (Tier 2)

    @Test("AppleFoundationModelsAdapter exposes contextSize & variant.displayName and converts cumulative streaming snapshots to strict text deltas")
    func appleFoundationModelsProbeAndStreamingDeltas() async throws {
        // Test available probe matching telemetry-sample.json (contextSize: 4096, variant: "AFM 3 Core")
        let availableAdapter = AppleFoundationModelsAdapter {
            .available(contextSize: 4096, variantName: "AFM 3 Core")
        }

        let status = await availableAdapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.version == "AFM 3 Core")
        #expect(status.loadedModels.first?.contextLength == 4096)

        let models = try await availableAdapter.listModels()
        #expect(models.count == 1)
        #expect(models[0].namespacedID == "apple/foundation-default")
        #expect(models[0].contextLength == 4096)
        #expect(models[0].format == .appleFoundation)
        #expect(models[0].isBundled == true)
        #expect(models[0].cloneability.isCloneable == false)

        // Test unavailable probe
        let unavailableAdapter = AppleFoundationModelsAdapter {
            .unavailable(reason: "Apple Intelligence is turned off in System Settings")
        }
        let unavailableStatus = await unavailableAdapter.status()
        #expect(unavailableStatus.installed == true)
        #expect(unavailableStatus.apiServing == false)
        #expect(unavailableStatus.state == .stopped)
        #expect(try await unavailableAdapter.listModels().isEmpty)

        // Test unsupported OS probe
        let unsupportedAdapter = AppleFoundationModelsAdapter { .unsupportedOS }
        let unsupportedStatus = await unsupportedAdapter.status()
        #expect(unsupportedStatus.installed == false)
        #expect(unsupportedStatus.state == .notInstalled)

        // Test cumulative ResponseStream.Snapshot.content -> strict text delta conversion
        var tracker = AppleFoundationStreamDeltaTracker()
        let snapshots = [
            "",
            "Hello",
            "Hello",
            "Hello, world",
            "Hello, world! 🚀",
            "Hello, world! 🚀 Done."
        ]
        let deltas = snapshots.map { tracker.nextDelta(fromCumulative: $0) }
        #expect(deltas == ["", "Hello", "", ", world", "! 🚀", " Done."])
        #expect(deltas.joined() == "Hello, world! 🚀 Done.")
    }

    // MARK: - Hugging Face Cache (Tier 2 Read-Only Source)

    @Test("HuggingFaceCacheAdapter scans GGUF blob symlinks (with SHA-256) and MLX safetensors snapshots read-only")
    func huggingFaceCacheScannerAndReadOnly() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "hf-cache-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let hub = tempHome.appendingPathComponent(".cache/huggingface/hub")

        // 1. GGUF repo with LFS sha256 blob + snapshot symlink
        let ggufRepo = hub.appendingPathComponent("models--bartowski--Llama-3.2-3B-GGUF")
        let ggufBlobs = ggufRepo.appendingPathComponent("blobs")
        let ggufSnap = ggufRepo.appendingPathComponent("snapshots/abc1234")
        try FileManager.default.createDirectory(at: ggufBlobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ggufSnap, withIntermediateDirectories: true)

        let fakeSHA = String(repeating: "a1b2c3d4", count: 8) // 64 hex chars
        let blobFile = ggufBlobs.appendingPathComponent(fakeSHA)
        try Data("0123456789abcdef".utf8).write(to: blobFile)
        try FileManager.default.createSymbolicLink(
            atPath: ggufSnap.appendingPathComponent("Llama-3.2-3B-Q4_K_M.gguf").path,
            withDestinationPath: blobFile.path
        )

        // 2. MLX safetensors repo
        let mlxRepo = hub.appendingPathComponent("models--mlx-community--Qwen3-4B-4bit")
        let mlxSnap = mlxRepo.appendingPathComponent("snapshots/rev999")
        try FileManager.default.createDirectory(at: mlxSnap, withIntermediateDirectories: true)
        try Data("{\"quantization\":{\"bits\":4}}".utf8).write(to: mlxSnap.appendingPathComponent("config.json"))
        try Data("weights-data".utf8).write(to: mlxSnap.appendingPathComponent("model.safetensors"))

        let adapter = HuggingFaceCacheAdapter(
            commandRunner: MockCommandRunner(),
            homeDirectory: tempHome.path,
            environment: [:]
        )

        let detection = await adapter.detect()
        #expect(detection.installed == true)
        #expect(detection.managementMode == .statusOnly)

        let models = try await adapter.listModels()
        #expect(models.count == 2)

        let gguf = try #require(models.first { $0.format == .gguf })
        #expect(gguf.engineModelID == "bartowski/Llama-3.2-3B-GGUF:Llama-3.2-3B-Q4_K_M.gguf")
        #expect(gguf.sha256 == fakeSHA)
        #expect(gguf.sizeBytes == 16)
        #expect(gguf.cloneability == .cloneable)

        let mlx = try #require(models.first { $0.format == .mlx })
        #expect(mlx.engineModelID == "mlx-community/Qwen3-4B-4bit")
        #expect(mlx.sizeBytes == 12)
        #expect(mlx.cloneability.isCloneable == false)

        // Must enforce read-only
        await #expect(throws: SwitchboardError.unsupportedOperation(engineID: .huggingFaceCache, operation: "start (read-only model source)")) {
            try await adapter.start()
        }
    }

    // MARK: - Exo Cluster (Tier 2 Status-Only)

    @Test("ExoAdapter detects running cluster peers and enforces status-only mode in v1")
    func exoClusterStatusOnly() async throws {
        let http = MockHTTPClient { _, url, _, _ in
            switch url.path {
            case "/v1/models":
                return AdapterHTTPResponse(
                    statusCode: 200,
                    body: Data("{\"object\":\"list\",\"data\":[{\"id\":\"llama-3.3-70b\"}]}".utf8)
                )
            case "/topology":
                return AdapterHTTPResponse(
                    statusCode: 200,
                    body: Data("{\"nodes\":{\"m1-pro\":{},\"m4-max\":{}}}".utf8)
                )
            default:
                return AdapterHTTPResponse(statusCode: 404)
            }
        }
        let cmd = MockCommandRunner { exe, _ in
            if exe == "/bin/ps" {
                return CommandOutput(exitCode: 0, stdout: "8801 1 256000 /opt/homebrew/bin/exo\n", stderr: "")
            }
            if exe == "/usr/sbin/lsof" {
                return CommandOutput(exitCode: 0, stdout: "p8801\ncexo\nn127.0.0.1:52415\n", stderr: "")
            }
            return CommandOutput(exitCode: 1, stdout: "", stderr: "")
        }

        let adapter = ExoAdapter(
            commandRunner: cmd,
            httpClient: http,
            homeDirectory: "/tmp/nonexistent-exo",
            environment: ["PATH": "/nonexistent"]
        )

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.version == "2 peers")
        #expect(status.managementMode == .statusOnly)
        #expect(status.endpoint?.port == 52415)
        #expect(status.loadedModels.map(\.modelID) == ["llama-3.3-70b"])

        await #expect(throws: SwitchboardError.unsupportedOperation(engineID: .exo, operation: "start (Exo is status-only in v1)")) {
            try await adapter.start()
        }
    }

    // MARK: - Tier 3 Stubs

    @Test("Tier 3 stubs honor Tier3FeatureFlags and throw unsupportedOperation for control actions")
    func tier3StubsFlagGatingAndErrors() async {
        let drawThings = DrawThingsAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none")
        let comfyUI = ComfyUIAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none")
        let whisper = WhisperCppAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none")
        let tts = LocalTTSAdapter(commandRunner: MockCommandRunner(), homeDirectory: "/tmp/none")

        let off = Tier3FeatureFlags()
        #expect(drawThings.isEnabled(in: off) == false)
        #expect(comfyUI.isEnabled(in: off) == false)
        #expect(whisper.isEnabled(in: off) == false)
        #expect(tts.isEnabled(in: off) == false)

        let allOn = Tier3FeatureFlags(
            enableDrawThings: true,
            enableComfyUI: true,
            enableWhisperCpp: true,
            enableLocalTTS: true
        )
        #expect(drawThings.isEnabled(in: allOn) == true)
        #expect(comfyUI.isEnabled(in: allOn) == true)
        #expect(whisper.isEnabled(in: allOn) == true)
        #expect(tts.isEnabled(in: allOn) == true)

        await #expect(throws: SwitchboardError.unsupportedOperation(engineID: .comfyUI, operation: "start (Tier 3 stub)")) {
            try await comfyUI.start()
        }
        await #expect(throws: SwitchboardError.unsupportedOperation(engineID: .whisperCpp, operation: "stop (Tier 3 stub)")) {
            try await whisper.stop()
        }
    }
}
