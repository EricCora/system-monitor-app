import XCTest
import SQLite3
@testable import PulseBarCore

final class MemoryHistoryStoreTests: XCTestCase {
    func testAgedMemoryHistoryUsesWeightedVectorRollupsAndPreservesGaps() async throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 1_800_300_000)
        let oldMinute = Int64((now.timeIntervalSince1970 - 16 * 60 * 60) / 60) * 60
        let store = MemoryHistoryStore(databaseURL: url, initialMaintenanceNow: now)

        await store.append(point: makePoint(timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 10)), appBytes: 100, wiredBytes: 200, activeBytes: 300, compressedBytes: 400, cacheBytes: 500, freeBytes: 600, totalBytes: 1_000, pressurePercent: 20), now: now)
        await store.append(point: makePoint(timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 20)), appBytes: 300, wiredBytes: 600, activeBytes: 900, compressedBytes: 1_200, cacheBytes: 1_500, freeBytes: 1_800, totalBytes: 3_000, pressurePercent: 60), now: now)
        await store.append(point: makePoint(timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 70)), appBytes: 700, wiredBytes: 1_400, activeBytes: 2_100, compressedBytes: 2_800, cacheBytes: 3_500, freeBytes: 4_200, totalBytes: 7_000, pressurePercent: 80), now: now)
        await store.append(point: makePoint(timestamp: Date(timeIntervalSince1970: TimeInterval(oldMinute + 2 * 60 * 60)), appBytes: 900, wiredBytes: 1_800, activeBytes: 2_700, compressedBytes: 3_600, cacheBytes: 4_500, freeBytes: 5_400, totalBytes: 9_000, pressurePercent: 90), now: now)
        await store.append(point: makePoint(timestamp: now.addingTimeInterval(-10), appBytes: 1_100, wiredBytes: 2_200, activeBytes: 3_300, compressedBytes: 4_400, cacheBytes: 5_500, freeBytes: 6_600, totalBytes: 11_000, pressurePercent: 95), now: now)

        let points = await store.series(window: .oneMonth, now: now.addingTimeInterval(61), maxPoints: 100)
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points.first?.appBytes ?? -1, 1_100.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(points.first?.wiredBytes ?? -1, 2 * (1_100.0 / 3.0), accuracy: 0.001)
        XCTAssertEqual(points.first?.totalBytes ?? -1, 11_000.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(points.first?.timestamp.timeIntervalSince1970 ?? 0, TimeInterval(oldMinute + 70), accuracy: 1)

        let rollup = try queryRollup(at: url)
        XCTAssertEqual(rollup.count, 3)
        XCTAssertEqual(rollup.firstTimestamp, oldMinute + 10)
        XCTAssertEqual(rollup.lastTimestamp, oldMinute + 70)
        XCTAssertEqual(try scalarInt64(at: url, sql: "SELECT COUNT(*) FROM memory_samples WHERE ts >= \(Int64(now.timeIntervalSince1970) - 6 * 60 * 60);"), 1)
    }

    func testAppendAndSeriesWithinWindow() async {
        let store = MemoryHistoryStore(databaseURL: temporaryDatabaseURL())
        let now = Date()

        await store.append(point: makePoint(timestamp: now.addingTimeInterval(-300), appBytes: 100, wiredBytes: 80, activeBytes: 120, compressedBytes: 40, cacheBytes: 20, freeBytes: 60, totalBytes: 400, pressurePercent: 55))
        await store.append(point: makePoint(timestamp: now.addingTimeInterval(-120), appBytes: 105, wiredBytes: 82, activeBytes: 122, compressedBytes: 41, cacheBytes: 21, freeBytes: 58, totalBytes: 400, pressurePercent: 56))
        await store.append(point: makePoint(timestamp: now.addingTimeInterval(-30), appBytes: 110, wiredBytes: 85, activeBytes: 126, compressedBytes: 43, cacheBytes: 22, freeBytes: 54, totalBytes: 400, pressurePercent: 58))

        let series = await store.series(window: .oneHour, now: now, maxPoints: 900)

        XCTAssertEqual(series.count, 3)
        XCTAssertLessThanOrEqual(
            abs((series.first?.timestamp.timeIntervalSince(now.addingTimeInterval(-300)) ?? 99)),
            1.0
        )
        XCTAssertLessThanOrEqual(
            abs((series.last?.timestamp.timeIntervalSince(now.addingTimeInterval(-30)) ?? 99)),
            1.0
        )
    }

    func testBucketedSeriesAndDownsampling() async {
        let store = MemoryHistoryStore(databaseURL: temporaryDatabaseURL())
        let now = Date()

        for offset in stride(from: 0, through: 3_600, by: 30) {
            let timestamp = now.addingTimeInterval(TimeInterval(-offset))
            await store.append(
                point: makePoint(
                    timestamp: timestamp,
                    appBytes: Double(200 + offset),
                    wiredBytes: 100,
                    activeBytes: 180,
                    compressedBytes: 70,
                    cacheBytes: 40,
                    freeBytes: 120,
                    totalBytes: 600,
                    pressurePercent: 65
                )
            )
        }

        let bucketed = await store.series(window: .oneDay, now: now, maxPoints: 900)
        let downsampled = await store.series(window: .oneDay, now: now, maxPoints: 8)

        XCTAssertFalse(bucketed.isEmpty)
        XCTAssertLessThan(bucketed.count, 121)
        XCTAssertLessThanOrEqual(downsampled.count, 8)
        XCTAssertLessThanOrEqual(downsampled.count, bucketed.count)
    }

    func testPrunesDataOlderThanRetentionWindow() async {
        let now = Date()
        let store = MemoryHistoryStore(databaseURL: temporaryDatabaseURL(), initialMaintenanceNow: now)
        let oldTimestamp = now.addingTimeInterval(-50 * 24 * 60 * 60)

        await store.append(
            point: makePoint(
                timestamp: oldTimestamp,
                appBytes: 1,
                wiredBytes: 1,
                activeBytes: 1,
                compressedBytes: 1,
                cacheBytes: 1,
                freeBytes: 1,
                totalBytes: 5,
                pressurePercent: 20
            ),
            now: now.addingTimeInterval(61)
        )

        let result = await store.series(window: .oneHour, now: now.addingTimeInterval(61), maxPoints: 900)
        XCTAssertTrue(result.isEmpty)
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("memory-history-\(UUID().uuidString).sqlite3")
    }

    private func makePoint(
        timestamp: Date,
        appBytes: Double,
        wiredBytes: Double,
        activeBytes: Double,
        compressedBytes: Double,
        cacheBytes: Double,
        freeBytes: Double,
        totalBytes: Double,
        pressurePercent: Double
    ) -> MemoryHistoryPoint {
        MemoryHistoryPoint(
            timestamp: timestamp,
            appBytes: appBytes,
            wiredBytes: wiredBytes,
            activeBytes: activeBytes,
            compressedBytes: compressedBytes,
            cacheBytes: cacheBytes,
            freeBytes: freeBytes,
            totalBytes: totalBytes,
            pressurePercent: pressurePercent
        )
    }

    private func queryRollup(at url: URL) throws -> (count: Int64, firstTimestamp: Int64, lastTimestamp: Int64) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT SUM(sample_count), MIN(first_ts), MAX(last_ts) FROM memory_rollups;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1), sqlite3_column_int64(statement, 2))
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
}
