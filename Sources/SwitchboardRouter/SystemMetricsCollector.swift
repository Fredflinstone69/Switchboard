import Darwin
import Foundation
import IOKit
import Metal
import SwitchboardCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Extended live Apple Silicon telemetry snapshot including optional SoC die temperature,
/// purgeable/cached memory breakdown, and per-pipeline GPU stats.
public struct ExtendedSystemMetrics: Codable, Sendable, Hashable {
    public let metrics: SystemMetrics
    public let appMemoryBytes: UInt64
    public let purgeableMemoryBytes: UInt64
    public let cachedFilesBytes: UInt64
    public let gpuAllocatedMemoryBytes: UInt64?
    public let gpuInUseMemoryBytes: UInt64?
    public let rendererUtilizationPercent: Double?
    public let tilerUtilizationPercent: Double?
    public let socDieTemperatureCelsius: Double?

    public init(
        metrics: SystemMetrics,
        appMemoryBytes: UInt64,
        purgeableMemoryBytes: UInt64,
        cachedFilesBytes: UInt64,
        gpuAllocatedMemoryBytes: UInt64? = nil,
        gpuInUseMemoryBytes: UInt64? = nil,
        rendererUtilizationPercent: Double? = nil,
        tilerUtilizationPercent: Double? = nil,
        socDieTemperatureCelsius: Double? = nil
    ) {
        self.metrics = metrics
        self.appMemoryBytes = appMemoryBytes
        self.purgeableMemoryBytes = purgeableMemoryBytes
        self.cachedFilesBytes = cachedFilesBytes
        self.gpuAllocatedMemoryBytes = gpuAllocatedMemoryBytes
        self.gpuInUseMemoryBytes = gpuInUseMemoryBytes
        self.rendererUtilizationPercent = rendererUtilizationPercent
        self.tilerUtilizationPercent = tilerUtilizationPercent
        self.socDieTemperatureCelsius = socDieTemperatureCelsius
    }
}

/// No-sudo Apple Silicon telemetry collector implementing `SystemMonitorProtocol`.
/// Uses `host_statistics64` / `vm_statistics64` (`vm_kernel_page_size`), `sysctl vm.swapusage`,
/// `ProcessInfo.processInfo.physicalMemory`, `IOKit` `IOAccelerator` `PerformanceStatistics`,
/// `ProcessInfo.processInfo.thermalState`, and best-effort dynamic `IOHIDEventSystemClient`
/// lookup for SoC die temperature (gracefully `nil` when unavailable).
public final class SystemMetricsCollector: SystemMonitorProtocol, Sendable {
    private let thermalReader: IOHIDThermalReader
    private let cachedProfileLock = NSLock()
    private nonisolated(unsafe) var cachedProfile: HardwareProfile?

    public init() {
        self.thermalReader = IOHIDThermalReader()
    }

    public func hardwareProfile() async -> HardwareProfile {
        if let existing = cachedProfileLock.withLock({ cachedProfile }) {
            return existing
        }

        let profile = collectHardwareProfileSync()

        cachedProfileLock.withLock {
            cachedProfile = profile
        }
        return profile
    }

    public func currentMetrics() async -> SystemMetrics {
        collectExtendedMetricsSync().metrics
    }

    /// Returns both core `SystemMetrics` and extended memory, GPU, and SoC die temperature readings.
    public func currentExtendedMetrics() async -> ExtendedSystemMetrics {
        collectExtendedMetricsSync()
    }

    /// Synchronous snapshot helper useful for tests and low-overhead telemetry reads.
    public func collectExtendedMetricsSync() -> ExtendedSystemMetrics {
        let now = Date()
        let totalMemory = ProcessInfo.processInfo.physicalMemory
        let vmBreakdown = readVMStatistics(totalPhysicalMemory: totalMemory)
        let swap = readSwapUsage()
        let gpu = readIOAcceleratorStats()
        let thermal = mapThermalState(ProcessInfo.processInfo.thermalState)
        let dieTemp = thermalReader.readSoCDieTemperatureCelsius()
        let pressure = readMemoryPressure(
            usedBytes: vmBreakdown.usedBytes,
            totalBytes: totalMemory,
            swapUsedBytes: swap.used,
            swapTotalBytes: swap.total
        )

        let metrics = SystemMetrics(
            timestamp: now,
            totalMemoryBytes: totalMemory,
            usedMemoryBytes: vmBreakdown.usedBytes,
            availableMemoryBytes: vmBreakdown.availableBytes,
            wiredMemoryBytes: vmBreakdown.wiredBytes,
            compressedMemoryBytes: vmBreakdown.compressedBytes,
            swapUsedBytes: swap.used,
            swapTotalBytes: swap.total,
            memoryPressure: pressure,
            gpuUtilizationPercent: gpu.deviceUtilizationPercent,
            thermalState: thermal
        )

        return ExtendedSystemMetrics(
            metrics: metrics,
            appMemoryBytes: vmBreakdown.appMemoryBytes,
            purgeableMemoryBytes: vmBreakdown.purgeableBytes,
            cachedFilesBytes: vmBreakdown.cachedFilesBytes,
            gpuAllocatedMemoryBytes: gpu.allocatedSystemMemoryBytes,
            gpuInUseMemoryBytes: gpu.inUseSystemMemoryBytes,
            rendererUtilizationPercent: gpu.rendererUtilizationPercent,
            tilerUtilizationPercent: gpu.tilerUtilizationPercent,
            socDieTemperatureCelsius: dieTemp
        )
    }

