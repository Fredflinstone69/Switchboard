import Darwin
import Foundation
import IOKit
import Metal
import SwitchboardCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Snapshot of IOKit `IOAccelerator` GPU performance statistics.
public struct GPUAcceleratorSnapshot: Sendable, Equatable {
    public let modelName: String?
    public let coreCount: Int?
    public let deviceUtilizationPercent: Double?
    public let inUseSystemMemoryBytes: UInt64?
    public let allocatedSystemMemoryBytes: UInt64?

    public init(
        modelName: String? = nil,
        coreCount: Int? = nil,
        deviceUtilizationPercent: Double? = nil,
        inUseSystemMemoryBytes: UInt64? = nil,
        allocatedSystemMemoryBytes: UInt64? = nil
    ) {
        self.modelName = modelName
        self.coreCount = coreCount
        self.deviceUtilizationPercent = deviceUtilizationPercent
        self.inUseSystemMemoryBytes = inUseSystemMemoryBytes
        self.allocatedSystemMemoryBytes = allocatedSystemMemoryBytes
    }
}

/// No-sudo Apple Silicon system telemetry provider backed by:
/// - `ProcessInfo.processInfo.physicalMemory` & `thermalState`
/// - Mach `host_statistics64` (`HOST_VM_INFO64`, Activity Monitor-aligned memory breakdown)
/// - `sysctlbyname("vm.swapusage")` & CPU core sysctls
/// - `MTLCreateSystemDefaultDevice()` (`name`, `recommendedMaxWorkingSetSize`)
/// - IOKit `IOAccelerator` (`Device Utilization %`, `gpu-core-count`)
/// - `#if canImport(FoundationModels)` availability check
public struct BasicSystemMonitor: SystemMonitorProtocol, Sendable {
    public init() {}

    public func hardwareProfile() async -> HardwareProfile {
        let total = ProcessInfo.processInfo.physicalMemory
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let versionString = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

        let metalDevice = MTLCreateSystemDefaultDevice()
        let gpuSnapshot = Self.readIOAccelerator()

        let chipName = metalDevice?.name
            ?? gpuSnapshot.modelName
            ?? Self.readSysctlString("machdep.cpu.brand_string")
            ?? "Apple Silicon"

        let recommendedWorkingSet: UInt64
        if let metalWorkingSet = metalDevice?.recommendedMaxWorkingSetSize, metalWorkingSet > 0 {
            recommendedWorkingSet = metalWorkingSet
        } else {
            recommendedWorkingSet = UInt64(Double(total) * 0.75)
        }

        let perfCores = Self.readSysctlInt("hw.perflevel0.physicalcpu")
            ?? ProcessInfo.processInfo.activeProcessorCount
        let effCores = Self.readSysctlInt("hw.perflevel1.physicalcpu") ?? 0

        let supportsFM = Self.checkFoundationModelsSupport()

        return HardwareProfile(
            chipName: chipName,
            totalMemoryBytes: total,
            recommendedMaxWorkingSetBytes: recommendedWorkingSet,
            cpuPerformanceCores: perfCores,
            cpuEfficiencyCores: effCores,
            gpuCores: gpuSnapshot.coreCount,
            macOSVersion: versionString,
            supportsFoundationModels: supportsFM
        )
    }

    public func currentMetrics() async -> SystemMetrics {
        let total = ProcessInfo.processInfo.physicalMemory
        let vm = Self.readVMStatistics(totalPhysicalMemory: total)
        let swap = Self.readSwapUsage()
        let gpu = Self.readIOAccelerator()
        let thermal = Self.readThermalState()
        let pressure = Self.computeMemoryPressure(
            totalBytes: total,
            usedBytes: vm.usedBytes,
            swapUsedBytes: swap.usedBytes,
            swapTotalBytes: swap.totalBytes
        )

        return SystemMetrics(
            timestamp: Date(),
            totalMemoryBytes: total,
            usedMemoryBytes: vm.usedBytes,
            availableMemoryBytes: vm.availableBytes,
            wiredMemoryBytes: vm.wiredBytes,
            compressedMemoryBytes: vm.compressedBytes,
            swapUsedBytes: swap.usedBytes,
            swapTotalBytes: swap.totalBytes,
            memoryPressure: pressure,
            gpuUtilizationPercent: gpu.deviceUtilizationPercent,
            thermalState: thermal
        )
    }

    // MARK: - Mach VM Statistics (No Sudo)

    public struct VMStatsBreakdown: Sendable, Equatable {
        public let usedBytes: UInt64
        public let availableBytes: UInt64
        public let wiredBytes: UInt64
        public let compressedBytes: UInt64
        public let appMemoryBytes: UInt64
        public let cachedFilesBytes: UInt64
    }

