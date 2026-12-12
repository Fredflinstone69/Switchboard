import Foundation

/// How Switchboard can install or guide installation of a local AI engine on macOS Apple Silicon.
public enum EngineInstallMethod: Codable, Sendable, Hashable {
    case homebrewFormula(String)
    case homebrewTapFormula(tap: String, tapURL: String? = nil, formula: String)
    case homebrewCask(String)
    case uvTool(String)
    case shellSetup(command: String, description: String)
    case manualDownload(url: String, instructions: String)
    case builtInMacOS

    /// Whether `SwitchboardHelper` can execute this install automatically without sudo.
    public var supportsAutomatedInstall: Bool {
        switch self {
        case .homebrewFormula, .homebrewTapFormula, .homebrewCask, .uvTool, .shellSetup:
            return true
        case .manualDownload, .builtInMacOS:
            return false
        }
    }

    /// Short user-facing badge describing the installation mechanism.
    public var badgeLabel: String {
        switch self {
        case .homebrewFormula: return "Homebrew"
        case .homebrewTapFormula: return "Homebrew Tap"
        case .homebrewCask: return "Homebrew Cask"
        case .uvTool: return "uv tool"
        case .shellSetup: return "Guided Setup"
        case .manualDownload: return "Manual Download"
        case .builtInMacOS: return "Built-in macOS"
        }
    }

    /// Shell-safe preview command for automated methods (if applicable).
    public var defaultCommandPreview: String? {
        switch self {
        case .homebrewFormula(let formula):
            return "brew install \(formula)"
        case .homebrewTapFormula(let tap, let tapURL, let formula):
            let qualified = formula.contains("/") ? formula : "\(tap)/\(formula)"
            if let tapURL, !tapURL.isEmpty {
                return "brew tap \(tap) \(tapURL) && brew trust --formula \(qualified) && brew install \(qualified)"
            }
            return "brew tap \(tap) && brew trust --formula \(qualified) && brew install \(qualified)"
        case .homebrewCask(let cask):
            return "brew install --cask \(cask)"
        case .uvTool(let package):
            return "uv tool install \(package)"
        case .shellSetup(let command, _):
            return command
        case .manualDownload, .builtInMacOS:
            return nil
        }
    }
}

/// Static install catalog metadata for a supported local AI engine or model source.
public struct EngineInstallSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: EngineID { engineID }
    public let engineID: EngineID
    public let displayName: String
    public let tier: EngineTier
    public let summary: String
    public let supportedFormats: [ModelFormat]
    public let installMethod: EngineInstallMethod
    public let commandPreview: String?
    public let downloadURL: String
    public let requiresManualStep: Bool

    public init(
        engineID: EngineID,
        displayName: String,
        tier: EngineTier,
        summary: String,
        supportedFormats: [ModelFormat],
        installMethod: EngineInstallMethod,
        commandPreview: String? = nil,
        downloadURL: String,
        requiresManualStep: Bool = false
    ) {
        self.engineID = engineID
        self.displayName = displayName
        self.tier = tier
        self.summary = summary
        self.supportedFormats = supportedFormats
        self.installMethod = installMethod
        self.commandPreview = commandPreview ?? installMethod.defaultCommandPreview
        self.downloadURL = downloadURL
        self.requiresManualStep = requiresManualStep
    }

    public var supportsAutomatedInstall: Bool {
        installMethod.supportsAutomatedInstall
    }
}

/// Execution lifecycle state for an engine install job tracked by `SwitchboardHelper`.
public enum EngineInstallJobStatus: String, Codable, Sendable, Hashable {
    case queued
    case running
    case succeeded
    case failed

    public var isActive: Bool {
        self == .queued || self == .running
    }
}

/// Live or historical install job executed by `EngineInstallerService` inside `SwitchboardHelper`.
public struct EngineInstallJob: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let engineID: EngineID
    public var status: EngineInstallJobStatus
    public let command: String
    public var outputLog: String
    public let startedAt: Date
    public var finishedAt: Date?
    public var errorMessage: String?

    public init(
        id: String = UUID().uuidString,
        engineID: EngineID,
        status: EngineInstallJobStatus = .queued,
        command: String,
        outputLog: String = "",
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.engineID = engineID
        self.status = status
        self.command = command
        self.outputLog = outputLog
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errorMessage = errorMessage
    }
}

/// Curated Apple Silicon macOS install catalog covering all 18 built-in `EngineID`s.
public enum EngineInstallCatalog: Sendable {
    /// Complete ordered list of all 18 built-in `EngineID`s supported by Switchboard.
    public static let allKnownEngineIDs: [EngineID] = [
        // Tier 1
        .ollama,
        .lmStudio,
        .strata,
        .llamaCpp,
        .llamaCppHermes,
        .mlxLM,
        .oMLX,
        .vllmMLX,
        .rapidMLX,
        .swama,
        // Tier 2
        .jan,
        .appleFoundationModels,
        .huggingFaceCache,
        .exo,
        // Tier 3
        .drawThings,
        .comfyUI,
        .whisperCpp,
        .localTTS,
    ]