    /// Reads best-effort SoC die temperature in Celsius without sudo (nil if unavailable).
    public func currentSoCDieTemperatureCelsius() async -> Double? {
        thermalReader.readSoCDieTemperatureCelsius()
    }

    // MARK: - Hardware Profile

    private func collectHardwareProfileSync() -> HardwareProfile {
        let totalMemory = ProcessInfo.processInfo.physicalMemory
        let metalDevice = MTLCreateSystemDefaultDevice()
        let gpuInfo = readIOAcceleratorStats()

        let chipName = readSysctlString("machdep.cpu.brand_string")
            ?? gpuInfo.modelName
            ?? metalDevice?.name
            ?? "Apple Silicon"

        let recommendedWorkingSet: UInt64
        if let metal = metalDevice, metal.recommendedMaxWorkingSetSize > 0 {
            recommendedWorkingSet = metal.recommendedMaxWorkingSetSize
        } else {
            recommendedWorkingSet = UInt64(Double(totalMemory) * 0.75)
        }

        let perfCores = readSysctlInt("hw.perflevel0.physicalcpu")
            ?? readSysctlInt("hw.physicalcpu")
            ?? ProcessInfo.processInfo.processorCount
        let effCores = readSysctlInt("hw.perflevel1.physicalcpu") ?? 0

        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        return HardwareProfile(
            chipName: chipName,
            totalMemoryBytes: totalMemory,
            recommendedMaxWorkingSetBytes: recommendedWorkingSet,
            cpuPerformanceCores: perfCores,
            cpuEfficiencyCores: effCores,
            gpuCores: gpuInfo.gpuCoreCount,
            macOSVersion: osVersionString,
            supportsFoundationModels: checkFoundationModelsAvailability()
        )
    }

    private func checkFoundationModelsAvailability() -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    // MARK: - VM Statistics (`host_statistics64`)

    private struct VMBreakdown {
        let usedBytes: UInt64
        let availableBytes: UInt64
        let wiredBytes: UInt64
        let compressedBytes: UInt64
        let appMemoryBytes: UInt64
        let purgeableBytes: UInt64
        let cachedFilesBytes: UInt64
    }

    private func readVMStatistics(totalPhysicalMemory: UInt64) -> VMBreakdown {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let hostPort = mach_host_self()
        var machPageSize: vm_size_t = 0
        let pageSizeKR = host_page_size(hostPort, &machPageSize)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        mach_port_deallocate(mach_task_self_, hostPort)

        guard kr == KERN_SUCCESS else {
            return VMBreakdown(
                usedBytes: 0,
                availableBytes: totalPhysicalMemory,
                wiredBytes: 0,
                compressedBytes: 0,
                appMemoryBytes: 0,
                purgeableBytes: 0,
                cachedFilesBytes: 0
            )
        }

        let pageSize: UInt64 = (pageSizeKR == KERN_SUCCESS && machPageSize > 0)
            ? UInt64(machPageSize)
            : UInt64(max(4096, Int(getpagesize())))
        let wiredBytes = UInt64(vmStats.wire_count) &* pageSize
        let compressedBytes = UInt64(vmStats.compressor_page_count) &* pageSize
        let internalBytes = UInt64(vmStats.internal_page_count) &* pageSize
        let purgeableBytes = UInt64(vmStats.purgeable_count) &* pageSize
        let appMemoryBytes = internalBytes > purgeableBytes ? (internalBytes - purgeableBytes) : 0
        let cachedFilesBytes = UInt64(vmStats.external_page_count) &* pageSize

        let rawUsed = appMemoryBytes &+ wiredBytes &+ compressedBytes
        let usedBytes = min(rawUsed, totalPhysicalMemory)
        let availableBytes = totalPhysicalMemory > usedBytes ? (totalPhysicalMemory - usedBytes) : 0

        return VMBreakdown(
            usedBytes: usedBytes,
            availableBytes: availableBytes,
            wiredBytes: wiredBytes,
            compressedBytes: compressedBytes,
            appMemoryBytes: appMemoryBytes,
            purgeableBytes: purgeableBytes,
            cachedFilesBytes: cachedFilesBytes
        )
    }

