import Foundation
import Testing
@testable import SwitchboardAdapters
@testable import SwitchboardCore

@Suite("Tier 1 Adapters — Fixture-Backed Tests")
struct Tier1AdaptersTests {

    // MARK: - Ollama (Dual Runner: GGUF + MLX)

    @Test("Ollama parses api-tags.json with both llamacpp GGUF and mlx safetensors (families: null, missing context_length) + falls back to /api/show")
    func ollamaDualRunnerTagsAndShowFallback() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "ollama-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Place real manifest fixtures on disk for both a GGUF vision model and an MLX model
        let ggufManifestDir = tempHome.appendingPathComponent(".ollama/models/manifests/registry.ollama.ai/orcarouter/OrcaSAQ-2-Cyber-27B-Uncensored")
        let mlxManifestDir = tempHome.appendingPathComponent(".ollama/models/manifests/registry.ollama.ai/library/qwen3.5")
        try FileManager.default.createDirectory(at: ggufManifestDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mlxManifestDir, withIntermediateDirectories: true)

        try AdapterTestFixtures.loadData("ollama/manifest-gguf.json")
            .write(to: ggufManifestDir.appendingPathComponent("latest"))
        try AdapterTestFixtures.loadData("ollama/manifest-mlx.json")
            .write(to: mlxManifestDir.appendingPathComponent("4b"))

        let versionData = try AdapterTestFixtures.loadData("ollama/api-version.json")
        let tagsData = try AdapterTestFixtures.loadData("ollama/api-tags.json")
        let psData = try AdapterTestFixtures.loadData("ollama/api-ps.json")
        let showMLXData = try AdapterTestFixtures.loadData("ollama/api-show-mlx.json")
        let showGGUFData = try AdapterTestFixtures.loadData("ollama/api-show-gguf.json")

        let http = MockHTTPClient { method, url, _, body in
            switch (method, url.path) {
            case ("GET", "/api/version"):
                return AdapterHTTPResponse(statusCode: 200, body: versionData)
            case ("GET", "/api/tags"):
                return AdapterHTTPResponse(statusCode: 200, body: tagsData)
            case ("GET", "/api/ps"):
                return AdapterHTTPResponse(statusCode: 200, body: psData)
            case ("POST", "/api/show"):
                let bodyStr = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if bodyStr.contains("qwen3.5:4b") {
                    return AdapterHTTPResponse(statusCode: 200, body: showMLXData)
                }
                return AdapterHTTPResponse(statusCode: 200, body: showGGUFData)
            default:
                return AdapterHTTPResponse(statusCode: 404)
            }
        }

        let cmd = MockCommandRunner { exe, _ in
            if exe == "/bin/ps" {
                return CommandOutput(exitCode: 0, stdout: "4200 1 512000 /opt/homebrew/bin/ollama serve\n", stderr: "")
            }
            if exe == "/usr/sbin/lsof" {
                return CommandOutput(exitCode: 0, stdout: "p4200\ncolllama\nn127.0.0.1:11434\n", stderr: "")
            }
            return CommandOutput(exitCode: 1, stdout: "", stderr: "")
        }

