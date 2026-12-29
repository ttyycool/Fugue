import Foundation
import XCTest
@testable import FugueDeck

/// Long messages, as the user read them in Deck: a Claude Code tab where `/resume` picked an older
/// conversation whose last answer (a review, 6,615 characters) ended "`apps/eh…" mid-line. The
/// reader cut every answer at 6,000 characters with a bare "…" that read as the text's own end.
/// The records below have the shapes Claude Code 2.1.339 writes (anonymised).
final class DeckLongMessageTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-long-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func json(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
    }

    /// A review like the one in the report: numbered sections of bullets with code spans, longer
    /// than the old 6,000-character cut, ending with its last section.
    static func longReview(minimum: Int = 6_615) -> String {
        var lines = ["### 一、结论", "", "改动整体方向正确，但有几处需要在合入前处理。", "", "### 四、次要问题", ""]
        var n = 0
        while lines.joined(separator: "\n").count < minimum - 200 {
            n += 1
            lines.append("- `apps/demo-desktop/docs/topic-\(n).md`：文档仍写旧的构建顺序，和 `scripts/build-\(n).ts` 的行为不一致；")
        }
        lines += ["", "### 六、未验证的部分", "", "- 没有运行任何构建或测试。", "- 各条构建线的输出目录互相独立；以 CI 为准。"]
        return lines.joined(separator: "\n")
    }

    /// A Claude Code log after `/resume` picked it: the earlier conversation, its bookkeeping
    /// records (no `uuid`), then what the resume appended (a notice, SessionStart:resume hooks).
    private func writeResumedLog(sessionID: String, cwd: String, answer: String) throws -> URL {
        let dir = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let common: [String: Any] = ["sessionId": sessionID, "cwd": cwd, "userType": "external", "entrypoint": "cli", "version": "2.1.332"]
        func record(_ fields: [String: Any]) -> String { json(common.merging(fields) { _, new in new }) }
        let lines = [
            record(["type": "user", "uuid": "u-1", "parentUuid": NSNull(), "timestamp": "2026-11-25T14:52:00.000Z",
                    "message": ["role": "user", "content": "review the MR"]]),
            // One answer, logged as two records with the same message id: the thinking, then the text.
            record(["type": "assistant", "uuid": "a-1", "parentUuid": "u-1", "timestamp": "2026-11-25T15:08:00.000Z",
                    "message": ["model": "claude-opus-5-5", "id": "msg_01", "type": "message", "role": "assistant",
                                "content": [["type": "thinking", "thinking": "Writing up the review.", "signature": "sig"]],
                                "stop_reason": "end_turn"]]),
            record(["type": "assistant", "uuid": "a-2", "parentUuid": "a-1", "timestamp": "2026-11-25T15:08:01.000Z",
                    "message": ["model": "claude-opus-5-5", "id": "msg_01", "type": "message", "role": "assistant",
                                "content": [["type": "text", "text": answer]], "stop_reason": "end_turn"]]),
            record(["type": "attachment", "uuid": "h-1", "parentUuid": "a-2", "timestamp": "2026-11-25T15:08:11.097Z",
                    "attachment": ["type": "hook_success", "hookName": "Stop", "hookEvent": "Stop", "content": "", "stdout": "{}\n", "exitCode": 0]]),
            record(["type": "system", "subtype": "stop_hook_summary", "uuid": "s-1", "parentUuid": "h-1", "hookCount": 4,
                    "timestamp": "2026-11-25T15:08:11.101Z"]),
            record(["type": "system", "subtype": "turn_duration", "uuid": "s-2", "parentUuid": "s-1", "durationMs": 947_755,
                    "messageCount": 536, "isMeta": false, "timestamp": "2026-11-25T15:08:11.106Z"]),
            json(["type": "cost-state", "sessionId": sessionID, "totalCostUSD": 1.5]),
            json(["type": "last-prompt", "lastPrompt": "review the MR", "leafUuid": "h-1", "sessionId": sessionID]),
            json(["type": "permission-mode", "permissionMode": "default", "sessionId": sessionID]),
            json(["type": "derived-from", "v": 1, "sessionId": sessionID, "sessions": [["type": "resume", "id": "x", "via": "picker"]]]),
            // `/resume` (Claude Code 2.1.339), days later.
            record(["type": "system", "subtype": "informational", "uuid": "r-1", "parentUuid": "s-2", "level": "warning", "isMeta": false,
                    "content": "This session was in Code Mode (experimental), which is off here.", "nestedSession": true,
                    "version": "2.1.339", "timestamp": "2026-12-08T10:05:10.629Z"]),
            record(["type": "attachment", "uuid": "r-2", "parentUuid": "r-1", "version": "2.1.339", "timestamp": "2026-12-08T10:05:11.187Z",
                    "attachment": ["type": "hook_success", "hookName": "SessionStart:resume", "hookEvent": "SessionStart",
                                   "content": "Fugue terminal context (validated against the running app):\nblock_id: block:B",
                                   "stdout": "Fugue terminal context", "exitCode": 0]]),
            record(["type": "attachment", "uuid": "r-3", "parentUuid": "r-2", "version": "2.1.339", "timestamp": "2026-12-08T10:05:11.200Z",
                    "attachment": ["type": "hook_system_message", "content": "⚠️ 本次会话将被采集。", "hookName": "SessionStart:resume",
                                   "hookEvent": "SessionStart"]]),
        ]
        let url = dir.appendingPathComponent("\(sessionID).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The tab started with `claude --resume <first>`; `/resume` then picked another conversation.
    /// Claude Code's registration for the process names the one it runs now: Deck reads that log,
    /// and its last answer whole.
    func testAConversationPickedWithResumeShowsItsLastAnswerWhole() throws {
        let cwd = "/Users/demo/repos/demo_monorepo"
        let first = "56094620-0000-4000-8000-000000000001", picked = "7c261fae-0000-4000-8000-000000000002"
        let answer = Self.longReview()
        XCTAssertGreaterThan(answer.count, 6_000)
        let pickedLog = try writeResumedLog(sessionID: picked, cwd: cwd, answer: answer)
        _ = try writeResumedLog(sessionID: first, cwd: cwd, answer: "the first conversation")
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let pid: Int32 = 2_000_000_001
        try json(["pid": pid, "sessionId": picked, "cwd": cwd, "version": "2.1.339", "kind": "interactive", "status": "idle"])
            .write(to: sessions.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        // The first conversation's log is the newer file: the registration, not the newest log, decides.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: pickedLog.path)

        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "MR review", label: nil,
            program_name: "claude", cwd: cwd, cols: 120, rows: 40, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let screen = "  - `apps/demo-desktop/docs/topic-1.md`：文档仍写旧的构建顺序\n\n❯ \n"
        let transcript = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: screen, homeDir: home.path).transcript
        XCTAssertEqual(transcript.source, "track_a_claude")
        XCTAssertEqual(URL(fileURLWithPath: transcript.source_path ?? "").lastPathComponent, "\(picked).jsonl")
        XCTAssertEqual(transcript.turns.map(\.kind), [.user, .assistant])
        let last = try XCTUnwrap(transcript.turns.last)
        XCTAssertEqual(last.text, answer, "the whole answer, not its first 6,000 characters")
        XCTAssertEqual(last.resolvedSteps.last { $0.kind == .text }?.text, answer)
        XCTAssertFalse(last.text.hasSuffix("…"))
        XCTAssertTrue(last.text.hasSuffix("- 各条构建线的输出目录互相独立；以 CI 为准。"))
    }

    /// An answer past the limit is cut, and says so in words; the cut is found again by its line.
    func testAnAnswerPastTheLimitSaysItWasCut() throws {
        let answer = Self.longReview(minimum: DeckLocalTrackAReader.messageTextLimit + 5_000)
        let dir = home.appendingPathComponent("p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("s.jsonl")
        try [
            json(["type": "user", "uuid": "u", "message": ["role": "user", "content": "review"]]),
            json(["type": "assistant", "uuid": "a", "parentUuid": "u",
                  "message": ["role": "assistant", "model": "claude-opus-5-5", "content": [["type": "text", "text": answer]]]]),
        ].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let last = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: url)?.last)
        let shown = last.text
        XCTAssertEqual(last.resolvedSteps.last { $0.kind == .text }?.text, shown, "the step and the turn cut alike, once")
        XCTAssertTrue(shown.hasSuffix("共 \(answer.count) 字）"), String(shown.suffix(80)).debugDescription)
        XCTAssertTrue(shown.contains("消息太长"))
        let kept = try XCTUnwrap(DeckLocalTrackAReader.keptHead(ofCutMessage: shown))
        XCTAssertEqual(kept.count, DeckLocalTrackAReader.messageTextLimit)
        XCTAssertTrue(answer.hasPrefix(kept))
        XCTAssertNil(DeckLocalTrackAReader.keptHead(ofCutMessage: answer), "a message shown whole is not a cut one")
        XCTAssertEqual(DeckLocalTrackAReader.truncateMessage("短消息"), "短消息")
    }

    /// A prompt a host's server cut the old way ("…") still matches the prompt Deck sent.
    func testAPromptCutWithABareEllipsisStillMatches() {
        let long = String(repeating: "很长的提示词，", count: 700)
        let prompt = DeckPendingPrompt(id: "p", text: long, sentAt: Date(), knownTurnIDs: [], ahead: 0)
        let turn = DeckTranscriptTurn(id: "u", kind: .user, text: String(long.prefix(4000)) + "…")
        XCTAssertEqual(DeckPendingPromptMatch.match([prompt], turns: [turn]).turnByPrompt, ["p": "u"])
    }

    /// A conversation read off the screen starts where the screen does, usually inside an
    /// answer: a marker on top says so, rather than showing that part as the whole message.
    /// The server's screen reading (a remote host's) gets the same marker, once.
    func testAConversationReadOffTheScreenSaysSo() {
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "MR review", label: nil,
            program_name: "zsh", cwd: "", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let screen = """
        - 资源组装提前发布：native 还在编译时资源组装就开始了。
        - 文档未同步：
          - apps/demo-desktop/docs/symbol-upload.md、pack

        ❯
        """
        let built = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: screen)
        XCTAssertEqual(built.turns.first?.kind, .notice)
        XCTAssertEqual(built.turns.first?.id, DeckTranscriptFallback.screenNoticeID)
        XCTAssertEqual(built.turns.dropFirst().first?.kind, .assistant)
        let applied = DeckAgentInterstitial.applied(to: built, screen: screen)
        XCTAssertEqual(applied.turns.filter { $0.kind == .notice }.count, 1, "marked once")

        var fromServer = built
        fromServer.turns = Array(built.turns.dropFirst())
        XCTAssertEqual(DeckAgentInterstitial.applied(to: fromServer, screen: screen).turns.first?.id, DeckTranscriptFallback.screenNoticeID)

        // Not on the agent's own log, and not over prompts alone.
        var fromLog = fromServer
        fromLog.source = "track_a_claude"
        XCTAssertNotEqual(DeckAgentInterstitial.applied(to: fromLog, screen: screen).turns.first?.kind, .notice)
        XCTAssertEqual(DeckTranscriptFallback.withScreenNotice([DeckTranscriptTurn(id: "u", kind: .user, text: "hi")]).count, 1)
    }
}
