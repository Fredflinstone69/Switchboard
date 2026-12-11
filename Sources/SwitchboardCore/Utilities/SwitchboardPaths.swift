import Foundation

/// Canonical constants and runtime path resolution for Switchboard.
/// Note: Engine-specific paths are ALWAYS discovered at runtime by adapters/scanners;
/// this type only defines Switchboard's own Application Support layout and XPC identifiers.
public enum SwitchboardConstants: Sendable {
    public static let appBundleIdentifier = "com.switchboard.app"
    public static let helperBundleIdentifier = "com.switchboard.helper"
    public static let helperLaunchAgentPlistName = "com.switchboard.helper.plist"
    public static let helperMachServiceName = "com.switchboard.helper"
    public static let defaultRouterHost = "127.0.0.1"
    public static let defaultRouterPort: UInt16 = 4000
    public static let databaseFileName = "switchboard.sqlite"
}

public struct SwitchboardPaths: Sendable {
    public let applicationSupportDirectory: URL
    public let databaseURL: URL
    public let backupsDirectory: URL
    public let logsDirectory: URL

    public init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
        self.databaseURL = applicationSupportDirectory.appendingPathComponent(SwitchboardConstants.databaseFileName)
        self.backupsDirectory = applicationSupportDirectory.appendingPathComponent("UndoBackups", isDirectory: true)
        self.logsDirectory = applicationSupportDirectory.appendingPathComponent("Logs", isDirectory: true)
    }

    public static func live(fileManager: FileManager = .default) -> SwitchboardPaths {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return SwitchboardPaths(applicationSupportDirectory: base.appendingPathComponent("Switchboard", isDirectory: true))
    }

    public func ensureDirectoriesExist(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: applicationSupportDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
    }
}