    // MARK: - Swap Usage (`sysctl vm.swapusage`)

    private struct SwapUsage {
        let used: UInt64
        let total: UInt64
        let available: UInt64
    }

    private func readSwapUsage() -> SwapUsage {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else {
            return SwapUsage(used: 0, total: 0, available: 0)
        }
        return SwapUsage(used: swap.xsu_used, total: swap.xsu_total, available: swap.xsu_avail)
    }

    // MARK: - Memory Pressure

    private func readMemoryPressure(
        usedBytes: UInt64,
        totalBytes: UInt64,
        swapUsedBytes: UInt64,
        swapTotalBytes: UInt64
    ) -> MemoryPressureLevel {
        if let kernelLevel = readSysctlInt("kern.memorystatus_vm_pressure_level") {
            switch kernelLevel {
            case 4...:
                return .critical
            case 2, 3:
                return .warning
            default:
                return .nominal
            }
        }

        guard totalBytes > 0 else { return .nominal }
        let usedRatio = Double(usedBytes) / Double(totalBytes)
        let swapRatio = swapTotalBytes > 0 ? Double(swapUsedBytes) / Double(swapTotalBytes) : 0
        if usedRatio >= 0.90 || swapRatio >= 0.75 {
            return .critical
        } else if usedRatio >= 0.78 || swapUsedBytes >= 2 * 1_073_741_824 {
            return .warning
        }
        return .nominal
    }

    // MARK: - IOKit IOAccelerator GPU Telemetry (No Sudo)

    private struct GPUStats {
        let modelName: String?
        let gpuCoreCount: Int?
        let deviceUtilizationPercent: Double?
        let rendererUtilizationPercent: Double?
        let tilerUtilizationPercent: Double?
        let allocatedSystemMemoryBytes: UInt64?
        let inUseSystemMemoryBytes: UInt64?
    }

    private func readIOAcceleratorStats() -> GPUStats {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        )
        guard kr == KERN_SUCCESS else {
            return GPUStats(
                modelName: nil,
                gpuCoreCount: nil,
                deviceUtilizationPercent: nil,
                rendererUtilizationPercent: nil,
                tilerUtilizationPercent: nil,
                allocatedSystemMemoryBytes: nil,
                inUseSystemMemoryBytes: nil
            )
        }
        defer { IOObjectRelease(iterator) }

        var modelName: String?
        var gpuCoreCount: Int?
        var deviceUtil: Double?
        var rendererUtil: Double?
        var tilerUtil: Double?
        var allocMem: UInt64?
        var inUseMem: UInt64?

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            var unmanagedProps: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &unmanagedProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = unmanagedProps?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            if modelName == nil, let name = dict["model"] as? String {
                modelName = name
            }
            if gpuCoreCount == nil, let cores = dict["gpu-core-count"] as? NSNumber {
                gpuCoreCount = cores.intValue
            }

            if let perf = dict["PerformanceStatistics"] as? [String: Any] {
                if let util = numberToDouble(perf["Device Utilization %"]) {
                    deviceUtil = max(deviceUtil ?? 0, util)
                }
                if let util = numberToDouble(perf["Renderer Utilization %"]) {
                    rendererUtil = max(rendererUtil ?? 0, util)
                }
                if let util = numberToDouble(perf["Tiler Utilization %"]) {
                    tilerUtil = max(tilerUtil ?? 0, util)
                }
                if let alloc = numberToUInt64(perf["Alloc system memory"]) {
                    allocMem = (allocMem ?? 0) &+ alloc
                }
                if let inUse = numberToUInt64(perf["In use system memory"]) {
                    inUseMem = (inUseMem ?? 0) &+ inUse
                }
            }
        }

        return GPUStats(
            modelName: modelName,
            gpuCoreCount: gpuCoreCount,
            deviceUtilizationPercent: deviceUtil,
            rendererUtilizationPercent: rendererUtil,
            tilerUtilizationPercent: tilerUtil,
            allocatedSystemMemoryBytes: allocMem,
            inUseSystemMemoryBytes: inUseMem
        )
    }

    // MARK: - Thermal State Mapping

    private func mapThermalState(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    // MARK: - Sysctl & Number Helpers

    private func readSysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readSysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &value, &size, nil, 0) == 0 {
            return Int(value)
        }
        var value64: Int64 = 0
        var size64 = MemoryLayout<Int64>.size
        if sysctlbyname(name, &value64, &size64, nil, 0) == 0 {
            return Int(value64)
        }
        return nil
    }

    private func numberToDouble(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }

    private func numberToUInt64(_ value: Any?) -> UInt64? {
        if let n = value as? NSNumber {
            let v = n.int64Value
            return v >= 0 ? UInt64(v) : nil
        }
        if let u = value as? UInt64 { return u }
        if let i = value as? Int, i >= 0 { return UInt64(i) }
        return nil
    }
}

