import Foundation
import SQLite3
import XCTest
@testable import FugueDeck

/// Codex / TRAE tabs whose process holds no session file open still find their rollout log.
final class DeckCodexSessionLookupTests: XCTestCase {
    func testResumeArgumentsNameTheThread() {
        XCTAssertEqual(DeckLocalTrackAReader.codexResumeID(["codex", "resume", "--yolo", "01a243d1-be16-71ec-87b7-c8bcc5876bc8"]),
                       "01a243d1-be16-71ec-87b7-c8bcc5876bc8")
        XCTAssertEqual(DeckLocalTrackAReader.codexResumeID(["codex", "--remote", "ws://127.0.0.1:1", "resume", "01a24b65-eefe-7267-b220-6f5e73b73d19"]),
                       "01a24b65-eefe-7267-b220-6f5e73b73d19")
        XCTAssertNil(DeckLocalTrackAReader.codexResumeID(["codex"]))
    }

    func testTheThreadIndexFindsTheRolloutByIdOrByFolderAndTitle() throws {
        let dir = NSTemporaryDirectory() + "codex-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let a = dir + "/a.jsonl", b = dir + "/b.jsonl"
        FileManager.default.createFile(atPath: a, contents: Data())
        FileManager.default.createFile(atPath: b, contents: Data())
        let sql = """
        CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER);
        INSERT INTO threads VALUES ('t1', '\(a)', '/w', '我现在网络出口ip是啥', '查询当前出口IP', 0, 10);
        INSERT INTO threads VALUES ('t2', '\(b)', '/w', 'other', NULL, 0, 20);
        """
        for name in ["state_4.sqlite", "state_5.sqlite"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            p.arguments = [dir + "/" + name, name == "state_5.sqlite" ? sql : "CREATE TABLE threads (id TEXT);"]
            try p.run()
            p.waitUntilExit()
        }
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "id = ?1", ["t2"]), b)
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "cwd = ?1 AND archived = 0 AND (name = ?2 OR title = ?2)", ["/w", "查询当前出口IP"]), a)
        XCTAssertNil(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "id = ?1", ["nope"]))
    }

    /// Codex's `/btw` side chat is a thread of its own, the newest in the folder and the one the
    /// tab's title names while it has the keys: the tab still shows the conversation it was
    /// opened from. A fork of the user's is its own conversation.
    func testASideChatIsReadAsTheConversationItWasOpenedFrom() throws {
        let dir = NSTemporaryDirectory() + "codex-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let main = dir + "/main.jsonl", side = dir + "/side.jsonl", fork = dir + "/fork.jsonl"
        for path in [main, side, fork] { FileManager.default.createFile(atPath: path, contents: Data()) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dir + "/state_5.sqlite", """
        CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER, attached_thread_parent_id TEXT, thread_source TEXT);
        INSERT INTO threads VALUES ('m', '\(main)', '/w', 'main', NULL, 0, 10, NULL, 'user');
        INSERT INTO threads VALUES ('s', '\(side)', '/w', 'side', NULL, 0, 20, 'm', 'tui_side_chat');
        INSERT INTO threads VALUES ('f', '\(fork)', '/v', 'fork', NULL, 0, 20, 'm', 'user');
        """]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "id = ?1", ["s"]), main)
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "cwd = ?1", ["/w"]), main)
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadRollout(dataDir: dir, where: "id = ?1", ["f"]), fork)
        // Its lock may be the one found: a prompt queued for that thread went into the side chat.
        func shown(_ id: String, agent: String = "codex", dir: String = dir) -> String {
            DeckLocalTrackAReader.conversationHint(DeckAgentSessionHint(agent: agent, sessionID: id, dataDir: dir)).sessionID
        }
        XCTAssertEqual(["s", "m", "f", "new"].map { shown($0) }, ["m", "m", "f", "new"])
        XCTAssertEqual(shown("s", agent: "agy"), "s")
        XCTAssertEqual(shown("s", dir: dir + "/none"), "s")
    }

    /// Codex 0.179 keeps `state_<n>.sqlite` in WAL mode and closes it between writes, which takes
    /// its `-wal` and `-shm` away. Opened plainly read-only it cannot be read; the tab named its
    /// thread and still showed nothing (2026-12-21). It is read without writing anything beside it.
    func testAClosedWALThreadIndexIsStillRead() throws {
        let dir = NSTemporaryDirectory() + "codex-wal-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let rollout = dir + "/r.jsonl"
        FileManager.default.createFile(atPath: rollout, contents: Data())
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dir + "/state_5.sqlite", """
        PRAGMA journal_mode=WAL;
        CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER);
        INSERT INTO threads VALUES ('01a292c0-16a6-7727-a051-641c5e52dfe7', '\(rollout)', '/w', 't', NULL, 0, 10);
        PRAGMA wal_checkpoint(TRUNCATE);
        """]
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        // As Codex's SQLite leaves it on close (macOS's keeps the files): all in the main file.
        try? FileManager.default.removeItem(atPath: dir + "/state_5.sqlite-wal")
        try? FileManager.default.removeItem(atPath: dir + "/state_5.sqlite-shm")
        let files = { Set(try FileManager.default.contentsOfDirectory(atPath: dir)) }
        let before = try files()
        XCTAssertEqual(before, ["state_5.sqlite", "r.jsonl"], "closed as Codex closes it")

        // What the plain read-only open did: the first statement fails.
        var plain: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dir + "/state_5.sqlite", &plain, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertNotEqual(sqlite3_prepare_v2(plain, "SELECT 1 FROM threads", -1, &stmt, nil), SQLITE_OK)
        sqlite3_finalize(stmt)
        sqlite3_close(plain)

        let block = DeckBlockSnapshot(block_id: "block:1", window_id: "window:1", session_id: "session:1",
                                      title: "Fix session restore | demo | 01a292c0-16a6-7727-a051-641c5...", label: nil,
                                      program_name: "codex", cwd: "/w", cols: 80, rows: 24, pid: 999_999,
                                      foreground_group: 999_999, starting: false, exited: nil, output_seq: 0, statuses: [:])
        let home = dir + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/.codex", withDestinationPath: dir)
        XCTAssertEqual(DeckLocalTrackAReader.codexConversation(block: block, agent: "codex", homeDir: home), .rollout(URL(fileURLWithPath: rollout)))
        XCTAssertEqual(try files(), before.union(["home"]), "nothing written beside the database")
    }

    func testANewConversationsTitleNamesItsThread() {
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadIDPrefix(inTitle: "01a24b98-088d-7c7b-84ac-56aa7..."), "01a24b98-088d-7c7b-84ac-56aa7")
        XCTAssertEqual(DeckLocalTrackAReader.codexThreadIDPrefix(inTitle: "01A24B98-088D-7C7B…"), "01a24b98-088d-7c7b")
        XCTAssertNil(DeckLocalTrackAReader.codexThreadIDPrefix(inTitle: "查询当前出口IP"))
        XCTAssertNil(DeckLocalTrackAReader.codexThreadIDPrefix(inTitle: "Codex"))
    }

    /// `[tui] terminal_title = ["activity", "thread-name", "project-name", "session-id"]`: the id
    /// and the name are parts of the title. They find the tab's own thread, not the newest one in
    /// its folder (another tab's).
    func testAConfiguredTitlesPartsNameTheThread() throws {
        let home = NSTemporaryDirectory() + "codex-home-\(UUID().uuidString)"
        let dataDir = home + "/.codex"
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let mine = dataDir + "/mine.jsonl", theirs = dataDir + "/theirs.jsonl"
        FileManager.default.createFile(atPath: mine, contents: Data())
        FileManager.default.createFile(atPath: theirs, contents: Data())
        let sql = """
        CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER);
        INSERT INTO threads VALUES ('01a27ead-6014-7a5c-8761-ef427c7fc2e3', '\(mine)', '/w', 'why does the build stop', '评估构建失败原因', 0, 10);
        INSERT INTO threads VALUES ('01a27ebf-ab32-7eed-a6f6-c70451c05633', '\(theirs)', '/w', 'hand over the home page', '评估首页改版交接', 0, 20);
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dataDir + "/state_5.sqlite", sql]
        try p.run()
        p.waitUntilExit()

        func found(_ title: String) -> String? {
            let block = DeckBlockSnapshot(
                block_id: "block:c", window_id: "window:c", session_id: "session:s", title: title, label: nil,
                program_name: "codex", cwd: "/w", cols: 80, rows: 24, pid: 0, foreground_group: 0,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckLocalTrackAReader.codexRolloutFallback(block: block, agent: "codex", homeDir: home)?.path
        }
        XCTAssertEqual(found("[ . ] Action Required | 评估构建失败原因 | w | 01a27ead-6014-7a5c-8761-ef427..."), mine)
        XCTAssertEqual(found("⠴ 评估首页改版交接 | w | 01a27ebf-ab32-7eed-a6f6-c7045..."), theirs)
        XCTAssertEqual(found("⠴ 评估构建失败原因 | w"), mine)
        XCTAssertNil(found("⠴ Working | w"))
    }

    func testThisProcessesArgumentsAreReadable() {
        let args = DeckLocalTrackAReader.processArguments(pid: getpid())
        XCTAssertFalse(args.isEmpty)
        XCTAssertNotNil(DeckLocalTrackAReader.processStartTime(pid: getpid()))
    }
}

/// A Codex / TRAE TUI's conversation from the app-server's log: the latest `thread/start` or
/// `thread/resume` it made (startup, `/clear`, `/resume`), on its own in-process server or on its
/// connection to a shared one. Rows as Codex 0.174 and TRAE 0.219 write them.
final class DeckCodexServerLogTests: XCTestCase {
    private func logDB(_ rows: [(ts: Int, process: String?, thread: String?, body: String)]) throws -> String {
        let dir = NSTemporaryDirectory() + "codex-log-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var sql = "CREATE TABLE logs (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, ts_nanos INTEGER, thread_id TEXT, feedback_log_body TEXT, process_uuid TEXT);"
        for row in rows {
            let thread = row.thread.map { "'\($0)'" } ?? "NULL"
            let process = row.process.map { "'\($0)'" } ?? "NULL"
            sql += "INSERT INTO logs (ts, ts_nanos, thread_id, feedback_log_body, process_uuid) VALUES (\(row.ts), 0, \(thread), '\(row.body.replacingOccurrences(of: "'", with: "''"))', \(process));"
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dir + "/logs_2.sqlite", sql]
        try p.run()
        p.waitUntilExit()
        return dir + "/logs_2.sqlite"
    }

    private func request(_ method: String, _ connection: Int, client: String = "codex-tui", transport: String = "unix_socket",
                         requestID: String = "1", spanThread: String? = nil) -> String {
        let span = spanThread.map { " app_server.thread_id=\"\($0)\"" } ?? ""
        return "app_server.request{otel.kind=\"server\" rpc.method=\"\(method)\" rpc.transport=\"\(transport)\" rpc.request_id=\(requestID) "
            + "app_server.connection_id=\(connection) app_server.api_version=\"v2\" app_server.client_name=\"\(client)\"\(span)}: x"
    }

    private func remove(_ path: String) {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    /// A TUI on a shared server (the daemon, `--remote`).
    func testTheTUIsConnectionAndItsLatestThread() throws {
        let server = "pid:8943:aaaa", other = "pid:7000:bbbb"
        let path = try logDB([
            (100, server, nil, request("account/rateLimits/read", 7)),     // another TUI, talking since before
            (100, other, nil, request("account/rateLimits/read", 9)),      // connection 9 of another server
            (1001, server, nil, request("account/rateLimits/read", 7)),
            (1001, server, "t-start", request("thread/start", 9)),         // this TUI starts at 1000
            (1050, server, "t-clear", request("thread/start", 9)),         // /clear
            (1055, other, "t-elsewhere", request("thread/start", 9)),      // connection 9 of the other server
            (1060, server, "t-other", request("thread/start", 7)),
            (1090, server, "t-old", request("thread/resume", 9)),          // /resume
            (1095, server, nil, request("turn/start", 9)),
        ])
        defer { remove(path) }
        let start = Date(timeIntervalSince1970: 1000)
        let connection = try XCTUnwrap(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start))
        XCTAssertEqual(connection, .init(process: server, id: 9))
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, connection: connection, since: start), "t-old")
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, connection: .init(process: server, id: 7), since: start), "t-other")
        XCTAssertNil(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: Date(timeIntervalSince1970: 2000)))
    }

    /// Tabs restored together start their TUIs within a second of each other, so each opens a
    /// connection inside the other's start window. The first one was taken for both, and both tabs
    /// showed one conversation (2026-12-17). Each is told by the thread it was started to resume.
    func testTUIsThatStartedTogetherEachGetTheirOwnConnection() throws {
        let server = "pid:2814:aaaa"
        let a = "01a27e63-3a60-77b6-a435-ea13e6e41f56", b = "01a27ead-6014-7a5c-8761-ef427c7fc2e3"
        let path = try logDB([
            (1006, server, a, request("thread/resume", 26)),
            (1007, server, b, request("thread/resume", 23)),
            (1400, server, "t-cleared", request("thread/start", 23)),   // /clear in b's tab
        ])
        defer { remove(path) }
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start, resumeID: a), .init(process: server, id: 26))
        XCTAssertEqual(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start, resumeID: b), .init(process: server, id: 23))
        // Nothing tells two plain starts apart: neither is given the other's.
        XCTAssertNil(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start))
        // The whole lookup: b's tab shows what its /clear started, a's tab its own thread.
        let later = start.addingTimeInterval(500)
        XCTAssertEqual(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: 4301, started: start, now: later,
                                                                  arguments: ["codex", "resume", "--yolo", b]), "t-cleared")
        XCTAssertEqual(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: 4302, started: start, now: later,
                                                                  arguments: ["codex", "resume", "--yolo", a]), a)
    }

    /// Codex keeps the last 1000 rows of a thread. Hours into a busy conversation its TUI's first
    /// rows are gone from the log, and only the connections of TUIs started with it are left in
    /// its start window. They are not its own.
    func testATUIWhoseFirstRowsAreGoneIsNotGivenAnotherTUIsConnection() throws {
        let server = "pid:2814:aaaa"
        let mine = "01a27ead-6014-7a5c-8761-ef427c7fc2e3"
        let a = "01a27e63-3a60-77b6-a435-ea13e6e41f56", c = "01a27ebf-ab32-7eed-a6f6-c70451c05633"
        let start = Date(timeIntervalSince1970: 1000)
        let path = try logDB([
            (1006, server, a, request("thread/resume", 26)),
            (1009, server, c, request("thread/resume", 24)),
            (9000, server, mine, request("turn/start", 23)),             // its own connection, hours later
        ])
        defer { remove(path) }
        XCTAssertNil(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start, resumeID: mine))
        XCTAssertNil(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: 4303, started: start, now: start.addingTimeInterval(9000),
                                                                arguments: ["codex", "resume", mine]))

        // One other TUI left in the window: still not its own, as it began with another thread.
        let single = try logDB([(1006, server, a, request("thread/resume", 26))])
        defer { remove(single) }
        XCTAssertNil(DeckLocalTrackAReader.codexTUIConnection(logPath: single, started: start, resumeID: mine))
        // A plain start has only the lone new connection to go by, as before.
        XCTAssertEqual(DeckLocalTrackAReader.codexTUIConnection(logPath: single, started: start), .init(process: server, id: 26))
    }

    /// The id in a tab's title names its thread, whatever connection the log suggests: a tab whose
    /// own rows had left the log showed the conversation of a tab started with it (2026-12-17).
    /// A real process stands in for the TUI (`sleep` run as `codex`).
    func testTheThreadTheTitleNamesComesBeforeTheServerLogsGuess() throws {
        let home = NSTemporaryDirectory() + "codex-home-\(UUID().uuidString)"
        let dataDir = home + "/.codex"
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/bin", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let mineID = "01a2832d-169d-799c-adb5-56fa48745966", theirsID = "01a27e63-3a60-77b6-a435-ea13e6e41f56"
        let mine = dataDir + "/mine.jsonl", theirs = dataDir + "/theirs.jsonl"
        FileManager.default.createFile(atPath: mine, contents: Data())
        FileManager.default.createFile(atPath: theirs, contents: Data())
        let index = Process()
        index.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        index.arguments = [dataDir + "/state_5.sqlite", """
            CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER);
            INSERT INTO threads VALUES ('\(mineID)', '\(mine)', '/w', 'is the readme licensed', '核查 README 许可证合规性', 0, 20);
            INSERT INTO threads VALUES ('\(theirsID)', '\(theirs)', '/elsewhere', 'the rubric', '梳理接口评测质量标准', 0, 10);
            """]
        try index.run()
        index.waitUntilExit()

        try FileManager.default.createSymbolicLink(atPath: home + "/bin/codex", withDestinationPath: "/bin/sleep")
        let tui = Process()
        tui.executableURL = URL(fileURLWithPath: home + "/bin/codex")
        tui.arguments = ["30"]
        try tui.run()
        defer { tui.terminate(); tui.waitUntilExit() }
        let pid = tui.processIdentifier
        var started: Date?
        for _ in 0..<50 where started == nil {
            started = DeckLocalTrackAReader.processStartTime(pid: pid)
            if started == nil { usleep(20_000) }
        }
        let start = Int(try XCTUnwrap(started).timeIntervalSince1970)
        // The log has one new connection in the TUI's start window: another tab's.
        let log = try logDB([(start + 1, "pid:2814:aaaa", theirsID, request("thread/resume", 26))])
        try FileManager.default.moveItem(atPath: log, toPath: dataDir + "/logs_2.sqlite")
        remove(log)

        func shown(_ title: String) -> DeckLocalTrackAReader.CodexTabConversation {
            let block = DeckBlockSnapshot(
                block_id: "block:c", window_id: "window:c", session_id: "session:s", title: title, label: nil,
                program_name: "codex", cwd: "/w", cols: 80, rows: 24, pid: pid, foreground_group: pid,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckLocalTrackAReader.codexConversation(block: block, agent: "codex", homeDir: home)
        }
        XCTAssertEqual(shown("核查 README 许可证合规性 | w | 01a2832d-169d-799c-adb5-56fa4..."), .rollout(URL(fileURLWithPath: mine)))
        // A title that names no thread leaves the log's lone new connection to go by.
        XCTAssertEqual(shown("Codex"), .rollout(URL(fileURLWithPath: theirs)))
    }

    /// A plain `codex` runs its app-server in-process: every one is connection 0 and logs under the
    /// TUI's pid. `/clear` there starts a thread Deck must follow, not another tab's.
    func testAnInProcessCodexFollowsClearAndResume() throws {
        let tui: Int32 = 71929
        let me = "pid:\(tui):cc8b", someoneElse = "pid:5000:dddd"
        var rows: [(ts: Int, process: String?, thread: String?, body: String)] = [
            (100, someoneElse, "t-theirs-old", request("thread/start", 0, transport: "in-process")),
            (1001, me, "t-first", request("thread/start", 0, transport: "in-process", requestID: "startup-thread-start-1")),
            (1030, me, nil, request("thread/start", 0, transport: "in-process", requestID: "temporary-structured-2")),
            (1040, someoneElse, "t-theirs", request("thread/start", 0, transport: "in-process")),
        ]
        var path = try logDB(rows)
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, inProcessOf: tui, since: start), "t-first")
        remove(path)

        rows.append((1050, me, "t-cleared", request("thread/start", 0, transport: "in-process", requestID: "8")))   // /clear
        path = try logDB(rows)
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, inProcessOf: tui, since: start), "t-cleared")
        // Its own requests are not a connection to a shared server.
        XCTAssertNil(DeckLocalTrackAReader.codexTUIConnection(logPath: path, started: start, excludingPID: tui))
        remove(path)

        rows.append((1090, me, "t-first", request("thread/resume", 0, transport: "in-process", requestID: "9")))   // /resume
        path = try logDB(rows)
        defer { remove(path) }
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, inProcessOf: tui, since: start), "t-first")
        // A later process with the same pid does not take the earlier one's threads.
        XCTAssertNil(DeckLocalTrackAReader.codexLatestThread(logPath: path, inProcessOf: tui, since: Date(timeIntervalSince1970: 3000)))
    }

    /// TRAE names the thread only in the request's span (`app_server.thread_id="…"`), and its
    /// in-process connection id is 2^64-1.
    func testTRAENamesTheThreadInTheRequestSpan() throws {
        let tui: Int32 = 9210
        let me = "pid:\(tui):5bac"
        let first = "01a24f99-a4ab-73a2-acf3-6df55cf29827", cleared = "01a24f9a-0000-7000-8000-000000000001"
        let path = try logDB([
            (1001, me, nil, request("thread/start", 0, client: "traex-tui", transport: "in-process", requestID: "3")),
            (1001, me, nil, request("thread/start", 0, client: "traex-tui", transport: "in-process", requestID: "3", spanThread: first)),
            (1060, me, nil, request("thread/start", 0, client: "traex-tui", transport: "in-process", requestID: "7", spanThread: cleared)),
        ].map { row in (row.0, row.1, row.2, row.3.replacingOccurrences(of: "connection_id=0 ", with: "connection_id=18446744073709551615 ")) })
        defer { remove(path) }
        XCTAssertEqual(DeckLocalTrackAReader.codexLatestThread(logPath: path, inProcessOf: tui, since: Date(timeIntervalSince1970: 1000)), cleared)
    }

    /// A TUI the log has no connection for (it talks to another app-server) is looked for until
    /// its first requests would long have been logged, then not again: looking read the whole
    /// log on every refresh of its tab. One still starting keeps being looked for.
    func testATUIMissingFromTheLogIsNotLookedForOnEveryRead() throws {
        let server = "pid:8943:aaaa"
        let path = try logDB([(100, server, nil, request("account/rateLimits/read", 7))])
        defer { remove(path) }
        let started = Date(timeIntervalSince1970: 1000)
        let pid: Int32 = 4242

        // Still starting: not found now, found once its requests are logged.
        XCTAssertNil(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: pid, started: started, now: started.addingTimeInterval(5)))
        try appendRows(path, [(1001, server, "t-new", request("thread/start", 9))])
        XCTAssertEqual(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: pid, started: started, now: started.addingTimeInterval(8)), "t-new")
        // Found once, it follows /clear and /resume.
        try appendRows(path, [(1200, server, "t-resumed", request("thread/resume", 9))])
        XCTAssertEqual(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: pid, started: started, now: started.addingTimeInterval(300)), "t-resumed")

        // Long started and not in the log: settled, not looked for again.
        let other: Int32 = 4243
        let otherStart = Date(timeIntervalSince1970: 5000)
        XCTAssertNil(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: other, started: otherStart, now: otherStart.addingTimeInterval(600)))
        try appendRows(path, [(5001, server, "t-late", request("thread/start", 11))])
        XCTAssertNil(DeckLocalTrackAReader.codexServerLogThread(logPath: path, pid: other, started: otherStart, now: otherStart.addingTimeInterval(610)),
                     "the answer was kept")
    }

    private func appendRows(_ path: String, _ rows: [(ts: Int, process: String?, thread: String?, body: String)]) throws {
        var sql = ""
        for row in rows {
            let thread = row.thread.map { "'\($0)'" } ?? "NULL"
            let process = row.process.map { "'\($0)'" } ?? "NULL"
            sql += "INSERT INTO logs (ts, ts_nanos, thread_id, feedback_log_body, process_uuid) VALUES (\(row.ts), 0, \(thread), '\(row.body.replacingOccurrences(of: "'", with: "''"))', \(process));"
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [path, sql]
        try p.run()
        p.waitUntilExit()
    }

    func testConnectionIDsAreReadFromLogLines() {
        XCTAssertEqual(DeckLocalTrackAReader.codexConnectionID(in: "a app_server.connection_id=101 b"), 101)
        XCTAssertNil(DeckLocalTrackAReader.codexConnectionID(in: "no id here"))
    }
}
