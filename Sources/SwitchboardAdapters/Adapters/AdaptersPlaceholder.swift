import Foundation
import SwitchboardCore

/// Scaffold placeholder for the `adapters` worker.
/// Implement concrete `EngineAdapter` types in `Sources/SwitchboardAdapters/Adapters/`:
/// - Tier 1: OllamaAdapter, LMStudioAdapter, StrataAdapter, LlamaCppAdapter (standalone + Hermes observer), MLXFamilyAdapters
/// - Tier 2: JanAdapter, AppleFoundationModelsAdapter, HuggingFaceCacheAdapter, ExoAdapter
/// - Tier 3 (feature-flagged): DrawThingsAdapter, ComfyUIAdapter, WhisperCppAdapter, LocalTTSAdapter
public enum SwitchboardAdaptersFactory: Sendable {
    public static func makeDefaultRegistry(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner()
    ) -> EngineRegistry {
        _ = commandRunner
        return EngineRegistry()
    }
}
