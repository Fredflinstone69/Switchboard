import Foundation
import SwitchboardCore

/// Factory wiring all Tier 1, Tier 2, and feature-flagged Tier 3 adapters into an `EngineRegistry`.
public enum SwitchboardAdaptersFactory: Sendable {
    public static func makeDefaultRegistry(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        httpClient: any AdapterHTTPClientProtocol = URLSessionAdapterHTTPClient(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        tier3Flags: Tier3FeatureFlags = Tier3FeatureFlags()
    ) -> EngineRegistry {
        var adapters: [any EngineAdapter] = [
            // Tier 1
            OllamaAdapter(
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            LMStudioAdapter(
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            StrataAdapter(
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            LlamaCppAdapter(
                mode: .standalone(),
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            LlamaCppAdapter(
                mode: .hermesObserved,
                allowControlOfObserved: false,
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
        ]

        // Tier 1 MLX Server Family (mlx_lm.server, vllm-mlx, oMLX, Rapid-MLX, Swama)
        adapters.append(contentsOf: MLXServerAdapter.allFamilyAdapters(
            commandRunner: commandRunner,
            httpClient: httpClient,
            homeDirectory: homeDirectory,
            environment: environment
        ))

        // Tier 2
        adapters.append(contentsOf: [
            JanAdapter(
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            AppleFoundationModelsAdapter(),
            HuggingFaceCacheAdapter(
                commandRunner: commandRunner,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            ExoAdapter(
                commandRunner: commandRunner,
                httpClient: httpClient,
                homeDirectory: homeDirectory,
                environment: environment
            ),
        ] as [any EngineAdapter])

        // Tier 3 (feature-flagged stubs, disabled by default in EngineRegistry)
        adapters.append(contentsOf: [
            DrawThingsAdapter(
                commandRunner: commandRunner,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            ComfyUIAdapter(
                commandRunner: commandRunner,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            WhisperCppAdapter(
                commandRunner: commandRunner,
                homeDirectory: homeDirectory,
                environment: environment
            ),
            LocalTTSAdapter(
                commandRunner: commandRunner,
                homeDirectory: homeDirectory,
                environment: environment
            ),
        ] as [any EngineAdapter])

        return EngineRegistry(adapters: adapters, tier3Flags: tier3Flags)
    }
}
