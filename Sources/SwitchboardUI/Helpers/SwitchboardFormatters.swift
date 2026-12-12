import AppKit
import Foundation
import SwitchboardCore
import SwiftUI

/// Pure formatting, presentation, and snippet-generation utilities for `SwitchboardUI`.
public enum SwitchboardFormatters {
    // MARK: - Byte Formatting

    /// Formats byte counts cleanly using binary GiB/MiB/KiB units (e.g. "14.2 GB", "512 MB").
    public static func formatBytes(_ bytes: UInt64, decimals: Int = 1) -> String {
        let gib: Double = 1_073_741_824.0
        let mib: Double = 1_048_576.0
        let kib: Double = 1_024.0
        let value = Double(bytes)

        if value >= gib {
            return String(format: "%.\(decimals)f GB", value / gib)
        } else if value >= mib {
            let formatted = value >= 100 * mib
                ? String(format: "%.0f MB", value / mib)
                : String(format: "%.\(decimals)f MB", value / mib)
            return formatted
        } else if value >= kib {
            return String(format: "%.0f KB", value / kib)
        } else {
            return "\(bytes) B"
        }
    }

    /// Formats a byte count as gigabytes with 1 decimal (e.g. "24.5 GB").
    public static func formatGigabytes(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.1f GB", gb)
    }

    // MARK: - Performance & Context Formatting

    /// Formats tokens per second (e.g. "64.2 tok/s").
    public static func formatTokensPerSecond(_ tps: Double?) -> String {
        guard let tps, tps.isFinite, tps >= 0 else { return "—" }
        if tps >= 100 {
            return String(format: "%.0f tok/s", tps)
        }
        return String(format: "%.1f tok/s", tps)
    }

    /// Formats context window sizes concisely (e.g. "8K", "32K", "128K", "4,096").
    public static func formatContextLength(_ tokens: Int?) -> String {
        guard let tokens, tokens > 0 else { return "—" }
        if tokens >= 1_024 && tokens % 1_024 == 0 {
            return "\(tokens / 1_024)K"
        }
        if tokens >= 1_000 && tokens % 1_000 == 0 {
            return "\(tokens / 1_000)k"
        }
        return "\(tokens)"
    }

    /// Formats parameter counts in billions (e.g. "7B", "32.5B", "0.5B").
    public static func formatParameterCount(_ billions: Double?) -> String {
        guard let billions, billions > 0 else { return "—" }
        if abs(billions.rounded() - billions) < 0.05 {
            return String(format: "%.0fB", billions)
        }
        return String(format: "%.1fB", billions)
    }

