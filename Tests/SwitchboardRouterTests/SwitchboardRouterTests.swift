import Foundation
import Hummingbird
import HummingbirdTesting
import Testing
@testable import SwitchboardCore
@testable import SwitchboardRouter

@Suite("SwitchboardRouter Scaffold Tests")
struct SwitchboardRouterTests {
    @Test("Health endpoint responds 200 OK via HummingbirdTesting")
    func healthEndpoint() async throws {
        let router = SmartRouterServer.buildHealthOnlyRouter()
        let app = Application(router: router)
        try await app.test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                let body = String(buffer: response.body)
                #expect(body.contains("switchboard-router"))
            }
        }
    }
}
