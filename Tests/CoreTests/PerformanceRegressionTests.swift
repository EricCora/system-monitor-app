import XCTest
import SQLite3
@testable import PulseBarCore

final class PerformanceRegressionTests: XCTestCase {
    // MARK: History writes

    func testMetricHistoryBuffersWritesUntilFlushInterval() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MetricHistoryStore(databaseURL: url, initialMaintenanceNow: start, writeFlushInterval: 60)

        await store.append(samples: [metric(.cpuTotalPercent, at: start, value: 10)], now: start)
        await store.append(samples: [metric(.cpuTotalPercent, at: start.addingTimeInterval(2), value: 20)], now: start.addingTimeInterval(2))
        XCTAssertEqual(try rowCount(in: "metric_samples", at: url), 0, "samples must stay buffered inside the flush interval")

        await store.append(samples: [metric(.cpuTotalPercent, at: start.addingTimeInterval(61), value: 30)], now: start.addingTimeInterval(61))
        XCTAssertEqual(try rowCount(in: "metric_samples", at: url), 3)
    }

    func testMetricHistoryReadsIncludeBufferedSamples() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MetricHistoryStore(databaseURL: url, initialMaintenanceNow: start, writeFlushInterval: 60)

        await store.append(samples: [metric(.cpuTotalPercent, at: start, value: 42)], now: start)

        let series = await store.samples(for: .cpuTotalPercent, window: .oneHour, now: start.addingTimeInterval(1))
        let latest = await store.latestByMetric()
        XCTAssertEqual(series.last?.value, 42)
        XCTAssertEqual(latest[.cpuTotalPercent]?.value, 42)
    }

    func testMetricHistoryCloseFlushesBufferedSamplesAndRemovesSidecars() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MetricHistoryStore(databaseURL: url, initialMaintenanceNow: start, writeFlushInterval: 60)

        await store.append(samples: [metric(.cpuTotalPercent, at: start, value: 42)], now: start)
        await store.close()

        // Check first: opening a WAL database read-only recreates its sidecars.
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        XCTAssertEqual(try rowCount(in: "metric_samples", at: url), 1)
    }

    func testMetricHistorySkipsLiveOnlyMetrics() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MetricHistoryStore(databaseURL: url, initialMaintenanceNow: start)

        await store.append(samples: [
            metric(.cpuCorePercent(0), at: start, value: 1),
            metric(.networkInterfaceInBytesPerSec("utun3"), at: start, value: 2),
            metric(.networkInterfaceOutBytesPerSec("utun3"), at: start, value: 3),
            metric(.cpuTotalPercent, at: start, value: 4)
        ], now: start)

        XCTAssertEqual(try rowCount(in: "metric_samples", at: url), 1)
        XCTAssertEqual(try rowCount(in: "latest_metric_samples", at: url), 1)
    }

    func testTemperatureHistoryBuffersWritesUntilFlushInterval() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = TemperatureHistoryStore(databaseURL: url, initialMaintenanceNow: start, writeFlushInterval: 60)

        await store.append(channels: [sensor(at: start)], now: start)
        XCTAssertEqual(try rowCount(in: "sensor_samples", at: url), 0)

        await store.append(channels: [sensor(at: start.addingTimeInterval(61))], now: start.addingTimeInterval(61))
        XCTAssertEqual(try rowCount(in: "sensor_samples", at: url), 2)

        await store.append(channels: [sensor(at: start.addingTimeInterval(63))], now: start.addingTimeInterval(63))
        await store.close()
        XCTAssertEqual(try rowCount(in: "sensor_samples", at: url), 3)
    }

    func testMemoryHistoryBuffersWritesUntilFlushInterval() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MemoryHistoryStore(databaseURL: url, initialMaintenanceNow: start, writeFlushInterval: 60)

        await store.append(point: memoryPoint(at: start), now: start)
        XCTAssertEqual(try rowCount(in: "memory_samples", at: url), 0)

        await store.append(point: memoryPoint(at: start.addingTimeInterval(61)), now: start.addingTimeInterval(61))
        XCTAssertEqual(try rowCount(in: "memory_samples", at: url), 2)

        await store.append(point: memoryPoint(at: start.addingTimeInterval(63)), now: start.addingTimeInterval(63))
        await store.close()
        XCTAssertEqual(try rowCount(in: "memory_samples", at: url), 3)
    }

    func testHistoryStoresUseWriteAheadLogging() async throws {
        let metricURL = temporaryDatabaseURL()
        let temperatureURL = temporaryDatabaseURL()
        let memoryURL = temporaryDatabaseURL()
        let metricStore = MetricHistoryStore(databaseURL: metricURL)
        let temperatureStore = TemperatureHistoryStore(databaseURL: temperatureURL)
        let memoryStore = MemoryHistoryStore(databaseURL: memoryURL)

        XCTAssertEqual(try journalMode(at: metricURL), "wal")
        XCTAssertEqual(try journalMode(at: temperatureURL), "wal")
        XCTAssertEqual(try journalMode(at: memoryURL), "wal")
        _ = (metricStore, temperatureStore, memoryStore)
    }

    func testMetricHistoryRunsMaintenanceOnItsConfiguredInterval() async throws {
        let url = temporaryDatabaseURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = MetricHistoryStore(databaseURL: url, initialMaintenanceNow: start, maintenanceInterval: 600)
        let old = start.addingTimeInterval(-7 * 60 * 60)

        await store.append(samples: [metric(.cpuTotalPercent, at: old, value: 10)], now: start)
        await store.append(samples: [metric(.cpuTotalPercent, at: start.addingTimeInterval(61), value: 20)], now: start.addingTimeInterval(61))
        XCTAssertEqual(try rowCount(in: "metric_rollups", at: url), 0, "rollups must wait for the maintenance interval")

        await store.append(samples: [metric(.cpuTotalPercent, at: start.addingTimeInterval(601), value: 30)], now: start.addingTimeInterval(601))
        XCTAssertEqual(try rowCount(in: "metric_rollups", at: url), 1)
    }

    func testHistoryConnectionsCheckpointInfrequently() throws {
        let url = temporaryDatabaseURL()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try HistoryStoreSQLite.configure(db: try XCTUnwrap(db), isNewDatabase: true)

        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA wal_autocheckpoint;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertGreaterThanOrEqual(sqlite3_column_int(statement, 0), 4000, "checkpoints rewrite the busiest pages, so batch them")
    }

    // MARK: Provider cost

    func testDiskFreeSpaceIsReadOnceWithinCacheWindow() async throws {
        let reads = Counter()
        let provider = DiskProvider(freeSpaceReader: {
            reads.increment()
            return 1_000
        })
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        _ = try await provider.sample(at: start)
        _ = try await provider.sample(at: start.addingTimeInterval(2))
        _ = try await provider.sample(at: start.addingTimeInterval(59))
        XCTAssertEqual(reads.value, 1)

        _ = try await provider.sample(at: start.addingTimeInterval(61))
        XCTAssertEqual(reads.value, 2)
    }

    func testIOHIDReadsReuseClientAndSensorNames() async throws {
        StubHID.reset()
        let source = IOHIDTemperatureDataSource(api: StubHID.api)

        for _ in 0..<3 {
            let reading = try await source.readTemperatures()
            XCTAssertEqual(reading.sensorCount, 2)
        }

        XCTAssertEqual(StubHID.clientsCreated, 1)
        XCTAssertEqual(StubHID.serviceListsCopied, 1)
        XCTAssertEqual(StubHID.namesCopied, 2)
        XCTAssertEqual(StubHID.eventsCopied, 6)
    }

    // MARK: Sampling loop

    func testSlowProviderDoesNotDelayFastProviders() async throws {
        let recorder = BatchRecorder()
        let fast = TimedProvider(providerID: "fast", delayNanoseconds: 0, metricID: .cpuTotalPercent)
        let slow = TimedProvider(providerID: "slow", delayNanoseconds: 1_500_000_000, metricID: .memoryUsedBytes)
        let engine = SamplingEngine(providers: [fast, slow], store: TimeSeriesStore(defaultCapacity: 16), intervalSeconds: 1)
        await engine.setOnBatch { batch in await recorder.record(batch) }

        await engine.start()
        defer { Task { await engine.stop() } }

        try await Task.sleep(nanoseconds: 800_000_000)
        let early = await recorder.batches
        XCTAssertTrue(early.contains { $0.samples.contains { $0.metricID == .cpuTotalPercent } }, "fast samples must not wait for the slow provider")
        XCTAssertFalse(early.contains { $0.samples.contains { $0.metricID == .memoryUsedBytes } })

        try await Task.sleep(nanoseconds: 1_400_000_000)
        let late = await recorder.batches
        XCTAssertTrue(late.contains { $0.samples.contains { $0.metricID == .memoryUsedBytes } }, "slow samples must still arrive")
        let peakCalls = await slow.maximumConcurrentCalls()
        XCTAssertEqual(peakCalls, 1, "a provider still running must not be sampled again")
    }

    // MARK: Helpers

    private func temporaryDatabaseURL() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("history.sqlite")
    }

    private func metric(_ id: MetricID, at date: Date, value: Double) -> MetricSample {
        MetricSample(metricID: id, timestamp: date, value: value, unit: .percent)
    }

    private func sensor(at date: Date) -> SensorReading {
        SensorReading(
            id: "sensor",
            rawName: "Sensor",
            displayName: "Sensor",
            category: .cpu,
            channelType: .temperatureCelsius,
            value: 40,
            source: "iohid",
            timestamp: date
        )
    }

    private func memoryPoint(at date: Date) -> MemoryHistoryPoint {
        MemoryHistoryPoint(
            timestamp: date,
            appBytes: 1,
            wiredBytes: 1,
            activeBytes: 1,
            compressedBytes: 1,
            cacheBytes: 1,
            freeBytes: 1,
            totalBytes: 6,
            pressurePercent: 10
        )
    }

    private func rowCount(in table: String, at url: URL) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ProviderError.unavailable("Unable to open \(url.path)")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &statement, nil) == SQLITE_OK else {
            throw ProviderError.unavailable(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ProviderError.unavailable(String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func journalMode(at url: URL) throws -> String {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ProviderError.unavailable("Unable to open \(url.path)")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else {
            throw ProviderError.unavailable(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        return String(cString: text)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private actor BatchRecorder {
    private(set) var batches: [SamplingBatch] = []

    func record(_ batch: SamplingBatch) {
        batches.append(batch)
    }
}

private actor TimedProvider: MetricProvider {
    nonisolated let providerID: String
    private let delayNanoseconds: UInt64
    private let metricID: MetricID
    private var activeCalls = 0
    private var peakCalls = 0

    init(providerID: String, delayNanoseconds: UInt64, metricID: MetricID) {
        self.providerID = providerID
        self.delayNanoseconds = delayNanoseconds
        self.metricID = metricID
    }

    func sample(at date: Date) async throws -> [MetricSample] {
        activeCalls += 1
        peakCalls = max(peakCalls, activeCalls)
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        activeCalls -= 1
        return [MetricSample(metricID: metricID, timestamp: date, value: 1, unit: .percent)]
    }

    func maximumConcurrentCalls() -> Int {
        peakCalls
    }
}

/// C-convention stubs for the private IOHID entry points. They cannot capture
/// state, so call counts live in statics reset by each test.
private enum StubHID {
    nonisolated(unsafe) static var clientsCreated = 0
    nonisolated(unsafe) static var serviceListsCopied = 0
    nonisolated(unsafe) static var namesCopied = 0
    nonisolated(unsafe) static var eventsCopied = 0

    static func reset() {
        clientsCreated = 0
        serviceListsCopied = 0
        namesCopied = 0
        eventsCopied = 0
    }

    private static func retainedObject() -> UnsafeMutableRawPointer {
        Unmanaged.passRetained(NSObject()).toOpaque()
    }

    static let api = IOHIDDynamicAPI(
        createClient: { _ in
            StubHID.clientsCreated += 1
            return StubHID.retainedObject()
        },
        setMatching: { _, _ in },
        copyServices: { _ in
            StubHID.serviceListsCopied += 1
            let services = [NSObject(), NSObject()] as NSArray
            return Unmanaged.passRetained(services as CFArray)
        },
        copyProperty: { service, _ in
            StubHID.namesCopied += 1
            let name = "sensor-\(UInt(bitPattern: service))" as NSString
            return Unmanaged.passRetained(name as CFTypeRef)
        },
        copyEvent: { _, _, _, _ in
            StubHID.eventsCopied += 1
            return StubHID.retainedObject()
        },
        getFloatValue: { _, _ in 50 }
    )
}
