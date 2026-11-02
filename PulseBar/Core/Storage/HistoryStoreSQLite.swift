import Foundation
import SQLite3

public enum HistoryStoreSQLite {
    static let rawHistorySeconds: Int64 = 6 * 60 * 60
    static let retentionSeconds: Int64 = 30 * 24 * 60 * 60
    static let bucketSeconds: Int64 = 60
    /// Pages in the WAL before a checkpoint. Flushes keep rewriting the same recent
    /// pages, so a longer WAL lets one checkpoint absorb many of those rewrites.
    static let walAutocheckpointPages = 4000
    static let walSizeLimitBytes: Int64 = 32 * 1024 * 1024
    /// Rollups and expiry touch every metric, so batching them saves whole pages.
    public static let runtimeMaintenanceInterval: TimeInterval = 600

    static func configure(db: OpaquePointer, isNewDatabase: Bool) throws {
        guard sqlite3_busy_timeout(db, 2_500) == SQLITE_OK else {
            throw error(db: db, fallback: "Unable to set SQLite busy timeout")
        }

        if isNewDatabase {
            try execute("PRAGMA auto_vacuum = INCREMENTAL;", db: db, fallback: "Unable to configure SQLite auto-vacuum")
        }

        // Tuning only: a store that can't switch keeps working in its current mode.
        sqlite3_exec(db, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA wal_autocheckpoint = \(walAutocheckpointPages);", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA journal_size_limit = \(walSizeLimitBytes);", nil, nil, nil)
    }

    /// Leaves a plain database behind. A WAL database with no sidecar files can't
    /// be opened read-only, which `scripts/compact_history.py` relies on.
    static func close(db: OpaquePointer) {
        let path = sqlite3_db_filename(db, "main").map { String(cString: $0) }
        sqlite3_exec(db, "PRAGMA journal_mode = DELETE;", nil, nil, nil)
        sqlite3_close(db)

        // Apple's SQLite can leave an unused -shm behind after leaving WAL mode.
        // With no -wal, the database no longer depends on it.
        guard let path, !FileManager.default.fileExists(atPath: path + "-wal") else { return }
        try? FileManager.default.removeItem(atPath: path + "-shm")
    }

    /// Whether buffered history is due to be written at `now`.
    static func isFlushDue(now: Date, lastFlushAt: Date, interval: TimeInterval) -> Bool {
        now < lastFlushAt || now.timeIntervalSince(lastFlushAt) >= interval
    }

    static func transaction(db: OpaquePointer, _ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE TRANSACTION;", db: db, fallback: "Unable to begin history transaction")
        var committed = false
        defer {
            if !committed {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            }
        }

        try body()
        try execute("COMMIT;", db: db, fallback: "Unable to commit history transaction")
        committed = true
    }

    static func execute(_ sql: String, db: OpaquePointer, fallback: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw error(db: db, fallback: fallback)
        }
    }

    static func checkedStep(_ statement: OpaquePointer?, db: OpaquePointer, fallback: String) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw error(db: db, fallback: fallback)
        }
    }

    static func bucketStart(_ timestamp: Int64) -> Int64 {
        (timestamp / bucketSeconds) * bucketSeconds
    }

    static func rawCutoff(now: Date) -> Int64 {
        bucketStart(Int64(now.timeIntervalSince1970) - rawHistorySeconds)
    }

    static func retentionBucketCutoff(now: Date, retentionSeconds: Int64 = HistoryStoreSQLite.retentionSeconds) -> Int64 {
        let cutoff = Int64(now.timeIntervalSince1970) - retentionSeconds
        return ((cutoff + bucketSeconds - 1) / bucketSeconds) * bucketSeconds
    }

    static func error(db: OpaquePointer, fallback: String) -> Error {
        let message = String(cString: sqlite3_errmsg(db))
        return NSError(domain: "HistoryStoreSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
