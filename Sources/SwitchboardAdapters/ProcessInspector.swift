import Foundation
import SwitchboardCore

/// Snapshot of a running OS process parsed from `ps`.
public struct InspectedProcess: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let ppid: Int32
    /// Resident set size in bytes (converted from `ps` KiB).
    public let rssBytes: UInt64
    public let commandLine: String

    public init(pid: Int32, ppid: Int32, rssBytes: UInt64, commandLine: String) {
        self.pid = pid
        self.ppid = ppid
        self.rssBytes = rssBytes
        self.commandLine = commandLine
    }

    /// Lowercased executable basename extracted from the first argument of `commandLine`.
    public var executableName: String {
        let firstToken = commandLine.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return URL(fileURLWithPath: firstToken).lastPathComponent.lowercased()
    }
}

/// Snapshot of a listening TCP socket parsed from `lsof -nP -iTCP -sTCP:LISTEN -F pcn`.
public struct ListeningSocket: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let command: String
    public let host: String
    public let port: Int

    public init(pid: Int32, command: String, host: String, port: Int) {
        self.pid = pid
        self.command = command
        self.host = host
        self.port = port
    }

    /// Normalized loopback-connectable host (`127.0.0.1` for wildcards `*`, `0.0.0.0`, `::`).
    public var connectableHost: String {
        switch host {
        case "*", "0.0.0.0", "::", "[::]", "":
            return "127.0.0.1"
        case "::1", "[::1]":
            return "127.0.0.1"
        default:
            return host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        }
    }
}

/// Runtime process, port, binary, and filesystem inspector used by all adapters.
/// Never hard-codes engine ports or paths: defaults are fallbacks only.
public struct ProcessInspector: Sendable {
    public let commandRunner: any CommandRunnerProtocol
    public let homeDirectory: String
    public let environment: [String: String]
    public let applicationsDirectories: [String]

    public init(
        commandRunner: any CommandRunnerProtocol = SystemCommandRunner(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationsDirectories: [String]? = nil
    ) {
        self.commandRunner = commandRunner
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.applicationsDirectories = applicationsDirectories ?? [
            "/Applications",
            (homeDirectory as NSString).appendingPathComponent("Applications"),
        ]
    }

    /// Expands a leading `~` using this inspector's configured `homeDirectory`.
    public func expandPath(_ path: String) -> String {
        if path == "~" {
            return homeDirectory
        }
        if path.hasPrefix("~/") {
            return (homeDirectory as NSString).appendingPathComponent(String(path.dropFirst(2)))
        }
        return path
    }

    /// Reads an environment variable from this inspector's environment snapshot.
    public func env(_ key: String) -> String? {
        guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    // MARK: - Process & Socket Inspection

    /// Lists currently running processes using `/bin/ps`.
    public func listProcesses() async -> [InspectedProcess] {
        guard let output = try? await commandRunner.run(
            executable: "/bin/ps",
            arguments: ["-axo", "pid=,ppid=,rss=,command="],
            environment: nil,
            currentDirectory: nil,
            timeoutSeconds: 5
        ), output.succeeded else {
            return []
        }
        return Self.parsePSOutput(output.stdout)
    }

    /// Lists currently listening TCP sockets using `/usr/sbin/lsof`.
    public func listListeningSockets() async -> [ListeningSocket] {
        guard let output = try? await commandRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"],
            environment: nil,
            currentDirectory: nil,
            timeoutSeconds: 5
        ), !output.stdout.isEmpty else {
            return []
        }
        return Self.parseLSOFOutput(output.stdout)
    }

    /// Returns listening sockets owned by any of the given PIDs.
    public func listeningSockets(forPIDs pids: Set<Int32>) async -> [ListeningSocket] {
        guard !pids.isEmpty else { return [] }
        return await listListeningSockets().filter { pids.contains($0.pid) }
    }

    /// Checks whether a specific PID is currently alive via `/bin/ps`.
    public func isProcessAlive(pid: Int32) async -> Bool {
        guard pid > 0 else { return false }
        guard let output = try? await commandRunner.run(
            executable: "/bin/ps",
            arguments: ["-p", String(pid), "-o", "pid="],
            environment: nil,
            currentDirectory: nil,
            timeoutSeconds: 3
        ) else {
            return false
        }
        return output.succeeded && !output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Sends SIGTERM (or SIGKILL when `force == true`) to a process via `/bin/kill`.
    public func terminateProcess(pid: Int32, force: Bool = false) async throws {
        guard pid > 0 else { return }
        let signal = force ? "-KILL" : "-TERM"
        let output = try await commandRunner.run(
            executable: "/bin/kill",
            arguments: [signal, String(pid)],
            environment: nil,
            currentDirectory: nil,
            timeoutSeconds: 5
        )
        if !output.succeeded && !output.stderr.lowercased().contains("no such process") {
            throw SwitchboardError.commandFailed(
                executable: "/bin/kill",
                exitCode: output.exitCode,
                stderr: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    // MARK: - Binary & App Bundle Resolution

    /// Locates an executable binary dynamically via `PATH`, optional extra search paths, and `/usr/bin/which`.
    public func findExecutable(named names: [String], extraSearchDirectories: [String] = []) async -> String? {
        let fm = FileManager.default
        var searchDirs: [String] = []

        if let pathEnv = environment["PATH"] {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
        }
        searchDirs.append(contentsOf: extraSearchDirectories.map { expandPath($0) })
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            expandPath("~/.local/bin"),
            expandPath("~/.lmstudio/bin"),
            "/usr/bin",
        ])

        var seen = Set<String>()
        for dir in searchDirs where !dir.isEmpty {
            let cleanDir = (dir as NSString).standardizingPath
            guard seen.insert(cleanDir).inserted else { continue }
            for name in names {
                let candidate = (cleanDir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        for name in names {
            if let output = try? await commandRunner.run(
                executable: "/usr/bin/which",
                arguments: [name],
                environment: environment,
                currentDirectory: nil,
                timeoutSeconds: 3
            ), output.succeeded {
                let resolved = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty {
                    return resolved
                }
            }
        }

        return nil
    }

    /// Finds an installed `.app` bundle across `/Applications` and `~/Applications` (or configured `applicationsDirectories`).
    public func findAppBundle(named bundleName: String, additionalPaths: [String] = []) -> String? {
        let fm = FileManager.default
        let normalizedName = bundleName.hasSuffix(".app") ? bundleName : "\(bundleName).app"
        let candidates = additionalPaths.map { expandPath($0) }
            + applicationsDirectories.map { (expandPath($0) as NSString).appendingPathComponent(normalizedName) }
        for path in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return path
            }
        }
        return nil
    }

    /// Reads `CFBundleShortVersionString` (or `CFBundleVersion`) from an `.app` bundle's `Info.plist`.
    public func appBundleVersion(at appBundlePath: String) -> String? {
        let plistPath = (appBundlePath as NSString).appendingPathComponent("Contents/Info.plist")
        guard let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        if let short = plist["CFBundleShortVersionString"] as? String, !short.isEmpty {
            return short
        }
        if let build = plist["CFBundleVersion"] as? String, !build.isEmpty {
            return build
        }
        return nil
    }

    // MARK: - Pure Parsers (Unit-Testable)

    /// Parses output of `ps -axo pid=,ppid=,rss=,command=`.
    public static func parsePSOutput(_ output: String) -> [InspectedProcess] {
        var results: [InspectedProcess] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 4,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]),
                  let rssKiB = UInt64(parts[2]) else {
                continue
            }
            let command = String(parts[3])
            results.append(InspectedProcess(
                pid: pid,
                ppid: ppid,
                rssBytes: rssKiB * 1024,
                commandLine: command
            ))
        }
        return results
    }

    /// Parses field-mode output of `lsof -nP -iTCP -sTCP:LISTEN -F pcn`.
    public static func parseLSOFOutput(_ output: String) -> [ListeningSocket] {
        var results: [ListeningSocket] = []
        var currentPID: Int32?
        var currentCommand: String = ""

        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let prefix = rawLine.first else { continue }
            let value = String(rawLine.dropFirst())
            switch prefix {
            case "p":
                currentPID = Int32(value)
                currentCommand = ""
            case "c":
                currentCommand = value
            case "n":
                guard let pid = currentPID,
                      let (host, port) = parseHostPort(value) else {
                    continue
                }
                let socket = ListeningSocket(
                    pid: pid,
                    command: currentCommand,
                    host: host,
                    port: port
                )
                if !results.contains(socket) {
                    results.append(socket)
                }
            default:
                continue
            }
        }
        return results
    }