    public static let allSpecs: [EngineInstallSpec] = [
        // MARK: - Tier 1
        EngineInstallSpec(
            engineID: .ollama,
            displayName: "Ollama",
            tier: .tier1,
            summary: "Popular local LLM runner with simple model pulls, Metal acceleration, and OpenAI/Ollama APIs.",
            supportedFormats: [.gguf, .ollamaTensor],
            installMethod: .homebrewCask("ollama"),
            downloadURL: "https://ollama.com/download",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .lmStudio,
            displayName: "LM Studio",
            tier: .tier1,
            summary: "Polished desktop app & headless `lms` server supporting both GGUF and Apple Silicon MLX models.",
            supportedFormats: [.gguf, .mlx],
            installMethod: .homebrewCask("lm-studio"),
            downloadURL: "https://lmstudio.ai",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .strata,
            displayName: "Strata",
            tier: .tier1,
            summary: "Native macOS AI studio & Metal inference engine optimized for Apple Silicon MoE model packs.",
            supportedFormats: [.mlx, .strataPack, .coreML],
            installMethod: .manualDownload(
                url: "https://github.com/Niko1221/Strata/releases/latest",
                instructions: "Download the latest macOS Apple Silicon DMG from GitHub Releases and drag Strata.app into /Applications, or run the terminal installer."
            ),
            commandPreview: "curl -fsSL https://github.com/Niko1221/Strata/releases/latest/download/install.sh -o install.sh && sh install.sh",
            downloadURL: "https://github.com/Niko1221/Strata/releases/latest",
            requiresManualStep: true
        ),
        EngineInstallSpec(
            engineID: .llamaCpp,
            displayName: "llama.cpp",
            tier: .tier1,
            summary: "High-performance C++ / Metal GGUF inference engine with `llama-server` OpenAI-compatible HTTP server.",
            supportedFormats: [.gguf],
            installMethod: .homebrewFormula("llama.cpp"),
            downloadURL: "https://github.com/ggml-org/llama.cpp",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .llamaCppHermes,
            displayName: "llama.cpp (Hermes)",
            tier: .tier1,
            summary: "Externally managed Hermes `llama-server` instance observed by Switchboard on its configured port.",
            supportedFormats: [.gguf],
            installMethod: .manualDownload(
                url: "https://github.com/ggml-org/llama.cpp",
                instructions: "Managed externally by Hermes. Install standard llama.cpp via Homebrew or start Hermes to expose this observed instance."
            ),
            downloadURL: "https://github.com/ggml-org/llama.cpp",
            requiresManualStep: true
        ),
        EngineInstallSpec(
            engineID: .mlxLM,
            displayName: "mlx-lm",
            tier: .tier1,
            summary: "Apple's official Python MLX inference toolkit (`mlx_lm.server`) for ultra-fast Apple Silicon LLM serving.",
            supportedFormats: [.mlx, .safetensors],
            installMethod: .uvTool("mlx-lm"),
            downloadURL: "https://github.com/ml-explore/mlx-lm",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .oMLX,
            displayName: "oMLX",
            tier: .tier1,
            summary: "OpenAI-compatible Apple Silicon MLX server with continuous batching and prompt caching.",
            supportedFormats: [.mlx, .safetensors],
            installMethod: .homebrewTapFormula(
                tap: "jundot/omlx",
                tapURL: "https://github.com/jundot/omlx",
                formula: "omlx"
            ),
            downloadURL: "https://github.com/jundot/omlx",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .vllmMLX,
            displayName: "vllm-mlx",
            tier: .tier1,
            summary: "High-throughput vLLM-inspired serving engine built natively on Apple MLX with OpenAI APIs.",
            supportedFormats: [.mlx, .safetensors],
            installMethod: .uvTool("vllm-mlx"),
            downloadURL: "https://github.com/waybarrios/vllm-mlx",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .rapidMLX,
            displayName: "Rapid-MLX",
            tier: .tier1,
            summary: "Fast Apple Silicon MLX inference server with OpenAI & Anthropic APIs, built for local coding agents.",
            supportedFormats: [.mlx],
            installMethod: .homebrewTapFormula(
                tap: "raullenchai/rapid-mlx",
                tapURL: nil,
                formula: "rapid-mlx"
            ),
            downloadURL: "https://github.com/raullenchai/Rapid-MLX",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .swama,
            displayName: "Swama",
            tier: .tier1,
            summary: "Swift-native macOS MLX runtime & menu bar daemon with OpenAI-compatible local endpoints.",
            supportedFormats: [.mlx],
            installMethod: .homebrewCask("swama"),
            downloadURL: "https://github.com/Trans-N-ai/Swama",
            requiresManualStep: false
        ),

        // MARK: - Tier 2
        EngineInstallSpec(
            engineID: .jan,
            displayName: "Jan",
            tier: .tier2,
            summary: "Open-source offline AI desktop workspace with local GGUF inference and OpenAI-compatible server.",
            supportedFormats: [.gguf],
            installMethod: .homebrewCask("jan"),
            downloadURL: "https://jan.ai",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .appleFoundationModels,
            displayName: "Apple Foundation Models",
            tier: .tier2,
            summary: "Built-in on-device Apple Intelligence language model provided directly by macOS 26+.",
            supportedFormats: [.appleFoundation],
            installMethod: .builtInMacOS,
            downloadURL: "https://developer.apple.com/documentation/foundationmodels",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .huggingFaceCache,
            displayName: "Hugging Face Cache",
            tier: .tier2,
            summary: "Initializes ~/.cache/huggingface/hub and installs the Hugging Face CLI (`hf`) so Switchboard indexes downloaded models.",
            supportedFormats: [.gguf, .mlx, .safetensors],
            installMethod: .shellSetup(
                command: "mkdir -p \"$HOME/.cache/huggingface/hub\" && (command -v hf >/dev/null 2>&1 || command -v huggingface-cli >/dev/null 2>&1 || uv tool install huggingface_hub)",
                description: "Creates ~/.cache/huggingface/hub and installs huggingface_hub CLI via uv if missing."
            ),
            downloadURL: "https://huggingface.co/docs/huggingface_hub",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .exo,
            displayName: "Exo Cluster",
            tier: .tier2,
            summary: "Run large models distributed across multiple Macs over Thunderbolt / LAN with automatic peer discovery.",
            supportedFormats: [.mlx, .safetensors],
            installMethod: .manualDownload(
                url: "https://github.com/exo-explore/exo",
                instructions: "Clone Exo from GitHub and run with uv: git clone https://github.com/exo-explore/exo && cd exo && uv run exo"
            ),
            commandPreview: "git clone https://github.com/exo-explore/exo && cd exo && uv run exo",
            downloadURL: "https://github.com/exo-explore/exo",
            requiresManualStep: true
        ),

        // MARK: - Tier 3
        EngineInstallSpec(
            engineID: .drawThings,
            displayName: "Draw Things",
            tier: .tier3,
            summary: "Native macOS Apple Silicon image & video generation studio powered by Core ML and Metal.",
            supportedFormats: [.coreML, .safetensors],
            installMethod: .manualDownload(
                url: "https://drawthings.ai",
                instructions: "Install Draw Things for macOS from the Mac App Store or download via drawthings.ai."
            ),
            downloadURL: "https://drawthings.ai",
            requiresManualStep: true
        ),
        EngineInstallSpec(
            engineID: .comfyUI,
            displayName: "ComfyUI",
            tier: .tier3,
            summary: "Node-based local image, video, and audio diffusion studio (Comfy Desktop for macOS).",
            supportedFormats: [.safetensors, .gguf],
            installMethod: .homebrewCask("comfyui"),
            downloadURL: "https://www.comfy.org",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .whisperCpp,
            displayName: "whisper.cpp",
            tier: .tier3,
            summary: "Fast local speech-to-text transcription accelerated by Apple Silicon Metal & Core ML.",
            supportedFormats: [.binary, .gguf],
            installMethod: .homebrewFormula("whisper-cpp"),
            downloadURL: "https://github.com/ggml-org/whisper.cpp",
            requiresManualStep: false
        ),
        EngineInstallSpec(
            engineID: .localTTS,
            displayName: "Local TTS",
            tier: .tier3,
            summary: "On-device neural text-to-speech via `kokoro-tts` CLI (Kokoro ONNX voices running locally).",
            supportedFormats: [.binary, .safetensors],
            installMethod: .uvTool("kokoro-tts"),
            downloadURL: "https://github.com/thewh1teagle/kokoro-onnx",
            requiresManualStep: false
        ),
    ]

