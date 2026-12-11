import Foundation

/// Typed domain errors shared across all Switchboard modules and XPC boundaries.
public enum SwitchboardError: Error, LocalizedError, Sendable, Codable, Equatable {
    case engineNotInstalled(EngineID)
    case engineNotRunning(EngineID)
    case engineAlreadyRunning(EngineID)
    case engineBusyCannotMutateFiles(EngineID)
    case observedEngineControlDenied(EngineID)
    case unsupportedOperation(engineID: EngineID, operation: String)
    case modelNotFound(String)
    case nonCloneableModel(path: String, reason: String)
    case lastCopyProtectionTriggered(sha256: String, path: String)
    case protectedPathViolation(path: String, reason: String)
    case insufficientMemory(requiredBytes: UInt64, availableBytes: UInt64, reason: String)
    case routerAuthRequired
    case routerNotRunning
    case invalidConfiguration(String)
    case commandFailed(executable: String, exitCode: Int32, stderr: String)
    case ipcConnectionFailed(String)
    case ipcEncodingFailed(String)
    case databaseError(String)
    case undoFailed(batchID: String, reason: String)
    case upstreamError(engineID: EngineID, statusCode: Int?, message: String)
    case internalError(String)

    public var errorDescription: String? {
        switch self {
        case .engineNotInstalled(let id):
            return "Engine '\(id.rawValue)' is not installed."
        case .engineNotRunning(let id):
            return "Engine '\(id.rawValue)' is not running."
        case .engineAlreadyRunning(let id):
            return "Engine '\(id.rawValue)' is already running."
        case .engineBusyCannotMutateFiles(let id):
            return "Cannot modify files for '\(id.rawValue)' while the engine is running. Stop it first."
        case .observedEngineControlDenied(let id):
            return "Engine '\(id.rawValue)' is observed (externally managed). Enable opt-in control in Settings before stopping or modifying it."
        case .unsupportedOperation(let id, let op):
            return "Engine '\(id.rawValue)' does not support '\(op)'."
        case .modelNotFound(let model):
            return "Model '\(model)' was not found."
        case .nonCloneableModel(let path, let reason):
            return "Model at '\(path)' cannot be zero-copy cloned: \(reason)"
        case .lastCopyProtectionTriggered(let sha, let path):
            return "Safety invariant blocked deletion of '\(path)': it is the last remaining copy of SHA-256 \(sha.prefix(12))."
        case .protectedPathViolation(let path, let reason):
            return "Safety invariant blocked mutation of protected path '\(path)': \(reason)"
        case .insufficientMemory(let required, let available, let reason):
            return "Insufficient unified memory (need \(required / 1_048_576) MiB, available \(available / 1_048_576) MiB): \(reason)"
        case .routerAuthRequired:
            return "Authentication required: valid API key missing or revoked."
        case .routerNotRunning:
            return "SmartRouter HTTP server is not running."
        case .invalidConfiguration(let detail):
            return "Invalid configuration: \(detail)"
        case .commandFailed(let executable, let code, let stderr):
            return "Command '\(executable)' failed with exit code \(code): \(stderr)"
        case .ipcConnectionFailed(let detail):
            return "Helper XPC connection failed: \(detail)"
        case .ipcEncodingFailed(let detail):
            return "IPC serialization error: \(detail)"
        case .databaseError(let detail):
            return "Database error: \(detail)"
        case .undoFailed(let batchID, let reason):
            return "Undo failed for batch \(batchID): \(reason)"
        case .upstreamError(let id, let status, let message):
            let codeStr = status.map { "HTTP \($0)" } ?? "error"
            return "Upstream '\(id.rawValue)' (\(codeStr)): \(message)"
        case .internalError(let detail):
            return "Internal error: \(detail)"
        }
    }
}
