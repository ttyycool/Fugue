import Darwin
import Foundation
import SQLite3

/// Which conversation a Codex / TRAE TUI shows, from the app-server's own log.
///
/// Codex 0.174 and TRAE run every conversation in an app-server; the TUI keeps no session file
/// open. The app-server logs each request (`logs_<n>.sqlite`) with the process that wrote it
/// (`process_uuid`, `pid:<pid>:<uuid>`) and the connection it came on: `thread/start` at startup
/// and on `/clear` / `/new`, `thread/resume` for `codex resume` and `/resume`. The latest of those
/// from the TUI is the conversation on its screen.
///
/// - A TUI that runs its app-server in-process (Codex and TRAE started plainly) logs under its own
///   pid. Its connection id means nothing across processes: every in-process server uses the same
///   one (Codex 0, TRAE 2^64-1), so matching on it picked up other tabs' threads, and the TUI's own
///   first request looked older than the TUI and was rejected: `/clear` was never followed.
/// - A TUI attached to a shared server (`--remote`, the app-server daemon) opens its own
///   connection on that server; connection ids are only unique within one server process.
///
/// The thread is in the row's `thread_id` (Codex) or only in the request's span as
/// `app_server.thread_id="…"` (TRAE 0.219).
extension DeckLocalTrackAReader {
    /// What a Codex / TRAE tab shows.
    enum CodexTabConversation: Equatable {
        /// Its rollout log.
        case rollout(URL)
        /// A conversation Codex has started but not written yet (no prompt since start or `/clear`).
        case notWritten
        case unknown
    }

    /// The conversation a Codex / TRAE tab shows: the thread its own title names, then the
    /// app-server's log, then the command line and the thread index (`codexRolloutFallback`).
    static func codexConversation(block: DeckBlockSnapshot, agent: String, homeDir: String) -> CodexTabConversation {
        let dataDir = codexDataDir(agent: agent, homeDir: homeDir)
        // The id in the tab's title is the TUI's own word on its thread (an item of
        // `[tui] terminal_title`; it follows /clear, /resume and a side conversation), and what
        // fugue-server goes by. The log only lets Deck guess which connection is this TUI's: on
        // 2026-12-17 a tab showed another tab's conversation that way.
        if let prefix = codexThreadIDPrefix(inAnyPartOf: block.title),
           let path = codexThreadRollout(dataDir: dataDir, where: "id LIKE ?1", [prefix + "%"]) {
            return .rollout(URL(fileURLWithPath: path))
        }
        for pid in codexProcessIDs(block: block) {
            if let threadID = codexServerLogThread(dataDir: dataDir, pid: pid) {
                if let path = codexThreadRollout(dataDir: dataDir, where: "id = ?1", [threadID]) {
                    return .rollout(URL(fileURLWithPath: path))
                }
                return .notWritten
            }
        }
        return codexRolloutFallback(block: block, agent: agent, homeDir: homeDir).map { .rollout($0) } ?? .unknown
    }

    /// A TUI's connection on a shared app-server: the server process's `process_uuid` (empty in
    /// a log without one) and the connection id on it.
    struct CodexConnection: Equatable, Sendable {
        var process: String
        var id: Int
    }

    /// Connections by log and TUI process (pid and start time), found once: a TUI keeps its
    /// connection. Also the TUIs the log has no connection for (`.absent`).
    private static let codexConnectionCache = DeckCodexConnectionCache()

    /// How long after a TUI starts its connection's first request can still reach the log
    /// (`codexTUIConnection` looks 30 s past the start; the server writes its log a little late).
    /// Past that, a TUI the log has no connection for never gets one there.
    static let codexConnectionSettleTime: TimeInterval = 120

    /// The thread the TUI `pid` last started or resumed.
    static func codexServerLogThread(dataDir: String, pid: Int32, now: Date = Date()) -> String? {
        guard let started = processStartTime(pid: pid),
              let path = newestSQLite(prefix: "logs_", in: dataDir) else { return nil }
        return codexServerLogThread(logPath: path, pid: pid, started: started, now: now)
    }

