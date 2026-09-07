import Foundation
import Darwin
import Darwin.Mach

@_silgen_name("memorystatus_get_level")
private func memorystatus_get_level(_ level: UnsafeMutablePointer<Int32>) -> Int32

public struct MemoryVMStatsSnapshot: Sendable, Equatable {
    public let pageSizeBytes: Double
    public let totalMemoryBytes: Double
    public let freePages: UInt64
    public let activePages: UInt64
    public let inactivePages: UInt64
    public let wiredPages: UInt64
    public let compressedPages: UInt64
    public let cachePages: UInt64
    public let pageIns: UInt64
    public let pageOuts: UInt64

    public init(
        pageSizeBytes: Double,
        totalMemoryBytes: Double,
        freePages: UInt64,
        activePages: UInt64,
        inactivePages: UInt64,
        wiredPages: UInt64,
        compressedPages: UInt64,
        cachePages: UInt64,
        pageIns: UInt64,
        pageOuts: UInt64
    ) {
        self.pageSizeBytes = pageSizeBytes
        self.totalMemoryBytes = totalMemoryBytes
        self.freePages = freePages
        self.activePages = activePages
        self.inactivePages = inactivePages
        self.wiredPages = wiredPages
        self.compressedPages = compressedPages
        self.cachePages = cachePages
        self.pageIns = pageIns
        self.pageOuts = pageOuts
    }
}

public struct MemorySwapUsageSnapshot: Sendable, Equatable {
    public let totalBytes: Double
    public let usedBytes: Double

    public init(totalBytes: Double, usedBytes: Double) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
    }
}

