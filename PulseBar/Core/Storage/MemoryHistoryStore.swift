import Foundation
import SQLite3

public actor MemoryHistoryStore {
    private let maintenanceIntervalSeconds: TimeInterval
    private let vacuumIntervalSeconds: TimeInterval = 10 * 60

    private var db: OpaquePointer?
    private var lastMaintenanceAt = Date.distantPast
    private var lastVacuumAt = Date.distantPast
    private var startupErrorMessage: String?
    private var lastFailureWasRead = false
    private let writeFlushInterval: TimeInterval
    private var pendingPoints: [MemoryHistoryPoint] = []
    private var lastFlushAt: Date

    public init(databaseURL: URL? = nil, initialMaintenanceNow: Date = Date(), writeFlushInterval: TimeInterval = 0, maintenanceInterval: TimeInterval = 60) {
        self.writeFlushInterval = writeFlushInterval
        self.maintenanceIntervalSeconds = maintenanceInterval
        self.lastFlushAt = initialMaintenanceNow
        var openedDB: OpaquePointer?
        do {
            let resolvedURL = try Self.resolveDatabaseURL(explicit: databaseURL)
            try Self.ensureDirectoryExists(resolvedURL.deletingLastPathComponent())
            let activeDB = try Self.openDatabase(at: resolvedURL)
            openedDB = activeDB
            try Self.createSchema(db: activeDB)
            db = activeDB
            do {
                try Self.maintain(db: activeDB, now: initialMaintenanceNow)
                lastMaintenanceAt = initialMaintenanceNow
            } catch {
                startupErrorMessage = error.localizedDescription
                lastFailureWasRead = false
            }
        } catch {
            if let openedDB {
                sqlite3_close(openedDB)
            }
            startupErrorMessage = error.localizedDescription
            db = nil
            lastFailureWasRead = false
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func startupError() -> String? {
        startupErrorMessage
    }

    /// Buffers points and writes them once per `writeFlushInterval`. Reads flush first.
    public func append(point: MemoryHistoryPoint, now: Date = Date()) {
        guard db != nil else { return }
        pendingPoints.append(point)
        if HistoryStoreSQLite.isFlushDue(now: now, lastFlushAt: lastFlushAt, interval: writeFlushInterval) {
            flush(now: now)
        }
    }

    public func flush(now: Date = Date()) {
        guard let db, !pendingPoints.isEmpty else { return }
        lastFlushAt = now
        // A failed batch rolls back and is dropped rather than retried.
        let points = pendingPoints
        pendingPoints.removeAll(keepingCapacity: true)

        let insertSQL = """
        INSERT OR REPLACE INTO memory_samples(
            ts, app_bytes, wired_bytes, active_bytes, compressed_bytes,
            cache_bytes, free_bytes, total_bytes, pressure_percent
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        do {
            let statement = try Self.prepare(db: db, sql: insertSQL, fallback: "Unable to prepare memory history insert")
            defer { sqlite3_finalize(statement) }

            try HistoryStoreSQLite.transaction(db: db) {
                for point in points {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    sqlite3_bind_int64(statement, 1, Int64(point.timestamp.timeIntervalSince1970))
                    sqlite3_bind_double(statement, 2, point.appBytes)
                    sqlite3_bind_double(statement, 3, point.wiredBytes)
                    sqlite3_bind_double(statement, 4, point.activeBytes)
                    sqlite3_bind_double(statement, 5, point.compressedBytes)
                    sqlite3_bind_double(statement, 6, point.cacheBytes)
                    sqlite3_bind_double(statement, 7, point.freeBytes)
                    sqlite3_bind_double(statement, 8, point.totalBytes)
                    sqlite3_bind_double(statement, 9, point.pressurePercent)
                    try HistoryStoreSQLite.checkedStep(statement, db: db, fallback: "Unable to write memory history")
                }
            }
            try runMaintenanceIfDue(db: db, now: now)
            if !lastFailureWasRead {
                startupErrorMessage = nil
            }
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = false
        }
    }

    /// Flushes and closes the database, which also removes its WAL files.
    public func close() {
        flush()
        if let db {
            HistoryStoreSQLite.close(db: db)
        }
        db = nil
    }

    public func series(
        window: ChartWindow,
        now: Date = Date(),
        maxPoints: Int = 900
    ) -> [MemoryHistoryPoint] {
        flush(now: now)
        guard let db else { return [] }
        if lastFailureWasRead {
            startupErrorMessage = nil
            lastFailureWasRead = false
        }

        do {
            try runMaintenanceIfDue(db: db, now: now)
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = false
        }

        let cutoff = Int64(now.timeIntervalSince1970 - window.seconds)
        let safeMaxPoints = max(1, maxPoints)

        let rows = loadSeriesRows(
            db: db,
            cutoff: cutoff,
            bucketSeconds: Int64(window.bucketSeconds),
            rawCutoff: HistoryStoreSQLite.rawCutoff(now: now)
        )

        if rows.isEmpty {
            return []
        }
        return downsample(rows: rows, maxPoints: safeMaxPoints)
    }

    private static func createSchema(db: OpaquePointer?) throws {
        guard let db else { return }
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS memory_samples(
            ts INTEGER PRIMARY KEY,
            app_bytes REAL NOT NULL,
            wired_bytes REAL NOT NULL,
            active_bytes REAL NOT NULL,
            compressed_bytes REAL NOT NULL,
            cache_bytes REAL NOT NULL,
            free_bytes REAL NOT NULL,
            total_bytes REAL NOT NULL,
            pressure_percent REAL NOT NULL
        );
        DROP INDEX IF EXISTS idx_memory_samples_ts;
        CREATE TABLE IF NOT EXISTS memory_rollups(
            bucket_ts INTEGER PRIMARY KEY,
            sample_count INTEGER NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            app_sum REAL NOT NULL,
            wired_sum REAL NOT NULL,
            active_sum REAL NOT NULL,
            compressed_sum REAL NOT NULL,
            cache_sum REAL NOT NULL,
            free_sum REAL NOT NULL,
            total_sum REAL NOT NULL,
            pressure_sum REAL NOT NULL
        );
        """
        guard sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK else {
            throw Self.sqliteError(db: db, fallback: "Unable to initialize memory history schema")
        }
    }

    private func runMaintenanceIfDue(db: OpaquePointer, now: Date) throws {
        if now >= lastMaintenanceAt,
           now.timeIntervalSince(lastMaintenanceAt) < maintenanceIntervalSeconds {
            return
        }
        try Self.maintain(db: db, now: now)
        lastMaintenanceAt = now
        if !lastFailureWasRead {
            startupErrorMessage = nil
        }

        if now < lastVacuumAt || now.timeIntervalSince(lastVacuumAt) >= vacuumIntervalSeconds {
            try HistoryStoreSQLite.execute(
                "PRAGMA incremental_vacuum(128);",
                db: db,
                fallback: "Unable to reclaim freed memory history pages"
            )
            lastVacuumAt = now
        }
    }

    private static func maintain(db: OpaquePointer, now: Date) throws {
        let rawCutoff = HistoryStoreSQLite.rawCutoff(now: now)
        let retentionCutoff = HistoryStoreSQLite.retentionBucketCutoff(now: now)
        try HistoryStoreSQLite.transaction(db: db) {
            if let range = try oldestRawRange(db: db, from: retentionCutoff, before: rawCutoff) {
                try executeBound(db: db, sql: memoryRollupSQL, bindings: [range.lowerBound, range.upperBound], fallback: "Unable to roll up memory history")
                try executeBound(db: db, sql: "DELETE FROM memory_samples WHERE ts >= ? AND ts < ?;", bindings: [range.lowerBound, range.upperBound], fallback: "Unable to remove rolled-up memory samples")
            }
            try executeBound(db: db, sql: "DELETE FROM memory_samples WHERE ts < ?;", bindings: [retentionCutoff], fallback: "Unable to expire memory samples")
            try executeBound(db: db, sql: "DELETE FROM memory_rollups WHERE bucket_ts < ?;", bindings: [retentionCutoff], fallback: "Unable to expire memory rollups")
        }
    }

    private static let memoryRollupSQL = """
    INSERT INTO memory_rollups(
        bucket_ts, sample_count, first_ts, last_ts, app_sum, wired_sum,
        active_sum, compressed_sum, cache_sum, free_sum, total_sum, pressure_sum
    )
    SELECT (ts / 60) * 60, COUNT(*), MIN(ts), MAX(ts), SUM(app_bytes), SUM(wired_bytes),
           SUM(active_bytes), SUM(compressed_bytes), SUM(cache_bytes), SUM(free_bytes),
           SUM(total_bytes), SUM(pressure_percent)
    FROM memory_samples
    WHERE ts >= ? AND ts < ?
    GROUP BY (ts / 60) * 60
    ON CONFLICT(bucket_ts) DO UPDATE SET
        sample_count = memory_rollups.sample_count + excluded.sample_count,
        first_ts = MIN(memory_rollups.first_ts, excluded.first_ts),
        last_ts = MAX(memory_rollups.last_ts, excluded.last_ts),
        app_sum = memory_rollups.app_sum + excluded.app_sum,
        wired_sum = memory_rollups.wired_sum + excluded.wired_sum,
        active_sum = memory_rollups.active_sum + excluded.active_sum,
        compressed_sum = memory_rollups.compressed_sum + excluded.compressed_sum,
        cache_sum = memory_rollups.cache_sum + excluded.cache_sum,
        free_sum = memory_rollups.free_sum + excluded.free_sum,
        total_sum = memory_rollups.total_sum + excluded.total_sum,
        pressure_sum = memory_rollups.pressure_sum + excluded.pressure_sum;
    """

    private static func oldestRawRange(db: OpaquePointer, from cutoff: Int64, before rawCutoff: Int64) throws -> Range<Int64>? {
        let sql = "SELECT MIN(ts) FROM memory_samples WHERE ts >= ? AND ts < ?;"
        let statement = try prepare(db: db, sql: sql, fallback: "Unable to inspect memory rollup range")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, cutoff)
        sqlite3_bind_int64(statement, 2, rawCutoff)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryStoreSQLite.error(db: db, fallback: "Unable to inspect memory rollup range")
        }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        let start = HistoryStoreSQLite.bucketStart(sqlite3_column_int64(statement, 0))
        let end = min(start + 3_600, rawCutoff)
        return start < end ? start..<end : nil
    }

    private func loadSeriesRows(db: OpaquePointer, cutoff: Int64, bucketSeconds: Int64, rawCutoff: Int64) -> [MemoryHistoryPoint] {
        if bucketSeconds <= 1 {
            return loadRawRows(db: db, cutoff: cutoff)
        }

        let sql = """
        WITH points AS (
            SELECT (ts / ?) * ? AS chart_bucket, MAX(ts) AS observed_ts, COUNT(*) AS sample_count,
                   SUM(app_bytes) AS app_sum, SUM(wired_bytes) AS wired_sum,
                   SUM(active_bytes) AS active_sum, SUM(compressed_bytes) AS compressed_sum,
                   SUM(cache_bytes) AS cache_sum, SUM(free_bytes) AS free_sum,
                   SUM(total_bytes) AS total_sum, SUM(pressure_percent) AS pressure_sum
            FROM memory_samples WHERE ts >= ? AND ts < ? GROUP BY chart_bucket
            UNION ALL
            SELECT (bucket_ts / ?) * ?, MAX(last_ts), SUM(sample_count), SUM(app_sum), SUM(wired_sum),
                   SUM(active_sum), SUM(compressed_sum), SUM(cache_sum), SUM(free_sum),
                   SUM(total_sum), SUM(pressure_sum)
            FROM memory_rollups
            WHERE bucket_ts >= ? AND bucket_ts < ? GROUP BY 1
            UNION ALL
            SELECT (ts / ?) * ?, MAX(ts), COUNT(*), SUM(app_bytes), SUM(wired_bytes),
                   SUM(active_bytes), SUM(compressed_bytes), SUM(cache_bytes), SUM(free_bytes),
                   SUM(total_bytes), SUM(pressure_percent)
            FROM memory_samples WHERE ts >= ? GROUP BY 1
        )
        SELECT MAX(observed_ts),
               SUM(app_sum) / SUM(sample_count), SUM(wired_sum) / SUM(sample_count),
               SUM(active_sum) / SUM(sample_count), SUM(compressed_sum) / SUM(sample_count),
               SUM(cache_sum) / SUM(sample_count), SUM(free_sum) / SUM(sample_count),
               SUM(total_sum) / SUM(sample_count), SUM(pressure_sum) / SUM(sample_count)
        FROM points GROUP BY chart_bucket ORDER BY chart_bucket;
        """
        do {
            let statement = try Self.prepare(db: db, sql: sql, fallback: "Unable to prepare memory history query")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, bucketSeconds)
            sqlite3_bind_int64(statement, 2, bucketSeconds)
            sqlite3_bind_int64(statement, 3, cutoff)
            sqlite3_bind_int64(statement, 4, rawCutoff)
            sqlite3_bind_int64(statement, 5, bucketSeconds)
            sqlite3_bind_int64(statement, 6, bucketSeconds)
            sqlite3_bind_int64(statement, 7, ((cutoff + 59) / 60) * 60)
            sqlite3_bind_int64(statement, 8, rawCutoff)
            sqlite3_bind_int64(statement, 9, bucketSeconds)
            sqlite3_bind_int64(statement, 10, bucketSeconds)
            sqlite3_bind_int64(statement, 11, max(cutoff, rawCutoff))
            return executeRows(db: db, statement: statement)
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = true
            return []
        }
    }

    private func loadRawRows(db: OpaquePointer, cutoff: Int64) -> [MemoryHistoryPoint] {
        let sql = """
        SELECT ts, app_bytes, wired_bytes, active_bytes, compressed_bytes,
               cache_bytes, free_bytes, total_bytes, pressure_percent
        FROM memory_samples WHERE ts >= ? ORDER BY ts ASC;
        """
        do {
            let statement = try Self.prepare(db: db, sql: sql, fallback: "Unable to prepare memory history query")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, cutoff)
            return executeRows(db: db, statement: statement)
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = true
            return []
        }
    }

    private func executeRows(db: OpaquePointer, statement: OpaquePointer) -> [MemoryHistoryPoint] {
        var points: [MemoryHistoryPoint] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return points }
            guard result == SQLITE_ROW else {
                startupErrorMessage = String(cString: sqlite3_errmsg(db))
                lastFailureWasRead = true
                return []
            }
            points.append(MemoryHistoryPoint(
                timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 0))),
                appBytes: sqlite3_column_double(statement, 1),
                wiredBytes: sqlite3_column_double(statement, 2),
                activeBytes: sqlite3_column_double(statement, 3),
                compressedBytes: sqlite3_column_double(statement, 4),
                cacheBytes: sqlite3_column_double(statement, 5),
                freeBytes: sqlite3_column_double(statement, 6),
                totalBytes: sqlite3_column_double(statement, 7),
                pressurePercent: sqlite3_column_double(statement, 8)
            ))
        }
    }

    private static func executeBound(db: OpaquePointer, sql: String, bindings: [Int64], fallback: String) throws {
        let statement = try prepare(db: db, sql: sql, fallback: fallback)
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), value)
        }
        try HistoryStoreSQLite.checkedStep(statement, db: db, fallback: fallback)
    }

    private static func prepare(db: OpaquePointer, sql: String, fallback: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HistoryStoreSQLite.error(db: db, fallback: fallback)
        }
        return statement
    }

    private func downsample(rows: [MemoryHistoryPoint], maxPoints: Int) -> [MemoryHistoryPoint] {
        if rows.count <= maxPoints {
            return rows
        }

        let stride = max(1, Int(ceil(Double(rows.count) / Double(maxPoints))))
        var result: [MemoryHistoryPoint] = []
        result.reserveCapacity(maxPoints)

        var index = 0
        while index < rows.count {
            result.append(rows[index])
            index += stride
        }

        if let last = rows.last, result.last?.timestamp != last.timestamp {
            if result.count >= maxPoints {
                result[result.count - 1] = last
            } else {
                result.append(last)
            }
        }
        return result
    }

    private static func resolveDatabaseURL(explicit: URL?) throws -> URL {
        if let explicit {
            return explicit
        }

        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return appSupport
            .appendingPathComponent("PulseBar", isDirectory: true)
            .appendingPathComponent("memory-history.sqlite3")
    }

    private static func ensureDirectoryExists(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private static func openDatabase(at url: URL) throws -> OpaquePointer {
        let isNewDatabase = !FileManager.default.fileExists(atPath: url.path)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(url.path, &db, flags, nil) != SQLITE_OK {
            let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "Unknown sqlite error"
            if let db {
                sqlite3_close(db)
            }
            throw NSError(domain: "MemoryHistoryStore", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let openedDB = db else {
            throw NSError(domain: "MemoryHistoryStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to open memory history database"])
        }
        do {
            try HistoryStoreSQLite.configure(db: openedDB, isNewDatabase: isNewDatabase)
        } catch {
            sqlite3_close(openedDB)
            throw error
        }
        return openedDB
    }

    private static func sqliteError(db: OpaquePointer, fallback: String) -> Error {
        let raw = sqlite3_errmsg(db)
        if let raw {
            return NSError(
                domain: "MemoryHistoryStore",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: String(cString: raw)]
            )
        }
        return NSError(domain: "MemoryHistoryStore", code: 3, userInfo: [NSLocalizedDescriptionKey: fallback])
    }
}
