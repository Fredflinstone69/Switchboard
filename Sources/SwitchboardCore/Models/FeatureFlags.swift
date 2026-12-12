import Foundation

/// Feature flags gating Tier 3 non-LLM adapters (OFF by default in v1).
public struct Tier3FeatureFlags: Codable, Sendable, Hashable {
    public var enableDrawThings: Bool
    public var enableComfyUI: Bool
    public var enableWhisperCpp: Bool
    public var enableLocalTTS: Bool

    public init(
        enableDrawThings: Bool = false,
        enableComfyUI: Bool = false,
        enableWhisperCpp: Bool = false,
        enableLocalTTS: Bool = false
    ) {
        self.enableDrawThings = enableDrawThings
        self.enableComfyUI = enableComfyUI
        self.enableWhisperCpp = enableWhisperCpp
        self.enableLocalTTS = enableLocalTTS
    }

    public var anyEnabled: Bool {
        enableDrawThings || enableComfyUI || enableWhisperCpp || enableLocalTTS
    }

    public func isEnabled(for engineID: EngineID) -> Bool {
        switch engineID {
        case .drawThings: return enableDrawThings
        case .comfyUI: return enableComfyUI
        case .whisperCpp: return enableWhisperCpp
        case .localTTS: return enableLocalTTS
        default: return true
        }
    }

    @discardableResult
    public mutating func enable(for engineID: EngineID) -> Bool {
        switch engineID {
        case .drawThings:
            guard !enableDrawThings else { return false }
            enableDrawThings = true
            return true
        case .comfyUI:
            guard !enableComfyUI else { return false }
            enableComfyUI = true
            return true
        case .whisperCpp:
            guard !enableWhisperCpp else { return false }
            enableWhisperCpp = true
            return true
        case .localTTS:
            guard !enableLocalTTS else { return false }
            enableLocalTTS = true
            return true
        default:
            return false
        }
    }
}

/// Global persisted Switchboard application preferences.
public struct AppSettings: Codable, Sendable, Hashable {
    public var launchHelperAtLogin: Bool
    public var showMenuBarExtra: Bool
    public var refreshIntervalSeconds: Double
    public var tier3Flags: Tier3FeatureFlags

    public init(
        launchHelperAtLogin: Bool = true,
        showMenuBarExtra: Bool = true,
        refreshIntervalSeconds: Double = 3.0,
        tier3Flags: Tier3FeatureFlags = Tier3FeatureFlags()
    ) {
        self.launchHelperAtLogin = launchHelperAtLogin
        self.showMenuBarExtra = showMenuBarExtra
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.tier3Flags = tier3Flags
    }
}