    public static func spec(for engineID: EngineID) -> EngineInstallSpec? {
        allSpecs.first { $0.engineID == engineID }
    }
}

/// Pure diagnostic parser turning installer stdout/stderr into actionable user-facing summaries.
public enum EngineInstallErrorParser: Sendable {
    /// Extracts a concise, actionable failure reason from installer stdout/stderr,
    /// explicitly surfacing Homebrew Tap Trust blocks instead of trailing help URLs.
    public static func extractFailureSummary(stdout: String, stderr: String, exitCode: Int32) -> String {
        let primary = stderr.isEmpty ? stdout : stderr
        let combined = [stderr, stdout].filter { !$0.isEmpty }.joined(separator: "\n")
        let combinedLower = combined.lowercased()

        let lines = primary
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let explicitError = lines.last { line in
            let lower = line.lowercased()
            return lower.hasPrefix("error:") || lower.hasPrefix("fatal:")
        }

        let isTapTrustWarning = combinedLower.contains("tap trust is required")
            || combinedLower.contains("taps are not trusted")
            || combinedLower.contains("because it is not trusted")
            || combinedLower.contains("docs.brew.sh/tap-trust")

        if isTapTrustWarning {
            if let explicitError {
                return "\(explicitError) (Homebrew Tap Trust required — trust the specific formula with `brew trust --formula <user>/<tap>/<formula>`)"
            }
            return "Homebrew Tap Trust blocked this install — trust the specific formula with `brew trust --formula <user>/<tap>/<formula>` and retry."
        }

        if let explicitError {
            return explicitError
        }

        return lines.last ?? "Installer exited with status \(exitCode)"
    }
}
