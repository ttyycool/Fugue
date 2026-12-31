import Darwin
import Foundation
import FugueCodingAgents
import FugueFoundation
import SQLite3
import XCTest
@testable import Fugue

final class AgentSessionLocatorTests: XCTestCase {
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

    func testClaudeAndCodexOSCTitleSanitization() {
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

        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle("TRAE CLI · Fugue", cwd: "/Users/developer/repos/Fugue", fallbackTitle: "TRAE"),
            "TRAE"
        )
        // Until Codex names a new conversation, its title holds the thread id cut short: the fallback shows.
        XCTAssertEqual(
            AgentTitleNormalizer.sanitizedCodexOSCTitle(
                "build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...",
                cwd: "/tmp/build-tools-platform"
            ),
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

    func testTraexThreadIsFoundFromItsOpenLock() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-traex-title-\(UUID().uuidString)", isDirectory: true)
        let traexDir = root.appendingPathComponent(".trae/cli", isDirectory: true)
        let locksDir = traexDir.appendingPathComponent("thread-lifecycle-locks", isDirectory: true)
        try FileManager.default.createDirectory(at: locksDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let namedID = "019d8f34-1234-7000-8000-000000000001"

        let lockURL = locksDir.appendingPathComponent("\(namedID).lock", isDirectory: false)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }

        let resolver = CodexThreadLocator.shared
        let location = resolver.resolvedThreadLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(location?.threadID, namedID)
        XCTAssertEqual(location?.dataDirectory?.standardizedFileURL.path, traexDir.standardizedFileURL.path)
    }