    /// Formats elapsed durations or idle timeouts (e.g. "15m", "1h 20m", "45s").
    public static func formatDuration(seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60

        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        } else if minutes > 0 {
            return "\(minutes)m"
        } else {
            return "\(secs)s"
        }
    }

    /// Formats a latency value in milliseconds (e.g. "42 ms", "1.35 s").
    public static func formatLatencyMs(_ ms: Double) -> String {
        if ms >= 1000 {
            return String(format: "%.2f s", ms / 1000.0)
        }
        return String(format: "%.0f ms", ms)
    }

    // MARK: - Memory Pressure & Thermal Presentation

    public static func pressureLabel(_ level: MemoryPressureLevel) -> String {
        switch level {
        case .nominal: return "Nominal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }

    public static func pressureColor(_ level: MemoryPressureLevel) -> Color {
        switch level {
        case .nominal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    public static func thermalLabel(_ level: ThermalLevel) -> String {
        switch level {
        case .nominal: return "Cool"
        case .fair: return "Warm"
        case .serious: return "Hot"
        case .critical: return "Throttling"
        }
    }

    public static func thermalColor(_ level: ThermalLevel) -> Color {
        switch level {
        case .nominal: return .green
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        }
    }

    /// Estimated SoC thermal band description when direct SMC sensor read isn't available without sudo.
    public static func thermalApproximateTemp(_ level: ThermalLevel) -> String {
        switch level {
        case .nominal: return "Cool (~40–55°C)"
        case .fair: return "Warm (~55–72°C)"
        case .serious: return "Hot (~72–88°C)"
        case .critical: return "Critical (>88°C)"
        }
    }

    // MARK: - Engine Status Presentation

    /// Formats an engine endpoint cleanly without locale thousands separators on port numbers,
    /// and labels in-process engines such as Apple Foundation Models (`port == 0`) as `In-Process (macOS)`.
    public static func formatEngineEndpoint(_ endpoint: EngineEndpoint?, engineID: EngineID) -> String? {
        guard let endpoint else { return nil }
        if endpoint.port == 0 || engineID == .appleFoundationModels {
            return "In-Process (macOS)"
        }
        return "\(endpoint.host):\(String(endpoint.port))"
    }

    /// Formats a compact port badge for menu bar rows without locale thousands separators.
    public static func formatEndpointPortBadge(_ endpoint: EngineEndpoint?, engineID: EngineID) -> String? {
        guard let endpoint else { return nil }
        if endpoint.port == 0 || engineID == .appleFoundationModels {
            return "In-Process (macOS)"
        }
        return ":\(String(endpoint.port))"
    }

    public static func engineStateLabel(_ status: EngineStatus) -> String {
        switch status.state {
        case .running:
            return status.apiServing ? "Running + Serving" : "Running"
        case .daemonOnly:
            return "Daemon Only (API Off)"
        case .starting:
            return "Starting…"
        case .stopped:
            return status.installed ? "Installed (Stopped)" : "Stopped"
        case .notInstalled:
            return "Not Installed"
        case .degraded:
            return "Degraded"
        case .error:
            return "Error"
        }
    }

    public static func engineStateColor(_ status: EngineStatus) -> Color {
        switch status.state {
        case .running:
            return status.apiServing ? .green : .mint
        case .daemonOnly:
            return .orange
        case .starting:
            return .yellow
        case .degraded:
            return .orange
        case .error:
            return .red
        case .stopped:
            return status.installed ? .yellow : .secondary
        case .notInstalled:
            return .secondary
        }
    }

    public static func formatBadgeTitle(_ format: ModelFormat) -> String {
        switch format {
        case .gguf: return "GGUF"
        case .mlx: return "MLX"
        case .safetensors: return "Safetensors"
        case .ollamaTensor: return "Ollama MLX"
        case .strataPack: return "Strata"
        case .coreML: return "Core ML"
        case .appleFoundation: return "Apple FM"
        case .binary: return "Binary"
        case .unknown: return "Unknown"
        }
    }

    public static func formatBadgeColor(_ format: ModelFormat) -> Color {
        switch format {
        case .gguf: return .blue
        case .mlx: return .purple
        case .safetensors: return .indigo
        case .ollamaTensor: return .teal
        case .strataPack: return .cyan
        case .coreML: return .mint
        case .appleFoundation: return .pink
        case .binary, .unknown: return .secondary
        }
    }

    public static func fitRatingLabel(_ rating: FitRating) -> String {
        switch rating {
        case .excellent: return "Excellent Fit"
        case .good: return "Good Fit"
        case .tight: return "Tight Fit"
        case .tooLarge: return "Too Large"
        }
    }

    public static func fitRatingColor(_ rating: FitRating) -> Color {
        switch rating {
        case .excellent: return .green
        case .good: return .blue
        case .tight: return .orange
        case .tooLarge: return .red
        }
    }

    // MARK: - Model Metadata & Compatibility Inference

    /// Infers a clean model family label (e.g. "Qwen", "Llama", "Gemma", "DeepSeek") from display name or metadata.
    public static func inferModelFamily(name: String, metadataJSON: String? = nil) -> String {
        let haystack = "\(name) \(metadataJSON ?? "")".lowercased()
        let families: [(keyword: String, label: String)] = [
            ("qwen", "Qwen"),
            ("llama", "Llama"),
            ("deepseek", "DeepSeek"),
            ("gemma", "Gemma"),
            ("mistral", "Mistral"),
            ("mixtral", "Mixtral"),
            ("phi", "Phi"),
            ("codestral", "Codestral"),
            ("command-r", "Command R"),
            ("granite", "Granite"),
            ("smollm", "SmolLM"),
            ("nomic", "Nomic"),
            ("bge", "BGE"),
            ("whisper", "Whisper"),
            ("flux", "FLUX"),
            ("apple", "Apple FM"),
        ]
        for entry in families where haystack.contains(entry.keyword) {
            return entry.label
        }
        let cleaned = name.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == "-" || $0 == "_" }).first
        return cleaned.map { String($0).capitalized } ?? "Other"
    }

    /// Returns the engines compatible with a given model format for zero-copy sharing or running.
    public static func compatibleEngines(for format: ModelFormat, cloneability: Cloneability) -> [EngineID] {
        switch format {
        case .gguf:
            return [.ollama, .lmStudio, .llamaCpp, .jan]
        case .mlx, .safetensors:
            return [.mlxLM, .oMLX, .vllmMLX, .lmStudio, .strata]
        case .ollamaTensor:
            return [.ollama]
        case .strataPack:
            return [.strata]
        case .appleFoundation:
            return [.appleFoundationModels]
        case .coreML:
            return [.strata]
        case .binary, .unknown:
            return cloneability.isCloneable ? [.llamaCpp] : []
        }
    }

    /// Human-readable display name for an `EngineID`.
    public static func engineDisplayName(_ id: EngineID) -> String {
        switch id {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .strata: return "Strata"
        case .llamaCpp: return "llama.cpp"
        case .llamaCppHermes: return "llama.cpp (Hermes)"
        case .mlxLM: return "mlx-lm"
        case .oMLX: return "oMLX"
        case .vllmMLX: return "vllm-mlx"
        case .rapidMLX: return "Rapid-MLX"
        case .swama: return "Swama"
        case .jan: return "Jan"
        case .appleFoundationModels: return "Apple Foundation Models"
        case .huggingFaceCache: return "Hugging Face Cache"
        case .exo: return "Exo Cluster"
        case .drawThings: return "Draw Things"
        case .comfyUI: return "ComfyUI"
        case .whisperCpp: return "whisper.cpp"
        case .localTTS: return "Local TTS"
        default: return id.rawValue
        }
    }

    // MARK: - SmartRouter Curl Snippet Generation

    /// Generates a copyable OpenAI-compatible `curl` snippet targeting SmartRouter.
    public static func openAICurlSnippet(
        baseURL: String,
        model: String = "coder",
        requireAPIKey: Bool = false,
        apiKeyPlaceholder: String = "sb_live_YOUR_API_KEY"
    ) -> String {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        var lines = [
            "curl \(trimmedBase)/v1/chat/completions \\",
            "  -H \"Content-Type: application/json\" \\",
        ]
        if requireAPIKey {
            lines.append("  -H \"Authorization: Bearer \(apiKeyPlaceholder)\" \\")
        }
        lines.append("  -d '{")
        lines.append("    \"model\": \"\(model)\",")
        lines.append("    \"messages\": [{\"role\": \"user\", \"content\": \"Hello from Switchboard!\"}],")
        lines.append("    \"stream\": true")
        lines.append("  }'")
        return lines.joined(separator: "\n")
    }

    /// Generates a copyable Anthropic Messages API `curl` snippet targeting SmartRouter.
    public static func anthropicCurlSnippet(
        baseURL: String,
        model: String = "coder",
        requireAPIKey: Bool = false,
        apiKeyPlaceholder: String = "sb_live_YOUR_API_KEY"
    ) -> String {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        var lines = [
            "curl \(trimmedBase)/v1/messages \\",
            "  -H \"Content-Type: application/json\" \\",
            "  -H \"anthropic-version: 2023-06-01\" \\",
        ]
        if requireAPIKey {
            lines.append("  -H \"x-api-key: \(apiKeyPlaceholder)\" \\")
        }
        lines.append("  -d '{")
        lines.append("    \"model\": \"\(model)\",")
        lines.append("    \"max_tokens\": 512,")
        lines.append("    \"messages\": [{\"role\": \"user\", \"content\": \"Hello from Switchboard!\"}]")
        lines.append("  }'")
        return lines.joined(separator: "\n")
    }

    // MARK: - Clipboard Helper

    @MainActor
    public static func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
