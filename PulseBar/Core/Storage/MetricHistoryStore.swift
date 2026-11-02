import Foundation
import SQLite3

public actor MetricHistoryStore {
    private static let nativeMemoryPressureMigrationKey = "migration.native-memory-pressure-v1"
    private let retentionPolicy: ChartHistoryRetentionPolicy
    private let maintenanceIntervalSeconds: TimeInterval
    private let vacuumIntervalSeconds: TimeInterval = 10 * 60

    private var db: OpaquePointer?
    private var lastMaintenanceAt = Date.distantPast
    private var lastVacuumAt = Date.distantPast
    private var startupErrorMessage: String?
    private var lastFailureWasRead = false
    private let writeFlushInterval: TimeInterval
    private var pendingSamples: [MetricSample] = []
    private var lastFlushAt: Date

    public init(
        databaseURL: URL? = nil,
        retentionPolicy: ChartHistoryRetentionPolicy = .thirtyDays,
        initialMaintenanceNow: Date = Date(),
        writeFlushInterval: TimeInterval = 0,
        maintenanceInterval: TimeInterval = 60
    ) {
        self.retentionPolicy = retentionPolicy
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
            try Self.invalidateLegacyMemoryPressureSamplesIfNeeded(db: activeDB)
            db = activeDB
            do {
                try Self.maintain(db: activeDB, now: initialMaintenanceNow, retentionSeconds: Int64(retentionPolicy.seconds))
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

    /// Buffers samples and writes them once per `writeFlushInterval`. Reads flush
    /// first, so callers always see everything appended so far.
    public func append(samples: [MetricSample], now: Date = Date()) {
        guard db != nil else { return }
        pendingSamples.append(contentsOf: samples.filter { Self.hasHistoryReader($0.metricID) })
        if HistoryStoreSQLite.isFlushDue(now: now, lastFlushAt: lastFlushAt, interval: writeFlushInterval) {
            flush(now: now)
        }
    }

    /// Per-core and per-interface values are only shown live, and they would
    /// otherwise be about half of all rows.
    private static func hasHistoryReader(_ metricID: MetricID) -> Bool {
        switch metricID {
        case .cpuCorePercent, .networkInterfaceInBytesPerSec, .networkInterfaceOutBytesPerSec:
            return false
        default:
            return true
        }
    }

    public func flush(now: Date = Date()) {
        guard let db, !pendingSamples.isEmpty else { return }
        lastFlushAt = now
        // A failed batch rolls back and is dropped rather than retried.
        let samples = pendingSamples
        pendingSamples.removeAll(keepingCapacity: true)

        let insertSQL = """
        INSERT OR REPLACE INTO metric_samples(metric_id, unit, value, ts)
        VALUES (?, ?, ?, ?);
        """

        let latestInsertSQL = """
        INSERT INTO latest_metric_samples(metric_id, unit, value, ts)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(metric_id) DO UPDATE SET
            unit = excluded.unit,
            value = excluded.value,
            ts = excluded.ts
        WHERE excluded.ts >= latest_metric_samples.ts;
        """

        do {
            let historyStatement = try Self.prepare(db: db, sql: insertSQL, fallback: "Unable to prepare metric history insert")
            defer { sqlite3_finalize(historyStatement) }
            let latestStatement = try Self.prepare(db: db, sql: latestInsertSQL, fallback: "Unable to prepare latest metric insert")
            defer { sqlite3_finalize(latestStatement) }

            try HistoryStoreSQLite.transaction(db: db) {
                for sample in samples {
                    sqlite3_reset(historyStatement)
                    sqlite3_clear_bindings(historyStatement)
                    sqlite3_bind_text(historyStatement, 1, (sample.metricID.storageKey as NSString).utf8String, -1, sqliteTransient)
                    sqlite3_bind_text(historyStatement, 2, (sample.unit.rawValue as NSString).utf8String, -1, sqliteTransient)
                    sqlite3_bind_double(historyStatement, 3, sample.value)
                    sqlite3_bind_int64(historyStatement, 4, Int64(sample.timestamp.timeIntervalSince1970))
                    try HistoryStoreSQLite.checkedStep(historyStatement, db: db, fallback: "Unable to write metric history")

                    sqlite3_reset(latestStatement)
                    sqlite3_clear_bindings(latestStatement)
                    sqlite3_bind_text(latestStatement, 1, (sample.metricID.storageKey as NSString).utf8String, -1, sqliteTransient)
                    sqlite3_bind_text(latestStatement, 2, (sample.unit.rawValue as NSString).utf8String, -1, sqliteTransient)
                    sqlite3_bind_double(latestStatement, 3, sample.value)
                    sqlite3_bind_int64(latestStatement, 4, Int64(sample.timestamp.timeIntervalSince1970))
                    try HistoryStoreSQLite.checkedStep(latestStatement, db: db, fallback: "Unable to update latest metric")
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

    public func latestByMetric() -> [MetricID: MetricSample] {
        flush()
        guard let db else { return [:] }

        let sql = """
        SELECT metric_id, unit, value, ts
        FROM latest_metric_samples;
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            startupErrorMessage = String(cString: sqlite3_errmsg(db))
            lastFailureWasRead = true
            return [:]
        }
        defer { sqlite3_finalize(statement) }

        var results: [MetricID: MetricSample] = [:]
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_DONE { break }
            guard stepResult == SQLITE_ROW else {
                startupErrorMessage = String(cString: sqlite3_errmsg(db))
                lastFailureWasRead = true
                return [:]
            }
            guard
                let metricIDCString = sqlite3_column_text(statement, 0),
                let unitCString = sqlite3_column_text(statement, 1)
            else {
                continue
            }

            let metricKey = String(cString: metricIDCString)
            let unitKey = String(cString: unitCString)
            guard
                let metricID = MetricID(storageKey: metricKey),
                let unit = MetricUnit(rawValue: unitKey)
            else {
                continue
            }

            results[metricID] = MetricSample(
                metricID: metricID,
                timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 3))),
                value: sqlite3_column_double(statement, 2),
                unit: unit
            )
        }

        if lastFailureWasRead {
            startupErrorMessage = nil
            lastFailureWasRead = false
        }

        return results
    }

    public func series(
        for metricID: MetricID,
        window: ChartWindow,
        now: Date = Date(),
        maxPoints: Int = 900
    ) -> [MetricHistoryPoint] {
        loadSeries(
            for: metricID,
            seconds: window.seconds,
            bucketSeconds: window.bucketSeconds,
            now: now,
            maxPoints: maxPoints
        ).map {
            MetricHistoryPoint(
                timestamp: $0.timestamp,
                value: $0.value,
                unit: $0.unit
            )
        }
    }

    public func samples(
        for metricID: MetricID,
        window: ChartWindow,
        now: Date = Date(),
        maxPoints: Int = 900
    ) -> [MetricSample] {
        loadSeries(
            for: metricID,
            seconds: window.seconds,
            bucketSeconds: window.bucketSeconds,
            now: now,
            maxPoints: maxPoints
        )
    }

    private func loadSeries(
        for metricID: MetricID,
        seconds: TimeInterval,
        bucketSeconds: Int,
        now: Date,
        maxPoints: Int
    ) -> [MetricSample] {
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

        let cutoff = Int64(now.timeIntervalSince1970 - seconds)
        let metricKey = metricID.storageKey
        let safeMaxPoints = max(1, maxPoints)

        let rows = loadSeriesRows(
            db: db,
            metricKey: metricKey,
            cutoff: cutoff,
            bucketSeconds: Int64(bucketSeconds),
            rawCutoff: HistoryStoreSQLite.rawCutoff(now: now)
        )

        if rows.isEmpty {
            return []
        }

        if rows.count <= safeMaxPoints {
            return rows
        }
        return Downsampler.downsample(rows, maxPoints: safeMaxPoints, bucketSeconds: bucketSeconds)
    }

    private static func createSchema(db: OpaquePointer?) throws {
        guard let db else { return }
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS metric_samples(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, ts)
        );
        DROP INDEX IF EXISTS idx_metric_samples_lookup;
        CREATE INDEX IF NOT EXISTS idx_metric_samples_expiry
            ON metric_samples(ts);
        CREATE TABLE IF NOT EXISTS latest_metric_samples(
            metric_id TEXT PRIMARY KEY,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS store_metadata(
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        INSERT INTO latest_metric_samples(metric_id, unit, value, ts)
        SELECT samples.metric_id, samples.unit, samples.value, samples.ts
        FROM metric_samples AS samples
        INNER JOIN (
            SELECT metric_id, MAX(ts) AS latest_ts
            FROM metric_samples
            GROUP BY metric_id
        ) AS latest
            ON latest.metric_id = samples.metric_id
           AND latest.latest_ts = samples.ts
        WHERE NOT EXISTS (
            SELECT 1 FROM latest_metric_samples LIMIT 1
        );
        CREATE TABLE IF NOT EXISTS metric_rollups(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL,
            value_sum REAL NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            min_value REAL NOT NULL,
            min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL,
            max_ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, unit, bucket_ts)
        );
        CREATE INDEX IF NOT EXISTS idx_metric_rollups_expiry ON metric_rollups(bucket_ts);
        """

        guard sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK else {
            throw Self.sqliteError(db: db, fallback: "Unable to initialize metric history schema")
        }
    }

    private static func invalidateLegacyMemoryPressureSamplesIfNeeded(db: OpaquePointer?) throws {
        guard let db else { return }
        guard metadataValue(forKey: nativeMemoryPressureMigrationKey, db: db).isEmpty else {
            return
        }

        let pressureKey = MetricID.memoryPressureLevel.storageKey
        let migrationSQL = """
        BEGIN TRANSACTION;
        DELETE FROM metric_samples WHERE metric_id = '\(pressureKey)';
        DELETE FROM metric_rollups WHERE metric_id = '\(pressureKey)';
        DELETE FROM latest_metric_samples WHERE metric_id = '\(pressureKey)';
        INSERT OR REPLACE INTO store_metadata(key, value)
        VALUES ('\(nativeMemoryPressureMigrationKey)', 'done');
        COMMIT;
        """

        guard sqlite3_exec(db, migrationSQL, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(db: db, fallback: "Unable to clean up legacy memory pressure history")
        }
    }

    private func runMaintenanceIfDue(db: OpaquePointer, now: Date) throws {
        if now >= lastMaintenanceAt,
           now.timeIntervalSince(lastMaintenanceAt) < maintenanceIntervalSeconds {
            return
        }

        try Self.maintain(db: db, now: now, retentionSeconds: Int64(retentionPolicy.seconds))
        lastMaintenanceAt = now
        if !lastFailureWasRead {
            startupErrorMessage = nil
        }

        if now < lastVacuumAt || now.timeIntervalSince(lastVacuumAt) >= vacuumIntervalSeconds {
            try HistoryStoreSQLite.execute(
                "PRAGMA incremental_vacuum(128);",
                db: db,
                fallback: "Unable to reclaim freed metric history pages"
            )
            lastVacuumAt = now
        }
    }

    private static func maintain(db: OpaquePointer, now: Date, retentionSeconds: Int64) throws {
        let rawCutoff = HistoryStoreSQLite.rawCutoff(now: now)
        let retentionCutoff = HistoryStoreSQLite.retentionBucketCutoff(now: now, retentionSeconds: retentionSeconds)

        try HistoryStoreSQLite.transaction(db: db) {
            if let range = try oldestRawRange(db: db, from: retentionCutoff, before: rawCutoff) {
                try executeBound(
                    db: db,
                    sql: metricRollupSQL,
                    bindings: [range.lowerBound, range.upperBound],
                    fallback: "Unable to roll up metric history"
                )
                try executeBound(
                    db: db,
                    sql: "DELETE FROM metric_samples WHERE ts >= ? AND ts < ?;",
                    bindings: [range.lowerBound, range.upperBound],
                    fallback: "Unable to remove rolled-up metric samples"
                )
            }

            for sql in [
                "DELETE FROM metric_samples WHERE ts < ?;",
                "DELETE FROM metric_rollups WHERE bucket_ts < ?;",
                "DELETE FROM latest_metric_samples WHERE ts < ?;"
            ] {
                try executeBound(db: db, sql: sql, bindings: [retentionCutoff], fallback: "Unable to expire metric history")
            }
        }
    }

    private static let metricRollupSQL = """
    WITH grouped AS (
        SELECT metric_id, unit, (ts / 60) * 60 AS bucket_ts,
               COUNT(*) AS sample_count, SUM(value) AS value_sum,
               MIN(value) AS min_value, MAX(value) AS max_value,
               MIN(ts) AS first_ts, MAX(ts) AS last_ts
        FROM metric_samples
        WHERE ts >= ? AND ts < ?
        GROUP BY metric_id, unit, bucket_ts
    )
    INSERT INTO metric_rollups(
        metric_id, unit, bucket_ts, sample_count, value_sum,
        first_ts, last_ts, min_value, min_ts, max_value, max_ts
    )
    SELECT grouped.metric_id, grouped.unit, grouped.bucket_ts, grouped.sample_count,
           grouped.value_sum, grouped.first_ts, grouped.last_ts, grouped.min_value,
           MIN(CASE WHEN samples.value = grouped.min_value THEN samples.ts END),
           grouped.max_value,
           MIN(CASE WHEN samples.value = grouped.max_value THEN samples.ts END)
    FROM grouped
    JOIN metric_samples AS samples
      ON samples.metric_id = grouped.metric_id
     AND samples.unit = grouped.unit
     AND samples.ts >= grouped.bucket_ts
     AND samples.ts < grouped.bucket_ts + 60
    WHERE 1
    GROUP BY grouped.metric_id, grouped.unit, grouped.bucket_ts
    ON CONFLICT(metric_id, unit, bucket_ts) DO UPDATE SET
        sample_count = metric_rollups.sample_count + excluded.sample_count,
        value_sum = metric_rollups.value_sum + excluded.value_sum,
        first_ts = MIN(metric_rollups.first_ts, excluded.first_ts),
        last_ts = MAX(metric_rollups.last_ts, excluded.last_ts),
        min_value = MIN(metric_rollups.min_value, excluded.min_value),
        min_ts = CASE
            WHEN excluded.min_value < metric_rollups.min_value THEN excluded.min_ts
            WHEN excluded.min_value = metric_rollups.min_value THEN MIN(metric_rollups.min_ts, excluded.min_ts)
            ELSE metric_rollups.min_ts END,
        max_value = MAX(metric_rollups.max_value, excluded.max_value),
        max_ts = CASE
            WHEN excluded.max_value > metric_rollups.max_value THEN excluded.max_ts
            WHEN excluded.max_value = metric_rollups.max_value THEN MIN(metric_rollups.max_ts, excluded.max_ts)
            ELSE metric_rollups.max_ts END;
    """

    private static func oldestRawRange(db: OpaquePointer, from cutoff: Int64, before rawCutoff: Int64) throws -> Range<Int64>? {
        let sql = "SELECT MIN(ts) FROM metric_samples WHERE ts >= ? AND ts < ?;"
        let statement = try prepare(db: db, sql: sql, fallback: "Unable to inspect metric rollup range")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, cutoff)
        sqlite3_bind_int64(statement, 2, rawCutoff)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryStoreSQLite.error(db: db, fallback: "Unable to inspect metric rollup range")
        }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        let start = HistoryStoreSQLite.bucketStart(sqlite3_column_int64(statement, 0))
        let end = min(start + 3_600, rawCutoff)
        return start < end ? start..<end : nil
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

    private static func metadataValue(forKey key: String, db: OpaquePointer) -> String {
        let sql = "SELECT value FROM store_metadata WHERE key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return ""
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, sqliteTransient)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let valueCString = sqlite3_column_text(statement, 0) else {
            return ""
        }
        return String(cString: valueCString)
    }

    private func loadSeriesRows(
        db: OpaquePointer,
        metricKey: String,
        cutoff: Int64,
        bucketSeconds: Int64,
        rawCutoff: Int64
    ) -> [MetricSample] {
        guard let metricID = MetricID(storageKey: metricKey) else { return [] }
        if bucketSeconds <= 1 {
            return loadRawSeriesRows(db: db, metricID: metricID, metricKey: metricKey, cutoff: cutoff)
        }

        let sql = """
        WITH points AS (
            SELECT unit, (ts / ?) * ? AS chart_bucket, MAX(ts) AS observed_ts,
                   SUM(value) AS value_sum, COUNT(*) AS sample_count
            FROM metric_samples
            WHERE metric_id = ? AND ts >= ? AND ts < ?
            GROUP BY chart_bucket, unit
            UNION ALL
            SELECT unit, (bucket_ts / ?) * ? AS chart_bucket, MAX(last_ts) AS observed_ts,
                   SUM(value_sum) AS value_sum, SUM(sample_count) AS sample_count
            FROM metric_rollups
            WHERE metric_id = ? AND bucket_ts >= ? AND bucket_ts < ?
            GROUP BY chart_bucket, unit
            UNION ALL
            SELECT unit, (ts / ?) * ? AS chart_bucket, MAX(ts) AS observed_ts,
                   SUM(value) AS value_sum, COUNT(*) AS sample_count
            FROM metric_samples
            WHERE metric_id = ? AND ts >= ?
            GROUP BY chart_bucket, unit
        )
        SELECT unit, chart_bucket, SUM(value_sum) / SUM(sample_count), MAX(observed_ts)
        FROM points
        GROUP BY unit, chart_bucket
        ORDER BY chart_bucket ASC;
        """

        do {
            let statement = try Self.prepare(db: db, sql: sql, fallback: "Unable to prepare metric history query")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, bucketSeconds)
            sqlite3_bind_int64(statement, 2, bucketSeconds)
            sqlite3_bind_text(statement, 3, (metricKey as NSString).utf8String, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 4, cutoff)
            sqlite3_bind_int64(statement, 5, rawCutoff)
            sqlite3_bind_int64(statement, 6, bucketSeconds)
            sqlite3_bind_int64(statement, 7, bucketSeconds)
            sqlite3_bind_text(statement, 8, (metricKey as NSString).utf8String, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 9, ((cutoff + 59) / 60) * 60)
            sqlite3_bind_int64(statement, 10, rawCutoff)
            sqlite3_bind_int64(statement, 11, bucketSeconds)
            sqlite3_bind_int64(statement, 12, bucketSeconds)
            sqlite3_bind_text(statement, 13, (metricKey as NSString).utf8String, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 14, max(cutoff, rawCutoff))

            var rows: [MetricSample] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    startupErrorMessage = String(cString: sqlite3_errmsg(db))
                    lastFailureWasRead = true
                    return []
                }
                guard let unitCString = sqlite3_column_text(statement, 0),
                      let unit = MetricUnit(rawValue: String(cString: unitCString)) else { continue }
                rows.append(MetricSample(
                    metricID: metricID,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 3))),
                    value: sqlite3_column_double(statement, 2),
                    unit: unit
                ))
            }
            return rows
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = true
            return []
        }
    }

    private func loadRawSeriesRows(
        db: OpaquePointer,
        metricID: MetricID,
        metricKey: String,
        cutoff: Int64
    ) -> [MetricSample] {
        let sql = "SELECT unit, value, ts FROM metric_samples WHERE metric_id = ? AND ts >= ? ORDER BY ts ASC;"
        do {
            let statement = try Self.prepare(db: db, sql: sql, fallback: "Unable to prepare metric history query")
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, (metricKey as NSString).utf8String, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 2, cutoff)
            var rows: [MetricSample] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    startupErrorMessage = String(cString: sqlite3_errmsg(db))
                    lastFailureWasRead = true
                    return []
                }
                guard let unitCString = sqlite3_column_text(statement, 0),
                      let unit = MetricUnit(rawValue: String(cString: unitCString)) else { continue }
                rows.append(MetricSample(
                    metricID: metricID,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 2))),
                    value: sqlite3_column_double(statement, 1),
                    unit: unit
                ))
            }
            return rows
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = true
            return []
        }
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
        let directory = appSupport.appendingPathComponent("PulseBar", isDirectory: true)
        return directory.appendingPathComponent("MetricHistory.sqlite")
    }

    private static func ensureDirectoryExists(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private static func openDatabase(at url: URL) throws -> OpaquePointer {
        let isNewDatabase = !FileManager.default.fileExists(atPath: url.path)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            throw sqliteError(db: db, fallback: "Unable to open metric history database")
        }
        do {
            try HistoryStoreSQLite.configure(db: db, isNewDatabase: isNewDatabase)
        } catch {
            sqlite3_close(db)
            throw error
        }
        return db
    }

    private static func sqliteError(db: OpaquePointer?, fallback: String) -> Error {
        let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? fallback
        return ProviderError.unavailable(message)
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
