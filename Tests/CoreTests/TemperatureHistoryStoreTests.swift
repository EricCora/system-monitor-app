import Foundation
import XCTest
import SQLite3
@testable import PulseBarCore

final class TemperatureHistoryStoreTests: XCTestCase {
    func testCompactsOldSensorHistoryWithWeightedAveragesAndPreservesGaps() async throws {
        let url = tempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 1_800_400_000)
        let oldMinute = Int64((now.timeIntervalSince1970 - 16 * 60 * 60) / 60) * 60
        let sensorID = "iohid:temperatureCelsius:rollup-sensor"
        let store = TemperatureHistoryStore(databaseURL: url, initialMaintenanceNow: now)
        await store.append(channels: [
            reading(sensorID: sensorID, timestamp: oldMinute + 10, value: 10),
            reading(sensorID: sensorID, timestamp: oldMinute + 20, value: 20),
            reading(sensorID: sensorID, timestamp: oldMinute + 70, value: 80),
            reading(sensorID: sensorID, timestamp: oldMinute + 2 * 60 * 60, value: 88),
            reading(sensorID: sensorID, timestamp: Int64(now.timeIntervalSince1970) - 10, value: 100)
        ], now: now)

        let points = await store.series(
            sensorID: sensorID,
            channelType: .temperatureCelsius,
            window: .oneMonth,
            now: now.addingTimeInterval(61),
            maxPoints: 100
        )
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points.first?.value ?? -1, 110.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(points.first?.timestamp.timeIntervalSince1970 ?? 0, TimeInterval(oldMinute + 70), accuracy: 1)

