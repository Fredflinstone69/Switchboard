import Foundation
import Testing
@testable import SwitchboardCore
@testable import SwitchboardUI

private struct MockIPCTransport: SwitchboardIPCTransport {
    func ping() async throws -> HelperPingResponse {
        HelperPingResponse(helperVersion: "0.1.0", pid: 123, uptimeSeconds: 10)
    }

    func fetchSnapshot() async throws -> DashboardSnapshot {
        DashboardSnapshot(
            hardware: HardwareProfile(
                chipName: "Apple M1 Pro",
                totalMemoryBytes: 32 * 1_073_741_824,
                recommendedMaxWorkingSetBytes: 24 * 1_073_741_824,
                cpuPerformanceCores: 8,
                cpuEfficiencyCores: 2,
                macOSVersion: "27.2.1",
                supportsFoundationModels: true
            ),
            systemMetrics: SystemMetrics(
                totalMemoryBytes: 32 * 1_073_741_824,
                usedMemoryBytes: 12 * 1_073_741_824,
                availableMemoryBytes: 20 * 1_073_741_824
            ),
            engines: [],
            routerStatus: RouterStatus(isRunning: true),
            memoryPolicy: MemoryPolicy()
        )
    }

    func sendEngine(_ request: EngineIPCRequest) async throws -> EngineIPCResponse { .ok }
    func sendVault(_ request: VaultIPCRequest) async throws -> VaultIPCResponse { .assets([]) }
    func sendRouter(_ request: RouterIPCRequest) async throws -> RouterIPCResponse { .ok }
    func sendMemory(_ request: MemoryIPCRequest) async throws -> MemoryIPCResponse { .ok }
    func assessFit(_ query: FitQuery) async throws -> FitAssessment {
        FitAssessment(
            queryLabel: "Test",
            rating: .excellent,
            estimatedMemory: MemoryEstimate(weightsBytes: 1000, kvCacheBytes: 1000, overheadBytes: 1000, contextLength: 8192),
            recommendedMaxContext: 8192
        )
    }
}

@Suite("SwitchboardUI Scaffold Tests")
struct SwitchboardUITests {
    @Test("SwitchboardAppState refreshes DashboardSnapshot via IPC transport")
    @MainActor
    func refreshSnapshot() async {
        let state = SwitchboardAppState(transport: MockIPCTransport())
        await state.refresh()
        #expect(state.snapshot?.hardware.chipName == "Apple M1 Pro")
        #expect(state.snapshot?.routerStatus.isRunning == true)
        #expect(state.lastErrorMessage == nil)
    }
}