    /// Activity Monitor-aligned breakdown from `host_statistics64(HOST_VM_INFO64)`.
    public static func readVMStatistics(totalPhysicalMemory: UInt64) -> VMStatsBreakdown {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let hostPort = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, hostPort) }

        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }

        guard kr == KERN_SUCCESS else {
            return VMStatsBreakdown(
                usedBytes: 0,
                availableBytes: totalPhysicalMemory,
                wiredBytes: 0,
                compressedBytes: 0,
                appMemoryBytes: 0,
                cachedFilesBytes: 0
            )
        }

        // Use runtime OS page size (16 KiB on Apple Silicon, 4 KiB on Intel).
        let pageSize = UInt64(max(4096, Int(getpagesize())))
        let wiredBytes = UInt64(vmStats.wire_count) * pageSize
        let compressedBytes = UInt64(vmStats.compressor_page_count) * pageSize
        let internalBytes = UInt64(vmStats.internal_page_count) * pageSize
        let purgeableBytes = UInt64(vmStats.purgeable_count) * pageSize
        let appMemoryBytes = internalBytes > purgeableBytes ? (internalBytes - purgeableBytes) : 0
        let cachedFilesBytes = UInt64(vmStats.external_page_count) * pageSize

        let usedBytes = min(totalPhysicalMemory, appMemoryBytes &+ wiredBytes &+ compressedBytes)
        let availableBytes = totalPhysicalMemory > usedBytes ? (totalPhysicalMemory - usedBytes) : 0

        return VMStatsBreakdown(
            usedBytes: usedBytes,
            availableBytes: availableBytes,
            wiredBytes: wiredBytes,
            compressedBytes: compressedBytes,
            appMemoryBytes: appMemoryBytes,
            cachedFilesBytes: cachedFilesBytes
        )
    }

    /// Reads `vm.swapusage` via `sysctlbyname`.
    public static func readSwapUsage() -> (totalBytes: UInt64, usedBytes: UInt64, availableBytes: UInt64) {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            return (swap.xsu_total, swap.xsu_used, swap.xsu_avail)
        }
        return (0, 0, 0)
    }

    /// Reads IOKit `IOAccelerator` GPU utilization and core count without sudo.
    public static func readIOAccelerator() -> GPUAcceleratorSnapshot {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        )
        guard kr == KERN_SUCCESS else {
            return GPUAcceleratorSnapshot()
        }
        defer { IOObjectRelease(iterator) }

        var modelName: String?
        var coreCount: Int?
        var deviceUtilPct: Double?
        var inUseBytes: UInt64?
        var allocBytes: UInt64?

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var unmanagedProps: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &unmanagedProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = unmanagedProps?.takeRetainedValue() as? [String: Any] {
                if modelName == nil, let model = dict["model"] as? String {
                    modelName = model
                }
                if coreCount == nil {
                    if let cores = dict["gpu-core-count"] as? Int {
                        coreCount = cores
                    } else if let coresNum = dict["gpu-core-count"] as? NSNumber {
                        coreCount = coresNum.intValue
                    }
                }
                if let perf = dict["PerformanceStatistics"] as? [String: Any] {
                    if let util = perf["Device Utilization %"] as? Int {
                        deviceUtilPct = Double(util)
                    } else if let utilNum = perf["Device Utilization %"] as? NSNumber {
                        deviceUtilPct = utilNum.doubleValue
                    }
                    if let inUse = perf["In use system memory"] as? UInt64 {
                        inUseBytes = inUse
                    } else if let inUseNum = perf["In use system memory"] as? NSNumber {
                        inUseBytes = inUseNum.uint64Value
                    }
                    if let alloc = perf["Alloc system memory"] as? UInt64 {
                        allocBytes = alloc
                    } else if let allocNum = perf["Alloc system memory"] as? NSNumber {
                        allocBytes = allocNum.uint64Value
                    }
                }
            }
        }

        return GPUAcceleratorSnapshot(
            modelName: modelName,
            coreCount: coreCount,
            deviceUtilizationPercent: deviceUtilPct,
            inUseSystemMemoryBytes: inUseBytes,
            allocatedSystemMemoryBytes: allocBytes
        )
    }

    public static func readThermalState() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    public static func computeMemoryPressure(
        totalBytes: UInt64,
        usedBytes: UInt64,
        swapUsedBytes: UInt64,
        swapTotalBytes: UInt64
    ) -> MemoryPressureLevel {
        guard totalBytes > 0 else { return .nominal }
        let ratio = Double(usedBytes) / Double(totalBytes)
        let swapPressure = swapTotalBytes > 0 && Double(swapUsedBytes) / Double(swapTotalBytes) > 0.75
        if ratio >= 0.90 || (ratio >= 0.85 && swapPressure) {
            return .critical
        }
        if ratio >= 0.78 || swapPressure {
            return .warning
        }
        return .nominal
    }

    private static func checkFoundationModelsSupport() -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    private static func readSysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func readSysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}

/// Alias highlighting the full Apple Silicon telemetry implementation.
public typealias AppleSiliconSystemMonitor = BasicSystemMonitor
