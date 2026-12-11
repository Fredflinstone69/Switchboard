#if !canImport(Hummingbird)
import Foundation
import Network

// MARK: - Native HTTP/1.1 + SSE Server & Hummingbird-Compatible API Surface (CLT Fallback)
//
// Active ONLY when building directly via Swift 6 CLT without SwiftPM-linked Hummingbird.
// Uses macOS's native `Network.framework` (`NWListener` + `NWConnection`) to provide a real,
// concurrent HTTP/1.1 server with both fixed-length JSON and live chunked SSE (`text/event-stream`)
// streaming on `127.0.0.1:<port>` (or `0.0.0.0:<port>` when LAN is explicitly enabled).

public struct HTTPField: Sendable, Hashable {
    public struct Name: Sendable, Hashable {
        public let rawName: String
        internal let canonical: String

        public init?(_ rawName: String) {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            self.rawName = trimmed
            self.canonical = trimmed.lowercased()
        }

        public static func == (lhs: Name, rhs: Name) -> Bool {
            lhs.canonical == rhs.canonical
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(canonical)
        }

        public static let authorization = Name("Authorization")!
        public static let contentType = Name("Content-Type")!
        public static let cacheControl = Name("Cache-Control")!
        public static let connection = Name("Connection")!
        public static let accept = Name("Accept")!
        public static let contentLength = Name("Content-Length")!
        public static let transferEncoding = Name("Transfer-Encoding")!
    }

    public let name: Name
    public let value: String

    public init(name: Name, value: String) {
        self.name = name
        self.value = value
    }
}

public struct HTTPFields: Sendable, ExpressibleByDictionaryLiteral {
    private var ordered: [HTTPField] = []

    public init() {}

    public init(dictionaryLiteral elements: (HTTPField.Name, String)...) {
        for (k, v) in elements {
            self[k] = v
        }
    }

    public subscript(name: HTTPField.Name) -> String? {
        get {
            ordered.first(where: { $0.name == name })?.value
        }
        set {
            ordered.removeAll(where: { $0.name == name })
            if let newValue {
                ordered.append(HTTPField(name: name, value: newValue))
            }
        }
    }

    public var allFields: [HTTPField] { ordered }
}

public enum HTTPRequestMethod: String, Sendable, Hashable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
    case head = "HEAD"
    case options = "OPTIONS"
    case patch = "PATCH"
}

public enum HTTPResponse {
    public struct Status: Sendable, Hashable, Equatable {
        public let code: Int
        public let reasonPhrase: String

        public init(code: Int, reasonPhrase: String = "") {
            self.code = code
            self.reasonPhrase = reasonPhrase.isEmpty ? Self.defaultReason(for: code) : reasonPhrase
        }

        public static func == (lhs: Status, rhs: Status) -> Bool {
            lhs.code == rhs.code
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(code)
        }

        public static let ok = Status(code: 200, reasonPhrase: "OK")
        public static let created = Status(code: 201, reasonPhrase: "Created")
        public static let noContent = Status(code: 204, reasonPhrase: "No Content")
        public static let badRequest = Status(code: 400, reasonPhrase: "Bad Request")
        public static let unauthorized = Status(code: 401, reasonPhrase: "Unauthorized")
        public static let forbidden = Status(code: 403, reasonPhrase: "Forbidden")
        public static let notFound = Status(code: 404, reasonPhrase: "Not Found")
        public static let methodNotAllowed = Status(code: 405, reasonPhrase: "Method Not Allowed")
        public static let payloadTooLarge = Status(code: 413, reasonPhrase: "Payload Too Large")
        public static let unprocessableContent = Status(code: 422, reasonPhrase: "Unprocessable Content")
        public static let tooManyRequests = Status(code: 429, reasonPhrase: "Too Many Requests")
        public static let internalServerError = Status(code: 500, reasonPhrase: "Internal Server Error")
        public static let badGateway = Status(code: 502, reasonPhrase: "Bad Gateway")
        public static let serviceUnavailable = Status(code: 503, reasonPhrase: "Service Unavailable")
        public static let gatewayTimeout = Status(code: 504, reasonPhrase: "Gateway Timeout")