    /// - Parameter arguments: the TUI's command line (read from the process when nil).
    static func codexServerLogThread(logPath path: String, pid: Int32, started: Date, now: Date = Date(),
                                     arguments: [String]? = nil) -> String? {
        // A TUI with its app-server in-process logs under its own pid, on every read: /clear and
        // /resume move it to another thread.
        if let thread = codexLatestThread(logPath: path, inProcessOf: pid, since: started) {
            return thread
        }
        let key = "\(path):\(pid):\(Int(started.timeIntervalSince1970))"
        let connection: CodexConnection
        switch codexConnectionCache.value(for: key) {
        case .found(let cached):
            connection = cached
        case .absent:
            // A TUI talking to another app-server (`--remote` to one with its own data folder)
            // is not in this log. Looking for it read the whole log (tens of MB) on every
            // refresh of its tab: 0.2-0.9 s each time.
            return nil
        case nil:
            let resumeID = codexResumeID(arguments ?? processArguments(pid: pid))
            guard let found = codexTUIConnection(logPath: path, started: started, excludingPID: pid, resumeID: resumeID) else {
                // Not found yet: the TUI may still be connecting; it is asked again on the next
                // read, until its first requests would long have been logged.
                if now.timeIntervalSince(started) > codexConnectionSettleTime {
                    codexConnectionCache.set(.absent, for: key)
                }
                return nil
            }
            codexConnectionCache.set(.found(found), for: key)
            connection = found
        }
        return codexLatestThread(logPath: path, connection: connection, since: started)
    }

    /// The TUI's connection on a shared server: a TUI client connection whose first logged request
    /// on that server came within seconds after the process started (connections already talking
    /// before are other TUIs'). Requests the TUI's own in-process server logged are not it.
    ///
    /// TUIs that start together (a restored session starts every tab at once) each open a
    /// connection in that time, and the log does not say whose is whose. The first one used to be
    /// taken for all of them, so each tab showed the same conversation; and Codex keeps only the
    /// last 1000 rows of a thread, so a busy TUI's own first rows go and only the others' are
    /// left. So: a TUI started as `codex resume <id>` (`resumeID`) takes the connection whose
    /// first thread is that one; without an id, the only new connection; else none (the caller
    /// goes by the command line and the thread index).
    static func codexTUIConnection(logPath: String, started: Date, excludingPID pid: Int32? = nil,
                                   resumeID: String? = nil) -> CodexConnection? {
        let start = Int(started.timeIntervalSince1970)
        let rows = sqliteRows(path: logPath, sql: """
            SELECT coalesce(process_uuid, ''), feedback_log_body FROM logs
            WHERE ts BETWEEN ?1 AND ?2 AND feedback_log_body LIKE '%client_name="%-tui"%'
              AND (?3 = '' OR coalesce(process_uuid, '') NOT LIKE ?3)
            ORDER BY ts, ts_nanos, id LIMIT 400
            """, args: [String(start - 2), String(start + 30), pid.map { "pid:\($0):%" } ?? ""])
        var seen: [CodexConnection] = []
        for row in rows where row.count == 2 {
            if let id = codexConnectionID(in: row[1]) {
                let connection = CodexConnection(process: row[0], id: id)
                if !seen.contains(connection) { seen.append(connection) }
            }
        }
        var new: [CodexConnection] = []
        for connection in seen {
            // Talking before the TUI started (on the same server): another TUI's. The newest
            // earlier line is looked for, walking back from the start on the time index: a
            // connection still in use is found within its last few lines, where its oldest line
            // (MIN) meant reading the whole log.
            let earlier = sqliteStrings(path: logPath, sql: """
                SELECT ts FROM logs WHERE ts < ?1 AND feedback_log_body LIKE ?2 AND coalesce(process_uuid, '') = ?3
                ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 1
                """, args: [String(start - 2), "%connection_id=\(connection.id) %", connection.process])
            if earlier.isEmpty { new.append(connection) }
        }
        guard let resumeID else { return new.count == 1 ? new[0] : nil }
        let firstThreads = new.map { codexFirstThread(logPath: logPath, connection: $0, since: started) }
        if let own = firstThreads.firstIndex(of: resumeID) { return new[own] }
        // No connection resumed it. A single one whose first thread the log no longer has may
        // still be it; one that began with another thread is another TUI's.
        return new.count == 1 && firstThreads[0] == nil ? new[0] : nil
    }

