import Foundation
import IOKit

public actor DiskProvider: MetricProvider {
    public nonisolated let providerID = "disk"

    struct DeviceByteCounters: Sendable, Equatable {
        let readBytes: UInt64
        let writeBytes: UInt64
    }

    struct ByteRates: Sendable, Equatable {
        let readBytesPerSecond: Double
        let writeBytesPerSecond: Double
    }

    private struct ByteSnapshot: Sendable {
        let timestamp: Date
        let byDevice: [String: DeviceByteCounters]
    }

    private var previousByteSnapshot: ByteSnapshot?
    private var cachedSMARTStatus: (timestamp: Date, statusCode: Double)?
    private var cachedFallbackThroughput: (timestamp: Date, bytesPerSecond: Double)?
    private var lastFallbackAttemptAt: Date?
    private let smartStatusCacheTTL: TimeInterval = 300
    private let fallbackThrottleInterval: TimeInterval = 30
    private var onFallbackInvocation: (@Sendable () -> Void)?

    private let freeSpaceReader: @Sendable () -> Double
    private let freeSpaceCacheTTL: TimeInterval = 60
    private var cachedFreeSpace: (timestamp: Date, bytes: Double)?

    public init() {
        freeSpaceReader = { DiskProvider.readFreeSpaceBytes() }
    }

    init(freeSpaceReader: @escaping @Sendable () -> Double) {
        self.freeSpaceReader = freeSpaceReader
    }

    public func setOnFallbackInvocation(_ handler: (@Sendable () -> Void)?) {
        onFallbackInvocation = handler
    }

    public func sample(at date: Date) async throws -> [MetricSample] {
        let freeBytes = await readCachedFreeSpaceBytes(now: date)
        let smartStatusCode = await readSMARTStatusCode(now: date)

        var samples: [MetricSample] = [
            MetricSample(metricID: .diskFreeBytes, timestamp: date, value: freeBytes, unit: .bytes),
            MetricSample(metricID: .diskSMARTStatusCode, timestamp: date, value: smartStatusCode, unit: .scalar)
        ]

        if let throughput = try? readReadWriteThroughput(at: date) {
            samples.append(
                MetricSample(
                    metricID: .diskReadBytesPerSec,
                    timestamp: date,
                    value: throughput.readBytesPerSecond,
                    unit: .bytesPerSecond
                )
            )
            samples.append(
                MetricSample(
                    metricID: .diskWriteBytesPerSec,
                    timestamp: date,
                    value: throughput.writeBytesPerSecond,
                    unit: .bytesPerSecond
                )
            )
            samples.append(
                MetricSample(
                    metricID: .diskThroughputBytesPerSec,
                    timestamp: date,
                    value: throughput.readBytesPerSecond + throughput.writeBytesPerSecond,
                    unit: .bytesPerSecond
                )
            )
            return samples
        }

        let combinedThroughputBytesPerSec = await readDeferredCombinedThroughputBytesPerSecond(now: date)
        samples.append(
            MetricSample(
                metricID: .diskThroughputBytesPerSec,
                timestamp: date,
                value: combinedThroughputBytesPerSec,
                unit: .bytesPerSecond
            )
        )
        return samples
    }

    private func readDeferredCombinedThroughputBytesPerSecond(now: Date) async -> Double {
        if let cachedFallbackThroughput,
           now.timeIntervalSince(cachedFallbackThroughput.timestamp) < fallbackThrottleInterval {
            return cachedFallbackThroughput.bytesPerSecond
        }

        if let lastFallbackAttemptAt,
           now.timeIntervalSince(lastFallbackAttemptAt) < fallbackThrottleInterval {
            return cachedFallbackThroughput?.bytesPerSecond ?? 0
        }

        lastFallbackAttemptAt = now
        onFallbackInvocation?()
        let measured = try? await ProcessListProviderSupport.runBlocking {
            try DiskProvider.readCombinedThroughputBytesPerSecond()
        }
        let throughput = measured ?? (cachedFallbackThroughput?.bytesPerSecond ?? 0)
        cachedFallbackThroughput = (now, throughput)
        return throughput
    }

    /// Volume capacity queries are comparatively slow and free space changes
    /// slowly, so one read per minute is enough.
    private func readCachedFreeSpaceBytes(now: Date) async -> Double {
        if let cachedFreeSpace,
           now >= cachedFreeSpace.timestamp,
           now.timeIntervalSince(cachedFreeSpace.timestamp) < freeSpaceCacheTTL {
            return cachedFreeSpace.bytes
        }

        let bytes = (try? await ProcessListProviderSupport.runBlocking(freeSpaceReader)) ?? cachedFreeSpace?.bytes ?? 0
        cachedFreeSpace = (now, bytes)
        return bytes
    }

    private static func readFreeSpaceBytes() -> Double {
        let rootURL = URL(fileURLWithPath: "/")

        if let values = try? rootURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            if let important = values.volumeAvailableCapacityForImportantUsage {
                return Double(important)
            }
            if let fallback = values.volumeAvailableCapacity {
                return Double(fallback)
            }
        }

        return 0
    }

    private func readReadWriteThroughput(at date: Date) throws -> (readBytesPerSecond: Double, writeBytesPerSecond: Double) {
        let counters = try readIOKitByteCounters()
        guard let previous = previousByteSnapshot else {
            previousByteSnapshot = ByteSnapshot(timestamp: date, byDevice: counters)
            return (0, 0)
        }

        let elapsed = max(0.001, date.timeIntervalSince(previous.timestamp))
        let rates = Self.byteRates(current: counters, previous: previous.byDevice, elapsed: elapsed)
        previousByteSnapshot = ByteSnapshot(timestamp: date, byDevice: counters)
        return (rates.readBytesPerSecond, rates.writeBytesPerSecond)
    }

    private func readIOKitByteCounters() throws -> [String: DeviceByteCounters] {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator)
        guard result == KERN_SUCCESS else {
            throw ProviderError.unavailable("IOKit disk statistics unavailable")
        }

        defer { IOObjectRelease(iterator) }

        var counters: [String: DeviceByteCounters] = [:]

        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }

            guard let property = IORegistryEntryCreateCFProperty(
                service,
                "Statistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue(),
            let stats = property as? [String: Any],
            let parsed = Self.parseIOKitStatistics(stats),
            let deviceID = Self.deviceIdentifier(for: service) else {
                continue
            }

            counters[deviceID] = DeviceByteCounters(readBytes: parsed.readBytes, writeBytes: parsed.writeBytes)
        }

        guard !counters.isEmpty else {
            throw ProviderError.parsingFailed("No IOBlockStorageDriver statistics dictionaries found")
        }

        return counters
    }

    static func byteRates(
        current: [String: DeviceByteCounters],
        previous: [String: DeviceByteCounters],
        elapsed: TimeInterval
    ) -> ByteRates {
        guard elapsed > 0 else { return ByteRates(readBytesPerSecond: 0, writeBytesPerSecond: 0) }

        let totals = current.reduce(into: (readBytes: 0.0, writeBytes: 0.0)) { totals, entry in
            let (deviceID, counters) = entry
            guard let previousCounters = previous[deviceID] else {
                // A new device has no known interval delta yet.
                return
            }

            if counters.readBytes >= previousCounters.readBytes {
                totals.readBytes += Double(counters.readBytes - previousCounters.readBytes) / elapsed
            }

            if counters.writeBytes >= previousCounters.writeBytes {
                totals.writeBytes += Double(counters.writeBytes - previousCounters.writeBytes) / elapsed
            }
        }

        return ByteRates(readBytesPerSecond: totals.readBytes, writeBytesPerSecond: totals.writeBytes)
    }

    private static func deviceIdentifier(for service: io_service_t) -> String? {
        var registryEntryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &registryEntryID) == KERN_SUCCESS else {
            return nil
        }
        // The registry entry ID remains stable for this device service while it
        // is present, so reconnects naturally start a new throughput baseline.
        return String(registryEntryID)
    }

    static func parseIOKitStatistics(_ statistics: [String: Any]) -> (readBytes: UInt64, writeBytes: UInt64)? {
        guard let readBytes = parseByteCounter(statistics["Bytes (Read)"]),
              let writeBytes = parseByteCounter(statistics["Bytes (Write)"]) else {
            return nil
        }
        return (readBytes, writeBytes)
    }

    static func parseByteCounter(_ value: Any?) -> UInt64? {
        switch value {
        case let number as NSNumber:
            return number.uint64Value
        case let intValue as Int:
            return UInt64(max(0, intValue))
        case let uint64Value as UInt64:
            return uint64Value
        case let doubleValue as Double:
            return UInt64(max(0, doubleValue))
        case let stringValue as String:
            return UInt64(stringValue)
        default:
            return nil
        }
    }

    private func readSMARTStatusCode(now: Date) async -> Double {
        if let cachedSMARTStatus, now.timeIntervalSince(cachedSMARTStatus.timestamp) < smartStatusCacheTTL {
            return cachedSMARTStatus.statusCode
        }

        let measured = try? await ProcessListProviderSupport.runBlocking {
            try DiskProvider.fetchSMARTStatusCode()
        }
        let statusCode = measured ?? -2
        cachedSMARTStatus = (now, statusCode)
        return statusCode
    }

    private static func fetchSMARTStatusCode() throws -> Double {
        let output = try ProcessListProviderSupport.runProcessOutput(
            executableURL: URL(fileURLWithPath: "/usr/sbin/diskutil"),
            arguments: ["info", "/"],
            timeout: 5
        )
        return parseSMARTStatusCode(from: output)
    }

    static func parseSMARTStatusCode(from diskutilOutput: String) -> Double {
        let lines = diskutilOutput.split(whereSeparator: \.isNewline)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.localizedCaseInsensitiveContains("SMART Status:") else { continue }
            let parts = line.components(separatedBy: ":")
            guard parts.count >= 2 else { return -2 }
            let statusText = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if statusText.contains("verified") {
                return 1
            }
            if statusText.contains("failing") {
                return -1
            }
            if statusText.contains("not supported") {
                return 0
            }
            return -2
        }
        return -2
    }

    private static func readCombinedThroughputBytesPerSecond() throws -> Double {
        let output = try ProcessListProviderSupport.runProcessOutput(
            executableURL: URL(fileURLWithPath: "/usr/sbin/iostat"),
            arguments: ["-d", "-K", "-c", "2"],
            timeout: 5
        )
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let numericLines = lines.filter { line in
            line.range(of: #"^[0-9\s\.]+$"#, options: .regularExpression) != nil
        }

        guard let latestDataLine = numericLines.last else {
            throw ProviderError.parsingFailed("No numeric iostat line found")
        }

        let values = latestDataLine
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .compactMap { Double($0) }

        guard values.count >= 3 else {
            throw ProviderError.parsingFailed("Unexpected iostat column count")
        }

        var combinedMBPerSecond = 0.0
        var index = 2
        while index < values.count {
            combinedMBPerSecond += values[index]
            index += 3
        }

        return combinedMBPerSecond * 1_000_000.0
    }
}
