import Foundation
import SwitchboardCore

/// HTTP response returned by `AdapterHTTPClientProtocol`.
public struct AdapterHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public var isSuccess: Bool {
        (200..<300).contains(statusCode)
    }

    public var bodyString: String {
        String(data: body, encoding: .utf8) ?? ""
    }
}

/// Injectable HTTP client protocol so every adapter can be deterministically
/// unit-tested against recorded `Fixtures/` without hitting live network ports.
public protocol AdapterHTTPClientProtocol: Sendable {
    func send(
        method: String,
        url: URL,
        headers: [String: String],
        body: Data?,
        timeoutSeconds: Double
    ) async throws -> AdapterHTTPResponse
}

public extension AdapterHTTPClientProtocol {
    func get(
        url: URL,
        headers: [String: String] = [:],
        timeoutSeconds: Double = 5.0
    ) async throws -> AdapterHTTPResponse {
        try await send(
            method: "GET",
            url: url,
            headers: headers,
            body: nil,
            timeoutSeconds: timeoutSeconds
        )
    }

    func postJSON<T: Encodable>(
        url: URL,
        body: T,
        headers: [String: String] = [:],
        timeoutSeconds: Double = 15.0
    ) async throws -> AdapterHTTPResponse {
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json"
        let encoded = try JSONEncoder().encode(body)
        return try await send(
            method: "POST",
            url: url,
            headers: allHeaders,
            body: encoded,
            timeoutSeconds: timeoutSeconds
        )
    }
}

/// Default `URLSession`-backed HTTP client for local engine communication.
/// Intentionally avoids sending browser `Origin` or `Sec-Fetch-Site` headers
/// (required by Strata's host request guard for native clients).
public final class URLSessionAdapterHTTPClient: AdapterHTTPClientProtocol, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 60
            config.httpShouldSetCookies = false
            config.urlCache = nil
            self.session = URLSession(configuration: config)
        }
    }

    public func send(
        method: String,
        url: URL,
        headers: [String: String],
        body: Data?,
        timeoutSeconds: Double
    ) async throws -> AdapterHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeoutSeconds
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SwitchboardError.internalError("Non-HTTP response from \(url.absoluteString)")
        }

        var responseHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            responseHeaders[String(describing: k).lowercased()] = String(describing: v)
        }

        return AdapterHTTPResponse(
            statusCode: http.statusCode,
            headers: responseHeaders,
            body: data
        )
    }
}
