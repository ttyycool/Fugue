import Foundation
import SQLite3
import XCTest
@testable import FugueCodingAgents
@testable import FugueFoundation

final class SQLiteQueryOnlyReaderTests: XCTestCase {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func execSQL(_ db: OpaquePointer, _ sql: String, file: StaticString = #filePath, line: UInt = #line) {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        XCTAssertEqual(rc, SQLITE_OK, "SQL failed (\(rc)): \(sql)", file: file, line: line)
    }

    private func fetchRows(_ db: OpaquePointer) -> [String]? {
        SQLiteQueryOnlyReader.withStatement(db, sql: "SELECT value FROM items ORDER BY id ASC;") { stmt in
            var rows: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(SQLiteQueryOnlyReader.columnString(stmt, index: 0))
            }
            return rows
        }
    }

    /// Creates a WAL database with `committed` in the main `.db` and `wal_only` left uncheckpointed
    /// in `-wal`, then closes the writer with `SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE` so no writer handle
    /// remains open (the exact condition where a naive `READWRITE` + `PRAGMA query_only = ON`
    /// reader previously triggered a full close-checkpoint).
    private func makeUncheckpointedWALDatabase(
        in dir: URL,
        name: String,
        use32KBIncrementalLayout: Bool = false
    ) throws -> (dbURL: URL, walURL: URL, shmURL: URL) {
        let dbURL = dir.appendingPathComponent(name, isDirectory: false)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm", isDirectory: false)

        var writer: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(dbURL.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil),
            SQLITE_OK
        )
        let handle = try XCTUnwrap(writer)
        defer { sqlite3_close(handle) }

        XCTAssertEqual(SQLiteQueryOnlyReader.disableCheckpointOnClose(handle), SQLITE_OK)
        if use32KBIncrementalLayout {
            execSQL(handle, "PRAGMA page_size=32768; PRAGMA auto_vacuum=INCREMENTAL;")
        }
        execSQL(handle, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        execSQL(handle, "CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);")
        execSQL(handle, "INSERT INTO items (id, value) VALUES (1, 'committed');")
        execSQL(handle, "PRAGMA wal_checkpoint(TRUNCATE);")
        execSQL(handle, "INSERT INTO items (id, value) VALUES (2, 'wal_only');")

        return (dbURL, walURL, shmURL)
    }

    private func backdate(_ urls: [URL], secondsAgo: TimeInterval = 20) throws {
        let past = Date(timeIntervalSinceNow: -secondsAgo)
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
        }
    }

    func testOpenReadsUncheckpointedWALWithSHMInReadOnlyModeWithoutModifyingDBOrWAL() throws {
        let dir = try makeTempDir(prefix: "fugue-sqlite-ro-wal")
        let (dbURL, walURL, shmURL) = try makeUncheckpointedWALDatabase(
            in: dir,
            name: "session.db",
            use32KBIncrementalLayout: true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: shmURL.path))
        try backdate([dbURL, walURL])

        let stampBefore = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        XCTAssertGreaterThan(stampBefore.walSize, 0, "Setup must leave uncheckpointed frames in -wal")
        let dbBytesBefore = try Data(contentsOf: dbURL)

        var openedReadOnly: Int32 = -1
        var mutationRC: Int32 = SQLITE_OK
        let rows = SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db -> [String]? in
            openedReadOnly = sqlite3_db_readonly(db, "main")
            mutationRC = sqlite3_exec(db, "INSERT INTO items (id, value) VALUES (3, 'blocked');", nil, nil, nil)
            return fetchRows(db)
        }

        XCTAssertEqual(openedReadOnly, 1, "WAL DB with -shm must open via SQLITE_OPEN_READONLY without fallback")
        XCTAssertEqual(mutationRC, SQLITE_READONLY)
        XCTAssertEqual(rows, ["committed", "wal_only"])

        let stampAfter = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        XCTAssertEqual(stampAfter.walSize, stampBefore.walSize)
        XCTAssertEqual(stampAfter.walSec, stampBefore.walSec)
        XCTAssertEqual(stampAfter.walNsec, stampBefore.walNsec)
        XCTAssertEqual(stampAfter.dbSize, stampBefore.dbSize)
        XCTAssertEqual(stampAfter.dbSec, stampBefore.dbSec)
        XCTAssertEqual(stampAfter.dbNsec, stampBefore.dbNsec)
        XCTAssertEqual(try Data(contentsOf: dbURL), dbBytesBefore)
    }

    func testOpenReadsLiveWriterUncheckpointedWALUpdatesInReadOnlyMode() throws {
        let dir = try makeTempDir(prefix: "fugue-sqlite-live-writer")
        let dbURL = dir.appendingPathComponent("live.db", isDirectory: false)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)

        var writer: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(dbURL.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil),
            SQLITE_OK
        )
        let writerHandle = try XCTUnwrap(writer)
        defer { sqlite3_close(writerHandle) }

        execSQL(writerHandle, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        execSQL(writerHandle, "CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);")
        execSQL(writerHandle, "INSERT INTO items (id, value) VALUES (1, 'initial');")
        execSQL(writerHandle, "PRAGMA wal_checkpoint(TRUNCATE);")
        execSQL(writerHandle, "INSERT INTO items (id, value) VALUES (2, 'live_wal_1');")

        try backdate([dbURL, walURL])
        let stampBefore1 = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        XCTAssertGreaterThan(stampBefore1.walSize, 0)

        var firstReadOnly: Int32 = -1
        let rows1 = SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db -> [String]? in
            firstReadOnly = sqlite3_db_readonly(db, "main")
            return fetchRows(db)
        }
        XCTAssertEqual(firstReadOnly, 1)
        XCTAssertEqual(rows1, ["initial", "live_wal_1"])
        XCTAssertEqual(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path), stampBefore1)

        // Append another uncheckpointed WAL frame while the writer stays open.
        execSQL(writerHandle, "INSERT INTO items (id, value) VALUES (3, 'live_wal_2');")
        try backdate([dbURL, walURL])
        let stampBefore2 = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        XCTAssertGreaterThan(stampBefore2.walSize, stampBefore1.walSize)

        var secondReadOnly: Int32 = -1
        let rows2 = SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db -> [String]? in
            secondReadOnly = sqlite3_db_readonly(db, "main")
            return fetchRows(db)
        }
        XCTAssertEqual(secondReadOnly, 1)
        XCTAssertEqual(rows2, ["initial", "live_wal_1", "live_wal_2"])
        XCTAssertEqual(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path), stampBefore2)
    }

    func testReadWriteFallbackDisablesCheckpointOnCloseForUncheckpointedWAL() throws {
        let dir = try makeTempDir(prefix: "fugue-sqlite-rw-nockpt")
        let (dbURL, walURL, shmURL) = try makeUncheckpointedWALDatabase(
            in: dir,
            name: "fallback.db",
            use32KBIncrementalLayout: true
        )

        // First exercise the fallback directly with `-shm` present, then again with `-shm` removed.
        for removeSHM in [false, true] {
            if removeSHM {
                try? FileManager.default.removeItem(at: shmURL)
            }
            try backdate([dbURL, walURL])

            let stampBefore = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
            XCTAssertGreaterThan(stampBefore.walSize, 0)
            let dbBytesBefore = try Data(contentsOf: dbURL)

            let handle = try XCTUnwrap(SQLiteQueryOnlyReader.openReadWriteQueryOnly(dbPath: dbURL.path))
            XCTAssertEqual(sqlite3_db_readonly(handle, "main"), 0, "Helper must exercise the READWRITE fallback path")
            XCTAssertEqual(
                sqlite3_exec(handle, "INSERT INTO items (id, value) VALUES (99, 'blocked');", nil, nil, nil),
                SQLITE_READONLY,
                "PRAGMA query_only = ON must forbid mutations on the fallback handle"
            )
            XCTAssertEqual(fetchRows(handle), ["committed", "wal_only"])
            XCTAssertEqual(sqlite3_close(handle), SQLITE_OK)

            let stampAfter = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
            XCTAssertEqual(
                stampAfter.walSize,
                stampBefore.walSize,
                "NO_CKPT_ON_CLOSE must prevent close-checkpoint from truncating -wal (removeSHM=\(removeSHM))"
            )
            XCTAssertEqual(stampAfter.walSec, stampBefore.walSec)
            XCTAssertEqual(stampAfter.walNsec, stampBefore.walNsec)
            XCTAssertEqual(stampAfter.dbSize, stampBefore.dbSize)
            XCTAssertEqual(
                stampAfter.dbSec,
                stampBefore.dbSec,
                "NO_CKPT_ON_CLOSE must leave .db mtime unchanged (removeSHM=\(removeSHM))"
            )
            XCTAssertEqual(stampAfter.dbNsec, stampBefore.dbNsec)
            XCTAssertEqual(try Data(contentsOf: dbURL), dbBytesBefore)
        }
    }

    func testOpenReadsCleanWALDatabaseWithoutSidecarsViaFallbackWithoutModifyingDB() throws {
        let dir = try makeTempDir(prefix: "fugue-sqlite-clean-wal")
        let dbURL = dir.appendingPathComponent("clean.db", isDirectory: false)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm", isDirectory: false)

        do {
            var writer: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(dbURL.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil),
                SQLITE_OK
            )
            let handle = try XCTUnwrap(writer)
            defer { sqlite3_close(handle) }
            execSQL(handle, "PRAGMA journal_mode=WAL;")
            execSQL(handle, "CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);")
            execSQL(handle, "INSERT INTO items (id, value) VALUES (1, 'clean_row');")
            execSQL(handle, "PRAGMA wal_checkpoint(TRUNCATE);")
        }

        // Remove sidecars to simulate a cleanly closed WAL database with neither -wal nor -shm.
        try? FileManager.default.removeItem(at: walURL)
        try? FileManager.default.removeItem(at: shmURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: walURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shmURL.path))

        try backdate([dbURL])
        let stampBefore = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        let normalizedBefore = AgentTranscriptFileStamp(sqliteStamp: stampBefore)
        let dbBytesBefore = try Data(contentsOf: dbURL)

        var firstReadOnly: Int32 = -1
        var mutationRC: Int32 = SQLITE_OK
        let firstRows = SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db -> [String]? in
            firstReadOnly = sqlite3_db_readonly(db, "main")
            mutationRC = sqlite3_exec(db, "INSERT INTO items (id, value) VALUES (2, 'blocked');", nil, nil, nil)
            return fetchRows(db)
        }

        XCTAssertEqual(firstReadOnly, 0, "Clean WAL DB without sidecars must succeed via READWRITE fallback")
        XCTAssertEqual(mutationRC, SQLITE_READONLY)
        XCTAssertEqual(firstRows, ["clean_row"])

        let stampAfterFirst = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path))
        XCTAssertEqual(stampAfterFirst.dbSize, stampBefore.dbSize)
        XCTAssertEqual(stampAfterFirst.dbSec, stampBefore.dbSec)
        XCTAssertEqual(stampAfterFirst.dbNsec, stampBefore.dbNsec)
        XCTAssertEqual(stampAfterFirst.walSize, 0)
        XCTAssertEqual(try Data(contentsOf: dbURL), dbBytesBefore)
        XCTAssertEqual(
            AgentTranscriptFileStamp(sqliteStamp: stampAfterFirst),
            normalizedBefore,
            "0-byte -wal materialization on clean WAL fallback must normalize identically to absent -wal"
        )

        // Once sidecars are present on disk, subsequent opens stay on the pure READONLY path.
        var secondReadOnly: Int32 = -1
        let secondRows = SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db -> [String]? in
            secondReadOnly = sqlite3_db_readonly(db, "main")
            return fetchRows(db)
        }
        XCTAssertEqual(secondReadOnly, 1)
        XCTAssertEqual(secondRows, ["clean_row"])
    }

    func testOpenReadsNonWALInReadOnlyModeAndRejectsCorruptOrMissingFilesWithoutWriting() throws {
        let dir = try makeTempDir(prefix: "fugue-sqlite-edge")

        // 1. Missing file returns nil and never creates a file.
        let missingURL = dir.appendingPathComponent("does-not-exist.db", isDirectory: false)
        XCTAssertNil(SQLiteQueryOnlyReader.open(dbPath: missingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingURL.path))

        // 2. Non-SQLite / corrupt file fails at READONLY probe without escalating to READWRITE.
        let badURL = dir.appendingPathComponent("not-a-db.db", isDirectory: false)
        let badData = Data("definitely not a sqlite database".utf8)
        try badData.write(to: badURL)
        try backdate([badURL])
        let badStampBefore = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: badURL.path, walPath: badURL.path + "-wal"))
        XCTAssertNil(SQLiteQueryOnlyReader.open(dbPath: badURL.path))
        let badStampAfter = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: badURL.path, walPath: badURL.path + "-wal"))
        XCTAssertEqual(badStampAfter, badStampBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: badURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: badURL.path + "-shm"))

        // 3. Rollback-journal (non-WAL) DB opens directly in READONLY mode.
        let deleteURL = dir.appendingPathComponent("rollback.db", isDirectory: false)
        do {
            var writer: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(deleteURL.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
            let handle = try XCTUnwrap(writer)
            defer { sqlite3_close(handle) }
            execSQL(handle, "PRAGMA journal_mode=DELETE;")
            execSQL(handle, "CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);")
            execSQL(handle, "INSERT INTO items (id, value) VALUES (1, 'plain');")
        }
        try backdate([deleteURL])
        let plainBefore = try XCTUnwrap(SQLiteQueryOnlyReader.statPair(dbPath: deleteURL.path, walPath: deleteURL.path + "-wal"))

        var plainReadOnly: Int32 = -1
        let plainRows = SQLiteQueryOnlyReader.withConnection(dbPath: deleteURL.path) { db -> [String]? in
            plainReadOnly = sqlite3_db_readonly(db, "main")
            return fetchRows(db)
        }
        XCTAssertEqual(plainReadOnly, 1)
        XCTAssertEqual(plainRows, ["plain"])
        XCTAssertEqual(SQLiteQueryOnlyReader.statPair(dbPath: deleteURL.path, walPath: deleteURL.path + "-wal"), plainBefore)

        // 4. Exclusively locked database fails with SQLITE_BUSY at probe and does not escalate.
        var locker: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(deleteURL.path, &locker, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil), SQLITE_OK)
        let lockHandle = try XCTUnwrap(locker)
        defer {
            _ = sqlite3_exec(lockHandle, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(lockHandle)
        }
        execSQL(lockHandle, "BEGIN EXCLUSIVE;")
        XCTAssertNil(SQLiteQueryOnlyReader.open(dbPath: deleteURL.path))
    }
}