        let rollups = try sensorRollups(at: url, sensorID: sensorID)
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
        XCTAssertEqual(rollups[1].minTimestamp, oldMinute + 70)
        XCTAssertEqual(rollups[1].max, 80, accuracy: 0.001)
        XCTAssertEqual(rollups[1].maxTimestamp, oldMinute + 70)
        XCTAssertEqual(try scalarInt64(at: url, sql: "SELECT COUNT(*) FROM sensor_samples WHERE ts >= \(Int64(now.timeIntervalSince1970) - 6 * 60 * 60);"), 1)
    }

    func testSensorBatchFailureRollsBackAndRemainsVisibleUntilSuccessfulWrite() async throws {
        let url = tempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 1_800_500_000)
        let sensorID = "iohid:temperatureCelsius:rollback-sensor"
        let store = TemperatureHistoryStore(databaseURL: url, initialMaintenanceNow: now)
        try executeSQL(at: url, sql: "CREATE TRIGGER reject_sensor BEFORE INSERT ON sensor_samples BEGIN SELECT RAISE(ABORT, 'injected sensor failure'); END;")

        await store.append(channels: [
            reading(sensorID: sensorID, timestamp: Int64(now.timeIntervalSince1970), value: 40),
            reading(sensorID: sensorID, timestamp: Int64(now.timeIntervalSince1970) + 1, value: 41)
        ], now: now)
        let appendError = await store.startupError()
        XCTAssertTrue(appendError?.contains("injected sensor failure") == true)
        XCTAssertEqual(try scalarInt64(at: url, sql: "SELECT COUNT(*) FROM sensor_samples;"), 0)

        try executeSQL(at: url, sql: "DROP TRIGGER reject_sensor;")
        await store.append(channels: [reading(sensorID: sensorID, timestamp: Int64(now.timeIntervalSince1970), value: 40)], now: now)
        let clearedError = await store.startupError()
        XCTAssertNil(clearedError)
        XCTAssertEqual(try scalarInt64(at: url, sql: "SELECT COUNT(*) FROM sensor_samples;"), 1)
    }

    func testStoresAndReadsRawOneHourSeries() async throws {
        let url = tempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let store = TemperatureHistoryStore(databaseURL: url)
        let startupError = await store.startupError()
        XCTAssertNil(startupError)

        let sensorID = "iohid:temperatureCelsius:test-sensor"
        let now = Date()

        let channels = (0..<5).map { index in
            SensorReading(
                id: sensorID,
                rawName: "Test Sensor",
                displayName: "Test Sensor",
                category: .cpu,
                channelType: .temperatureCelsius,
                value: 40 + Double(index),
                source: "iohid",
                timestamp: now.addingTimeInterval(Double(index))
            )
        }

        await store.append(channels: channels)
        let points = await store.series(
            sensorID: sensorID,
            channelType: .temperatureCelsius,
            window: .oneHour,
            now: now.addingTimeInterval(10),
            maxPoints: 100
        )

        XCTAssertEqual(points.count, 5)
        XCTAssertEqual(points.first?.value ?? -1, 40, accuracy: 0.001)
        XCTAssertEqual(points.last?.value ?? -1, 44, accuracy: 0.001)
    }

    func testTwentyFourHourWindowBucketsByMinute() async throws {
        let url = tempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let store = TemperatureHistoryStore(databaseURL: url)
        let startupError = await store.startupError()
        XCTAssertNil(startupError)

        let sensorID = "iohid:temperatureCelsius:bucket-sensor"
        let roundedMinute = floor(Date().timeIntervalSince1970 / 60) * 60
        let base = Date(timeIntervalSince1970: roundedMinute)

        let channels = [
            SensorReading(
                id: sensorID,
                rawName: "Bucket Sensor",
                displayName: "Bucket Sensor",
                category: .cpu,
                channelType: .temperatureCelsius,
                value: 50,
                source: "iohid",
                timestamp: base
            ),
            SensorReading(
                id: sensorID,
                rawName: "Bucket Sensor",
                displayName: "Bucket Sensor",
                category: .cpu,
                channelType: .temperatureCelsius,
                value: 54,
                source: "iohid",
                timestamp: base.addingTimeInterval(20)
            ),
            SensorReading(
                id: sensorID,
                rawName: "Bucket Sensor",
                displayName: "Bucket Sensor",
                category: .cpu,
                channelType: .temperatureCelsius,
                value: 60,
                source: "iohid",
                timestamp: base.addingTimeInterval(70)
            )
        ]

        await store.append(channels: channels)
        let points = await store.series(
            sensorID: sensorID,
            channelType: .temperatureCelsius,
            window: .oneDay,
            now: base.addingTimeInterval(120),
            maxPoints: 100
        )

        XCTAssertGreaterThanOrEqual(points.count, 2)
        if points.count >= 2 {
            XCTAssertEqual(points[0].value, 52, accuracy: 0.001)
            XCTAssertEqual(points[1].value, 60, accuracy: 0.001)
        }
    }

    func testSeriesRespectsMaxPointsCap() async throws {
        let url = tempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let store = TemperatureHistoryStore(databaseURL: url)
        let startupError = await store.startupError()
        XCTAssertNil(startupError)

        let sensorID = "iohid:temperatureCelsius:max-points-sensor"
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let channels = (0..<1_800).map { index in
            SensorReading(
                id: sensorID,
                rawName: "Max Points Sensor",
                displayName: "Max Points Sensor",
                category: .cpu,
                channelType: .temperatureCelsius,
                value: 55 + Double(index % 10),
                source: "iohid",
                timestamp: base.addingTimeInterval(Double(index))
            )
        }

        await store.append(channels: channels)
        let points = await store.series(
            sensorID: sensorID,
            channelType: .temperatureCelsius,
            window: .oneHour,
            now: base.addingTimeInterval(1_801),
            maxPoints: 900
        )

        XCTAssertLessThanOrEqual(points.count, 900)
    }

    private func tempDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("pulsebar-history-\(UUID().uuidString).sqlite3")
    }

    private func reading(sensorID: String, timestamp: Int64, value: Double) -> SensorReading {
        SensorReading(
            id: sensorID,
            rawName: "Rollup Sensor",
            displayName: "Rollup Sensor",
            category: .cpu,
            channelType: .temperatureCelsius,
            value: value,
            source: "iohid",
            timestamp: Date(timeIntervalSince1970: TimeInterval(timestamp))
        )
    }

    private func sensorRollups(at url: URL, sensorID: String) throws -> [(count: Int64, min: Double, minTimestamp: Int64, max: Double, maxTimestamp: Int64, firstTimestamp: Int64, lastTimestamp: Int64)] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT sample_count, min_value, min_ts, max_value, max_ts, first_ts, last_ts FROM sensor_rollups WHERE sensor_id = ? ORDER BY bucket_ts;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (sensorID as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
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
}
