import CSQLiteSupport
import Darwin
import Foundation
import SQLite3

/// Opens external agent SQLite (including WAL) databases as a non-intrusive read-only observer.
///
/// Strategy:
/// 1. Prefer `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` and verify readability with a lightweight
///    `sqlite_master` prepare probe. Whenever `-shm` or `-wal` is present (all active or crash-left
///    WAL databases), this succeeds with zero writes to `.db` or `-wal` and can never trigger a
///    close-time WAL checkpoint.
/// 2. Only when the read-only probe fails because WAL sidecars cannot be initialized in read-only
///    mode (e.g. a clean WAL database with no `-wal`/`-shm` returning `SQLITE_CANTOPEN` (14) at
///    prepare time, or `SQLITE_READONLY_*`), fall back to `SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX`
///    and immediately disable close-time checkpointing (`SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE = 1`)
///    **before** `PRAGMA query_only = ON;`. Without `NO_CKPT_ON_CLOSE`, `PRAGMA query_only = ON`
///    still allows `sqlite3_close()` to run WAL recovery + full checkpoint, rewriting `.db` mtime /
///    SQLite header version and risking cross-version WAL-reset corruption against newer embedded
///    SQLite engines (e.g. agy's SQLite 3.54.x vs macOS `/usr/lib/libsqlite3.dylib` 3.51.0).
public enum SQLiteQueryOnlyReader {
    private static let readinessProbeSQL = "SELECT 1 FROM sqlite_master LIMIT 1;"

    private enum ReadOnlyOpenResult {
        case opened(OpaquePointer)
        case requiresReadWriteFallback
        case failed
    }

    public static var transient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    public struct FileStamp: Equatable, Sendable {
        public let dbSec: Int
        public let dbNsec: Int
        public let dbSize: Int64
        public let walSec: Int
        public let walNsec: Int
        public let walSize: Int64

        public init(dbSec: Int, dbNsec: Int, dbSize: Int64, walSec: Int, walNsec: Int, walSize: Int64) {
            self.dbSec = dbSec
            self.dbNsec = dbNsec
            self.dbSize = dbSize
            self.walSec = walSec
            self.walNsec = walNsec
            self.walSize = walSize
        }

        public var modifiedAt: Date {
            let dbDate = Date(timeIntervalSince1970: Double(dbSec) + Double(dbNsec) / 1_000_000_000.0)
            let walDate: Date = (walSec > 0 || walNsec > 0)
                ? Date(timeIntervalSince1970: Double(walSec) + Double(walNsec) / 1_000_000_000.0)
                : .distantPast
            return max(dbDate, walDate)
        }
    }

    public static func statPair(dbPath: String, walPath: String) -> FileStamp? {
        var dbStat = Darwin.stat()
        guard Darwin.lstat(dbPath, &dbStat) == 0 else { return nil }
        var walStat = Darwin.stat()
        let hasWal = Darwin.lstat(walPath, &walStat) == 0
        return FileStamp(
            dbSec: dbStat.st_mtimespec.tv_sec,
            dbNsec: dbStat.st_mtimespec.tv_nsec,
            dbSize: Int64(dbStat.st_size),
            walSec: hasWal ? walStat.st_mtimespec.tv_sec : 0,
            walNsec: hasWal ? walStat.st_mtimespec.tv_nsec : 0,
            walSize: hasWal ? Int64(walStat.st_size) : 0
        )
    }

    public static func open(dbPath: String) -> OpaquePointer? {
        switch openReadOnly(dbPath: dbPath) {
        case .opened(let handle):
            return handle
        case .requiresReadWriteFallback:
            return openReadWriteQueryOnly(dbPath: dbPath)
        case .failed:
            return nil
        }
    }

    @discardableResult
    static func disableCheckpointOnClose(_ db: OpaquePointer) -> Int32 {
        fugue_sqlite_disable_checkpoint_on_close(db)
    }

    static func openReadWriteQueryOnly(dbPath: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let handle = db {
                sqlite3_close(handle)
            }
            return nil
        }

        // Disable automatic WAL checkpoint-on-close BEFORE any PRAGMA or statement so closing
        // this observer can never rewrite `.db` or truncate `-wal` even if it is the last handle.
        guard disableCheckpointOnClose(handle) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }

        sqlite3_busy_timeout(handle, 20)

        guard sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        return handle
    }

    private static func openReadOnly(dbPath: String) -> ReadOnlyOpenResult {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let handle = db {
                sqlite3_close(handle)
            }
            return .failed
        }

        sqlite3_busy_timeout(handle, 20)

        // Do not rely solely on `sqlite3_open_v2`: a clean WAL DB without `-wal`/`-shm` opens
        // cleanly under `SQLITE_OPEN_READONLY` and only fails with `SQLITE_CANTOPEN` (14) when
        // the first statement prepare initializes schema / WAL shared memory.
        var probeStmt: OpaquePointer?
        let probeRC = sqlite3_prepare_v2(handle, readinessProbeSQL, -1, &probeStmt, nil)
        if let probeStmt {
            sqlite3_finalize(probeStmt)
        }
        if probeRC == SQLITE_OK {
            return .opened(handle)
        }

        let extendedRC = sqlite3_extended_errcode(handle)
        sqlite3_close(handle)

        if shouldFallbackToReadWrite(primaryCode: probeRC, extendedCode: extendedRC) {
            return .requiresReadWriteFallback
        }
        return .failed
    }

    private static func shouldFallbackToReadWrite(primaryCode: Int32, extendedCode: Int32) -> Bool {
        fugue_sqlite_is_wal_readonly_fallback_error(primaryCode, extendedCode) != 0
    }

    public static func withConnection<T>(dbPath: String, _ body: (OpaquePointer) -> T?) -> T? {
        guard let db = open(dbPath: dbPath) else {
            FugueLog.agents.debug("SQLite query-only open failed for db=\(dbPath, privacy: .private)")
            return nil
        }
        defer { sqlite3_close(db) }
        return body(db)
    }

    public static func withStatement<T>(_ db: OpaquePointer, sql: String, _ body: (OpaquePointer) -> T?) -> T? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        return body(stmt)
    }

    public static func withFirstPreparableStatement<T>(
        _ db: OpaquePointer,
        queries: [String],
        _ body: (OpaquePointer) -> T?
    ) -> T? {
        var stmt: OpaquePointer?
        for sql in queries {
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, stmt != nil {
                break
            }
            stmt = nil
        }
        guard let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        return body(stmt)
    }

    @discardableResult
    public static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) -> Int32 {
        value.withCString { pointer in
            sqlite3_bind_text(stmt, index, pointer, -1, transient)
        }
    }

    public static func columnString(_ stmt: OpaquePointer, index: Int32) -> String {
        guard let pointer = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: pointer)
    }

    public static func columnBlob(_ stmt: OpaquePointer, index: Int32) -> Data {
        // SQLite requires calling sqlite3_column_blob() BEFORE sqlite3_column_bytes()
        // so any type conversion occurs before querying the byte length.
        guard let pointer = sqlite3_column_blob(stmt, index) else { return Data() }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return Data() }
        return Data(bytes: pointer, count: count)
    }
}
