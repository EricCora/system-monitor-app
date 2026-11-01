import XCTest
import SQLite3
@testable import PulseBarCore

final class MetricHistoryStoreTests: XCTestCase {
    func testAppendAndQuerySeriesAcrossRelaunch() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("metric-history-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start)

        await store.append(samples: [
            MetricSample(metricID: .cpuUserPercent, timestamp: start, value: 20, unit: .percent),
            MetricSample(metricID: .cpuUserPercent, timestamp: start.addingTimeInterval(60), value: 40, unit: .percent)
        ], now: start.addingTimeInterval(60))

        let reopened = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start.addingTimeInterval(120))
        let series = await reopened.samples(
            for: .cpuUserPercent,
            window: .oneHour,
            now: start.addingTimeInterval(120),
            maxPoints: 10
        )

        XCTAssertEqual(series.count, 2)
        XCTAssertEqual(series.last?.value ?? -1, 40, accuracy: 0.01)
    }

    func testLatestByMetricReturnsMostRecentSample() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("metric-history-latest-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let start = Date(timeIntervalSince1970: 1_700_100_000)
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start)

        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start, value: 10, unit: .percent),
            MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(10), value: 33, unit: .percent)
        ], now: start.addingTimeInterval(10))

        let latest = await store.latestByMetric()
        XCTAssertEqual(latest[.cpuTotalPercent]?.value ?? -1, 33, accuracy: 0.01)
    }

    func testLegacyRawOnlyDatabaseBackfillsLatestCache() async throws {
        let databaseURL = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let now = Date(timeIntervalSince1970: 1_800_600_000)
        try seedLegacyRawOnlyMetricHistoryDatabase(at: databaseURL, sampleTime: now.addingTimeInterval(-10))

        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: now)
        let latest = await store.latestByMetric()

        XCTAssertEqual(latest[.cpuTotalPercent]?.value ?? -1, 64, accuracy: 0.001)
        XCTAssertEqual(latest[.cpuTotalPercent]?.timestamp, now.addingTimeInterval(-10))
    }

    func testLatestByMetricPersistsAcrossRelaunch() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("metric-history-latest-reopen-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let start = Date(timeIntervalSince1970: 1_700_200_000)
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start)

        await store.append(samples: [
            MetricSample(metricID: .cpuLoadAverage1, timestamp: start, value: 2.5, unit: .scalar),
            MetricSample(metricID: .cpuLoadAverage1, timestamp: start.addingTimeInterval(15), value: 4.25, unit: .scalar),
            MetricSample(metricID: .batteryChargePercent, timestamp: start.addingTimeInterval(20), value: 81, unit: .percent)
        ], now: start.addingTimeInterval(20))

        let reopened = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start.addingTimeInterval(30))
        let latest = await reopened.latestByMetric()

        XCTAssertEqual(latest[.cpuLoadAverage1]?.value ?? -1, 4.25, accuracy: 0.01)
        XCTAssertEqual(latest[.batteryChargePercent]?.value ?? -1, 81, accuracy: 0.01)
    }

    func testCompactsOldSamplesIntoWeightedMinuteRollupsAndKeepsRecentRawRows() async throws {
        let databaseURL = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldMinute = Int64((now.timeIntervalSince1970 - 16 * 60 * 60) / 60) * 60
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: now)

        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 10)), value: 10, unit: .percent),
            MetricSample(metricID: .cpuTotalPercent, timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 20)), value: 20, unit: .percent),
            MetricSample(metricID: .cpuTotalPercent, timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 70)), value: 80, unit: .percent),
            MetricSample(metricID: .cpuTotalPercent, timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 3 * 60 * 60)), value: 88, unit: .percent),
            MetricSample(metricID: .cpuTotalPercent, timestamp: now.addingTimeInterval(-10), value: 100, unit: .percent)
        ], now: now)

        let points = await store.samples(for: .cpuTotalPercent, window: .oneMonth, now: now.addingTimeInterval(61), maxPoints: 100)
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points.first?.value ?? -1, 110.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(points.first?.timestamp.timeIntervalSince1970 ?? 0, TimeInterval(oldMinute + 70), accuracy: 1)

        let rollups = try queryMetricRollups(at: databaseURL, metricID: "cpuTotalPercent")
        XCTAssertEqual(rollups.count, 2)
        XCTAssertEqual(rollups[0].count, 2)
        XCTAssertEqual(rollups[0].min, 10, accuracy: 0.001)
        XCTAssertEqual(rollups[0].minTimestamp, oldMinute + 10)
        XCTAssertEqual(rollups[0].max, 20, accuracy: 0.001)
        XCTAssertEqual(rollups[0].maxTimestamp, oldMinute + 20)
        XCTAssertEqual(rollups[0].firstTimestamp, oldMinute + 10)
        XCTAssertEqual(rollups[0].lastTimestamp, oldMinute + 20)
        XCTAssertEqual(rollups[1].count, 1)
        XCTAssertEqual(rollups[1].min, 80, accuracy: 0.001)
        XCTAssertEqual(rollups[1].max, 80, accuracy: 0.001)
        XCTAssertEqual(rollups[1].minTimestamp, oldMinute + 70)
        XCTAssertEqual(rollups[1].maxTimestamp, oldMinute + 70)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_samples WHERE ts >= \(Int64(now.timeIntervalSince1970) - 6 * 60 * 60);"), 1)
    }

    func testExpiredMetricHistoryIsRemovedAndAppendFailureRollsBackBatch() async throws {
        let databaseURL = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: now)
        try executeSQL(at: databaseURL, sql: expiredMetricRollupInsertSQL(now: now))

        let expiredSamples = (0..<2_500).map { offset in
            MetricSample(
                metricID: .cpuTotalPercent,
                timestamp: now.addingTimeInterval(-31 * 24 * 60 * 60 + Double(offset)),
                value: Double(offset % 100),
                unit: .percent
            )
        }
        await store.append(samples: expiredSamples, now: now.addingTimeInterval(61))
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_samples;"), 0)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_rollups;"), 0)

        try executeSQL(at: databaseURL, sql: "CREATE TRIGGER reject_metric BEFORE INSERT ON metric_samples BEGIN SELECT RAISE(ABORT, 'injected metric failure'); END;")
        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: now, value: 25, unit: .percent),
            MetricSample(metricID: .cpuUserPercent, timestamp: now, value: 10, unit: .percent)
        ], now: now.addingTimeInterval(122))
        let injectedError = await store.startupError()
        XCTAssertTrue(injectedError?.contains("injected metric failure") == true)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_samples;"), 0)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM latest_metric_samples;"), 0)

        try executeSQL(at: databaseURL, sql: "DROP TRIGGER reject_metric;")
        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: now, value: 25, unit: .percent)
        ], now: now.addingTimeInterval(183))
        let recoveredError = await store.startupError()
        XCTAssertNil(recoveredError)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_samples;"), 1)
    }

    func testMetricBatchWaitsForBusyWriterAndReportsLockFailure() async throws {
        let databaseURL = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let now = Date(timeIntervalSince1970: 1_800_200_000)
        let store = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: now)
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &blocker), SQLITE_OK)
        defer { sqlite3_close(blocker) }
        XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: now, value: 25, unit: .percent)
        ], now: now)
        let lockError = await store.startupError()
        XCTAssertTrue(lockError?.localizedCaseInsensitiveContains("locked") == true)
        XCTAssertEqual(try scalarInt64(at: databaseURL, sql: "SELECT COUNT(*) FROM metric_samples;"), 0)

        XCTAssertEqual(sqlite3_exec(blocker, "COMMIT;", nil, nil, nil), SQLITE_OK)
        await store.append(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: now, value: 25, unit: .percent)
        ], now: now)
        let clearedLockError = await store.startupError()
        XCTAssertNil(clearedLockError)
    }

    func testReopenInvalidatesLegacyMemoryPressureHistoryOnlyOnce() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("metric-history-pressure-migration-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let start = Date(timeIntervalSince1970: 1_700_300_000)
        try seedLegacyMetricHistoryDatabase(at: databaseURL, start: start)

        let reopened = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start.addingTimeInterval(10))
        let pressureSeries = await reopened.samples(
            for: .memoryPressureLevel,
            window: .oneHour,
            now: start.addingTimeInterval(10),
            maxPoints: 10
        )
        let latestAfterMigration = await reopened.latestByMetric()

        XCTAssertTrue(pressureSeries.isEmpty)
        XCTAssertNil(latestAfterMigration[.memoryPressureLevel])
        XCTAssertEqual(latestAfterMigration[.cpuTotalPercent]?.value ?? -1, 22, accuracy: 0.01)

        await reopened.append(samples: [
            MetricSample(metricID: .memoryPressureLevel, timestamp: start.addingTimeInterval(20), value: 55, unit: .percent)
        ], now: start.addingTimeInterval(20))

        let reopenedAgain = MetricHistoryStore(databaseURL: databaseURL, initialMaintenanceNow: start.addingTimeInterval(30))
        let migratedSeries = await reopenedAgain.samples(
            for: .memoryPressureLevel,
            window: .oneHour,
            now: start.addingTimeInterval(30),
            maxPoints: 10
        )

        XCTAssertEqual(migratedSeries.count, 1)
        XCTAssertEqual(migratedSeries.first?.value ?? -1, 55, accuracy: 0.01)
    }

    private func seedLegacyMetricHistoryDatabase(at databaseURL: URL, start: Date) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schemaSQL = """
        CREATE TABLE metric_samples(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, ts)
        );
        CREATE INDEX idx_metric_samples_lookup
            ON metric_samples(metric_id, ts);
        CREATE TABLE latest_metric_samples(
            metric_id TEXT PRIMARY KEY,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schemaSQL, nil, nil, nil), SQLITE_OK)

        let insertSQL = """
        INSERT INTO metric_samples(metric_id, unit, value, ts) VALUES
            ('memoryPressureLevel', 'percent', 91, \(Int64(start.timeIntervalSince1970))),
            ('cpuTotalPercent', 'percent', 22, \(Int64(start.timeIntervalSince1970)));
        INSERT INTO latest_metric_samples(metric_id, unit, value, ts) VALUES
            ('memoryPressureLevel', 'percent', 91, \(Int64(start.timeIntervalSince1970))),
            ('cpuTotalPercent', 'percent', 22, \(Int64(start.timeIntervalSince1970)));
        """
        XCTAssertEqual(sqlite3_exec(db, insertSQL, nil, nil, nil), SQLITE_OK)
    }

    private func seedLegacyRawOnlyMetricHistoryDatabase(at databaseURL: URL, sampleTime: Date) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let timestamp = Int64(sampleTime.timeIntervalSince1970)
        let sql = """
        CREATE TABLE metric_samples(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, ts)
        );
        INSERT INTO metric_samples(metric_id, unit, value, ts)
        VALUES ('cpuTotalPercent', 'percent', 64, \(timestamp));
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("metric-history-\(UUID().uuidString).sqlite")
    }

    private func queryMetricRollups(at url: URL, metricID: String) throws -> [(count: Int64, min: Double, minTimestamp: Int64, max: Double, maxTimestamp: Int64, firstTimestamp: Int64, lastTimestamp: Int64)] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT sample_count, min_value, min_ts, max_value, max_ts, first_ts, last_ts FROM metric_rollups WHERE metric_id = ? ORDER BY bucket_ts;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (metricID as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var rows: [(Int64, Double, Int64, Double, Int64, Int64, Int64)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((
                sqlite3_column_int64(statement, 0), sqlite3_column_double(statement, 1), sqlite3_column_int64(statement, 2),
                sqlite3_column_double(statement, 3), sqlite3_column_int64(statement, 4), sqlite3_column_int64(statement, 5), sqlite3_column_int64(statement, 6)
            ))
        }
        return rows
    }

    private func scalarInt64(at url: URL, sql: String) throws -> Int64 {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }

    private func executeSQL(at url: URL, sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func expiredMetricRollupInsertSQL(now: Date) -> String {
        let firstBucket = Int64(now.timeIntervalSince1970) - 33 * 24 * 60 * 60
        return """
        WITH RECURSIVE buckets(value) AS (
            SELECT 0
            UNION ALL
            SELECT value + 1 FROM buckets WHERE value < 2_499
        )
        INSERT INTO metric_rollups(
            metric_id, unit, bucket_ts, sample_count, value_sum, first_ts, last_ts,
            min_value, min_ts, max_value, max_ts
        )
        SELECT 'cpuTotalPercent', 'percent', \(firstBucket) + value * 60, 1, 1,
               \(firstBucket) + value * 60, \(firstBucket) + value * 60,
               1, \(firstBucket) + value * 60, 1, \(firstBucket) + value * 60
        FROM buckets;
        """
    }
}
