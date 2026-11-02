import Foundation
import SQLite3

public actor TemperatureHistoryStore {
    private let maintenanceIntervalSeconds: TimeInterval
    private let vacuumIntervalSeconds: TimeInterval = 10 * 60
    private var databaseURL: URL?
    private var db: OpaquePointer?
    private var lastMaintenanceAt = Date.distantPast
    private var lastVacuumAt = Date.distantPast
    private var startupErrorMessage: String?
    private var lastFailureWasRead = false
    private let writeFlushInterval: TimeInterval
    private var pendingChannels: [SensorReading] = []
    private var lastFlushAt: Date
    private var isClosed = false

    public init(databaseURL: URL? = nil, initialMaintenanceNow: Date = Date(), writeFlushInterval: TimeInterval = 0, maintenanceInterval: TimeInterval = 60) {
        self.databaseURL = databaseURL
        self.writeFlushInterval = writeFlushInterval
        self.maintenanceIntervalSeconds = maintenanceInterval
        self.lastFlushAt = initialMaintenanceNow
        do {
            let resolvedURL = try Self.resolveDatabaseURL(explicit: databaseURL)
            self.databaseURL = resolvedURL
            try Self.ensureDirectoryExists(resolvedURL.deletingLastPathComponent())
            db = try Self.openDatabaseWithRecovery(at: resolvedURL)
            if let db {
                do {
                    try Self.maintain(db: db, now: initialMaintenanceNow)
                    lastMaintenanceAt = initialMaintenanceNow
                } catch {
                    startupErrorMessage = error.localizedDescription
                    lastFailureWasRead = false
                }
            }
        } catch {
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

    /// Buffers readings and writes them once per `writeFlushInterval`. Reads flush first.
    public func append(channels: [SensorReading], now: Date = Date()) {
        guard !channels.isEmpty, !isClosed else { return }
        pendingChannels.append(contentsOf: channels)
        if HistoryStoreSQLite.isFlushDue(now: now, lastFlushAt: lastFlushAt, interval: writeFlushInterval) {
            flush(now: now)
        }
    }

    public func flush(now: Date = Date()) {
        guard !pendingChannels.isEmpty else { return }
        lastFlushAt = now
        // A failed batch rolls back and is dropped rather than retried.
        let channels = pendingChannels
        pendingChannels.removeAll(keepingCapacity: true)
        guard ensureDatabaseReady() else { return }
        guard let currentDB = db else { return }

        do {
            try append(channels: channels, to: currentDB)
            try runMaintenanceIfDue(db: currentDB, now: now)
            if !lastFailureWasRead {
                startupErrorMessage = nil
            }
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = false
            guard Self.isRecoverableDatabaseError(error), recoverDatabaseIfPossible(), let recoveredDB = self.db else { return }
            do {
                try append(channels: channels, to: recoveredDB)
                try runMaintenanceIfDue(db: recoveredDB, now: now)
                if !lastFailureWasRead {
                    startupErrorMessage = nil
                }
            } catch {
                startupErrorMessage = error.localizedDescription
                lastFailureWasRead = false
            }
        }
    }

    /// Flushes and closes the database, which also removes its WAL files.
    public func close() {
        flush()
        if let db {
            HistoryStoreSQLite.close(db: db)
        }
        db = nil
        isClosed = true
    }

    private func append(channels: [SensorReading], to db: OpaquePointer) throws {
        let insertSQL = """
        INSERT OR REPLACE INTO sensor_samples(sensor_id, channel_type, value, ts)
        VALUES (?, ?, ?, ?);
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertSQL, -1, &statement, nil) == SQLITE_OK else {
            throw HistoryStoreSQLite.error(db: db, fallback: "Unable to prepare sensor history insert")
        }
        defer { sqlite3_finalize(statement) }

        try HistoryStoreSQLite.transaction(db: db) {
            for channel in channels {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)

                let sensorID = channel.id as NSString
                let channelType = channel.channelType.rawValue as NSString
                let timestamp = Int64(channel.timestamp.timeIntervalSince1970)

                sqlite3_bind_text(statement, 1, sensorID.utf8String, -1, sqliteTransient)
                sqlite3_bind_text(statement, 2, channelType.utf8String, -1, sqliteTransient)
                sqlite3_bind_double(statement, 3, channel.value)
                sqlite3_bind_int64(statement, 4, timestamp)
                try HistoryStoreSQLite.checkedStep(statement, db: db, fallback: "Unable to write sensor history")
            }
        }
    }

    public func series(
        sensorID: String,
        channelType: SensorChannelType,
        window: ChartWindow,
        now: Date = Date(),
        maxPoints: Int = 900
    ) -> [TemperatureHistoryPoint] {
        flush(now: now)
        if lastFailureWasRead {
            startupErrorMessage = nil
            lastFailureWasRead = false
        }
        do {
            if let db = activeDatabaseForRead() {
                try runMaintenanceIfDue(db: db, now: now)
            }
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = false
        }
        let cutoff = Int64(now.timeIntervalSince1970 - window.seconds)
        let safeMaxPoints = max(1, maxPoints)

        guard let rows = loadSeriesRows(
            sensorID: sensorID,
            channelType: channelType,
            cutoff: cutoff,
            bucketSeconds: window.bucketSeconds,
            now: now
        ) else {
            return []
        }
        if rows.isEmpty {
            return []
        }

        let sampled = downsample(rows: rows, maxPoints: safeMaxPoints)
        return sampled.map {
            TemperatureHistoryPoint(
                sensorID: sensorID,
                timestamp: Date(timeIntervalSince1970: TimeInterval($0.ts)),
                value: $0.value,
                channelType: channelType
            )
        }
    }

    private func loadSeriesRows(
        sensorID: String,
        channelType: SensorChannelType,
        cutoff: Int64,
        bucketSeconds: Int,
        now: Date
    ) -> [(ts: Int64, value: Double)]? {
        guard let activeDB = activeDatabaseForRead() else { return nil }
        let initialRows = loadRows(
            db: activeDB,
            sensorID: sensorID,
            channelType: channelType.rawValue,
            cutoff: cutoff,
            bucketSeconds: bucketSeconds,
            rawCutoff: HistoryStoreSQLite.rawCutoff(now: now)
        )
        if let initialRows {
            return initialRows
        }

        guard startupErrorMessage.map(isRecoverableDatabaseMessage) == true else { return nil }
        guard recoverDatabaseIfPossible(), let recoveredDB = self.db else {
            return nil
        }
        return loadRows(
            db: recoveredDB,
            sensorID: sensorID,
            channelType: channelType.rawValue,
            cutoff: cutoff,
            bucketSeconds: bucketSeconds,
            rawCutoff: HistoryStoreSQLite.rawCutoff(now: now)
        )
    }

    private func loadRows(
        db: OpaquePointer,
        sensorID: String,
        channelType: String,
        cutoff: Int64,
        bucketSeconds: Int,
        rawCutoff: Int64
    ) -> [(ts: Int64, value: Double)]? {
        if bucketSeconds <= 1 {
            return loadRawRows(
                db: db,
                sensorID: sensorID,
                channelType: channelType,
                cutoff: cutoff
            )
        }

        return loadBucketedRows(db: db, sensorID: sensorID, channelType: channelType, cutoff: cutoff, rawCutoff: rawCutoff, bucketSeconds: Int64(bucketSeconds))
    }

    private static func createSchema(db: OpaquePointer?) throws {
        guard let db else { return }
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS sensor_samples(
            sensor_id TEXT NOT NULL,
            channel_type TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(sensor_id, channel_type, ts)
        );
        DROP INDEX IF EXISTS idx_sensor_samples_lookup;
        CREATE INDEX IF NOT EXISTS idx_sensor_samples_expiry ON sensor_samples(ts);
        CREATE TABLE IF NOT EXISTS sensor_rollups(
            sensor_id TEXT NOT NULL,
            channel_type TEXT NOT NULL,
            bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL,
            value_sum REAL NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            min_value REAL NOT NULL,
            min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL,
            max_ts INTEGER NOT NULL,
            PRIMARY KEY(sensor_id, channel_type, bucket_ts)
        );
        CREATE INDEX IF NOT EXISTS idx_sensor_rollups_expiry ON sensor_rollups(bucket_ts);
        """
        guard sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK else {
            throw Self.sqliteError(db: db, fallback: "Unable to initialize temperature history schema")
        }
    }

    private static func openDatabaseWithRecovery(at url: URL) throws -> OpaquePointer {
        do {
            return try openAndPrepareDatabase(at: url)
        } catch {
            guard isRecoverableDatabaseError(error),
                  FileManager.default.fileExists(atPath: url.path) else {
                throw error
            }

            try backupCorruptedDatabase(at: url)
            return try openAndPrepareDatabase(at: url)
        }
    }

    private static func openAndPrepareDatabase(at url: URL) throws -> OpaquePointer {
        var openedDB: OpaquePointer?
        do {
            openedDB = try Self.openDatabase(at: url)
            try Self.createSchema(db: openedDB)
            try Self.validateDatabase(db: openedDB)
            return openedDB!
        } catch {
            if let openedDB {
                sqlite3_close(openedDB)
            }
            throw error
        }
    }

    private static func isRecoverableDatabaseError(_ error: Error) -> Bool {
        isRecoverableDatabaseMessage(error.localizedDescription)
    }

    private func isRecoverableDatabaseMessage(_ message: String) -> Bool {
        Self.isRecoverableDatabaseMessage(message)
    }

    private static func isRecoverableDatabaseMessage(_ message: String) -> Bool {
        let message = message.lowercased()
        return message.contains("malformed")
            || message.contains("not a database")
            || message.contains("database disk image is malformed")
    }

    private static func validateDatabase(db: OpaquePointer?) throws {
        guard let db else { return }

        let readSQL = "SELECT 1 FROM sensor_samples LIMIT 1;"
        var readStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, readSQL, -1, &readStatement, nil) == SQLITE_OK else {
            throw sqliteError(db: db, fallback: "Unable to validate temperature history database")
        }
        defer { sqlite3_finalize(readStatement) }

        let stepResult = sqlite3_step(readStatement)
        guard stepResult == SQLITE_ROW || stepResult == SQLITE_DONE else {
            throw sqliteError(db: db, fallback: "Unable to validate temperature history database")
        }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(db: db, fallback: "Unable to validate temperature history database")
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        let writeSQL = """
        INSERT OR REPLACE INTO sensor_samples(sensor_id, channel_type, value, ts)
        VALUES ('__validation__', 'temperatureCelsius', 0, 0);
        """
        guard sqlite3_exec(db, writeSQL, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(db: db, fallback: "Unable to validate temperature history database")
        }
    }

    private static func backupCorruptedDatabase(at url: URL) throws {
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupBaseURL = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(timestamp)")
            .appendingPathExtension(url.pathExtension)

        try moveItemIfPresent(from: url, to: backupBaseURL)
        try moveSQLiteSidecarIfPresent(from: url, to: backupBaseURL, suffix: "-wal")
        try moveSQLiteSidecarIfPresent(from: url, to: backupBaseURL, suffix: "-shm")
    }

    private static func moveSQLiteSidecarIfPresent(from originalURL: URL, to backupURL: URL, suffix: String) throws {
        let originalSidecarURL = URL(fileURLWithPath: originalURL.path + suffix)
        let backupSidecarURL = URL(fileURLWithPath: backupURL.path + suffix)
        try moveItemIfPresent(from: originalSidecarURL, to: backupSidecarURL)
    }

    private static func moveItemIfPresent(from sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sourceURL.path) else { return }

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    private func ensureDatabaseReady() -> Bool {
        if db != nil {
            return true
        }
        return recoverDatabaseIfPossible()
    }

    private func activeDatabaseForRead() -> OpaquePointer? {
        if ensureDatabaseReady(), let db {
            return db
        }
        return nil
    }

    private func recoverDatabaseIfPossible() -> Bool {
        guard let databaseURL else { return false }

        if let db {
            sqlite3_close(db)
            self.db = nil
        }

        do {
            self.db = try Self.openDatabaseWithRecovery(at: databaseURL)
            startupErrorMessage = nil
            lastFailureWasRead = false
            lastMaintenanceAt = .distantPast
            return true
        } catch {
            startupErrorMessage = error.localizedDescription
            lastFailureWasRead = false
            self.db = nil
            return false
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
            try HistoryStoreSQLite.execute("PRAGMA incremental_vacuum(128);", db: db, fallback: "Unable to reclaim freed sensor history pages")
            lastVacuumAt = now
        }
    }

    private static func maintain(db: OpaquePointer, now: Date) throws {
        let rawCutoff = HistoryStoreSQLite.rawCutoff(now: now)
        let retentionCutoff = HistoryStoreSQLite.retentionBucketCutoff(now: now)
        try HistoryStoreSQLite.transaction(db: db) {
            if let range = try oldestRawRange(db: db, from: retentionCutoff, before: rawCutoff) {
                try executeBound(db: db, sql: sensorRollupSQL, bindings: [range.lowerBound, range.upperBound], fallback: "Unable to roll up sensor history")
                try executeBound(db: db, sql: "DELETE FROM sensor_samples WHERE ts >= ? AND ts < ?;", bindings: [range.lowerBound, range.upperBound], fallback: "Unable to remove rolled-up sensor samples")
            }
            try executeBound(db: db, sql: "DELETE FROM sensor_samples WHERE ts < ?;", bindings: [retentionCutoff], fallback: "Unable to expire sensor samples")
            try executeBound(db: db, sql: "DELETE FROM sensor_rollups WHERE bucket_ts < ?;", bindings: [retentionCutoff], fallback: "Unable to expire sensor rollups")
        }
    }

    private static let sensorRollupSQL = """
    WITH grouped AS (
        SELECT sensor_id, channel_type, (ts / 60) * 60 AS bucket_ts,
               COUNT(*) AS sample_count, SUM(value) AS value_sum,
               MIN(value) AS min_value, MAX(value) AS max_value,
               MIN(ts) AS first_ts, MAX(ts) AS last_ts
        FROM sensor_samples WHERE ts >= ? AND ts < ?
        GROUP BY sensor_id, channel_type, bucket_ts
    )
    INSERT INTO sensor_rollups(
        sensor_id, channel_type, bucket_ts, sample_count, value_sum,
        first_ts, last_ts, min_value, min_ts, max_value, max_ts
    )
    SELECT grouped.sensor_id, grouped.channel_type, grouped.bucket_ts, grouped.sample_count,
           grouped.value_sum, grouped.first_ts, grouped.last_ts, grouped.min_value,
           MIN(CASE WHEN samples.value = grouped.min_value THEN samples.ts END),
           grouped.max_value,
           MIN(CASE WHEN samples.value = grouped.max_value THEN samples.ts END)
    FROM grouped
    JOIN sensor_samples AS samples
      ON samples.sensor_id = grouped.sensor_id
     AND samples.channel_type = grouped.channel_type
     AND samples.ts >= grouped.bucket_ts
     AND samples.ts < grouped.bucket_ts + 60
    WHERE 1
    GROUP BY grouped.sensor_id, grouped.channel_type, grouped.bucket_ts
    ON CONFLICT(sensor_id, channel_type, bucket_ts) DO UPDATE SET
        sample_count = sensor_rollups.sample_count + excluded.sample_count,
        value_sum = sensor_rollups.value_sum + excluded.value_sum,
        first_ts = MIN(sensor_rollups.first_ts, excluded.first_ts),
        last_ts = MAX(sensor_rollups.last_ts, excluded.last_ts),
        min_value = MIN(sensor_rollups.min_value, excluded.min_value),
        min_ts = CASE
            WHEN excluded.min_value < sensor_rollups.min_value THEN excluded.min_ts
            WHEN excluded.min_value = sensor_rollups.min_value THEN MIN(sensor_rollups.min_ts, excluded.min_ts)
            ELSE sensor_rollups.min_ts END,
        max_value = MAX(sensor_rollups.max_value, excluded.max_value),
        max_ts = CASE
            WHEN excluded.max_value > sensor_rollups.max_value THEN excluded.max_ts
            WHEN excluded.max_value = sensor_rollups.max_value THEN MIN(sensor_rollups.max_ts, excluded.max_ts)
            ELSE sensor_rollups.max_ts END;
    """

    private static func oldestRawRange(db: OpaquePointer, from cutoff: Int64, before rawCutoff: Int64) throws -> Range<Int64>? {
        let statement = try prepare(db: db, sql: "SELECT MIN(ts) FROM sensor_samples WHERE ts >= ? AND ts < ?;", fallback: "Unable to inspect sensor rollup range")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, cutoff)
        sqlite3_bind_int64(statement, 2, rawCutoff)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HistoryStoreSQLite.error(db: db, fallback: "Unable to inspect sensor rollup range")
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

    private func loadRawRows(
        db: OpaquePointer,
        sensorID: String,
        channelType: String,
        cutoff: Int64
    ) -> [(ts: Int64, value: Double)]? {
        let sql = """
        SELECT ts, value
        FROM sensor_samples
        WHERE sensor_id = ? AND channel_type = ? AND ts >= ?
        ORDER BY ts ASC;
        """
        return executeRowQuery(
            db: db,
            sql: sql,
            sensorID: sensorID,
            channelType: channelType,
            cutoff: cutoff
        )
    }

    private func loadBucketedRows(
        db: OpaquePointer,
        sensorID: String,
        channelType: String,
        cutoff: Int64,
        rawCutoff: Int64,
        bucketSeconds: Int64
    ) -> [(ts: Int64, value: Double)]? {
        let sql = """
        WITH points AS (
            SELECT (ts / ?) * ? AS chart_bucket, MAX(ts) AS observed_ts,
                   SUM(value) AS value_sum, COUNT(*) AS sample_count
            FROM sensor_samples
            WHERE sensor_id = ? AND channel_type = ? AND ts >= ? AND ts < ?
            GROUP BY chart_bucket
            UNION ALL
            SELECT (bucket_ts / ?) * ?, MAX(last_ts), SUM(value_sum), SUM(sample_count)
            FROM sensor_rollups
            WHERE sensor_id = ? AND channel_type = ? AND bucket_ts >= ? AND bucket_ts < ?
            GROUP BY 1
            UNION ALL
            SELECT (ts / ?) * ?, MAX(ts), SUM(value), COUNT(*)
            FROM sensor_samples
            WHERE sensor_id = ? AND channel_type = ? AND ts >= ?
            GROUP BY 1
        )
        SELECT MAX(observed_ts), SUM(value_sum) / SUM(sample_count)
        FROM points GROUP BY chart_bucket ORDER BY chart_bucket;
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            startupErrorMessage = String(cString: sqlite3_errmsg(db))
            lastFailureWasRead = true
            return nil
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, bucketSeconds)
        sqlite3_bind_int64(statement, 2, bucketSeconds)
        sqlite3_bind_text(statement, 3, (sensorID as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_text(statement, 4, (channelType as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_int64(statement, 5, cutoff)
        sqlite3_bind_int64(statement, 6, rawCutoff)
        sqlite3_bind_int64(statement, 7, bucketSeconds)
        sqlite3_bind_int64(statement, 8, bucketSeconds)
        sqlite3_bind_text(statement, 9, (sensorID as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_text(statement, 10, (channelType as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_int64(statement, 11, ((cutoff + 59) / 60) * 60)
        sqlite3_bind_int64(statement, 12, rawCutoff)
        sqlite3_bind_int64(statement, 13, bucketSeconds)
        sqlite3_bind_int64(statement, 14, bucketSeconds)
        sqlite3_bind_text(statement, 15, (sensorID as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_text(statement, 16, (channelType as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_int64(statement, 17, max(cutoff, rawCutoff))

        var rows: [(Int64, Double)] = []
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_ROW {
                rows.append((sqlite3_column_int64(statement, 0), sqlite3_column_double(statement, 1)))
                continue
            }
            guard stepResult == SQLITE_DONE else {
                startupErrorMessage = String(cString: sqlite3_errmsg(db))
                lastFailureWasRead = true
                return nil
            }
            break
        }
        return rows
    }

    private func executeRowQuery(
        db: OpaquePointer,
        sql: String,
        sensorID: String,
        channelType: String,
        cutoff: Int64
    ) -> [(ts: Int64, value: Double)]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            startupErrorMessage = String(cString: sqlite3_errmsg(db))
            lastFailureWasRead = true
            return nil
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, (sensorID as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_text(statement, 2, (channelType as NSString).utf8String, -1, sqliteTransient)
        sqlite3_bind_int64(statement, 3, cutoff)

        var rows: [(Int64, Double)] = []
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_ROW {
                rows.append((sqlite3_column_int64(statement, 0), sqlite3_column_double(statement, 1)))
                continue
            }
            guard stepResult == SQLITE_DONE else {
                startupErrorMessage = String(cString: sqlite3_errmsg(db))
                lastFailureWasRead = true
                return nil
            }
            break
        }
        return rows
    }

    private func downsample(rows: [(ts: Int64, value: Double)], maxPoints: Int) -> [(ts: Int64, value: Double)] {
        if rows.count <= maxPoints {
            return rows
        }
        let stride = max(1, Int(ceil(Double(rows.count) / Double(maxPoints))))
        var result: [(ts: Int64, value: Double)] = []
        result.reserveCapacity(maxPoints)

        var index = 0
        while index < rows.count {
            result.append(rows[index])
            index += stride
        }
        if let last = rows.last, result.last?.ts != last.ts {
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
            .appendingPathComponent("temperature-history.sqlite3")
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
            throw NSError(domain: "TemperatureHistoryStore", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let openedDB = db else {
            throw NSError(domain: "TemperatureHistoryStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to open temperature history database"])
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
                domain: "TemperatureHistoryStore",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: String(cString: raw)]
            )
        }
        return NSError(domain: "TemperatureHistoryStore", code: 3, userInfo: [NSLocalizedDescriptionKey: fallback])
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