public actor MemoryProvider: MetricProvider {
    public nonisolated let providerID = "memory"

    public typealias VMStatsReader = @Sendable () throws -> MemoryVMStatsSnapshot
    public typealias SwapUsageReader = @Sendable () -> MemorySwapUsageSnapshot?
    /// `memorystatus_get_level` returns the system's available-memory percentage.
    /// It is not the kernel's memory-pressure enum.
    public typealias AvailableMemoryPercentReader = @Sendable () -> Int32?
    /// The userspace pressure mask is a separate value exposed by the
    /// `kern.memorystatus_vm_pressure_level` sysctl: 1 normal, 2 warning, and
    /// 4 critical. (The kernel's internal enum is translated to this mask.)
    public typealias PressureStateReader = @Sendable () -> Int32?

    private let vmStatsReader: VMStatsReader
    private let swapUsageReader: SwapUsageReader
    private let availableMemoryPercentReader: AvailableMemoryPercentReader
    private let pressureStateReader: PressureStateReader
    private var previousPagingCounters: (timestamp: Date, pageIns: UInt64, pageOuts: UInt64)?

    public init(
        vmStatsReader: @escaping VMStatsReader = { try MemoryProvider.readVMStatsSnapshot() },
        swapUsageReader: @escaping SwapUsageReader = { MemoryProvider.readSwapUsageSnapshot() },
        availableMemoryPercentReader: @escaping AvailableMemoryPercentReader = { MemoryProvider.readAvailableMemoryPercent() },
        pressureStateReader: @escaping PressureStateReader = { MemoryProvider.readPressureState() }
    ) {
        self.vmStatsReader = vmStatsReader
        self.swapUsageReader = swapUsageReader
        self.availableMemoryPercentReader = availableMemoryPercentReader
        self.pressureStateReader = pressureStateReader
    }

    public func sample(at date: Date) async throws -> [MetricSample] {
        let vmStats = try vmStatsReader()
        let swapUsage = swapUsageReader()

        let pageSize = vmStats.pageSizeBytes
        let activeBytes = max(0, Double(vmStats.activePages) * pageSize)
        let inactiveBytes = max(0, Double(vmStats.inactivePages) * pageSize)
        let wiredBytes = max(0, Double(vmStats.wiredPages) * pageSize)
        let compressedBytes = max(0, Double(vmStats.compressedPages) * pageSize)
        let cacheBytes = max(0, Double(vmStats.cachePages) * pageSize)
        let freeBytes = max(0, Double(vmStats.freePages) * pageSize)
        let usedBytes = activeBytes + inactiveBytes + wiredBytes + compressedBytes
        let appBytes = max(0, activeBytes + inactiveBytes - cacheBytes)

        let pressurePercent = Self.estimatedMemoryPressurePercent(
            totalMemoryBytes: vmStats.totalMemoryBytes,
            freeBytes: freeBytes,
            inactiveBytes: inactiveBytes,
            cacheBytes: cacheBytes,
            availableMemoryPercent: availableMemoryPercentReader(),
            nativePressureState: pressureStateReader()
        )

        let swapUsedBytes = max(0, swapUsage?.usedBytes ?? 0)
        let swapTotalBytes = max(swapUsedBytes, max(0, swapUsage?.totalBytes ?? 0))
        let pageRates = pageRateBytesPerSecond(current: vmStats, date: date)

        return [
            MetricSample(metricID: .memoryUsedBytes, timestamp: date, value: usedBytes, unit: .bytes),
            MetricSample(metricID: .memoryFreeBytes, timestamp: date, value: freeBytes, unit: .bytes),
            MetricSample(metricID: .memoryCompressedBytes, timestamp: date, value: compressedBytes, unit: .bytes),
            MetricSample(metricID: .memorySwapUsedBytes, timestamp: date, value: swapUsedBytes, unit: .bytes),
            MetricSample(metricID: .memorySwapTotalBytes, timestamp: date, value: swapTotalBytes, unit: .bytes),
            MetricSample(metricID: .memoryActiveBytes, timestamp: date, value: activeBytes, unit: .bytes),
            MetricSample(metricID: .memoryWiredBytes, timestamp: date, value: wiredBytes, unit: .bytes),
            MetricSample(metricID: .memoryCacheBytes, timestamp: date, value: cacheBytes, unit: .bytes),
            MetricSample(metricID: .memoryAppBytes, timestamp: date, value: appBytes, unit: .bytes),
            MetricSample(metricID: .memoryPressureLevel, timestamp: date, value: pressurePercent, unit: .percent),
            MetricSample(metricID: .memoryPageInsBytesPerSec, timestamp: date, value: pageRates.pageIns, unit: .bytesPerSecond),
            MetricSample(metricID: .memoryPageOutsBytesPerSec, timestamp: date, value: pageRates.pageOuts, unit: .bytesPerSecond)
        ]
    }

    private func pageRateBytesPerSecond(
        current: MemoryVMStatsSnapshot,
        date: Date
    ) -> (pageIns: Double, pageOuts: Double) {
        defer {
            previousPagingCounters = (timestamp: date, pageIns: current.pageIns, pageOuts: current.pageOuts)
        }

        guard let previousPagingCounters else {
            return (0, 0)
        }

        let elapsed = max(0.001, date.timeIntervalSince(previousPagingCounters.timestamp))
        let pageInsDelta = current.pageIns &- previousPagingCounters.pageIns
        let pageOutsDelta = current.pageOuts &- previousPagingCounters.pageOuts
        let pageSize = current.pageSizeBytes

        return (
            max(0, (Double(pageInsDelta) * pageSize) / elapsed),
            max(0, (Double(pageOutsDelta) * pageSize) / elapsed)
        )
    }

    static func estimatedMemoryPressurePercent(
        totalMemoryBytes: Double,
        freeBytes: Double,
        inactiveBytes: Double,
        cacheBytes: Double,
        availableMemoryPercent: Int32?,
        nativePressureState: Int32?
    ) -> Double {
        guard totalMemoryBytes > 0 else {
            return 0
        }

        let reclaimableBytes = min(
            totalMemoryBytes,
            max(0, freeBytes) + max(0, inactiveBytes) + max(0, cacheBytes)
        )
        let reclaimabilityPressure = (1.0 - (reclaimableBytes / totalMemoryBytes)) * 100.0

        // `memorystatus_get_level` is an available-memory percentage. Invert it
        // before combining it with the VM-stat estimate; never interpret this
        // value as one of the kernel pressure-state enum values.
        let availableMemoryPressure = availableMemoryPercent.map {
            100 - min(max(Double($0), 0), 100)
        } ?? 0

        // Pressure masks are discrete values, not percentages. These floors
        // deliberately remain a documented estimate for the chart, rather than
        // presenting the OS value as a percentage.
        let nativePressureFloor: Double
        switch nativePressureState {
        case 4: // DISPATCH_MEMORYPRESSURE_CRITICAL
            nativePressureFloor = 90
        case 2: // DISPATCH_MEMORYPRESSURE_WARN
            nativePressureFloor = 67
        default:
            nativePressureFloor = 0
        }

        return min(max(max(reclaimabilityPressure, max(availableMemoryPressure, nativePressureFloor)), 0), 100)
    }

    public static func readVMStatsSnapshot() throws -> MemoryVMStatsSnapshot {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)

        let result: kern_return_t = withUnsafeMutablePointer(to: &vmStats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, reboundPointer, &count)
            }
        }

        guard result == KERN_SUCCESS else {
            throw ProviderError.unavailable("VM statistics unavailable")
        }

        let pageSize = Double(vm_kernel_page_size)
        let totalMemoryBytes = Double(ProcessInfo.processInfo.physicalMemory)

        return MemoryVMStatsSnapshot(
            pageSizeBytes: pageSize,
            totalMemoryBytes: totalMemoryBytes,
            freePages: UInt64(vmStats.free_count) &+ UInt64(vmStats.speculative_count),
            activePages: UInt64(vmStats.active_count),
            inactivePages: UInt64(vmStats.inactive_count),
            wiredPages: UInt64(vmStats.wire_count),
            compressedPages: UInt64(vmStats.compressor_page_count),
            cachePages: UInt64(vmStats.external_page_count),
            pageIns: UInt64(vmStats.pageins),
            pageOuts: UInt64(vmStats.pageouts)
        )
    }

    public static func readSwapUsageSnapshot() -> MemorySwapUsageSnapshot? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.stride
        let result = sysctlbyname("vm.swapusage", &usage, &size, nil, 0)
        guard result == 0 else {
            return nil
        }

        return MemorySwapUsageSnapshot(
            totalBytes: Double(usage.xsu_total),
            usedBytes: Double(usage.xsu_used)
        )
    }

    /// Read the available-memory percentage returned by the private
    /// `memorystatus_get_level` syscall. Despite its historical name, this is
    /// not a pressure level enum.
    public static func readAvailableMemoryPercent() -> Int32? {
        var level: Int32 = 0
        let result = memorystatus_get_level(&level)
        guard result == 0 else {
            return nil
        }
        return level
    }

    /// Read the userspace pressure mask for the actual kernel memory-pressure
    /// state independently from the available-memory percentage. XNU maps its
    /// internal states to 1 (normal), 2 (warning), or 4 (critical). This sysctl
    /// may be unavailable in a sandbox, in which case the estimate omits it.
    public static func readPressureState() -> Int32? {
        var state: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let result = sysctlbyname(
            "kern.memorystatus_vm_pressure_level",
            &state,
            &size,
            nil,
            0
        )
        guard result == 0, size == MemoryLayout<Int32>.size else {
            return nil
        }
        return state
    }
}