        private static func defaultReason(for code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 201: return "Created"
            case 204: return "No Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 413: return "Payload Too Large"
            case 429: return "Too Many Requests"
            case 500: return "Internal Server Error"
            case 502: return "Bad Gateway"
            case 503: return "Service Unavailable"
            case 504: return "Gateway Timeout"
            default: return "HTTP \(code)"
            }
        }
    }
}

public struct ByteBuffer: Sendable, Hashable {
    internal var storage: Data

    public init(data: Data = Data()) {
        self.storage = data
    }

    public init(string: String) {
        self.storage = Data(string.utf8)
    }

    public var readableBytes: Int { storage.count }
    public var readableBytesView: Data { storage }

    public mutating func writeBytes(_ data: Data) {
        storage.append(data)
    }

    public mutating func writeBytes(_ bytes: [UInt8]) {
        storage.append(contentsOf: bytes)
    }

    public mutating func writeString(_ string: String) {
        storage.append(Data(string.utf8))
    }
}

public extension String {
    init(buffer: ByteBuffer) {
        self = String(decoding: buffer.storage, as: UTF8.self)
    }
}

public struct ByteBufferAllocator: Sendable {
    public init() {}

    public func buffer(capacity: Int) -> ByteBuffer {
        var data = Data()
        data.reserveCapacity(capacity)
        return ByteBuffer(data: data)
    }
}

public struct RequestBody: Sendable {
    private let data: Data

    public init(data: Data = Data()) {
        self.data = data
    }

    public init(buffer: ByteBuffer) {
        self.data = buffer.storage
    }

    public func collect(upTo maxBytes: Int) async throws -> ByteBuffer {
        guard data.count <= maxBytes else {
            throw NSError(
                domain: "SwitchboardHTTP",
                code: 413,
                userInfo: [NSLocalizedDescriptionKey: "Request body exceeds maximum allowed size (\(maxBytes) bytes)"]
            )
        }
        return ByteBuffer(data: data)
    }
}

public struct Request: Sendable {
    public let method: HTTPRequestMethod
    public let uri: String
    public let headers: HTTPFields
    public let body: RequestBody

    public init(
        method: HTTPRequestMethod = .get,
        uri: String = "/",
        headers: HTTPFields = HTTPFields(),
        body: RequestBody = RequestBody()
    ) {
        self.method = method
        self.uri = uri
        self.headers = headers
        self.body = body
    }
}

public struct ResponseBody: Sendable {
    internal enum Storage: Sendable {
        case buffer(ByteBuffer)
        case stream(AsyncThrowingStream<ByteBuffer, any Error>)
    }

    internal let storage: Storage

    public init(byteBuffer: ByteBuffer) {
        self.storage = .buffer(byteBuffer)
    }

    public init(asyncSequence: AsyncThrowingStream<ByteBuffer, any Error>) {
        self.storage = .stream(asyncSequence)
    }

    internal func collectAll() async throws -> ByteBuffer {
        switch storage {
        case .buffer(let buf):
            return buf
        case .stream(let stream):
            var combined = Data()
            for try await chunk in stream {
                combined.append(chunk.storage)
            }
            return ByteBuffer(data: combined)
        }
    }
}

public struct Response: Sendable {
    public let status: HTTPResponse.Status
    public let headers: HTTPFields
    public let body: ResponseBody

    public init(
        status: HTTPResponse.Status = .ok,
        headers: HTTPFields = HTTPFields(),
        body: ResponseBody = ResponseBody(byteBuffer: ByteBuffer())
    ) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public protocol ResponseGenerator: Sendable {
    func response(from request: Request, context: BasicRequestContext) -> Response
}

extension Response: ResponseGenerator {
    public func response(from request: Request, context: BasicRequestContext) -> Response { self }
}

extension String: ResponseGenerator {
    public func response(from request: Request, context: BasicRequestContext) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "text/plain; charset=utf-8"
        return Response(status: .ok, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(string: self)))
    }
}