// MARK: - Best-Effort Dynamic IOHID SoC Die Temperature Reader (No Sudo)

/// Uses `dlopen`/`dlsym` against `IOKit.framework` to sample Apple Silicon die temperature
/// sensors via `IOHIDEventSystemClient` without requiring sudo or private headers.
/// Gracefully degrades to `nil` if any symbol or sensor is unavailable.
private final class IOHIDThermalReader: @unchecked Sendable {
    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatValueFn = @convention(c) (AnyObject, Int32) -> Double

    private struct Symbols {
        let createClient: CreateClientFn
        let setMatching: SetMatchingFn
        let copyServices: CopyServicesFn
        let copyProperty: CopyPropertyFn
        let copyEvent: CopyEventFn
        let getFloatValue: GetFloatValueFn
    }

    private let lock = NSLock()
    private var resolved = false
    private var symbols: Symbols?

    func readSoCDieTemperatureCelsius() -> Double? {
        guard let sym = loadSymbols() else { return nil }

        guard let clientObj = sym.createClient(kCFAllocatorDefault)?.takeRetainedValue() else {
            return nil
        }

        let matching: NSDictionary = [
            "PrimaryUsagePage": 0xFF00,
            "PrimaryUsage": 5,
        ]
        sym.setMatching(clientObj, matching)

        guard let servicesCF = sym.copyServices(clientObj)?.takeRetainedValue() else {
            return nil
        }

        let count = CFArrayGetCount(servicesCF)
        guard count > 0 else { return nil }

        // IOHIDEventTypeTemperature = 15, field = kIOHIDEventFieldTemperatureLevel (15 << 16)
        let tempEventType: Int64 = 15
        let tempField: Int32 = 15 << 16

        var dieTemps: [Double] = []
        var fallbackTemps: [Double] = []

        for idx in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(servicesCF, idx) else { continue }
            let service = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeUnretainedValue()

            guard let eventObj = sym.copyEvent(service, tempEventType, 0, 0)?.takeRetainedValue() else {
                continue
            }
            let celsius = sym.getFloatValue(eventObj, tempField)
            guard celsius.isFinite, celsius >= 10.0, celsius <= 125.0 else {
                continue
            }

            let productName = sym.copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String ?? ""
            let lower = productName.lowercased()
            if lower.contains("tdie") || lower.contains("soc") || lower.contains("pacc") || lower.contains("eacc") {
                dieTemps.append(celsius)
            } else {
                fallbackTemps.append(celsius)
            }
        }

        let sample = dieTemps.isEmpty ? fallbackTemps : dieTemps
        guard !sample.isEmpty else { return nil }
        let average = sample.reduce(0, +) / Double(sample.count)
        return (average * 10.0).rounded() / 10.0
    }

    private func loadSymbols() -> Symbols? {
        lock.lock()
        defer { lock.unlock() }

        if resolved {
            return symbols
        }
        resolved = true

        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            return nil
        }

        guard let createPtr = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let matchPtr = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let servicesPtr = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let propPtr = dlsym(handle, "IOHIDServiceClientCopyProperty"),
              let eventPtr = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let floatPtr = dlsym(handle, "IOHIDEventGetFloatValue") else {
            return nil
        }

        let loaded = Symbols(
            createClient: unsafeBitCast(createPtr, to: CreateClientFn.self),
            setMatching: unsafeBitCast(matchPtr, to: SetMatchingFn.self),
            copyServices: unsafeBitCast(servicesPtr, to: CopyServicesFn.self),
            copyProperty: unsafeBitCast(propPtr, to: CopyPropertyFn.self),
            copyEvent: unsafeBitCast(eventPtr, to: CopyEventFn.self),
            getFloatValue: unsafeBitCast(floatPtr, to: GetFloatValueFn.self)
        )
        symbols = loaded
        return loaded
    }
}