    func testAntigravityAndCodexFDCachesRespectTTLOnTwoSecondCadence() throws {
        XCTAssertGreaterThan(CodexThreadLocator.fdCacheTTL, 2.0)
        XCTAssertGreaterThan(AntigravitySessionLocator.fdCacheTTL, 2.0)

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
        let agy = AntigravitySessionLocator(uptime: { now })
        let codex = CodexThreadLocator(uptime: { now })

        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // 2.0 s and 8.0 s later: both caches must still hit instead of rescanning FDs.
        now = 102.0
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        now = 108.0
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Past aligned TTL (12 s): both caches refresh.
        now = 100.0 + max(AntigravitySessionLocator.fdCacheTTL, CodexThreadLocator.fdCacheTTL) + 0.5
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 2)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 2)

        // Explicit bypass always scans immediately.
        _ = agy.conversationLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(agy.fdScanCountForTesting, 3)
        _ = codex.resolvedThreadLocation(forProcess: getpid(), bypassCache: true)
        XCTAssertEqual(codex.fdScanCountForTesting, 3)

        // Explicit invalidation (used on `/clear` and `/resume`) forces an immediate rescan within TTL.
        agy.invalidateFDCache(forProcess: getpid())
        codex.invalidateFDCache(forProcess: getpid())
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 4)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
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
        let agy = AntigravitySessionLocator(uptime: { now })
        let codex = CodexThreadLocator(uptime: { now })

        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Within TTL, cache serves without rescanning.
        now = 202.0
        _ = agy.conversationLocation(forProcess: getpid())
        _ = codex.resolvedThreadLocation(forProcess: getpid())
        XCTAssertEqual(agy.fdScanCountForTesting, 1)
        XCTAssertEqual(codex.fdScanCountForTesting, 1)

        // Invalidation evicts cached entries immediately before TTL expires.
        agy.invalidateProcess(getpid())
        codex.invalidateProcess(getpid())
        XCTAssertEqual(agy.conversationLocation(forProcess: getpid())?.conversationID, agyID)
        XCTAssertEqual(agy.fdScanCountForTesting, 2)
        XCTAssertEqual(codex.resolvedThreadLocation(forProcess: getpid())?.threadID, codexID)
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
        let resolver = AntigravitySessionLocator(uptime: { now })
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

        now += AntigravitySessionLocator.negativeFDCacheTTL + 0.1
        XCTAssertEqual(resolver.conversationLocation(forProcess: getpid())?.conversationID, uuidA)
        XCTAssertEqual(resolver.fdScanCountForTesting, 2)
        let session = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: root))
        XCTAssertEqual(session.agent, .agy)
        XCTAssertEqual(session.sessionID, uuidA)
        XCTAssertEqual(session.url.standardizedFileURL, brainLogsDirA.appendingPathComponent("transcript_full.jsonl").standardizedFileURL)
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
        let singleMatch = CodexThreadLocator.selectDaemonThreadCandidate(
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
        XCTAssertNil(CodexThreadLocator.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: 1000))
        XCTAssertNil(CodexThreadLocator.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: nil))
        XCTAssertEqual(
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: [otherTabsIdleThread], tuiCWD: cwdA, tuiStartTime: 1000, argvThreadID: idA1)?.threadID,
            idA1, "`codex resume <id>` still names its thread")

        // 2. Two concurrent TUI threads in the same cwd: disambiguate cleanly by launch timestamp proximity.
        let twoSameCWD: [CodexDaemonThreadCandidate] = [
            CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1002, lockTimestamp: 1002),
            CodexDaemonThreadCandidate(threadID: idA2, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1062, lockTimestamp: 1062)
        ]
        XCTAssertEqual(
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: twoSameCWD, tuiCWD: cwdA, tuiStartTime: 1000)?.threadID,
            idA1
        )
        XCTAssertEqual(
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: twoSameCWD, tuiCWD: cwdA, tuiStartTime: 1060)?.threadID,
            idA2
        )

        // 3. Genuinely ambiguous concurrent TUI threads in same cwd must return nil (never cross-contaminate), unless argv names the UUID.
        let ambiguous: [CodexDaemonThreadCandidate] = [
            CodexDaemonThreadCandidate(threadID: idA1, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1001, lockTimestamp: 1001),
            CodexDaemonThreadCandidate(threadID: idA2, cwd: cwdA, originator: "codex-tui", source: "vscode", createdAt: 1004, lockTimestamp: 1004)
        ]
        XCTAssertNil(
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: ambiguous, tuiCWD: cwdA, tuiStartTime: 1000),
            "Ambiguous concurrent sessions must fall back to nil instead of guessing the wrong pane"
        )
        XCTAssertEqual(
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: ambiguous, tuiCWD: cwdA, tuiStartTime: 1000, argvThreadID: idA2)?.threadID,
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
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: [staleLock], tuiCWD: cwdA, tuiStartTime: 1000),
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
            CodexThreadLocator.selectDaemonThreadCandidate(candidates: [staleLock, freshLock], tuiCWD: cwdA, tuiStartTime: 1000)?.threadID,
            idA2
        )

        // 5. Daemon PID file parser + line-0 `session_meta` parser (including >64 KiB `base_instructions` truncation).
        let tmp = URL(fileURLWithPath: "/tmp/fugue-codex-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        let pidFile = tmp.appendingPathComponent("daemon.pid")
        try #"{"pid":31919,"processIdentity":{"startSeconds":1795481632,"startMicroseconds":647057}}"#.write(to: pidFile, atomically: true, encoding: .utf8)
        let parsedPID = CodexThreadLocator.parseDaemonPIDFile(at: pidFile)
        XCTAssertEqual(parsedPID?.pid, 31919)
        XCTAssertEqual(parsedPID?.startSeconds, 1795481632)

        let badPIDFile = tmp.appendingPathComponent("bad.pid")
        try "not-json".write(to: badPIDFile, atomically: true, encoding: .utf8)
        XCTAssertNil(CodexThreadLocator.parseDaemonPIDFile(at: badPIDFile))

        let hugeInstructions = String(repeating: "A", count: 70_000)
        let oversizedRollout = tmp.appendingPathComponent("rollout-oversized.jsonl")
        let line0 = #"{"timestamp":"2026-11-24T02:18:21.552Z","type":"session_meta","payload":{"id":"\#(idA1)","timestamp":"2026-11-24T02:18:19.160Z","cwd":"\#(cwdA)","originator":"codex-tui","source":"vscode","base_instructions":{"text":"\#(hugeInstructions)"}}}"# + "\n"
        try line0.write(to: oversizedRollout, atomically: true, encoding: .utf8)
        let meta = try XCTUnwrap(CodexThreadLocator.parseRolloutSessionMeta(at: oversizedRollout))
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

        let resolver = CodexThreadLocator()

        // Layer 2 (daemon.pid + state_5.sqlite): exact match + direct rolloutURL.
        let located = try XCTUnwrap(resolver.resolvedThreadLocation(
            forProcess: clientProc.processIdentifier,
            foregroundGroup: 0,
            defaultDirectory: codexDir,
            bypassCache: true
        ))
        XCTAssertEqual(located.threadID, targetThreadID)
        XCTAssertEqual(located.rolloutURL?.resolvingSymlinksInPath().path, targetRollout.resolvingSymlinksInPath().path)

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
}