    /// Parses `host:port`, `[::1]:port`, `*:port`, or URL strings like `http://127.0.0.1:11434`.
    public static func parseHostPort(_ raw: String, defaultPort: Int? = nil) -> (host: String, port: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip trailing lsof annotations like " (LISTEN)"
        let cleaned = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? trimmed

        if cleaned.contains("://"), let url = URL(string: cleaned) {
            let host = url.host ?? "127.0.0.1"
            let port = url.port ?? defaultPort ?? (url.scheme == "https" ? 443 : 80)
            return (normalizeHost(host), port)
        }

        // Bracketed IPv6: [::1]:11434 or [::]:11434
        if cleaned.hasPrefix("["), let closeBracket = cleaned.firstIndex(of: "]") {
            let host = String(cleaned[cleaned.index(after: cleaned.startIndex)..<closeBracket])
            let afterBracket = cleaned[cleaned.index(after: closeBracket)...]
            if afterBracket.hasPrefix(":"), let port = Int(afterBracket.dropFirst()) {
                return (normalizeHost(host), port)
            }
            if let defaultPort {
                return (normalizeHost(host), defaultPort)
            }
            return nil
        }

        // Standard host:port (or :port)
        if let lastColon = cleaned.lastIndex(of: ":") {
            let hostPart = String(cleaned[..<lastColon])
            let portPart = String(cleaned[cleaned.index(after: lastColon)...])
            if let port = Int(portPart) {
                return (normalizeHost(hostPart), port)
            }
        }

        if let defaultPort {
            return (normalizeHost(cleaned), defaultPort)
        }
        return nil
    }

    private static func normalizeHost(_ host: String) -> String {
        switch host {
        case "", "*", "0.0.0.0", "::", "[::]":
            return "127.0.0.1"
        case "::1", "[::1]":
            return "127.0.0.1"
        default:
            return host
        }
    }

    /// Parses human-readable parameter count strings such as `"55.5B"`, `"4.5B"`, `"7B"`, `"500M"`.
    public static func parseParameterCountBillions(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !raw.isEmpty else {
            return nil
        }
        if raw.hasSuffix("B"), let val = Double(raw.dropLast()) {
            return val
        }
        if raw.hasSuffix("M"), let val = Double(raw.dropLast()) {
            return val / 1000.0
        }
        if raw.hasSuffix("K"), let val = Double(raw.dropLast()) {
            return val / 1_000_000.0
        }
        return Double(raw)
    }
}
