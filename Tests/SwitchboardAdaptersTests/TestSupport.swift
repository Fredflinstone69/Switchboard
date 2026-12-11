import Foundation
@testable import SwitchboardAdapters
@testable import SwitchboardCore

/// Shared fixture loader and deterministic mocks for `SwitchboardAdaptersTests`.
enum AdapterTestFixtures {
    static var fixturesRootURL: URL {
        // Tests/SwitchboardAdaptersTests/TestSupport.swift -> repo root -> Fixtures/
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
    }

    static func loadData(_ relativePath: String) throws -> Data {
        let url = fixturesRootURL.appendingPathComponent(relativePath)
        return try Data(contentsOf: url)
    }

    static func loadString(_ relativePath: String) throws -> String {
        let data = try loadData(relativePath)
        return String(decoding: data, as: UTF8.self)
    }

    static func makeTempDirectory(prefix: String = "switchboard-adapter-test") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Recorded subprocess invocation.
struct RecordedCommand: Sendable, Equatable {
    let executable: String
    let arguments: [String]
}

/// Thread-safe mock `CommandRunnerProtocol` for deterministic unit tests.
final class MockCommandRunner: CommandRunnerProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (_ executable: String, _ arguments: [String]) -> CommandOutput

    private let lock = NSLock()
    private var _recorded: [RecordedCommand] = []
    private let handler: Handler

    init(handler: @escaping Handler = { _, _ in CommandOutput(exitCode: 1, stdout: "", stderr: "unhandled") }) {
        self.handler = handler
    }

    var recordedCommands: [RecordedCommand] {
        lock.withLock { _recorded }
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        currentDirectory: String?,
        timeoutSeconds: Double?
    ) async throws -> CommandOutput {
        lock.withLock {
            _recorded.append(RecordedCommand(executable: executable, arguments: arguments))
        }
        return handler(executable, arguments)
    }
}

/// Recorded HTTP request.
struct RecordedHTTPRequest: Sendable, Equatable {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data?
}

/// Thread-safe mock `AdapterHTTPClientProtocol` for deterministic fixture-backed HTTP tests.
final class MockHTTPClient: AdapterHTTPClientProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (_ method: String, _ url: URL, _ headers: [String: String], _ body: Data?) throws -> AdapterHTTPResponse

    private let lock = NSLock()
    private var _recorded: [RecordedHTTPRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler = { _, _, _, _ in AdapterHTTPResponse(statusCode: 404) }) {
        self.handler = handler
    }

    var recordedRequests: [RecordedHTTPRequest] {
        lock.withLock { _recorded }
    }

    func send(
        method: String,
        url: URL,
        headers: [String: String],
        body: Data?,
        timeoutSeconds: Double
    ) async throws -> AdapterHTTPResponse {
        lock.withLock {
            _recorded.append(RecordedHTTPRequest(method: method, url: url, headers: headers, body: body))
        }
        return try handler(method, url, headers, body)
    }
}

/// Thread-safe recorder for background daemon spawn calls.
final class SpawnRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _spawns: [RecordedCommand] = []

    var spawns: [RecordedCommand] {
        lock.withLock { _spawns }
    }

    func record(executable: String, arguments: [String]) {
        lock.withLock {
            _spawns.append(RecordedCommand(executable: executable, arguments: arguments))
        }
    }
}