    /// The first thread started or resumed on a TUI's connection to a shared server.
    static func codexFirstThread(logPath: String, connection: CodexConnection, since started: Date) -> String? {
        sqliteStrings(path: logPath, sql: codexThreadRowSQL + """
              AND feedback_log_body LIKE ?2 AND coalesce(process_uuid, '') = ?3
            ORDER BY ts, ts_nanos, id LIMIT 1
            """, args: [String(Int(started.timeIntervalSince1970) - 2), "%connection_id=\(connection.id) %", connection.process]).first
    }

    /// The thread a `thread/start` / `thread/resume` row names (not the throwaway threads a TUI
    /// starts for structured answers, `rpc.request_id=temporary-…`), newest first.
    private static let codexThreadRowSQL = """
        SELECT CASE WHEN thread_id IS NOT NULL AND thread_id != '' THEN thread_id
                    ELSE substr(feedback_log_body, instr(feedback_log_body, 'app_server.thread_id="') + 22, 36) END
        FROM logs
        WHERE ts >= ?1
          AND (feedback_log_body LIKE '%rpc.method="thread/start"%' OR feedback_log_body LIKE '%rpc.method="thread/resume"%')
          AND feedback_log_body NOT LIKE '%rpc.request_id=temporary-%'
          AND ((thread_id IS NOT NULL AND thread_id != '') OR feedback_log_body LIKE '%app_server.thread_id="%')
        """

    /// The latest thread the in-process app-server of TUI `pid` started or resumed.
    static func codexLatestThread(logPath: String, inProcessOf pid: Int32, since started: Date) -> String? {
        sqliteStrings(path: logPath, sql: codexThreadRowSQL + """
              AND process_uuid LIKE ?2
            ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 1
            """, args: [String(Int(started.timeIntervalSince1970) - 2), "pid:\(pid):%"]).first
    }

    /// The latest thread started or resumed on a TUI's connection to a shared server.
    static func codexLatestThread(logPath: String, connection: CodexConnection, since started: Date) -> String? {
        sqliteStrings(path: logPath, sql: codexThreadRowSQL + """
              AND feedback_log_body LIKE ?2 AND coalesce(process_uuid, '') = ?3
            ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 1
            """, args: [String(Int(started.timeIntervalSince1970) - 2), "%connection_id=\(connection.id) %", connection.process]).first
    }

    /// `app_server.connection_id=97 ` in a log line.
    static func codexConnectionID(in body: String) -> Int? {
        guard let range = body.range(of: "connection_id=") else { return nil }
        return Int(body[range.upperBound...].prefix { $0.isNumber })
    }

    static func newestSQLite(prefix: String, in dir: String) -> String? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return files
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".sqlite") }
            .max { (Int($0.dropFirst(prefix.count).dropLast(7)) ?? 0) < (Int($1.dropFirst(prefix.count).dropLast(7)) ?? 0) }
            .map { dir + "/" + $0 }
    }

    /// The first column of every row, as text.
    static func sqliteStrings(path: String, sql: String, args: [String]) -> [String] {
        sqliteRows(path: path, sql: sql, args: args).compactMap(\.first)
    }

    /// Every row, its columns as text (empty for NULL).
    static func sqliteRows(path: String, sql: String, args: [String]) -> [[String]] {
        guard let db = DeckSQLiteReader.open(path) else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, arg) in args.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), arg, -1, transient) }
        var out: [[String]] = []
        let columns = sqlite3_column_count(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW {
            // A NULL first column is no value at all, as before.
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL || columns > 1 else { continue }
            out.append((0..<columns).map { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" })
        }
        return out
    }
}

/// Connection ids by process, shared by the readers' threads.
final class DeckCodexConnectionCache: @unchecked Sendable {
    enum Entry: Equatable {
        case found(DeckLocalTrackAReader.CodexConnection)
        /// The log has no connection for the process and will not get one.
        case absent
    }

    private let lock = NSLock()
    private var values: [String: Entry] = [:]

    func value(for key: String) -> Entry? {
        lock.withLock { values[key] }
    }

    func set(_ value: Entry, for key: String) {
        lock.withLock {
            if values.count > 256 { values.removeAll() }
            values[key] = value
        }
    }
}
