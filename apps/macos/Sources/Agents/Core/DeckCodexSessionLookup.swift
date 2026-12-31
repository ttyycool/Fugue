import Darwin
import Foundation
import SQLite3

/// Finding a Codex / TRAE terminal tab's rollout log when its process holds no session file open.
///
/// Codex 0.174 writes the rollout without keeping it open, and a TUI attached to an app-server
/// (`--remote ws://…`) never touches it, so the open-file lookup (`extractAgentSessionHint`)
/// found nothing and Deck showed the screen instead of the conversation. Two other records name
/// the session:
///
/// 1. the command line: `codex resume <thread id>`;
/// 2. the agent's thread index (`state_<n>.sqlite`, table `threads`): the newest thread in the
///    tab's folder whose name is the terminal title Codex sets, else the newest one in that
///    folder touched since the process started.
extension DeckLocalTrackAReader {
    /// Where each agent keeps its thread index and sessions.
    static func codexDataDir(agent: String, homeDir: String) -> String {
        agent == "traex" ? homeDir + "/.trae/cli" : homeDir + "/.codex"
    }

    /// The rollout log of the Codex / TRAE session a tab shows, or nil.
    static func codexRolloutFallback(block: DeckBlockSnapshot, agent: String, homeDir: String) -> URL? {
        let dataDir = codexDataDir(agent: agent, homeDir: homeDir)
        let agentPIDs = codexProcessIDs(block: block)
        for pid in agentPIDs {
            if let id = codexResumeID(processArguments(pid: pid)),
               let path = codexThreadRollout(dataDir: dataDir, where: "id = ?1", [id]) {
                return URL(fileURLWithPath: path)
            }
        }
        // Codex titles a conversation with no name yet by its thread id ("01a24b98-088d-…", cut
        // short), and shows the id as one part of a title built from `[tui] terminal_title`: the id
        // names the thread once Codex has written it.
        if let prefix = codexThreadIDPrefix(inAnyPartOf: block.title),
           let path = codexThreadRollout(dataDir: dataDir, where: "id LIKE ?1", [prefix + "%"]) {
            return URL(fileURLWithPath: path)
        }
        guard !block.cwd.isEmpty else { return nil }
        // The thread's name: the whole title, or one of its parts.
        let names = codexTitleParts(block.title)
        if !names.isEmpty {
            let list = (2...(names.count + 1)).map { "?\($0)" }.joined(separator: ", ")
            if let path = codexThreadRollout(
                dataDir: dataDir,
                where: "cwd = ?1 AND archived = 0 AND (name IN (\(list)) OR title IN (\(list)))",
                [block.cwd] + names) {
                return URL(fileURLWithPath: path)
            }
        }
        if let started = agentPIDs.compactMap(processStartTime(pid:)).min(),
           let path = codexThreadRollout(
               dataDir: dataDir,
               where: "cwd = ?1 AND archived = 0 AND updated_at >= ?2",
               [block.cwd, String(Int(started.timeIntervalSince1970) - 5)]) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// The Codex / TRAE processes running in a tab.
    static func codexProcessIDs(block: DeckBlockSnapshot) -> [Int32] {
        guard block.pid > 0 else { return [] }
        return ([block.pid] + descendantPIDs(of: block.pid)).filter { pid in
            guard let exe = processArguments(pid: pid).first else { return false }
            let name = (exe as NSString).lastPathComponent.lowercased()
            return name.contains("codex") || name.contains("trae")
        }
    }

    /// The thread id a Codex title starts with (Codex shows a new conversation's id, often cut
    /// short with "…"): at least its first three groups, lowercased.
    static func codexThreadIDPrefix(inTitle title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let range = trimmed.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}(-[0-9a-f]{1,4}(-[0-9a-f]{0,12})?)?"#, options: .regularExpression) else {
            return nil
        }
        return String(trimmed[range])
    }

    /// A Codex title, whole, then each of its parts without a spinner or mark before it: Codex
    /// joins the items of `[tui] terminal_title` (activity, thread name, project, thread id, …)
    /// with " | ", as in "⠴ Fix the build | repo | 01a27ead-6014-7a5c-8761-ef427...".
    static func codexTitleParts(_ title: String) -> [String] {
        let marks = CharacterSet(charactersIn: "✳✻✶✢·•●○◦*")
            .union(CharacterSet(charactersIn: UnicodeScalar(0x2800)!...UnicodeScalar(0x28FF)!))
            .union(.whitespacesAndNewlines)
        func bare(_ text: String) -> String {
            String(text.unicodeScalars.drop { marks.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var parts = [bare(title)]
        for separator in [" · ", " | ", " — "] {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        var out: [String] = []
        for part in [bare(title)] + parts.map(bare) where !part.isEmpty && !out.contains(part) {
            out.append(part)
        }
        return out
    }

    /// The thread id a Codex title shows, whole or in any of its parts (`codexTitleParts`).
    static func codexThreadIDPrefix(inAnyPartOf title: String) -> String? {
        codexTitleParts(title).lazy.compactMap { codexThreadIDPrefix(inTitle: $0) }.first
    }

    /// `resume <id>` on a Codex command line (`codex --remote ws://… resume <id>`).
    static func codexResumeID(_ args: [String]) -> String? {
        guard let i = args.firstIndex(of: "resume") else { return nil }
        return args[(i + 1)...].first { arg in
            arg.count == 36 && arg.split(separator: "-").map(\.count) == [8, 4, 4, 4, 12]
        }
    }

    private static func openCodexThreadIndex(dataDir: String) -> OpaquePointer? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dataDir)) ?? []
        return files
            .filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
            .max { (Int($0.dropFirst(6).dropLast(7)) ?? 0) < (Int($1.dropFirst(6).dropLast(7)) ?? 0) }
            .flatMap { DeckSQLiteReader.open(dataDir + "/" + $0) }
    }

    /// `hint`, with the conversation's thread in place of a side chat's (`/btw`): Codex holds the
    /// locks of both while one is open, and a prompt queued for the side chat's went into it.
    static func conversationHint(_ hint: DeckAgentSessionHint) -> DeckAgentSessionHint {
        guard hint.agent == "codex" || hint.agent == "traex", let db = openCodexThreadIndex(dataDir: hint.dataDir) else { return hint }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT attached_thread_parent_id FROM threads WHERE id = ?1 AND thread_source = 'tui_side_chat' LIMIT 1"
        // An index of a Codex without side chats has no such column.
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return hint }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, hint.sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0) else { return hint }
        let parent = String(cString: raw)
        return parent.isEmpty ? hint : DeckAgentSessionHint(agent: hint.agent, sessionID: parent, dataDir: hint.dataDir)
    }

    /// The newest matching thread's rollout path in the newest `state_<n>.sqlite`.
    static func codexThreadRollout(dataDir: String, where condition: String, _ args: [String]) -> String? {
        guard let db = openCodexThreadIndex(dataDir: dataDir) else { return nil }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT rollout_path FROM threads WHERE \(condition) ORDER BY updated_at DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, arg) in args.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), arg, -1, transient) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0) else { return nil }
        let path = sideChatParentRollout(db: db, rollout: String(cString: raw)) ?? String(cString: raw)
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// The rollout of the conversation a side chat (Codex's `/btw`) was opened from, when `rollout`
    /// is one's: its thread is one of its own, which the TUI's title names while it has the keys,
    /// but what the tab shows is the conversation. Nil for any other thread, and for an index of a
    /// Codex without side chats.
    private static func sideChatParentRollout(db: OpaquePointer, rollout: String) -> String? {
        var stmt: OpaquePointer?
        let sql = "SELECT p.rollout_path FROM threads s JOIN threads p ON p.id = s.attached_thread_parent_id "
            + "WHERE s.rollout_path = ?1 AND s.thread_source = 'tui_side_chat' LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, rollout, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: raw)
    }

    /// A process's arguments (`KERN_PROCARGS2`), argv[0] first; empty when unreadable.
    static func processArguments(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 } // the executable path
        while index < size, buffer[index] == 0 { index += 1 }
        var args: [String] = []
        while args.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            args.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return args
    }

    /// The environment process `pid` was started with (`KERN_PROCARGS2`, after its arguments);
    /// nil when it cannot be read: another user's process, one that has ended, or one of Apple's
    /// platform binaries (`/bin/zsh`), whose environment macOS withholds. Claude Code keeps its
    /// sessions where its own `CLAUDE_CONFIG_DIR` says.
    public static func processEnvironment(pid: Int32) -> [String: String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcessEnvironment(procargs2: Array(buffer.prefix(size)))
    }

    /// The environment strings of a `KERN_PROCARGS2` buffer: after its `argc` arguments, up to the
    /// first empty string; the first of a repeated name wins. Nil when the buffer ends with the
    /// arguments (withheld, so unknown rather than empty). `ProcessEnvironment.parse` in Fugue.
    public static func parseProcessEnvironment(procargs2 buffer: [UInt8]) -> [String: String]? {
        guard buffer.count >= 4 else { return nil }
        let argc = max(0, Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        var index = 4
        while index < buffer.count, buffer[index] != 0 { index += 1 } // the executable path
        guard index < buffer.count else { return nil }
        while index < buffer.count, buffer[index] == 0 { index += 1 } // its padding
        var skipped = 0
        while skipped < argc, index < buffer.count {
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            index += 1
            skipped += 1
        }
        guard skipped == argc, index < buffer.count,
              buffer[index...].contains(where: { $0 != 0 }) else { return nil }
        var environment: [String: String] = [:]
        while index < buffer.count, buffer[index] != 0 {
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            let entry = String(decoding: buffer[start..<index], as: UTF8.self)
            if let equals = entry.firstIndex(of: "="), equals != entry.startIndex {
                let name = String(entry[..<equals])
                if environment[name] == nil {
                    environment[name] = String(entry[entry.index(after: equals)...])
                }
            }
            index += 1
        }
        return environment
    }

    /// A process's parent; nil when unreadable.
    static func parentPID(pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    static func processStartTime(pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    }
}