public struct BasicRequestContext: Sendable {
    public init() {}
}

public final class Router<Context: Sendable>: @unchecked Sendable {
    public typealias Handler = @Sendable (Request, Context) async throws -> Response

    private struct RouteKey: Hashable {
        let method: HTTPRequestMethod
        let path: String
    }

    private let lock = NSLock()
    private var routes: [RouteKey: Handler] = [:]

    public init(context: Context.Type = Context.self) {}

    public func get<R: ResponseGenerator>(
        _ path: String,
        use handler: @escaping @Sendable (Request, Context) async throws -> R
    ) {
        register(method: .get, path: path, handler: handler)
    }

    public func post<R: ResponseGenerator>(
        _ path: String,
        use handler: @escaping @Sendable (Request, Context) async throws -> R
    ) {
        register(method: .post, path: path, handler: handler)
    }

    public func put<R: ResponseGenerator>(
        _ path: String,
        use handler: @escaping @Sendable (Request, Context) async throws -> R
    ) {
        register(method: .put, path: path, handler: handler)
    }

    public func delete<R: ResponseGenerator>(
        _ path: String,
        use handler: @escaping @Sendable (Request, Context) async throws -> R
    ) {
        register(method: .delete, path: path, handler: handler)
    }

    private func register<R: ResponseGenerator>(
        method: HTTPRequestMethod,
        path: String,
        handler: @escaping @Sendable (Request, Context) async throws -> R
    ) {
        let normalized = Self.normalizePath(path)
        let wrapped: Handler = { req, ctx in
            let generated = try await handler(req, ctx)
            return generated.response(from: req, context: BasicRequestContext())
        }
        lock.lock()
        routes[RouteKey(method: method, path: normalized)] = wrapped
        lock.unlock()
    }

    internal func handle(_ request: Request, context: Context) async -> Response {
        let pathOnly = Self.extractPath(from: request.uri)
        if request.method == .options {
            var headers = HTTPFields()
            headers[HTTPField.Name("Access-Control-Allow-Origin")!] = "*"
            headers[HTTPField.Name("Access-Control-Allow-Methods")!] = "GET, POST, PUT, DELETE, OPTIONS"
            headers[HTTPField.Name("Access-Control-Allow-Headers")!] = "Authorization, Content-Type, x-api-key, anthropic-version"
            return Response(status: .noContent, headers: headers)
        }

        let handler: Handler? = {
            lock.lock()
            defer { lock.unlock() }
            return routes[RouteKey(method: request.method, path: pathOnly)]
        }()

        guard let handler else {
            var headers = HTTPFields()
            headers[.contentType] = "application/json; charset=utf-8"
            let body = #"{"error":{"message":"Route not found","type":"not_found_error","code":404}}"#
            return Response(status: .notFound, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(string: body)))
        }

        do {
            return try await handler(request, context)
        } catch {
            var headers = HTTPFields()
            headers[.contentType] = "application/json; charset=utf-8"
            let escaped = error.localizedDescription.replacingOccurrences(of: "\"", with: "\\\"")
            let body = "{\"error\":{\"message\":\"\(escaped)\",\"type\":\"server_error\",\"code\":500}}"
            return Response(status: .internalServerError, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(string: body)))
        }
    }

    private static func normalizePath(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.hasPrefix("/") { trimmed = "/" + trimmed }
        if trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private static func extractPath(from uri: String) -> String {
        let raw = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri
        return normalizePath(raw)
    }
}

public struct ApplicationConfiguration: Sendable {
    public enum Address: Sendable {
        case hostname(String, port: Int)
    }

    public let address: Address

    public init(address: Address = .hostname("127.0.0.1", port: 8080)) {
        self.address = address
    }
}

/// Real `Network.framework` (`NWListener` + `NWConnection`) HTTP/1.1 & Chunked SSE server.
public struct Application<Context: Sendable>: Sendable {
    public let router: Router<Context>
    public let configuration: ApplicationConfiguration

