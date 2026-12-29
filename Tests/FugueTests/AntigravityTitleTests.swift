import Darwin
import Foundation
import FugueCodingAgents
import FugueFoundation
import SQLite3
import XCTest
@testable import Fugue

final class AntigravityTitleTests: XCTestCase {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "sqlite error \(rc)"
            sqlite3_free(errMsg)
            XCTFail(msg)
            throw NSError(domain: "SQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func upsertRow(
        db: OpaquePointer,
        id: String,
        title: String,
        preview: String,
        parent: String = ""
    ) throws {
        let sql = """
        INSERT INTO conversation_summaries (conversation_id, title, preview, parent_conversation_id)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(conversation_id) DO UPDATE SET
            title = excluded.title,
            preview = excluded.preview,
            parent_conversation_id = excluded.parent_conversation_id;
        """
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        guard let stmt else { return }

        _ = id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.transient) }
        _ = title.withCString { sqlite3_bind_text(stmt, 2, $0, -1, Self.transient) }
        _ = preview.withCString { sqlite3_bind_text(stmt, 3, $0, -1, Self.transient) }
        _ = parent.withCString { sqlite3_bind_text(stmt, 4, $0, -1, Self.transient) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    func testResolvesTitlePreviewParentChainWALUpdateAndOpenPresenceFD() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-agy-title-\(UUID().uuidString)", isDirectory: true)
        let dataDir = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let presenceDir = dataDir.appendingPathComponent("presence", isDirectory: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let dbURL = dataDir.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        guard let db else { return XCTFail("Failed to open temp sqlite DB") }
        defer { sqlite3_close(db) }

        try execSQL(db, "PRAGMA journal_mode=WAL;")
        try execSQL(db, """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            preview TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT ''
        );
        """)

        let rootID = "11111111-2222-3333-4444-555555555555"
        let childID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let previewOnlyID = "99999999-8888-7777-6666-555555555555"

        // Empty title initially falls back to cleaned single-line preview.
        try upsertRow(db: db, id: rootID, title: "", preview: "\n[plan review]\n调研飞书集成方案\n第二行补充")
        try upsertRow(db: db, id: childID, title: "子代理任务", preview: "child preview", parent: rootID)
        try upsertRow(db: db, id: previewOnlyID, title: "", preview: "修复 Antigravity Tab 标题显示问题")

        let resolver = AntigravityTitleResolver.shared
        XCTAssertEqual(resolver.resolveTitle(conversationID: rootID, dataDirectory: dataDir), "调研飞书集成方案")
        XCTAssertEqual(resolver.resolveTitle(conversationID: previewOnlyID, dataDirectory: dataDir), "修复 Antigravity Tab 标题显示问题")

        // Child subagent walks up parent_conversation_id to root conversation's title/preview.
        XCTAssertEqual(resolver.resolveTitle(conversationID: childID, dataDirectory: dataDir), "调研飞书集成方案")

        // Updating title in WAL mode invalidates statPair cache even without WAL checkpoint.
        usleep(20_000)
        try upsertRow(db: db, id: rootID, title: "飞书机器人与Agent双向联动调研", preview: "调研飞书集成方案")
        XCTAssertEqual(resolver.resolveTitle(conversationID: rootID, dataDirectory: dataDir), "飞书机器人与Agent双向联动调研")
        XCTAssertEqual(resolver.resolveTitle(conversationID: childID, dataDirectory: dataDir), "飞书机器人与Agent双向联动调研")

        // End-to-end FD lookup on current process with an open presence/<uuid>.lock descriptor.
        let lockURL = presenceDir.appendingPathComponent("\(rootID).lock", isDirectory: false)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }

        let resolvedViaProcess = resolver.title(forProcess: getpid())
        XCTAssertEqual(resolvedViaProcess, "飞书机器人与Agent双向联动调研")
    }

    private func upsertCodexThread(
        db: OpaquePointer,
        id: String,
        name: String,
        title: String,
        firstUserMessage: String = "",
        parentID: String = ""
    ) throws {
        let sql = """
        INSERT INTO threads (id, name, title, first_user_message, attached_thread_parent_id)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            title = excluded.title,
            first_user_message = excluded.first_user_message,
            attached_thread_parent_id = excluded.attached_thread_parent_id;
        """
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        guard let stmt else { return }

        _ = id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.transient) }
        _ = name.withCString { sqlite3_bind_text(stmt, 2, $0, -1, Self.transient) }
        _ = title.withCString { sqlite3_bind_text(stmt, 3, $0, -1, Self.transient) }
        _ = firstUserMessage.withCString { sqlite3_bind_text(stmt, 4, $0, -1, Self.transient) }
        _ = parentID.withCString { sqlite3_bind_text(stmt, 5, $0, -1, Self.transient) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    func testCodexTitleResolverReadsWALStateDBOpenLockFDAndOSCUUID() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-codex-title-\(UUID().uuidString)", isDirectory: true)
        let codexDir = root.appendingPathComponent(".codex", isDirectory: true)
        let locksDir = codexDir.appendingPathComponent("thread-writer-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: locksDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let dbURL = codexDir.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let walURL = codexDir.appendingPathComponent("state_5.sqlite-wal", isDirectory: false)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        guard let db else { return XCTFail("Failed to open temp codex sqlite DB") }
        defer { sqlite3_close(db) }

        try execSQL(db, "PRAGMA journal_mode=WAL;")
        try execSQL(db, """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            name TEXT,
            title TEXT NOT NULL DEFAULT '',
            first_user_message TEXT NOT NULL DEFAULT '',
            attached_thread_parent_id TEXT
        );
        """)

        let emptyID = "01a1a420-5d4e-709d-9f76-ee02583d496f"
        let promptOnlyID = "01a181e6-9fde-7ae3-9762-4654c2111ad3"
        let namedID = "01a18803-0986-7b6e-873d-12282a92c08d"
        let childID = "01a19999-1111-2222-3333-444444444444"

        try upsertCodexThread(db: db, id: emptyID, name: "", title: "")
        try upsertCodexThread(db: db, id: promptOnlyID, name: "", title: "--NATIVE-AUTOMATION--\n你知道Fugue这个终端么")
        try upsertCodexThread(db: db, id: namedID, name: "了解 Fugue 终端", title: "你知道Fugue这个终端么")
        try upsertCodexThread(db: db, id: childID, name: "子会话", title: "child prompt", parentID: namedID)

        let resolver = CodexTitleResolver.shared
        let stampBefore = SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path)

        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "Idle · Fugue · \(emptyID)",
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "Codex"
        )
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "",
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "Codex"
        )
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "Working · \(promptOnlyID)",
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "你知道Fugue这个终端么"
        )
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "⠋ Working · 了解 Fugue 终端 · Fugue · \(namedID)",
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "了解 Fugue 终端"
        )
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: childID,
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "了解 Fugue 终端"
        )

        // Read-only query must leave SQLite and WAL timestamps/sizes completely unchanged.
        let stampAfter = SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path)
        XCTAssertEqual(stampBefore, stampAfter)

        // WAL update invalidates cached DB result without requiring checkpoint.
        usleep(20_000)
        try upsertCodexThread(db: db, id: namedID, name: "统一 Codex 会话标题", title: "你知道Fugue这个终端么")
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "Idle · Fugue · \(namedID)",
                cwd: "/Users/developer/repos/Fugue",
                dataDirectory: codexDir
            ),
            "统一 Codex 会话标题"
        )

        // End-to-end FD lookup on current process via open thread-writer-locks/<uuid>.lock.
        let lockURL = locksDir.appendingPathComponent("\(namedID).lock", isDirectory: false)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }

        let location = resolver.threadLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(location?.threadID, namedID)
        XCTAssertEqual(location?.dataDirectory?.standardizedFileURL.path, codexDir.standardizedFileURL.path)
    }

    /// Two Codex tabs in one folder: the app-server holds both threads, and a new conversation
    /// (nothing written yet) matched the other tab's busy thread and showed its name. Codex's own
    /// title names its thread id, cut short; a thread found otherwise must start with it.
    func testCodexTitleThreadIDPrefixRejectsAnotherTabsThread() {
        let newTab = "build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e..."
        let busyTab = "⠼ 分析 build 脚本并配置默认模型 | build-tools-platform | 01a25e90-e1ef-76d4-a517-06ba8..."
        XCTAssertEqual(AgentTitleNormalizer.codexThreadIDPrefix(in: newTab), "01a25e98-f090-7c9c-bb16-d264e")
        XCTAssertEqual(AgentTitleNormalizer.codexThreadIDPrefix(in: busyTab), "01a25e90-e1ef-76d4-a517-06ba8")
        XCTAssertEqual(
            AgentTitleNormalizer.codexThreadIDPrefix(in: "Codex | 01A25E98-F090-7C9C-BB16-D264E1234567"),
            "01a25e98-f090-7c9c-bb16-d264e1234567"
        )
        XCTAssertNil(AgentTitleNormalizer.codexThreadIDPrefix(in: "分析 build 脚本 | build-tools-platform"))

        let busyThread = "01a25e90-e1ef-76d4-a517-06ba8aaaaaaa"
        let newThread = "01a25e98-f090-7c9c-bb16-d264ebbbbbbb"
        XCTAssertFalse(AgentTitleNormalizer.codexTitleAdmitsThread(busyThread, oscTitle: newTab),
                       "the other tab's thread is not this Codex's")
        XCTAssertTrue(AgentTitleNormalizer.codexTitleAdmitsThread(newThread, oscTitle: newTab))
        XCTAssertTrue(AgentTitleNormalizer.codexTitleAdmitsThread(busyThread, oscTitle: "分析 build 脚本 | build-tools-platform"),
                      "a title without an id leaves the correlation as it was")
        // Until Codex names the new conversation, the tab shows the fallback, not a borrowed name.
        XCTAssertEqual(AgentTitleNormalizer.sanitizedCodexOSCTitle(newTab, cwd: "/tmp/build-tools-platform"), "Codex")
    }

    func testClaudeAndCodexOSCTitleSanitizationAndCodingAgentTitlePath() {
        XCTAssertEqual(AgentTitleNormalizer.sanitizedClaudeTitle("✳ 移动端首页加载优化"), "移动端首页加载优化")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedClaudeTitle("✢ 移动端首页加载优化"), "移动端首页加载优化")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedClaudeTitle("⠋ 移动端首页加载优化"), "移动端首页加载优化")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedClaudeTitle("✳ Claude Code"), "Claude Code")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedClaudeTitle(""), "Claude Code")

        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle(
                "Idle · 了解 Fugue 终端 · Fugue · 01a18803-0986-7b6e-873d-12282a92c08d",
                cwd: "/Users/developer/repos/Fugue"
            ),
            "了解 Fugue 终端"
        )
        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle(
                "Idle · Fugue · 01a1a420-8523-7ee3-be04-bb16ab9bc5ef",
                cwd: "/Users/developer/repos/Fugue"
            ),
            "Codex"
        )
        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle("⠋ Fugue", cwd: "/Users/developer/repos/Fugue"),
            "Codex"
        )

        XCTAssertTrue(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "claude", oscTitle: "✳ 移动端首页加载优化"))
        XCTAssertTrue(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "node", oscTitle: "✳ 移动端首页加载优化"))
        XCTAssertTrue(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "codex", oscTitle: "Idle · Fugue"))
        XCTAssertTrue(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "agy", oscTitle: ""))
        XCTAssertTrue(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "antigravity", oscTitle: ""))
        XCTAssertFalse(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "zsh", oscTitle: ""))
        XCTAssertFalse(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "vim", oscTitle: "TerminalPane.swift - VIM"))
        XCTAssertFalse(AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: "sh", oscTitle: "SCRIPT_TITLE"))
    }

    func testTraexTitleResolverReadsLockFDAndSQLiteWithoutAttachedParentColumn() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-traex-title-\(UUID().uuidString)", isDirectory: true)
        let traexDir = root.appendingPathComponent(".trae/cli", isDirectory: true)
        let locksDir = traexDir.appendingPathComponent("thread-lifecycle-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: locksDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let dbURL = traexDir.appendingPathComponent("state_5.sqlite", isDirectory: false)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        guard let db else { return XCTFail("Failed to open temp traex sqlite DB") }
        defer { sqlite3_close(db) }

        try execSQL(db, "PRAGMA journal_mode=WAL;")
        // traex state_5.sqlite omits attached_thread_parent_id.
        try execSQL(db, """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            name TEXT,
            title TEXT NOT NULL DEFAULT '',
            first_user_message TEXT NOT NULL DEFAULT ''
        );
        """)

        let namedID = "019d8f34-1234-7000-8000-000000000001"
        let promptOnlyID = "019d8f34-1234-7000-8000-000000000002"
        try execSQL(db, """
        INSERT INTO threads(id, name, title, first_user_message) VALUES
            ('\(namedID)', '修复 TRAE 会话标题', 'fallback prompt', 'first message'),
            ('\(promptOnlyID)', '', '', '帮我查看这个仓库');
        """)

        let lockURL = locksDir.appendingPathComponent("\(namedID).lock", isDirectory: false)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }

        let resolver = CodexTitleResolver.shared
        let location = resolver.threadLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(location?.threadID, namedID)
        XCTAssertEqual(location?.dataDirectory?.standardizedFileURL.path, traexDir.standardizedFileURL.path)

        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: getpid(),
                oscTitle: "TRAE CLI",
                cwd: "/Users/developer/repos/Fugue",
                defaultDirectory: traexDir,
                fallbackTitle: "TRAE"
            ),
            "修复 TRAE 会话标题"
        )
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: 0,
                oscTitle: "Idle · Fugue · \(promptOnlyID)",
                cwd: "/Users/developer/repos/Fugue",
                defaultDirectory: traexDir,
                fallbackTitle: "TRAE"
            ),
            "帮我查看这个仓库"
        )
        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle("TRAE CLI · Fugue", cwd: "/Users/developer/repos/Fugue", fallbackTitle: "TRAE"),
            "TRAE"
        )
    }

    func testAntigravityAndCodexFDCachesRespectTTLOnTwoSecondCadence() throws {
        XCTAssertGreaterThan(CodexTitleResolver.fdCacheTTL, 2.0)
        XCTAssertGreaterThan(AntigravityTitleResolver.fdCacheTTL, 2.0)

        let root = URL(fileURLWithPath: "/tmp/fugue-fdcache-\(UUID().uuidString)", isDirectory: true)
        let agyPresence = root.appendingPathComponent("antigravity-cli/presence", isDirectory: true)
        let codexLocks = root.appendingPathComponent(".codex/thread-writer-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: agyPresence, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexLocks, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let agyID = "22222222-3333-4444-5555-666666666666"
        let codexID = "01b18803-0986-7e62-8ec2-a33ff0a999f7"
        let agyFD = Darwin.open(agyPresence.appendingPathComponent("\(agyID).lock").path, O_CREAT | O_RDWR, 0o600)
        let codexFD = Darwin.open(codexLocks.appendingPathComponent("\(codexID).lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(agyFD, 0)
        XCTAssertGreaterThanOrEqual(codexFD, 0)
        defer {
            if agyFD >= 0 { Darwin.close(agyFD) }
            if codexFD >= 0 { Darwin.close(codexFD) }
        }

        var now: TimeInterval = 100.0
        let agy = AntigravityTitleResolver(uptime: { now })
        let codex = CodexTitleResolver(uptime: { now })

        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // 2.0 s and 8.0 s later: both caches must still hit instead of rescanning FDs.
        now = 102.0
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        now = 108.0
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Past aligned TTL (12 s): both caches refresh.
        now = 100.0 + max(AntigravityTitleResolver.fdCacheTTL, CodexTitleResolver.fdCacheTTL) + 0.5
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 2)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 2)

        // Explicit bypass always scans immediately.
        _ = agy.conversationLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(agy.fdScanCountForTesting, 3)
        _ = codex.threadLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(codex.fdScanCountForTesting, 3)

        // Explicit invalidation (used on `/clear` and `/resume`) forces an immediate rescan within TTL.
        agy.invalidateFDCache(forProcess: getpid())
        codex.invalidateFDCache(forProcess: getpid())
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 4)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 4)
    }

    func testAntigravityAndCodexInvalidateProcessClearsCacheBeforeTTL() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-invalidate-\(UUID().uuidString)", isDirectory: true)
        let agyPresence = root.appendingPathComponent("antigravity-cli/presence", isDirectory: true)
        let codexLocks = root.appendingPathComponent(".codex/thread-writer-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: agyPresence, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexLocks, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let agyID = "33333333-4444-5555-6666-777777777777"
        let codexID = "01b18803-0986-7e62-8ec2-a33ff0a999f8"
        let agyFD = Darwin.open(agyPresence.appendingPathComponent("\(agyID).lock").path, O_CREAT | O_RDWR, 0o600)
        let codexFD = Darwin.open(codexLocks.appendingPathComponent("\(codexID).lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(agyFD, 0)
        XCTAssertGreaterThanOrEqual(codexFD, 0)
        defer {
            if agyFD >= 0 { Darwin.close(agyFD) }
            if codexFD >= 0 { Darwin.close(codexFD) }
        }

        var now: TimeInterval = 200.0
        let agy = AntigravityTitleResolver(uptime: { now })
        let codex = CodexTitleResolver(uptime: { now })

        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Within TTL, cache serves without rescanning.
        now = 202.0
        _ = agy.conversationLocation(forProcess: getpid())
        _ = codex.threadLocation(forProcess: getpid())
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Invalidation evicts cached entries immediately before TTL expires.
        agy.invalidateProcess(getpid())
        codex.invalidateProcess(getpid())
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 2)
        XCTAssertEqual(codex.threadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 2)

        // Foreground-group negative cache entry (-group) is also cleared by invalidateProcess(_:foregroundGroup:).
        _ = codex.resolvedThreadLocation(forProcess: 0, foregroundGroup: 88776)
        XCTAssertEqual(codex.fdScanCountForTesting, 3)
        now = 202.2
        _ = codex.resolvedThreadLocation(forProcess: 0, foregroundGroup: 88776)
        XCTAssertEqual(codex.fdScanCountForTesting, 3)
        codex.invalidateProcess(0, foregroundGroup: 88776)
        _ = codex.resolvedThreadLocation(forProcess: 0, foregroundGroup: 88776)
        XCTAssertEqual(codex.fdScanCountForTesting, 4)
    }

    func testHiddenPaneAgentTitleCadenceThrottlesQuarterRateWithoutChangingVisibleBehavior() {
        func simulate(hidden: Bool, hasTitle: Bool, ticks: Int) -> [Int] {
            var processPollCount = 0
            var lastPID: Int32 = 0
            var queriedTicks: [Int] = []
            for pollTick in 1...ticks {
                if pollTick > 1, hidden, pollTick % 4 != 0 { continue }
                processPollCount += 1
                if TerminalPane.shouldQuerySynthesizedTitle(
                    process: 4242,
                    lastProcess: lastPID,
                    hasTitle: hasTitle,
                    processPollCount: processPollCount,
                    hidden: hidden
                ) {
                    lastPID = 4242
                    queriedTicks.append(pollTick)
                }
            }
            return queriedTicks
        }

        // Visible titled pane: initial tick + every 4th tick (2.0 s).
        XCTAssertEqual(simulate(hidden: false, hasTitle: true, ticks: 20), [1, 4, 8, 12, 16, 20])
        // Visible untitled pane: queries every tick (0.5 s) so title appears promptly.
        XCTAssertEqual(simulate(hidden: false, hasTitle: false, ticks: 6), [1, 2, 3, 4, 5, 6])
        // Hidden titled pane: initial tick (count=1), then ticks 4(2), 8(3), 12(4 -> query), 16(5), 20(6), 24(7), 28(8 -> query) = every 8.0 s!
        XCTAssertEqual(simulate(hidden: true, hasTitle: true, ticks: 28), [1, 12, 28])
        // Hidden untitled pane: queries on every hidden poll until a real title resolves so background
        // restored tabs don't miss `% 4 == 0` before TerminalPaneProcessMonitor enters 0 Hz sleep.
        XCTAssertEqual(simulate(hidden: true, hasTitle: false, ticks: 28), [1, 4, 8, 12, 16, 20, 24, 28])
    }

    func testSynthesizedTitleSkipsIdlePollsWhenOutputGenerationUnchanged() {
        // First query for a new PID always runs.
        XCTAssertTrue(
            TerminalPane.shouldQuerySynthesizedTitle(
                process: 9001,
                lastProcess: 0,
                hasTitle: false,
                processPollCount: 1,
                hidden: false,
                outputGeneration: 5,
                lastOutputGeneration: 5
            )
        )
        // Idle pane (same PID and same PTY output generation) must NOT re-query on any poll tick.
        for poll in 1...32 {
            for hidden in [false, true] {
                for hasTitle in [false, true] {
                    XCTAssertFalse(
                        TerminalPane.shouldQuerySynthesizedTitle(
                            process: 9001,
                            lastProcess: 9001,
                            hasTitle: hasTitle,
                            processPollCount: poll,
                            hidden: hidden,
                            outputGeneration: 5,
                            lastOutputGeneration: 5
                        ),
                        "Idle poll \(poll) (hidden=\(hidden), hasTitle=\(hasTitle)) must skip synthesized title resolution"
                    )
                }
            }
        }
        // Advancing outputGeneration re-enables cadence-gated queries immediately.
        XCTAssertTrue(
            TerminalPane.shouldQuerySynthesizedTitle(
                process: 9001,
                lastProcess: 9001,
                hasTitle: true,
                processPollCount: 4,
                hidden: false,
                outputGeneration: 6,
                lastOutputGeneration: 5
            )
        )
        // Switching foreground PID also re-enables immediately even if outputGeneration matches.
        XCTAssertTrue(
            TerminalPane.shouldQuerySynthesizedTitle(
                process: 9002,
                lastProcess: 9001,
                hasTitle: true,
                processPollCount: 5,
                hidden: true,
                outputGeneration: 6,
                lastOutputGeneration: 6
            )
        )

        // When Antigravity has its own non-generic OSC title, idle worker polls must not bounce to main.
        XCTAssertFalse(
            TerminalPane.needsSynthesizedTitleCheck(
                programName: "agy",
                process: 9001,
                group: 9001,
                oscTitleWasShell: false,
                oscTitleGroup: 9001,
                oscReportedTitle: "Refactor Metal Atlas",
                outputGeneration: 10,
                lastOutputGeneration: 5,
                lastAgentPID: 0
            ),
            "agy pane with its own non-generic OSC title must not request synthesized title check on idle polls"
        )
        // Generic agy OSC title still requests synthesized check when output or PID changes.
        XCTAssertTrue(
            TerminalPane.needsSynthesizedTitleCheck(
                programName: "agy",
                process: 9001,
                group: 9001,
                oscTitleWasShell: false,
                oscTitleGroup: 9001,
                oscReportedTitle: "Antigravity",
                outputGeneration: 10,
                lastOutputGeneration: 5,
                lastAgentPID: 9001
            )
        )
    }

    func testAgentOpenFileMatcherPathsAndPrimaryOverFallbackPriority() throws {
        let uuidA = "11111111-2222-3333-4444-555555555555"
        let uuidB = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

        // Antigravity primary under /antigravity-cli/presence/ accepts non-UUID ids too.
        XCTAssertEqual(
            AgentOpenFileMatcher.matchAntigravityPath("/Users/me/.gemini/antigravity-cli/presence/session-1.lock"),
            .primary(conversationID: "session-1", dataDirectory: URL(fileURLWithPath: "/Users/me/.gemini/antigravity-cli", isDirectory: true))
        )
        // Custom presence root requires a strict 36-char UUID.
        XCTAssertEqual(
            AgentOpenFileMatcher.matchAntigravityPath("/custom/agy/presence/\(uuidA).lock"),
            .primary(conversationID: uuidA, dataDirectory: URL(fileURLWithPath: "/custom/agy", isDirectory: true))
        )
        XCTAssertNil(AgentOpenFileMatcher.matchAntigravityPath("/custom/agy/presence/not-a-uuid.lock"))
        // Antigravity conversations/*.db handles are ignored (startup ListConversations / summary
        // reconciliation opens historical DBs from unrelated directories while no presence lock exists).
        XCTAssertNil(AgentOpenFileMatcher.matchAntigravityPath("/Users/me/.gemini/antigravity-cli/conversations/\(uuidB).db"))
        XCTAssertNil(AgentOpenFileMatcher.matchAntigravityPath("/Users/me/.gemini/antigravity-cli/conversations/conversation_summaries.db"))

        // Codex & TRAE primary locks.
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/thread-writer-locks/\(uuidA).lock"),
            .primary(threadID: uuidA, dataDirectory: URL(fileURLWithPath: "/Users/me/.codex", isDirectory: true))
        )
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexPath("/Users/me/.trae/cli/thread-lifecycle-locks/\(uuidB).lock"),
            .primary(threadID: uuidB, dataDirectory: URL(fileURLWithPath: "/Users/me/.trae/cli", isDirectory: true))
        )
        XCTAssertNil(AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/thread-writer-locks/short.lock"))

        // Codex rollout JSONL fallback accepts '-', '/', '_' before the 36-char UUID.
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/sessions/2026/11/rollout-2026-\(uuidA).jsonl"),
            .fallback(threadID: uuidA, dataDirectory: URL(fileURLWithPath: "/Users/me/.codex", isDirectory: true))
        )
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/sessions/sub/\(uuidB).jsonl"),
            .fallback(threadID: uuidB, dataDirectory: URL(fileURLWithPath: "/Users/me/.codex", isDirectory: true))
        )
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/sessions/rollout_\(uuidA).jsonl"),
            .fallback(threadID: uuidA, dataDirectory: URL(fileURLWithPath: "/Users/me/.codex", isDirectory: true))
        )
        XCTAssertNil(AgentOpenFileMatcher.matchCodexPath("/Users/me/.codex/sessions/rollout+\(uuidA).jsonl"))

        // Cursor chat store matching & -wal/-shm normalization.
        let hash = "0123456789abcdef0123456789abcdef"
        let expectedStore = "/Users/me/.cursor/chats/\(hash)/\(uuidA)/store.db"
        XCTAssertEqual(AgentOpenFileMatcher.matchCursorChatStorePath(expectedStore), expectedStore)
        XCTAssertEqual(AgentOpenFileMatcher.matchCursorChatStorePath(expectedStore + "-wal"), expectedStore)
        XCTAssertEqual(AgentOpenFileMatcher.matchCursorChatStorePath(expectedStore + "-shm"), expectedStore)
        XCTAssertNil(AgentOpenFileMatcher.matchCursorChatStorePath(expectedStore + "-journal"))
        XCTAssertNil(AgentOpenFileMatcher.matchCursorChatStorePath("/Users/me/.cursor/chats/\(hash.uppercased())/\(uuidA)/store.db"))

        // Live FD test: an open conversations/*.db without a presence lock (e.g., startup
        // ListConversations / summary reconciliation) must NOT resolve to an unrelated conversation;
        // once a presence lock opens, it resolves immediately.
        let root = URL(fileURLWithPath: "/tmp/fugue-matcher-prio-\(UUID().uuidString)", isDirectory: true)
        let agyDir = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let presenceDir = agyDir.appendingPathComponent("presence", isDirectory: true)
        let convsDir = agyDir.appendingPathComponent("conversations", isDirectory: true)
        let brainLogsDirA = agyDir.appendingPathComponent("brain/\(uuidA)/.system_generated/logs", isDirectory: true)
        let brainLogsDirB = agyDir.appendingPathComponent("brain/\(uuidB)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLogsDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brainLogsDirB, withIntermediateDirectories: true)
        try "{}\n".write(to: brainLogsDirA.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)
        try "{}\n".write(to: brainLogsDirB.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let staleDBFD = Darwin.open(convsDir.appendingPathComponent("\(uuidB).db").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(staleDBFD, 0)
        defer { if staleDBFD >= 0 { Darwin.close(staleDBFD) } }

        var now: TimeInterval = 500.0
        let resolver = AntigravityTitleResolver(uptime: { now })
        XCTAssertNil(
            AgentOpenFileMatcher.locateAntigravityConversation(forProcess: getpid()),
            "Open conversations/*.db without a presence/*.lock must never hijack a new session"
        )
        XCTAssertNil(resolver.conversationLocation(forProcess: getpid()))
        XCTAssertEqual(resolver.fdScanCountForTesting, 1)
        let adapter = AntigravityAgentAdapter(resolver: resolver)
        XCTAssertNil(
            adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: root),
            "AntigravityAgentAdapter must not bind Track A to a historical conversations/*.db without a presence lock"
        )

        // Even while staleDBFD stays open, opening a presence lock resolves to the active session
        // after the short negativeFDCacheTTL without waiting the full 12s fdCacheTTL.
        let primaryFD = Darwin.open(presenceDir.appendingPathComponent("\(uuidA).lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(primaryFD, 0)
        defer { if primaryFD >= 0 { Darwin.close(primaryFD) } }

        let located = AgentOpenFileMatcher.locateAntigravityConversation(forProcess: getpid())
        XCTAssertEqual(located?.conversationID, uuidA, "Presence lock must resolve even when unrelated conversations/*.db is open")

        now += AntigravityTitleResolver.negativeFDCacheTTL + 0.1
        XCTAssertEqual(resolver.conversationLocation(forProcess: getpid())?.conversationID, uuidA)
        XCTAssertEqual(resolver.fdScanCountForTesting, 2)
        let session = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: root))
        XCTAssertEqual(session.agent, .agy)
        XCTAssertEqual(session.sessionID, uuidA)
        XCTAssertEqual(session.url.standardizedFileURL, brainLogsDirA.appendingPathComponent("transcript_full.jsonl").standardizedFileURL)
    }

    func testTerminalAgentTitleCoordinatorResolvesAndDropsStaleGeneration() {
        final class MockTitleHost: TerminalAgentTitleHost {
            var isClosed = false
            var foregroundGroup: Int32 = 4242
            var programName = "agy"
            var preferGeneratedTitles = true
            var applied: [(display: String, isReported: Bool)] = []
            func applyResolvedTitle(display: String, isReported: Bool) {
                applied.append((display, isReported))
            }
        }

        let host = MockTitleHost()
        let firstResolved = expectation(description: "first title resolves")
        var blockGate: DispatchSemaphore?
        let coordinator = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { pid in
                blockGate?.wait()
                return "Session \(pid)"
            },
            resolveCodexDisplayTitle: { _, _, _, _, _, fallback in fallback }
        )
        coordinator.host = host

        coordinator.refreshSynthesizedProgramTitle(
            programName: "agy",
            group: 4242,
            process: 4242,
            cwd: "/tmp",
            outputGeneration: 1,
            processPollCount: 1,
            hidden: false
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            firstResolved.fulfill()
        }
        wait(for: [firstResolved], timeout: 2.0)
        XCTAssertEqual(host.applied.last?.display, "Session 4242")
        XCTAssertEqual(host.applied.last?.isReported, true)

        // Start a blocked resolution, invalidate before it returns, and verify stale result is ignored.
        let gate = DispatchSemaphore(value: 0)
        blockGate = gate
        coordinator.refreshSynthesizedProgramTitle(
            programName: "agy",
            group: 4242,
            process: 4243,
            cwd: "/tmp",
            outputGeneration: 2,
            processPollCount: 2,
            hidden: false
        )
        coordinator.invalidate()
        gate.signal()

        let drained = expectation(description: "stale resolution drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2.0)
        XCTAssertEqual(host.applied.last?.display, "Session 4242", "Invalidated generation must not overwrite displayed title")
    }

    func testHiddenPaneSynthesizedTitleResolvesAcrossStartupFallbackAndBoundedIdleRetries() {
        final class MockTitleHost: TerminalAgentTitleHost {
            var isClosed = false
            var foregroundGroup: Int32 = 7001
            var programName = "codex"
            var preferGeneratedTitles = true
            var applied: [(display: String, isReported: Bool)] = []
            func applyResolvedTitle(display: String, isReported: Bool) {
                applied.append((display, isReported))
            }
        }

        // 1. Background Codex pane whose first poll returns generic fallback "Codex" must retry on
        //    the next settle poll even when hidden, outputGeneration is unchanged, and pollCount % 4 != 0.
        let host = MockTitleHost()
        let lock = NSLock()
        var attempts = 0
        var resolvedTitle = "Codex"
        let coordinator = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { _ in nil },
            resolveCodexDisplayTitle: { _, _, _, _, _, _ in
                lock.lock()
                attempts += 1
                let value = resolvedTitle
                lock.unlock()
                return value
            }
        )
        coordinator.host = host

        func drainMain(_ delay: TimeInterval = 0.12) {
            let exp = expectation(description: "drain")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { exp.fulfill() }
            wait(for: [exp], timeout: 2.0)
        }

        // Poll 1: agent just launched, daemon not ready yet -> fallback "Codex".
        coordinator.refreshSynthesizedProgramTitle(
            programName: "codex",
            group: 7001,
            process: 7001,
            cwd: "/tmp/repo",
            outputGeneration: 10,
            processPollCount: 1,
            hidden: true
        )
        drainMain()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(host.applied.last?.display, "Codex")
        // Generic fallback must NOT count as resolved -> idle startup retry remains enabled.
        XCTAssertTrue(
            coordinator.needsSynthesizedTitleCheck(programName: "codex", process: 7001, group: 7001, outputGeneration: 10),
            "Generic fallback must leave startup retry armed on idle polls"
        )

        // Daemon finishes loading thread quietly (no new PTY bytes, outputGeneration stays 10).
        lock.lock()
        resolvedTitle = "Fix Background Tab Restore"
        lock.unlock()

        // Poll 2 (hidden, processPollCount = 2 -> NOT % 4 == 0, outputGeneration unchanged): must resolve!
        coordinator.refreshSynthesizedProgramTitle(
            programName: "codex",
            group: 7001,
            process: 7001,
            cwd: "/tmp/repo",
            outputGeneration: 10,
            processPollCount: 2,
            hidden: true
        )
        drainMain()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(host.applied.last?.display, "Fix Background Tab Restore")
        // Once resolved, idle polls stop checking so App Nap stays at 0 Hz.
        XCTAssertFalse(
            coordinator.needsSynthesizedTitleCheck(programName: "codex", process: 7001, group: 7001, outputGeneration: 10),
            "Resolved title must disable idle checks"
        )

        // 2. A genuinely untitled session stops retrying strictly after `maxUnresolvedStartupRetries`.
        let untitledHost = MockTitleHost()
        untitledHost.foregroundGroup = 7002
        var untitledAttempts = 0
        let untitledCoordinator = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { _ in nil },
            resolveCodexDisplayTitle: { _, _, _, _, _, fallback in
                lock.lock()
                untitledAttempts += 1
                lock.unlock()
                return fallback
            }
        )
        untitledCoordinator.host = untitledHost

        for poll in 1...(TerminalAgentTitleCoordinator.maxUnresolvedStartupRetries + 4) {
            untitledCoordinator.refreshSynthesizedProgramTitle(
                programName: "codex",
                group: 7002,
                process: 7002,
                cwd: "/tmp/repo",
                outputGeneration: 20,
                processPollCount: poll,
                hidden: true
            )
            drainMain(0.06)
        }
        XCTAssertEqual(
            untitledAttempts,
            1 + TerminalAgentTitleCoordinator.maxUnresolvedStartupRetries,
            "Idle unresolved retries must stay strictly bounded"
        )
        XCTAssertFalse(
            untitledCoordinator.needsSynthesizedTitleCheck(programName: "codex", process: 7002, group: 7002, outputGeneration: 20),
            "Exhausted startup retries must return to 0 Hz when outputGeneration is unchanged"
        )
    }

    func testRestoredAgentTitleSeedSurvivesGenericStartupAndClearsOnLiveTitleExitOrTimeout() {
        final class MockTitleHost: TerminalAgentTitleHost {
            var isClosed = false
            var foregroundGroup: Int32 = 100
            var programName = "zsh"
            var preferGeneratedTitles = true
            var applied: [(display: String, isReported: Bool)] = []
            func applyResolvedTitle(display: String, isReported: Bool) {
                applied.append((display, isReported))
            }
        }

        func drainMain(_ delay: TimeInterval = 0.1) {
            let exp = expectation(description: "drain-seed")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { exp.fulfill() }
            wait(for: [exp], timeout: 2.0)
        }

        // 1. Seeded Codex title survives shell boot + generic fallback, then yields to live resolved title.
        var now: TimeInterval = 100.0
        let codexHost = MockTitleHost()
        var codexResult = "Codex"
        let codexCoord = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { _ in nil },
            resolveCodexDisplayTitle: { _, _, _, _, _, _ in codexResult },
            uptime: { now }
        )
        codexCoord.host = codexHost
        codexCoord.seedRestoredAgentTitle("Investigate Sparkle Beta", agent: .codex)
        XCTAssertTrue(codexCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(codexHost.applied.last?.display, "Investigate Sparkle Beta")
        XCTAssertEqual(codexHost.applied.last?.isReported, true)

        // Shell OSC title and interactive shell poll before resume completes must not clobber the seed.
        codexCoord.receiveOSCTitle("zsh", programName: "zsh", foregroundGroup: 100, targetProcess: 100, cwd: "/tmp", interactiveShell: true)
        codexCoord.refreshSynthesizedProgramTitle(
            programName: "zsh",
            group: 100,
            process: 100,
            cwd: "/tmp",
            outputGeneration: 1,
            processPollCount: 1,
            hidden: true,
            interactiveShell: true,
            hasPendingFirstPromptInput: true
        )
        codexCoord.updateDisplayedTitle()
        XCTAssertTrue(codexCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(codexHost.applied.last?.display, "Investigate Sparkle Beta")

        // Codex launches and returns generic fallback "Codex" -> seed stays intact!
        codexHost.programName = "codex"
        codexHost.foregroundGroup = 200
        codexCoord.refreshSynthesizedProgramTitle(
            programName: "codex",
            group: 200,
            process: 200,
            cwd: "/tmp",
            outputGeneration: 2,
            processPollCount: 2,
            hidden: true,
            interactiveShell: false,
            hasPendingFirstPromptInput: false
        )
        drainMain()
        XCTAssertTrue(codexCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(codexHost.applied.last?.display, "Investigate Sparkle Beta")

        // Codex resolves real title -> seed clears and live title takes over.
        codexResult = "Updated Sparkle Thread"
        codexCoord.refreshSynthesizedProgramTitle(
            programName: "codex",
            group: 200,
            process: 200,
            cwd: "/tmp",
            outputGeneration: 2,
            processPollCount: 3,
            hidden: true,
            interactiveShell: false,
            hasPendingFirstPromptInput: false
        )
        drainMain()
        XCTAssertFalse(codexCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(codexHost.applied.last?.display, "Updated Sparkle Thread")

        // 2. Seeded Claude title survives generic "✳ Claude Code" on --resume, and clears when Claude exits to zsh.
        let claudeHost = MockTitleHost()
        let claudeCoord = TerminalAgentTitleCoordinator(uptime: { now })
        claudeCoord.host = claudeHost
        claudeCoord.seedRestoredAgentTitle("Session Restore Audit", agent: .claude)
        claudeHost.programName = "claude"
        claudeHost.foregroundGroup = 300
        claudeCoord.receiveOSCTitle("✳ Claude Code", programName: "claude", foregroundGroup: 300, targetProcess: 300, cwd: "/tmp", interactiveShell: false)
        XCTAssertTrue(claudeCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(claudeHost.applied.last?.display, "Session Restore Audit")

        // Claude exits back to zsh -> seed clears immediately.
        claudeHost.programName = "zsh"
        claudeHost.foregroundGroup = 100
        claudeCoord.refreshSynthesizedProgramTitle(
            programName: "zsh",
            group: 100,
            process: 100,
            cwd: "/tmp",
            outputGeneration: 5,
            processPollCount: 2,
            hidden: true,
            interactiveShell: true,
            hasPendingFirstPromptInput: false
        )
        claudeCoord.updateDisplayedTitle()
        XCTAssertFalse(claudeCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(claudeHost.applied.last?.display, "zsh")

        // 3. Failed launch (agent never starts) expires cleanly once startup grace passes.
        let failedHost = MockTitleHost()
        let failedCoord = TerminalAgentTitleCoordinator(uptime: { now })
        failedCoord.host = failedHost
        failedCoord.seedRestoredAgentTitle("Orphaned Title", agent: .codex)
        XCTAssertFalse(failedCoord.hasExpiredRestoredTitleSeed)
        now += TerminalAgentTitleCoordinator.restoredTitleSeedStartupGrace + 0.5
        XCTAssertTrue(failedCoord.hasExpiredRestoredTitleSeed)
        failedCoord.refreshSynthesizedProgramTitle(
            programName: "zsh",
            group: 100,
            process: 100,
            cwd: "/tmp",
            outputGeneration: 1,
            processPollCount: 2,
            hidden: true,
            interactiveShell: true,
            hasPendingFirstPromptInput: false
        )
        failedCoord.updateDisplayedTitle()
        XCTAssertFalse(failedCoord.hasActiveRestoredTitleSeed)
        XCTAssertEqual(failedHost.applied.last?.display, "zsh")

        // 4. Generic "Antigravity" OSC title arriving mid-flight must not cancel pending agy lookup.
        let agyHost = MockTitleHost()
        agyHost.programName = "agy"
        agyHost.foregroundGroup = 400
        let gate = DispatchSemaphore(value: 0)
        let agyCoord = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { _ in
                gate.wait()
                return "Build Release Pipeline"
            },
            uptime: { now }
        )
        agyCoord.host = agyHost
        agyCoord.refreshSynthesizedProgramTitle(
            programName: "agy",
            group: 400,
            process: 400,
            cwd: "/tmp",
            outputGeneration: 1,
            processPollCount: 1,
            hidden: true
        )
        agyCoord.receiveOSCTitle("Antigravity", programName: "agy", foregroundGroup: 400, targetProcess: 400, cwd: "/tmp", interactiveShell: false)
        gate.signal()
        drainMain()
        XCTAssertEqual(agyHost.applied.last?.display, "Build Release Pipeline")
    }

    func testCodexAppServerDaemonCandidateSelectionAndFallbacks() throws {
        let cwdA = "/Users/me/repos/garden"
        let cwdB = "/Users/me/repos/other"
        let idA1 = "01a20b58-ce5b-723d-8b82-0259ca40b952"
        let idA2 = "01a20b58-ce5b-723d-8b82-0259ca40b957"
        let idDesktop = "01a20b58-ce5b-723d-8b82-0259ca40b958"
        let idOtherRepo = "01a20b58-ce5b-723d-8b82-0259ca40b959"
        let idSubagent = "01a20b58-ce5b-723d-8b82-0259ca40b95a"

        // 1. Filters out non-TUI clients (Codex Desktop, other apps, exec, subagents), archived threads, and other cwds.
        let mixed: [CodexDaemonThreadCandidate] = [
            CodexDaemonThreadCandidate(threadID: idOtherRepo, cwd: cwdB, originator: "codex-tui", source: "vscode", createdAt: 1002),
            CodexDaemonThreadCandidate(threadID: idDesktop, cwd: cwdA, originator: "Codex Desktop", source: "vscode", createdAt: 1001),
            CodexDaemonThreadCandidate(threadID: idSubagent, cwd: cwdA, originator: "", source: #"{"subagent":{"thread_spawn":{}}}"#, createdAt: 1001),
            CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 500, updatedAt: 1005)
        ]
        let singleMatch = CodexTitleResolver.selectDaemonThreadCandidate(
            candidates: mixed,
            tuiCWD: cwdA,
            tuiStartTime: 1000
        )
        XCTAssertEqual(singleMatch?.threadID, idA1, "Single active TUI thread in matching cwd must resolve even when resumed from an older created_at")

        // 1a. A new conversation's title is its thread id cut short: not a name.
        XCTAssertEqual(AgentTitleNormalizer.sanitizedCodexOSCTitle("01a24b98-088d-7c7b-84ac-56aa7...", cwd: "/tmp/x"), "Codex")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedCodexOSCTitle("01a24b98-088d-7c7b…", cwd: "/tmp/x", fallbackTitle: "TRAE"), "TRAE")
        XCTAssertEqual(AgentTitleNormalizer.sanitizedCodexOSCTitle("2026-12-06 notes", cwd: "/tmp/x"), "2026-12-06 notes")

        // 1b. A new TUI in a folder where another tab resumed a thread that has been idle since
        // before it started: the daemon holds that thread, but it is not this TUI's (it took that
        // tab's title).
        let otherTabsIdleThread = CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 500, updatedAt: 520)
        XCTAssertNil(CodexTitleResolver.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: 1000))
        XCTAssertNil(CodexTitleResolver.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: nil))
        XCTAssertEqual(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: 1000, argvThreadID: idA1)?.threadID,
            idA1, "`codex resume <id>` still names its thread")

        // 2. Two concurrent TUI threads in the same cwd: disambiguate cleanly by launch timestamp proximity.
        let twoSameCWD: [CodexDaemonThreadCandidate] = [
            CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1002, lockTimestamp: 1002),
            CodexDaemonThreadCandidate(threadID: idA2, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1062, lockTimestamp: 1062)
        ]
        XCTAssertEqual(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: twoSameCWD, tuiCWD: cwdA, tuiStartTime: 1000)?.threadID,
            idA1
        )
        XCTAssertEqual(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: twoSameCWD, tuiCWD: cwdA, tuiStartTime: 1060)?.threadID,
            idA2
        )

        // 3. Genuinely ambiguous concurrent TUI threads in same cwd must return nil (never cross-contaminate), unless argv names the UUID.
        let ambiguous: [CodexDaemonThreadCandidate] = [
            CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1001, lockTimestamp: 1001),
            CodexDaemonThreadCandidate(threadID: idA2, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1004, lockTimestamp: 1004)
        ]
        XCTAssertNil(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: ambiguous, tuiCWD: cwdA, tuiStartTime: 1000),
            "Ambiguous concurrent sessions must fall back to nil instead of guessing the wrong pane"
        )
        XCTAssertEqual(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: ambiguous, tuiCWD: cwdA, tuiStartTime: 1000, argvThreadID: idA2)?.threadID,
            idA2
        )

        // 4. Unverified lock-directory fallback rejects stale crash locks predating tuiStartTime, accepts fresh ones.
        let staleLock = CodexDaemonThreadCandidate(
            threadID: idA1,
            cwd: cwdA,
            originator: "codex-tui",
            source: "vscode",
            createdAt: 500,
            updatedAt: 520,
            lockTimestamp: 520,
            verifiedHeldByDaemon: false
        )
        XCTAssertNil(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: [staleLock], tuiCWD: cwdA, tuiStartTime: 1000),
            "Stale leftover lock files from before TUI launch must not match in unverified fallback mode"
        )
        let freshLock = CodexDaemonThreadCandidate(
            threadID: idA2,
            cwd: cwdA,
            originator: "codex-tui",
            source: "vscode",
            createdAt: 1002,
            updatedAt: 1002,
            lockTimestamp: 1002,
            verifiedHeldByDaemon: false
        )
        XCTAssertEqual(
            CodexTitleResolver.selectDaemonThreadCandidate(candidates: [staleLock, freshLock], tuiCWD: cwdA, tuiStartTime: 1000)?.threadID,
            idA2
        )

        // 5. Daemon PID file parser + line-0 `session_meta` parser (including >64 KiB `base_instructions` truncation).
        let tmp = URL(fileURLWithPath: "/tmp/fugue-codex-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        let pidFile = tmp.appendingPathComponent("daemon.pid")
        try #"{"pid":31919,"processIdentity":{"startSeconds":1795481632,"startMicroseconds":647057}}"#.write(to: pidFile, atomically: true, encoding: .utf8)
        let parsedPID = CodexTitleResolver.parseDaemonPIDFile(at: pidFile)
        XCTAssertEqual(parsedPID?.pid, 31919)
        XCTAssertEqual(parsedPID?.startSeconds, 1795481632)

        let badPIDFile = tmp.appendingPathComponent("bad.pid")
        try "not-json".write(to: badPIDFile, atomically: true, encoding: .utf8)
        XCTAssertNil(CodexTitleResolver.parseDaemonPIDFile(at: badPIDFile))

        let hugeInstructions = String(repeating: "A", count: 70_000)
        let oversizedRollout = tmp.appendingPathComponent("rollout-oversized.jsonl")
        let line0 = #"{"timestamp":"2026-11-24T02:18:21.552Z","type":"session_meta","payload":{"id":"\#(idA1)","timestamp":"2026-11-24T02:18:19.160Z","cwd":"\#(cwdA)","originator":"codex-tui","source":"vscode","base_instructions":{"text":"\#(hugeInstructions)"}}}"# + "\n"
        try line0.write(to: oversizedRollout, atomically: true, encoding: .utf8)
        let meta = try XCTUnwrap(CodexTitleResolver.parseRolloutSessionMeta(at: oversizedRollout))
        XCTAssertEqual(meta.threadID, idA1)
        XCTAssertEqual(meta.cwd, cwdA)
        XCTAssertEqual(meta.originator, "codex-tui")
        XCTAssertEqual(meta.source, "vscode")

        // 6. Data directory inference only accepts directories that look like a Codex/TRAE root.
        let randomDir = tmp.appendingPathComponent("random-project", isDirectory: true)
        try FileManager.default.createDirectory(at: randomDir, withIntermediateDirectories: true)
        XCTAssertNil(AgentOpenFileMatcher.matchCodexDataDirectory(randomDir.appendingPathComponent("state_5.sqlite").path))
        let realCodexDir = tmp.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: realCodexDir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        XCTAssertEqual(
            AgentOpenFileMatcher.matchCodexDataDirectory(realCodexDir.appendingPathComponent("state_5.sqlite-wal").path),
            realCodexDir
        )
    }

    func testCodexAppServerDaemonEndToEndProcessDiscoveryWithSQLiteAndSessionMetaFallbacks() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-codex-daemon-e2e-\(UUID().uuidString)", isDirectory: true)
        let codexDir = root.appendingPathComponent(".codex", isDirectory: true)
        let daemonDir = codexDir.appendingPathComponent("app-server-daemon", isDirectory: true)
        let locksDir = codexDir.appendingPathComponent("thread-writer-locks", isDirectory: true)
        let sessionsDayDir = codexDir.appendingPathComponent("sessions/2026/11/24", isDirectory: true)
        let projectDir = root.appendingPathComponent("project-garden", isDirectory: true)
        let otherProjectDir = root.appendingPathComponent("project-other", isDirectory: true)
        for dir in [daemonDir, locksDir, sessionsDayDir, projectDir, otherProjectDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let targetThreadID = "01a20b58-ce5b-723d-8b82-0259ca40b952"
        let otherThreadID = "01a20b58-ce5b-723d-8b82-0259ca40b9ff"
        let targetLock = locksDir.appendingPathComponent("\(targetThreadID).lock")
        let otherLock = locksDir.appendingPathComponent("\(otherThreadID).lock")
        let targetRollout = sessionsDayDir.appendingPathComponent("rollout-2026-11-24T10-18-19-\(targetThreadID).jsonl")
        let otherRollout = sessionsDayDir.appendingPathComponent("rollout-2026-11-24T10-18-19-\(otherThreadID).jsonl")
        try Data().write(to: targetLock)
        try Data().write(to: otherLock)

        let canonicalProjectPath = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalOtherPath = otherProjectDir.resolvingSymlinksInPath().standardizedFileURL.path

        let targetJSONL = [
            #"{"timestamp":"2026-11-24T02:18:21.552Z","type":"session_meta","payload":{"id":"\#(targetThreadID)","timestamp":"2026-11-24T02:18:19.160Z","cwd":"\#(canonicalProjectPath)","originator":"codex-tui","source":"vscode"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"hi"}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Hi! What can I help you with?"}]}}}"#
        ].joined(separator: "\n") + "\n"
        try targetJSONL.write(to: targetRollout, atomically: true, encoding: .utf8)

        let otherJSONL = #"{"timestamp":"2026-11-24T02:18:21.552Z","type":"session_meta","payload":{"id":"\#(otherThreadID)","timestamp":"2026-11-24T02:18:19.160Z","cwd":"\#(canonicalOtherPath)","originator":"codex-tui","source":"vscode"}}"# + "\n"
        try otherJSONL.write(to: otherRollout, atomically: true, encoding: .utf8)

        // Create state_5.sqlite populated like real Codex v0.169/v0.172 app-server.
        let dbURL = codexDir.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        guard let db else { return XCTFail("Failed to open temp state_5.sqlite") }
        try execSQL(db, """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            cwd TEXT NOT NULL,
            rollout_path TEXT NOT NULL,
            originator TEXT,
            source TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            created_at_ms INTEGER,
            updated_at_ms INTEGER,
            archived INTEGER NOT NULL DEFAULT 0,
            name TEXT,
            title TEXT NOT NULL DEFAULT '',
            first_user_message TEXT NOT NULL DEFAULT '',
            attached_thread_parent_id TEXT
        );
        """)
        let nowSec = Int64(Date().timeIntervalSince1970)
        try execSQL(db, """
        INSERT INTO threads(id, cwd, rollout_path, originator, source, created_at, updated_at, created_at_ms, updated_at_ms, archived, name, title, first_user_message)
        VALUES ('\(targetThreadID)', '\(canonicalProjectPath)', '\(targetRollout.path)', 'codex-tui', 'vscode', \(nowSec), \(nowSec), \(nowSec * 1000), \(nowSec * 1000), 0, 'Respond to greeting', 'hi', 'hi'),
               ('\(otherThreadID)', '\(canonicalOtherPath)', '\(otherRollout.path)', 'codex-tui', 'vscode', \(nowSec), \(nowSec), \(nowSec * 1000), \(nowSec * 1000), 0, 'Other repo', 'yo', 'yo');
        """)
        sqlite3_close(db)

        // Spawn simulated `codex app-server` daemon holding open BOTH thread locks and rollouts.
        let daemonProc = Process()
        daemonProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        daemonProc.arguments = [
            "-c",
            """
            import sys, time
            files = [open(p, 'rb') for p in sys.argv[1:]]
            sys.stdout.write('READY\\n')
            sys.stdout.flush()
            time.sleep(30)
            """,
            targetLock.path, otherLock.path, targetRollout.path, otherRollout.path
        ]
        let daemonOut = Pipe()
        daemonProc.standardOutput = daemonOut
        try daemonProc.run()
        defer {
            if daemonProc.isRunning { daemonProc.terminate() }
            daemonProc.waitUntilExit()
        }
        _ = daemonOut.fileHandleForReading.readData(ofLength: 6)

        // Spawn simulated thin-client `codex --yolo` in `projectDir` holding ONLY `state_5.sqlite` (NO lock/rollout FD).
        let clientProc = Process()
        clientProc.currentDirectoryURL = projectDir
        clientProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        clientProc.arguments = [
            "-c",
            """
            import sys, time
            f = open(sys.argv[1], 'rb')
            sys.stdout.write('READY\\n')
            sys.stdout.flush()
            time.sleep(30)
            """,
            dbURL.path
        ]
        let clientOut = Pipe()
        clientProc.standardOutput = clientOut
        try clientProc.run()
        defer {
            if clientProc.isRunning { clientProc.terminate() }
            clientProc.waitUntilExit()
        }
        _ = clientOut.fileHandleForReading.readData(ofLength: 6)

        let daemonStart = try XCTUnwrap(ProcessOpenFileScanner.processCWDAndStartTime(pid: daemonProc.processIdentifier).startTime)
        let daemonPIDJSON = #"{"pid":\#(daemonProc.processIdentifier),"processIdentity":{"startSeconds":\#(Int64(daemonStart))}}"#
        let daemonPIDFile = daemonDir.appendingPathComponent("daemon.pid")
        try daemonPIDJSON.write(to: daemonPIDFile, atomically: true, encoding: .utf8)

        // Ensure lock mtime reflects post-start activity.
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: targetLock.path)

        let resolver = CodexTitleResolver()

        // Layer 2 (daemon.pid + state_5.sqlite): exact match + direct rolloutURL + title lookup!
        let located = try XCTUnwrap(resolver.resolvedThreadLocation(
            forProcess: clientProc.processIdentifier,
            foregroundGroup: 0,
            defaultDirectory: codexDir,
            bypassCache: true
        ))
        XCTAssertEqual(located.threadID, targetThreadID)
        XCTAssertEqual(located.rolloutURL?.resolvingSymlinksInPath().path, targetRollout.resolvingSymlinksInPath().path)
        XCTAssertEqual(
            resolver.resolveDisplayTitle(
                process: clientProc.processIdentifier,
                oscTitle: "",
                cwd: canonicalProjectPath,
                dataDirectory: codexDir
            ),
            "Respond to greeting"
        )

        // Verify Track A reads the located rollout cleanly (no startup banner, clean UserMessage/AgentMessage).
        let reading = try XCTUnwrap(AgentTranscriptTailReader().read(
            AgentSessionLocation(agent: .codex, sessionID: located.threadID, url: try XCTUnwrap(located.rolloutURL)),
            includeSummary: true
        ))
        XCTAssertEqual(reading.lines, ["> hi", "", "  Hi! What can I help you with?"])

        // Fallback test A: remove `state_5.sqlite` completely -> line-0 `session_meta` fallback STILL resolves!
        try FileManager.default.removeItem(at: dbURL)
        let fallbackSessionMeta = try XCTUnwrap(resolver.resolvedThreadLocation(
            forProcess: clientProc.processIdentifier,
            foregroundGroup: 0,
            defaultDirectory: codexDir,
            bypassCache: true
        ))
        XCTAssertEqual(fallbackSessionMeta.threadID, targetThreadID)
        XCTAssertEqual(fallbackSessionMeta.rolloutURL?.resolvingSymlinksInPath().path, targetRollout.resolvingSymlinksInPath().path)

        // Fallback test B: remove `daemon.pid` -> Layer 3b lock-directory fallback STILL resolves fresh active thread!
        try FileManager.default.removeItem(at: daemonPIDFile)
        let fallbackLockDir = try XCTUnwrap(resolver.resolvedThreadLocation(
            forProcess: clientProc.processIdentifier,
            foregroundGroup: 0,
            defaultDirectory: codexDir,
            bypassCache: true
        ))
        XCTAssertEqual(fallbackLockDir.threadID, targetThreadID)

        // Fallback test C: stale lock predating client launch (and no daemon.pid) -> returns nil safely (Track B fallback).
        let oldDate = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: targetLock.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: targetRollout.path)
        XCTAssertNil(
            resolver.resolvedThreadLocation(
                forProcess: clientProc.processIdentifier,
                foregroundGroup: 0,
                defaultDirectory: codexDir,
                bypassCache: true
            ),
            "Stale lock without a validated live daemon must return nil so sync degrades cleanly to Track B"
        )
    }

    func testCodexLocateSessionAndActiveSessionIdentityKeyShareFDCacheOnMissingRollout() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-fd-cache-share-\(UUID().uuidString)", isDirectory: true)
        let locksDir = root.appendingPathComponent(".codex/thread-writer-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: locksDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let threadID = "019d9c00-4444-7777-8888-111122223333"
        let lockURL = locksDir.appendingPathComponent("\(threadID).lock")
        try Data().write(to: lockURL)
        let fd = open(lockURL.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { close(fd) } }

        let pid = getpid()
        CodexTitleResolver.shared.invalidateFDCache(forProcess: pid)
        defer { CodexTitleResolver.shared.invalidateFDCache(forProcess: pid) }

        let scansBefore = CodexTitleResolver.shared.fdScanCountForTesting
        // 1. Normal locateSession returns nil when rollout file has not been written yet.
        let located = CodexAgentAdapter(agent: .codex).locateSession(pid: pid, foregroundGroup: 0, homeDirectory: root)
        XCTAssertNil(located)
        // 2. Follow-up activeSessionIdentityKey must hit the exact same fdCache slot (no 2nd FD scan).
        let liveKey = AgentRegistry.activeSessionIdentityKey(
            programName: "codex",
            pid: pid,
            foregroundGroup: 0,
            homeDirectory: root
        )
        XCTAssertEqual(liveKey, "codex:\(threadID)")
        XCTAssertEqual(
            CodexTitleResolver.shared.fdScanCountForTesting - scansBefore,
            1,
            "locateSession + activeSessionIdentityKey must share a single FD scan when rollout is absent"
        )
    }
}
