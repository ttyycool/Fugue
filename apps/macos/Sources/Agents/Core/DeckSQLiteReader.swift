import Foundation
import SQLite3

/// Opens another program's SQLite database (Codex's thread index and log)
/// to read it, never writing to it or beside it.
///
/// A WAL database whose program has closed it has no `-wal` / `-shm` beside it, and SQLite opened
/// read-only cannot make the `-shm` a WAL read needs: the open succeeds and the first statement
/// fails with `SQLITE_CANTOPEN`. Codex 0.179 closes `state_<n>.sqlite` between writes, so its
/// thread index was unreadable most of the time and a tab that named its thread showed nothing
/// (2026-12-21). With no `-wal`, everything is in the main file: it is then read as immutable.
enum DeckSQLiteReader {
    /// The database at `path`, ready for queries, or nil. Close it with `sqlite3_close`.
    static func open(_ path: String, busyTimeoutMs: Int32 = 200) -> OpaquePointer? {
        if let db = openReadOnly(path, busyTimeoutMs: busyTimeoutMs) { return db }
        // A `-wal` holds writes the main file lacks: reading the file alone would miss them.
        guard FileManager.default.fileExists(atPath: path),
              !FileManager.default.fileExists(atPath: path + "-wal") else { return nil }
        let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return openReadOnly("file:" + escaped + "?immutable=1", flags: SQLITE_OPEN_URI, busyTimeoutMs: busyTimeoutMs)
    }

    /// Opens read-only and reads the schema, where a closed WAL database fails.
    private static func openReadOnly(_ target: String, flags: Int32 = 0, busyTimeoutMs: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(target, &db, SQLITE_OPEN_READONLY | flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, busyTimeoutMs)
        var probe: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &probe, nil)
        sqlite3_finalize(probe)
        guard rc == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        return db
    }
}
