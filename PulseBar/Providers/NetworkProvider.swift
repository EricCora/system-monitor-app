import Foundation
import Darwin

public actor NetworkProvider: MetricProvider {
    public nonisolated let providerID = "network"

    private struct Snapshot: Sendable {
        let timestamp: Date
        let byInterface: [String: InterfaceCounters]
    }

    struct InterfaceCounters: Sendable, Equatable {
        let inBytes: UInt64
        let outBytes: UInt64
    }

    struct InterfaceRates: Sendable, Equatable {
        let inboundBytesPerSecond: Double
        let outboundBytesPerSecond: Double
    }

    private var previousSnapshot: Snapshot?

    public init() {}

    public func sample(at date: Date) async throws -> [MetricSample] {
        let byInterface = try readCounters()
        let snapshot = Snapshot(
            timestamp: date,
            byInterface: byInterface
        )

        let previous = previousSnapshot
        previousSnapshot = snapshot

        guard let previous else {
            return bootstrapSamples(timestamp: date, byInterface: byInterface)
        }

        let elapsed = max(0.001, date.timeIntervalSince(previous.timestamp))

        let ratesByInterface = Self.ratesByInterface(
            current: byInterface,
            previous: previous.byInterface,
            elapsed: elapsed
        )
        let aggregateRates = ratesByInterface.values.reduce(into: (inbound: 0.0, outbound: 0.0)) { totals, rates in
            totals.inbound += rates.inboundBytesPerSecond
            totals.outbound += rates.outboundBytesPerSecond
        }

        var samples: [MetricSample] = [
            MetricSample(metricID: .networkInBytesPerSec, timestamp: date, value: aggregateRates.inbound, unit: .bytesPerSecond),
            MetricSample(metricID: .networkOutBytesPerSec, timestamp: date, value: aggregateRates.outbound, unit: .bytesPerSecond)
        ]

        for interface in byInterface.keys.sorted() {
            let rates = ratesByInterface[interface] ?? InterfaceRates(inboundBytesPerSecond: 0, outboundBytesPerSecond: 0)

            samples.append(
                MetricSample(
                    metricID: .networkInterfaceInBytesPerSec(interface),
                    timestamp: date,
                    value: rates.inboundBytesPerSecond,
                    unit: .bytesPerSecond
                )
            )
            samples.append(
                MetricSample(
                    metricID: .networkInterfaceOutBytesPerSec(interface),
                    timestamp: date,
                    value: rates.outboundBytesPerSecond,
                    unit: .bytesPerSecond
                )
            )
        }

        return samples
    }

    static func bytesPerSecond(current: UInt64, previous: UInt64, elapsed: TimeInterval) -> Double {
        guard elapsed > 0, current >= previous else { return 0 }
        return Double(current - previous) / elapsed
    }

    static func ratesByInterface(
        current: [String: InterfaceCounters],
        previous: [String: InterfaceCounters],
        elapsed: TimeInterval
    ) -> [String: InterfaceRates] {
        current.reduce(into: [:]) { rates, entry in
            let (interface, counters) = entry
            guard let previousCounters = previous[interface] else {
                rates[interface] = InterfaceRates(inboundBytesPerSecond: 0, outboundBytesPerSecond: 0)
                return
            }

            rates[interface] = InterfaceRates(
                inboundBytesPerSecond: bytesPerSecond(
                    current: counters.inBytes,
                    previous: previousCounters.inBytes,
                    elapsed: elapsed
                ),
                outboundBytesPerSecond: bytesPerSecond(
                    current: counters.outBytes,
                    previous: previousCounters.outBytes,
                    elapsed: elapsed
                )
            )
        }
    }

    private func bootstrapSamples(
        timestamp: Date,
        byInterface: [String: InterfaceCounters]
    ) -> [MetricSample] {
        var samples: [MetricSample] = [
            MetricSample(metricID: .networkInBytesPerSec, timestamp: timestamp, value: 0, unit: .bytesPerSecond),
            MetricSample(metricID: .networkOutBytesPerSec, timestamp: timestamp, value: 0, unit: .bytesPerSecond)
        ]

        for interface in byInterface.keys.sorted() {
            samples.append(
                MetricSample(
                    metricID: .networkInterfaceInBytesPerSec(interface),
                    timestamp: timestamp,
                    value: 0,
                    unit: .bytesPerSecond
                )
            )
            samples.append(
                MetricSample(
                    metricID: .networkInterfaceOutBytesPerSec(interface),
                    timestamp: timestamp,
                    value: 0,
                    unit: .bytesPerSecond
                )
            )
        }

        return samples
    }

    private func readCounters() throws -> [String: InterfaceCounters] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let start = addrs else {
            throw ProviderError.unavailable("Unable to read network interfaces")
        }

        defer { freeifaddrs(start) }

        var byInterface: [String: InterfaceCounters] = [:]

        var cursor: UnsafeMutablePointer<ifaddrs>? = start
        while let iface = cursor {
            let flags = Int32(iface.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp,
               !isLoopback,
               let addr = iface.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK),
               let dataPointer = iface.pointee.ifa_data,
               let namePointer = iface.pointee.ifa_name {
                let name = String(cString: namePointer)
                let networkData = dataPointer.assumingMemoryBound(to: if_data.self).pointee
                let inBytes = UInt64(networkData.ifi_ibytes)
                let outBytes = UInt64(networkData.ifi_obytes)

                byInterface[name] = InterfaceCounters(inBytes: inBytes, outBytes: outBytes)
            }

            cursor = iface.pointee.ifa_next
        }

        return byInterface
    }
}