        let adapter = OllamaAdapter(
            commandRunner: cmd,
            httpClient: http,
            homeDirectory: tempHome.path,
            environment: ["PATH": "/nonexistent"]
        )

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.version == "0.40.21")
        #expect(status.endpoint?.port == 11434)

        let models = try await adapter.listModels()
        #expect(models.count == 6)

        // Verify GGUF model with manifest on disk
        let orca = try #require(models.first { $0.engineModelID == "orcarouter/OrcaSAQ-2-Cyber-27B-Uncensored:latest" })
        #expect(orca.format == .gguf)
        #expect(orca.cloneability == .cloneable)
        #expect(orca.parameterCountBillions == 27.3)
        #expect(orca.quantization == "IQ4_XS")
        #expect(orca.contextLength == 262144)
        #expect(orca.primaryPath?.hasSuffix(".ollama/models/blobs/sha256-4ab6bdf8a9008869abf1630fb92d04b5439805f96b56692962fa240b1d439977") == true)
        #expect(orca.sha256 == "4ab6bdf8a9008869abf1630fb92d04b5439805f96b56692962fa240b1d439977")

        // Verify MLX model: families == null in /api/tags, populated via /api/show fallback, non-cloneable engine internal
        let qwenMLX = try #require(models.first { $0.engineModelID == "qwen3.5:4b" })
        #expect(qwenMLX.format == .ollamaTensor)
        #expect(qwenMLX.cloneability.isCloneable == false)
        #expect(qwenMLX.cloneability.kindCode == "engine_internal")
        #expect(qwenMLX.primaryPath == nil)
        #expect(qwenMLX.quantization == "nvfp4")
        #expect(qwenMLX.parameterCountBillions == 4.5)
        #expect(qwenMLX.contextLength == 262144)
    }

    @Test("Ollama manifest analyzer handles GGUF vision projector and MLX tensor layers")
    func ollamaManifestAnalysis() throws {
        let visionData = try AdapterTestFixtures.loadData("ollama/manifest-gguf-vision.json")
        let visionManifest = try JSONDecoder().decode(OllamaManifest.self, from: visionData)
        let visionAnalysis = visionManifest.analyze(blobsDirectory: "/tmp/blobs")
        #expect(visionAnalysis.format == .gguf)
        #expect(visionAnalysis.cloneability == .cloneable)
        #expect(visionAnalysis.hasVisionProjector == true)
        #expect(visionAnalysis.primaryBlobPath == "/tmp/blobs/sha256-7042868b036a29983e2ef19dcf3c9d1c498c3be3c53fed5c815bce09e1edb061")

        let mlxData = try AdapterTestFixtures.loadData("ollama/manifest-mlx.json")
        let mlxManifest = try JSONDecoder().decode(OllamaManifest.self, from: mlxData)
        let mlxAnalysis = mlxManifest.analyze(blobsDirectory: "/tmp/blobs")
        #expect(mlxAnalysis.format == .ollamaTensor)
        #expect(mlxAnalysis.cloneability.isCloneable == false)
        #expect(mlxAnalysis.tensorLayerCount == 5)
        #expect(mlxAnalysis.primaryBlobPath == nil)
    }

    @Test("Ollama unload posts keep_alive: 0 to /api/generate")
    func ollamaUnloadUsesKeepAliveZero() async throws {
        let http = MockHTTPClient { _, _, _, _ in
            AdapterHTTPResponse(statusCode: 200, body: Data("{\"done\":true,\"done_reason\":\"unload\"}".utf8))
        }
        let adapter = OllamaAdapter(
            commandRunner: MockCommandRunner(),
            httpClient: http,
            homeDirectory: "/tmp/nonexistent-ollama",
            environment: ["OLLAMA_HOST": "127.0.0.1:11435"]
        )
        let model = ModelRef(engineID: .ollama, engineModelID: "qwen3.5:4b", format: .ollamaTensor)
        try await adapter.unload(model: model)

        let req = try #require(http.recordedRequests.first)
        #expect(req.method == "POST")
        #expect(req.url.absoluteString == "http://127.0.0.1:11435/api/generate")
        let payload = try #require(req.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(payload["model"] as? String == "qwen3.5:4b")
        #expect(payload["keep_alive"] as? Int == 0)
    }

    // MARK: - LM Studio

    @Test("LM Studio respects ~/.lmstudio-home-pointer, separates daemonOnly from apiServing, and NEVER reads .internal/http-server.json port 41343")
    func lmStudioPointerDaemonVsServerAndBundledModels() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "lms-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Custom LMS home pointed to by ~/.lmstudio-home-pointer
        let customLMSHome = tempHome.appendingPathComponent("custom-lms-home")
        let internalDir = customLMSHome.appendingPathComponent(".internal")
        let binDir = customLMSHome.appendingPathComponent("bin")
        let bundledModelFile = internalDir.appendingPathComponent("bundled-models/nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: bundledModelFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try Data("gguf".utf8).write(to: bundledModelFile)

        // Write fake executable `lms`
        let lmsBin = binDir.appendingPathComponent("lms")
        try Data("#!/bin/sh\n".utf8).write(to: lmsBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lmsBin.path)

        // Write ~/.lmstudio-home-pointer
        try customLMSHome.path.write(
            to: tempHome.appendingPathComponent(".lmstudio-home-pointer"),
            atomically: true,
            encoding: .utf8
        )

        // Write BOTH http-server-config.json (:1234) and http-server.json (:41343) from real fixtures
        try AdapterTestFixtures.loadData("lmstudio/http-server-config.json")
            .write(to: internalDir.appendingPathComponent("http-server-config.json"))
        try AdapterTestFixtures.loadData("lmstudio/http-server.json")
            .write(to: internalDir.appendingPathComponent("http-server.json"))

        let daemonOut = try AdapterTestFixtures.loadString("lmstudio/lms-daemon-status.txt")
        let serverStatusOut = try AdapterTestFixtures.loadString("lmstudio/lms-server-status.json")
        let lsOut = try AdapterTestFixtures.loadString("lmstudio/lms-ls.json")
        let psOut = try AdapterTestFixtures.loadString("lmstudio/lms-ps.json")

        let cmd = MockCommandRunner { _, args in
            if args == ["daemon", "status"] {
                return CommandOutput(exitCode: 0, stdout: daemonOut, stderr: "")
            }
            if args == ["server", "status", "--json"] {
                return CommandOutput(exitCode: 0, stdout: serverStatusOut, stderr: "")
            }
            if args == ["ls", "--json"] {
                return CommandOutput(exitCode: 0, stdout: lsOut, stderr: "")
            }
            if args == ["ps", "--json"] {
                return CommandOutput(exitCode: 0, stdout: psOut, stderr: "")
            }
            return CommandOutput(exitCode: 0, stdout: "", stderr: "")
        }

        let adapter = LMStudioAdapter(
            commandRunner: cmd,
            homeDirectory: tempHome.path,
            environment: ["PATH": binDir.path]
        )

        #expect(adapter.resolveHomeDirectory() == customLMSHome.path)

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.daemonRunning == true)
        #expect(status.apiServing == false)
        #expect(status.state == .daemonOnly)
        #expect(status.version == "0.4.30+2")
        #expect(status.pid == 53233)
        // CRITICAL: Must use user API port 1234, NEVER internal daemon IPC port 41343
        #expect(status.endpoint?.port == 1234)
        #expect(status.endpoint?.port != 41343)

        let models = try await adapter.listModels()
        #expect(models.count == 1)
        let nomic = try #require(models.first)
        #expect(nomic.engineModelID == "text-embedding-nomic-embed-text-v1.5")
        #expect(nomic.format == .gguf)
        #expect(nomic.quantization == "Q4_K_M")
        #expect(nomic.contextLength == 2048)
        #expect(nomic.isBundled == true)
        #expect(nomic.cloneability.isCloneable == false)
        #expect(nomic.cloneability.kindCode == "protected")
        #expect(nomic.primaryPath == bundledModelFile.path)

        // Verify load passes -y and unload passes identifier / --all
        try await adapter.load(model: nomic, options: ModelLoadOptions(contextLength: 4096))
        try await adapter.unload(model: nomic)
        try await adapter.unloadAll()

        let recordedArgs = cmd.recordedCommands.map(\.arguments)
        #expect(recordedArgs.contains(["load", "text-embedding-nomic-embed-text-v1.5", "-y", "-c", "4096"]))
        #expect(recordedArgs.contains(["unload", "text-embedding-nomic-embed-text-v1.5"]))
        #expect(recordedArgs.contains(["unload", "--all"]))
    }

    // MARK: - Strata

    @Test("Strata resolves 4-root layout, newest data_dir, shell-prefs port 0 -> 47831, native-benchmark, and per-model Bearer instances")
    func strataFourRootLayoutAndInstances() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "strata-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let componentsDir = tempHome.appendingPathComponent(".local/share/strata")
        let stateDataDir = tempHome.appendingPathComponent(".strata/data")
        let instancesDir = stateDataDir.appendingPathComponent("native-instances")
        let dataDir = tempHome.appendingPathComponent("Documents/Strata")
        let modelsDir = dataDir.appendingPathComponent("Models")
        let packsDir = dataDir.appendingPathComponent("packs")

        try FileManager.default.createDirectory(at: componentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packsDir, withIntermediateDirectories: true)

        // Write app-settings.json pointing to tempHome/Documents/Strata
        let appSettingsJSON = """
        {"data_dir":"\(dataDir.path)","data_dir_at":1796358967.869,"installs":[]}
        """
        try Data(appSettingsJSON.utf8).write(to: componentsDir.appendingPathComponent("app-settings.json"))
        try AdapterTestFixtures.loadData("strata/shell-prefs.json")
            .write(to: componentsDir.appendingPathComponent("shell-prefs.json"))
        try AdapterTestFixtures.loadData("strata/native-host.json")
            .write(to: stateDataDir.appendingPathComponent("native-host.json"))
        try AdapterTestFixtures.loadData("strata/native-benchmark.json")
            .write(to: stateDataDir.appendingPathComponent("native-benchmark.json"))

        // Write a per-model native instance descriptor with a Bearer key on port 18501
        let secretKey = "sk-strata-unit-test-secret-never-leak"
        let instancePath = instancesDir.appendingPathComponent("inst-1.json")
        let instanceJSON = """
        {"id":"inst-1","profile":"app-1","model":"qwen-q4","host":"127.0.0.1","port":18501,"pid":9911,"api_key":"\(secretKey)"}
        """
        try Data(instanceJSON.utf8).write(to: instancePath)

        // Create ready models + incomplete .part download (which MUST be ignored)
        try Data("gguf".utf8).write(to: modelsDir.appendingPathComponent("llama3-8b.gguf"))
        try Data("partial".utf8).write(to: modelsDir.appendingPathComponent("downloading.gguf.part"))
        try Data("pack".utf8).write(to: packsDir.appendingPathComponent("qwen-q4.pack"))

        let http = MockHTTPClient { _, url, headers, _ in
            if url.port == 18501 && url.path == "/health" {
                #expect(headers["Authorization"] == "Bearer \(secretKey)")
                return AdapterHTTPResponse(
                    statusCode: 200,
                    body: Data("{\"status\":\"ok\",\"max_context\":32768,\"model\":\"qwen-q4\",\"loaded\":true,\"service\":\"strata\"}".utf8)
                )
            }
            return AdapterHTTPResponse(statusCode: 404)
        }

        let adapter = StrataAdapter(
            commandRunner: MockCommandRunner(),
            httpClient: http,
            homeDirectory: tempHome.path,
            environment: ["PATH": "/nonexistent"]
        )

        let layout = adapter.resolveLayout()
        #expect(layout.dataDirectory == dataDir.path)
        #expect(layout.modelsDirectory == modelsDir.path)
        #expect(layout.preferredDesktopPort == 47831)

        let benchmark = try #require(adapter.readLatestBenchmark())
        #expect(benchmark.model == "q2_0")
        #expect(benchmark.outputTps == 6.3)
        #expect(benchmark.promptTps == 9.1)

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.endpoint?.port == 18501)
        // Security invariant: hint must be file path, NEVER the secret key!
        #expect(status.endpoint?.authSecretSourceHint == instancePath.path)
        #expect(status.endpoint?.authSecretSourceHint?.contains(secretKey) == false)
        #expect(status.loadedModels.map(\.modelID) == ["qwen-q4"])

        let models = try await adapter.listModels()
        #expect(models.count == 2)
        let gguf = try #require(models.first { $0.engineModelID == "llama3-8b" })
        #expect(gguf.format == .gguf)
        #expect(gguf.cloneability == .cloneable)
        let pack = try #require(models.first { $0.engineModelID == "qwen-q4" })
        #expect(pack.format == .strataPack)
        #expect(pack.cloneability.isCloneable == false)
        #expect(pack.isLoaded == true)
    }

    // MARK: - llama.cpp & Hermes Observed Router Mode

    @Test("Hermes llama-server is observed by default, parses router-mode props, tolerates 400 on bare /slots, and refuses control until opted in")
    func hermesRouterModeObservedControl() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "hermes-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let hermesDir = tempHome.appendingPathComponent(".hermes/runtimes/llamacpp")
        try FileManager.default.createDirectory(at: hermesDir, withIntermediateDirectories: true)

        let secretKey = "hermes-test-secret-token"
        let serverFixture = try AdapterTestFixtures.loadString("hermes-llamacpp/server.json")
            .replacingOccurrences(of: "<REDACTED>", with: secretKey)
        try Data(serverFixture.utf8).write(to: hermesDir.appendingPathComponent("server.json"))
        try Data(secretKey.utf8).write(to: hermesDir.appendingPathComponent(".api_key"))

        let healthData = try AdapterTestFixtures.loadData("hermes-llamacpp/health.json")
        let propsData = try AdapterTestFixtures.loadData("hermes-llamacpp/props.json")
        let modelsData = try AdapterTestFixtures.loadData("hermes-llamacpp/v1-models.json")
        let slots400Fixture = try AdapterTestFixtures.loadData("hermes-llamacpp/slots-router-400.json")

        let http = MockHTTPClient { _, url, headers, _ in
            switch url.path {
            case "/health":
                return AdapterHTTPResponse(statusCode: 200, body: healthData)
            case "/props":
                #expect(headers["Authorization"] == "Bearer \(secretKey)")
                return AdapterHTTPResponse(statusCode: 200, body: propsData)
            case "/v1/models":
                #expect(headers["Authorization"] == "Bearer \(secretKey)")
                return AdapterHTTPResponse(statusCode: 200, body: modelsData)
            case "/slots":
                if url.query?.contains("model=qwen-7b") == true {
                    return AdapterHTTPResponse(statusCode: 200, body: Data("[{\"id\":0,\"n_ctx\":8192,\"is_processing\":false}]".utf8))
                }
                return AdapterHTTPResponse(statusCode: 400, body: slots400Fixture)
            default:
                return AdapterHTTPResponse(statusCode: 404)
            }
        }

        let cmd = MockCommandRunner { exe, args in
            if exe == "/bin/ps" && args.contains("48475") {
                return CommandOutput(exitCode: 0, stdout: "48475\n", stderr: "")
            }
            return CommandOutput(exitCode: 0, stdout: "", stderr: "")
        }

        let adapter = LlamaCppAdapter(
            mode: .hermesObserved,
            allowControlOfObserved: false,
            commandRunner: cmd,
            httpClient: http,
            homeDirectory: tempHome.path
        )

        let detection = await adapter.detect()
        #expect(detection.installed == true)
        #expect(detection.managementMode == .observed)
        #expect(detection.version == "b12969-74e7f4465")
        #expect(detection.discoveredEndpoints.first?.port == 18434)
        #expect(detection.discoveredEndpoints.first?.authSecretSourceHint?.hasSuffix(".api_key") == true)
        #expect(detection.discoveredEndpoints.first?.authSecretSourceHint?.contains(secretKey) == false)

        let status = await adapter.status()
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.pid == 48475)

        // Verify router-mode /slots handling: bare call returns nil gracefully (no crash/error), ?model= returns slots
        let props = try JSONDecoder().decode(LlamaServerPropsResponse.self, from: propsData)
        #expect(props.isRouterMode == true)
        let rootURL = try #require(URL(string: "http://127.0.0.1:18434"))
        let bareSlots = await adapter.fetchSlots(rootURL: rootURL, props: props, modelID: nil, headers: ["Authorization": "Bearer \(secretKey)"])
        #expect(bareSlots == nil)
        let modelSlots = await adapter.fetchSlots(rootURL: rootURL, props: props, modelID: "qwen-7b", headers: ["Authorization": "Bearer \(secretKey)"])
        #expect(modelSlots?.first?.nCtx == 8192)

        // Observed mode MUST refuse stop/unload by default
        await #expect(throws: SwitchboardError.observedEngineControlDenied(.llamaCppHermes)) {
            try await adapter.stop()
        }
        await #expect(throws: SwitchboardError.observedEngineControlDenied(.llamaCppHermes)) {
            try await adapter.unload(model: ModelRef(engineID: .llamaCppHermes, engineModelID: "qwen-7b"))
        }

        // Once explicitly opted in, stop is allowed and sends SIGTERM to PID 48475
        await adapter.setAllowControlOfObserved(true)
        try await adapter.stop()
        #expect(cmd.recordedCommands.contains(RecordedCommand(executable: "/bin/kill", arguments: ["-TERM", "48475"])))
    }

    // MARK: - MLX Server Family

    @Test("MLXServerAdapter discovers running vllm-mlx via ps + lsof and probes OpenAI /v1/models")
    func mlxServerDiscoveryAndModels() async throws {
        let http = MockHTTPClient { _, url, _, _ in
            if url.absoluteString == "http://127.0.0.1:8123/v1/models" {
                return AdapterHTTPResponse(
                    statusCode: 200,
                    body: Data("{\"object\":\"list\",\"data\":[{\"id\":\"mlx-community/Qwen3-8B-4bit\"}]}".utf8)
                )
            }
            return AdapterHTTPResponse(statusCode: 404)
        }
        let cmd = MockCommandRunner { exe, _ in
            if exe == "/bin/ps" {
                return CommandOutput(exitCode: 0, stdout: "7777 1 1048576 /opt/homebrew/bin/vllm-mlx serve --port 8123\n", stderr: "")
            }
            if exe == "/usr/sbin/lsof" {
                return CommandOutput(exitCode: 0, stdout: "p7777\ncvllm-mlx\nn127.0.0.1:8123\n", stderr: "")
            }
            return CommandOutput(exitCode: 1, stdout: "", stderr: "")
        }

        let adapter = MLXServerAdapter(
            variant: .vllmMLX,
            commandRunner: cmd,
            httpClient: http,
            homeDirectory: "/tmp/nonexistent-mlx",
            environment: ["PATH": "/nonexistent"]
        )

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.apiServing == true)
        #expect(status.state == .running)
        #expect(status.endpoint?.port == 8123)
        #expect(status.loadedModels.map(\.modelID) == ["mlx-community/Qwen3-8B-4bit"])

        let models = try await adapter.listModels()
        #expect(models.count == 1)
        #expect(models.first?.format == .mlx)
        #expect(models.first?.namespacedID == "mlx/mlx-community/Qwen3-8B-4bit")
    }

    @Test("MLXServerAdapter detects installed rapid-mlx binary and parses --version cleanly")
    func rapidMLXBinaryDetectionAndVersion() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "rapid-mlx-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let binDir = tempHome.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let rapidBin = binDir.appendingPathComponent("rapid-mlx")
        try Data("#!/bin/sh\n".utf8).write(to: rapidBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rapidBin.path)

        let cmd = MockCommandRunner { exe, args in
            if exe == rapidBin.path && args == ["--version"] {
                return CommandOutput(exitCode: 0, stdout: "rapid-mlx 1.1.7\n", stderr: "")
            }
            if exe == "/bin/ps" {
                return CommandOutput(exitCode: 0, stdout: "", stderr: "")
            }
            return CommandOutput(exitCode: 1, stdout: "", stderr: "")
        }

        let adapter = MLXServerAdapter(
            variant: .rapidMLX,
            commandRunner: cmd,
            httpClient: MockHTTPClient(),
            homeDirectory: tempHome.path,
            environment: ["PATH": binDir.path]
        )

        let detection = await adapter.detect()
        #expect(detection.installed == true)
        #expect(detection.executablePath == rapidBin.path)
        #expect(detection.version == "rapid-mlx 1.1.7")

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.state == .stopped)
        #expect(status.version == "rapid-mlx 1.1.7")
    }

    @Test("Ollama parses non-empty /api/ps with VRAM, context_length, and fractional ISO-8601 expires_at")
    func ollamaPSLoadedParsing() throws {
        let psJSON = """
        {
          "models": [
            {
              "name": "qwen3.5:4b",
              "model": "qwen3.5:4b",
              "size": 3973305013,
              "size_vram": 3973305013,
              "context_length": 32768,
              "expires_at": "2026-12-10T20:15:30.123456Z",
              "details": { "format": "safetensors", "runner": "mlx", "quantization_level": "nvfp4" }
            }
          ]
        }
        """
        let loaded = try OllamaAdapter.parseLoadedModels(from: Data(psJSON.utf8))
        #expect(loaded.count == 1)
        #expect(loaded[0].modelID == "qwen3.5:4b")
        #expect(loaded[0].vramBytes == 3973305013)
        #expect(loaded[0].contextLength == 32768)
        #expect(loaded[0].format == .ollamaTensor)
        #expect(loaded[0].quantization == "nvfp4")
        #expect(loaded[0].expiresAt != nil)
    }

    @Test("Strata prefers newest data_dir_at between app-settings.json and XDG ~/.config/strata/settings.json")
    func strataDataDirTimestampPrecedence() throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "strata-ts-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let appSettingsDir = tempHome.appendingPathComponent(".local/share/strata")
        let cliSettingsDir = tempHome.appendingPathComponent(".config/strata")
        try FileManager.default.createDirectory(at: appSettingsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliSettingsDir, withIntermediateDirectories: true)

        try Data("{\"data_dir\":\"\(tempHome.path)/OldStrata\",\"data_dir_at\":1000.0}".utf8)
            .write(to: appSettingsDir.appendingPathComponent("app-settings.json"))
        try Data("{\"data_dir\":\"\(tempHome.path)/NewStrata\",\"data_dir_at\":2000.5}".utf8)
            .write(to: cliSettingsDir.appendingPathComponent("settings.json"))

        let adapter = StrataAdapter(
            commandRunner: MockCommandRunner(),
            homeDirectory: tempHome.path,
            environment: [:]
        )
        let layout = adapter.resolveLayout()
        #expect(layout.dataDirectory == "\(tempHome.path)/NewStrata")
    }

    @Test("Standalone LlamaCppAdapter excludes Hermes PID and spawns llama-server with -m, -c, -ngl on load")
    func standaloneLlamaCppLoadAndHermesExclusion() async throws {
        let tempHome = try AdapterTestFixtures.makeTempDirectory(prefix: "llamacpp-standalone-test")
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let binDir = tempHome.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let llamaBin = binDir.appendingPathComponent("llama-server")
        try Data("#!/bin/sh\n".utf8).write(to: llamaBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: llamaBin.path)

        let spawner = SpawnRecorder()
        let cmd = MockCommandRunner { exe, _ in
            if exe == "/bin/ps" {
                // Only Hermes llama-server is running — standalone adapter must NOT treat it as standalone!
                return CommandOutput(
                    exitCode: 0,
                    stdout: "48475 11272 204800 /Users/example/.hermes/tools/llama-server --models-preset /Users/example/.hermes/runtimes/llamacpp/presets.ini\n",
                    stderr: ""
                )
            }
            return CommandOutput(exitCode: 1, stdout: "", stderr: "")
        }

        let adapter = LlamaCppAdapter(
            mode: .standalone(defaultPort: 9931),
            commandRunner: cmd,
            httpClient: MockHTTPClient(),
            homeDirectory: tempHome.path,
            environment: ["PATH": binDir.path],
            spawnDaemon: { exe, args in spawner.record(executable: exe, arguments: args) }
        )

        let status = await adapter.status()
        #expect(status.installed == true)
        #expect(status.daemonRunning == false)
        #expect(status.state == .stopped)

        let model = ModelRef(
            engineID: .llamaCpp,
            engineModelID: "mistral-7b",
            format: .gguf,
            primaryPath: "/models/mistral-7b.gguf"
        )
        try await adapter.load(model: model, options: ModelLoadOptions(contextLength: 16384, gpuLayers: 99))

        let spawn = try #require(spawner.spawns.first)
        #expect(spawn.executable == llamaBin.path)
        #expect(spawn.arguments.contains("-m"))
        #expect(spawn.arguments.contains("/models/mistral-7b.gguf"))
        #expect(spawn.arguments.contains("-c"))
        #expect(spawn.arguments.contains("16384"))
        #expect(spawn.arguments.contains("-ngl"))
        #expect(spawn.arguments.contains("99"))
    }
}
