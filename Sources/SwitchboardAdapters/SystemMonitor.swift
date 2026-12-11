import Foundation
import SwitchboardCore

/// Baseline no-sudo Apple Silicon system telemetry provider.
/// The `adapters` worker extends this with full `host_statistics64`, `vm.swapusage`,
/// IOKit `IOAccelerator` GPU utilization, and `MTLCreateSystemDefaultDevice()` working set sizing.
public struct BasicSystemMonitor: SystemMonitorProtocol, Sendable {
    public init() {}

    public func hardwareProfile() async -> HardwareProfile {
        let total = ProcessInfo.processInfo.physicalMemory
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let versionString = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        return HardwareProfile(
            chipName: "Apple Silicon",
            totalMemoryBytes: total,
            recommendedMaxWorkingSetBytes: UInt64(Double(total) * 0.75),
            cpuPerformanceCores: ProcessInfo.processInfo.activeProcessorCount,
            cpuEfficiencyCores: 0,
            gpuCores: nil,
            macOSVersion: versionString,
            supportsFoundationModels: version.majorVersion >= 26
        )
    }

    public func currentMetrics() async -> SystemMetrics {
        let total = ProcessInfo.processInfo.physicalMemory
        let thermal: ThermalLevel
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .nominal
        }
        return SystemMetrics(
            totalMemoryBytes: total,
            usedMemoryBytes: 0,
            availableMemoryBytes: total,
            thermalState: thermal
        )
    }
}