    public init(
        router: Router<Context>,
        configuration: ApplicationConfiguration = ApplicationConfiguration()
    ) {
        self.router = router
        self.configuration = configuration
    }

    public func runService() async throws where Context == BasicRequestContext {
        let (host, portValue): (String, Int) = {
            switch configuration.address {
            case .hostname(let h, let p): return (h, p)
            }
        }()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: portValue)) else {
            throw NSError(domain: "SwitchboardHTTP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(portValue)"])
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let lowerHost = host.lowercased()
        if lowerHost == "127.0.0.1" || lowerHost == "localhost" {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        } else if lowerHost == "::1" || lowerHost == "[::1]" {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv6(.loopback), port: nwPort)
        } else if lowerHost != "0.0.0.0" && lowerHost != "::" {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        }

        let listener: NWListener
        if lowerHost == "0.0.0.0" || lowerHost == "::" {
            listener = try NWListener(using: params, on: nwPort)
        } else {
            listener = try NWListener(using: params)
        }

        let queue = DispatchQueue(label: "com.switchboard.http.listener", qos: .userInitiated)
        let router = self.router

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let once = OnceFlag()

                listener.stateUpdateHandler = { state in
                    switch state {
                    case .failed(let error):
                        if once.tryMark() {
                            listener.cancel()
                            continuation.resume(throwing: error)
                        }
                    case .cancelled:
                        if once.tryMark() {
                            continuation.resume(returning: ())
                        }
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { connection in
                    Task {
                        await Self.handleConnection(connection, router: router, queue: queue)
                    }
                }

                listener.start(queue: queue)
            }
        } onCancel: {
            listener.cancel()
        }
    }

    private static func handleConnection(
        _ connection: NWConnection,
        router: Router<BasicRequestContext>,
        queue: DispatchQueue
    ) async {
        connection.start(queue: queue)
        defer { connection.cancel() }

        guard let request = await readHTTPRequest(from: connection, maxBodyBytes: 16 * 1024 * 1024) else {
            return
        }

        let response = await router.handle(request, context: BasicRequestContext())
        await writeHTTPResponse(response, to: connection)
    }

    private static func readHTTPRequest(from connection: NWConnection, maxBodyBytes: Int) async -> Request? {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        // 1. Read until end of HTTP headers
        while buffer.range(of: delimiter) == nil {
            guard let chunk = await receiveChunk(from: connection), !chunk.isEmpty else {
                return nil
            }
            buffer.append(chunk)
            if buffer.count > 65536 { return nil }
        }

        guard let headerEndRange = buffer.range(of: delimiter) else { return nil }
        let headerData = buffer[..<headerEndRange.lowerBound]
        var bodyData = Data(buffer[headerEndRange.upperBound...])

        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = HTTPRequestMethod(rawValue: String(parts[0]).uppercased()) ?? .get
        let uri = String(parts[1])

        var headers = HTTPFields()
        var contentLength = 0
        var isChunked = false

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let rawName = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let rawValue = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if let fieldName = HTTPField.Name(rawName) {
                headers[fieldName] = rawValue
                if fieldName == .contentLength, let len = Int(rawValue) {
                    contentLength = max(0, len)
                } else if fieldName == .transferEncoding, rawValue.lowercased().contains("chunked") {
                    isChunked = true
                }
            }
        }

        if isChunked {
            var rawChunked = bodyData
            while rawChunked.range(of: Data("0\r\n\r\n".utf8)) == nil && rawChunked.count < maxBodyBytes {
                guard let more = await receiveChunk(from: connection), !more.isEmpty else { break }
                rawChunked.append(more)
            }
            bodyData = decodeChunkedBody(rawChunked)
        } else if contentLength > 0 {
            let target = min(contentLength, maxBodyBytes + 1)
            while bodyData.count < target {
                guard let more = await receiveChunk(from: connection), !more.isEmpty else { break }
                bodyData.append(more)
            }
            if bodyData.count > contentLength {
                bodyData = Data(bodyData.prefix(contentLength))
            }
        }

        return Request(method: method, uri: uri, headers: headers, body: RequestBody(data: bodyData))
    }

    private static func decodeChunkedBody(_ data: Data) -> Data {
        var result = Data()
        var idx = data.startIndex
        let crlf = Data("\r\n".utf8)
        while idx < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else { break }
            let sizeStr = String(decoding: data[idx..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
            guard let chunkSize = Int(sizeStr, radix: 16), chunkSize > 0 else { break }
            let dataStart = lineEnd.upperBound
            guard let dataEnd = data.index(dataStart, offsetBy: chunkSize, limitedBy: data.endIndex) else { break }
            result.append(data[dataStart..<dataEnd])
            idx = data.index(dataEnd, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return result
    }

    private static func writeHTTPResponse(_ response: Response, to connection: NWConnection) async {
        switch response.body.storage {
        case .buffer(let buf):
            var head = "HTTP/1.1 \(response.status.code) \(response.status.reasonPhrase)\r\n"
            for field in response.headers.allFields {
                if field.name == .contentLength || field.name == .transferEncoding || field.name == .connection { continue }
                head += "\(field.name.rawName): \(field.value)\r\n"
            }
            head += "Content-Length: \(buf.storage.count)\r\n"
            head += "Connection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(buf.storage)
            await sendData(payload, on: connection)

        case .stream(let stream):
            var head = "HTTP/1.1 \(response.status.code) \(response.status.reasonPhrase)\r\n"
            for field in response.headers.allFields {
                if field.name == .contentLength || field.name == .transferEncoding || field.name == .connection { continue }
                head += "\(field.name.rawName): \(field.value)\r\n"
            }
            head += "Transfer-Encoding: chunked\r\n"
            head += "Connection: close\r\n\r\n"
            await sendData(Data(head.utf8), on: connection)

            do {
                for try await chunk in stream {
                    guard !chunk.storage.isEmpty else { continue }
                    let sizeHex = String(chunk.storage.count, radix: 16)
                    var framed = Data("\(sizeHex)\r\n".utf8)
                    framed.append(chunk.storage)
                    framed.append(Data("\r\n".utf8))
                    await sendData(framed, on: connection)
                }
            } catch {
                // Stream terminated early; finish chunked transfer cleanly.
            }
            await sendData(Data("0\r\n\r\n".utf8), on: connection)
        }
    }

    private static func receiveChunk(from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if error != nil {
                    continuation.resume(returning: nil)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func sendData(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    func tryMark() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if marked { return false }
        marked = true
        return true
    }
}

// MARK: - HummingbirdTesting-Compatible In-Process Test Harness

public enum TestingSetup: Sendable {
    case router
}

public struct TestResponse: Sendable {
    public let status: HTTPResponse.Status
    public let headers: HTTPFields
    public let body: ByteBuffer
}

public struct RouterTestClient<Context: Sendable>: Sendable {
    private let router: Router<Context>

    internal init(router: Router<Context>) {
        self.router = router
    }

    public func execute<T>(
        uri: String,
        method: HTTPRequestMethod,
        headers: HTTPFields = HTTPFields(),
        body: ByteBuffer? = nil,
        testCallback: (TestResponse) async throws -> T
    ) async throws -> T where Context == BasicRequestContext {
        let req = Request(
            method: method,
            uri: uri,
            headers: headers,
            body: body.map { RequestBody(buffer: $0) } ?? RequestBody()
        )
        let response = await router.handle(req, context: BasicRequestContext())
        let collected = try await response.body.collectAll()
        let testResp = TestResponse(status: response.status, headers: response.headers, body: collected)
        return try await testCallback(testResp)
    }
}

public extension Application where Context == BasicRequestContext {
    func test<T>(
        _ setup: TestingSetup,
        _ body: (RouterTestClient<Context>) async throws -> T
    ) async throws -> T {
        _ = setup
        return try await body(RouterTestClient(router: router))
    }
}
#endif
