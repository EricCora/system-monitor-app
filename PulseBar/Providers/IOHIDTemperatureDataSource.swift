import Foundation
import Darwin

public struct IOHIDTemperatureDataSource: TemperatureDataSource {
    private let minimumValidCelsius: Double
    private let maximumValidCelsius: Double
    private let injectedAPI: IOHIDDynamicAPI?
    private let session = IOHIDSession()

    init(api: IOHIDDynamicAPI) {
        minimumValidCelsius = 1
        maximumValidCelsius = 125
        injectedAPI = api
    }

    public init(
        minimumValidCelsius: Double = 0,
        maximumValidCelsius: Double = 125
    ) {
        self.minimumValidCelsius = minimumValidCelsius
        self.maximumValidCelsius = maximumValidCelsius
        self.injectedAPI = nil
    }

    public func readTemperatures() async throws -> PowermetricsTemperatureReading {
        let api = try injectedAPI ?? IOHIDSymbolLoader.api.get()

        let sensors = try session.withServices(api: api, now: Date()) { services in
            var sensors: [HIDSensorTemperature] = []
            sensors.reserveCapacity(services.count)

            for service in services {
                guard let event = api.copyEvent(service.pointer, kIOHIDEventTypeTemperature, 0, 0) else {
                    continue
                }
                defer {
                    Unmanaged<AnyObject>.fromOpaque(event).release()
                }

                let rawValue = api.getFloatValue(event, kIOHIDEventFieldTemperatureLevel)
                guard rawValue.isFinite,
                      rawValue >= minimumValidCelsius,
                      rawValue <= maximumValidCelsius else {
                    continue
                }

                sensors.append(HIDSensorTemperature(name: service.name, celsius: rawValue))
            }
            return sensors
        }

        guard !sensors.isEmpty else {
            throw ProviderError.parsingFailed("No valid Celsius temperatures found in IOHID sensor output")
        }

        let timestamp = Date()
        let sortedReadings = sensors
            .sorted { lhs, rhs in
                if lhs.celsius != rhs.celsius {
                    return lhs.celsius > rhs.celsius
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        let channelReadings = sortedReadings.map { sensor in
            SensorReading(
                id: PowermetricsTemperatureReading.makeStableID(
                    from: sensor.name,
                    source: "iohid",
                    channelType: .temperatureCelsius
                ),
                rawName: sensor.name,
                displayName: sensor.name,
                category: categorizeSensor(named: sensor.name),
                channelType: .temperatureCelsius,
                value: sensor.celsius,
                source: "iohid",
                timestamp: timestamp
            )
        }
        let legacyReadings = sortedReadings.map { TemperatureSensorReading(name: $0.name, celsius: $0.celsius) }
        let primary = preferredPrimarySensor(from: sensors)?.celsius ?? sensors[0].celsius
        let maximum = sortedReadings.first?.celsius ?? primary

        return PowermetricsTemperatureReading(
            primaryCelsius: primary,
            maxCelsius: maximum,
            sensorCount: sortedReadings.count,
            sensors: legacyReadings,
            channels: channelReadings,
            source: "iohid"
        )
    }

    private func preferredPrimarySensor(from sensors: [HIDSensorTemperature]) -> HIDSensorTemperature? {
        sensors.min { lhs, rhs in
            let left = primaryPriority(for: lhs.name)
            let right = primaryPriority(for: rhs.name)
            if left != right {
                return left < right
            }
            return lhs.celsius > rhs.celsius
        }
    }

    private func primaryPriority(for name: String) -> Int {
        let lower = name.lowercased()
        if lower.contains("pmgr soc die") {
            return 0
        }
        if lower.contains("soc mtr") {
            return 1
        }
        if lower.contains("tdie") {
            return 2
        }
        if lower.contains("gpu mtr") {
            return 3
        }
        if lower.contains("ane") {
            return 4
        }
        if lower.contains("nand") {
            return 5
        }
        return 10
    }

    private func categorizeSensor(named name: String) -> SensorCategory {
        let lower = name.lowercased()
        if lower.contains("gpu") {
            return .gpu
        }
        if lower.contains("ane") {
            return .ane
        }
        if lower.contains("soc") || lower.contains("pmgr") {
            return .soc
        }
        if lower.contains("nand") || lower.contains("ssd") {
            return .storage
        }
        if lower.contains("battery") || lower.contains("gas gauge") {
            return .battery
        }
        if lower.contains("cpu") || lower.contains("pacc") || lower.contains("eacc") || lower.contains("pmu") {
            return .cpu
        }
        return .other
    }
}

private struct HIDSensorTemperature: Sendable {
    let name: String
    let celsius: Double
}

private enum IOHIDSymbolLoader {
    static let api: Result<IOHIDDynamicAPI, ProviderError> = {
        do {
            return .success(try IOHIDDynamicAPI.load())
        } catch let error as ProviderError {
            return .failure(error)
        } catch {
            return .failure(.unavailable("Failed to initialize IOHID symbols: \(error.localizedDescription)"))
        }
    }()
}

/// Holds the HID client and sensor list between reads. Creating a client and
/// copying every sensor name on each tick was most of the cost of a read.
private final class IOHIDSession: @unchecked Sendable {
    struct Service {
        let pointer: UnsafeMutableRawPointer
        let name: String
    }

    private let refreshInterval: TimeInterval = 60
    private let lock = NSLock()
    private var client: UnsafeMutableRawPointer?
    private var serviceList: CFArray?
    private var services: [Service] = []
    private var refreshedAt: Date?

    deinit {
        if let client {
            Unmanaged<AnyObject>.fromOpaque(client).release()
        }
    }

    func withServices<T: Collection>(
        api: IOHIDDynamicAPI,
        now: Date,
        _ body: ([Service]) throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }

        try refreshIfNeeded(api: api, now: now)
        let result = try body(services)
        if result.isEmpty {
            // Sensors can disappear across sleep; look them up again on the next read.
            refreshedAt = nil
        }
        return result
    }

    private func refreshIfNeeded(api: IOHIDDynamicAPI, now: Date) throws {
        if let refreshedAt,
           now >= refreshedAt,
           now.timeIntervalSince(refreshedAt) < refreshInterval {
            return
        }

        let activeClient: UnsafeMutableRawPointer
        if let client {
            activeClient = client
        } else {
            guard let created = api.createClient(kCFAllocatorDefault) else {
                throw ProviderError.unavailable("Failed to create IOHID event system client")
            }
            let matching: [String: Any] = [
                "PrimaryUsagePage": Int(kIOHIDVendorUsagePage),
                "PrimaryUsage": Int(kIOHIDTemperatureUsage)
            ]
            api.setMatching(created, matching as CFDictionary)
            client = created
            activeClient = created
        }

        guard let list = api.copyServices(activeClient)?.takeRetainedValue() else {
            throw ProviderError.unavailable("IOHID temperature services unavailable")
        }

        var refreshed: [Service] = []
        for index in 0..<CFArrayGetCount(list) {
            guard let unmanaged = CFArrayGetValueAtIndex(list, index) else {
                continue
            }
            let pointer = UnsafeMutableRawPointer(mutating: unmanaged)
            refreshed.append(Service(pointer: pointer, name: Self.readName(of: pointer, api: api)))
        }

        // `serviceList` keeps the pointers in `services` alive.
        serviceList = list
        services = refreshed
        refreshedAt = now
    }

    private static func readName(of service: UnsafeMutableRawPointer, api: IOHIDDynamicAPI) -> String {
        guard let property = api.copyProperty(service, "Product" as CFString)?.takeRetainedValue(),
              let string = property as? String,
              !string.isEmpty else {
            return "unknown"
        }
        return string
    }
}

struct IOHIDDynamicAPI: @unchecked Sendable {
    typealias CreateClientFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer?, CFDictionary?) -> Void
    typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer?) -> Unmanaged<CFArray>?
    typealias CopyPropertyFn = @convention(c) (UnsafeMutableRawPointer?, CFString) -> Unmanaged<CFTypeRef>?
    typealias CopyEventFn = @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int32) -> UnsafeMutableRawPointer?
    typealias GetFloatValueFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Double

    let createClient: CreateClientFn
    let setMatching: SetMatchingFn
    let copyServices: CopyServicesFn
    let copyProperty: CopyPropertyFn
    let copyEvent: CopyEventFn
    let getFloatValue: GetFloatValueFn

    static func load() throws -> IOHIDDynamicAPI {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            throw ProviderError.unavailable("Unable to load IOKit for IOHID temperature sensors")
        }

        guard
            let createClient: CreateClientFn = symbol(handle: handle, named: "IOHIDEventSystemClientCreate"),
            let setMatching: SetMatchingFn = symbol(handle: handle, named: "IOHIDEventSystemClientSetMatching"),
            let copyServices: CopyServicesFn = symbol(handle: handle, named: "IOHIDEventSystemClientCopyServices"),
            let copyProperty: CopyPropertyFn = symbol(handle: handle, named: "IOHIDServiceClientCopyProperty"),
            let copyEvent: CopyEventFn = symbol(handle: handle, named: "IOHIDServiceClientCopyEvent"),
            let getFloatValue: GetFloatValueFn = symbol(handle: handle, named: "IOHIDEventGetFloatValue")
        else {
            throw ProviderError.unavailable("Required IOHID temperature symbols are unavailable on this macOS build")
        }

        // Keep the image loaded for process lifetime; unloading would invalidate function pointers.
        _ = handle

        return IOHIDDynamicAPI(
            createClient: createClient,
            setMatching: setMatching,
            copyServices: copyServices,
            copyProperty: copyProperty,
            copyEvent: copyEvent,
            getFloatValue: getFloatValue
        )
    }

    private static func symbol<T>(handle: UnsafeMutableRawPointer, named name: String) -> T? {
        guard let rawSymbol = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(rawSymbol, to: T.self)
    }
}

private let kIOHIDVendorUsagePage: Int32 = 0xFF00
private let kIOHIDTemperatureUsage: Int32 = 5
private let kIOHIDEventTypeTemperature: Int64 = 0x0F
private let kIOHIDEventFieldTemperatureLevel: Int32 = Int32(kIOHIDEventTypeTemperature << 16)
