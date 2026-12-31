import XCTest
@testable import FugueDeck

/// Codex / TRAE / Claude Code failing a turn (usage limit, auth, network): the error is a row of
/// the conversation and the thread is in error, not idle.
final class DeckAgentErrorTests: XCTestCase {
    /// As Codex 0.174's `thread/read` returns a turn that hit the usage limit (from this machine).
    static let failedTurn: [String: Any] = [
        "id": "01a24f9c-f071-73b1-ad38-f859b375d8bc",
        "status": "failed",
        "error": [
            "message": "You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 4:45 PM.",
            "codexErrorInfo": "usageLimitExceeded",
            "additionalDetails": NSNull(),
        ] as [String: Any],
        "items": [
            ["type": "userMessage", "id": "u1", "content": [["type": "text", "text": "Reply with exactly: CX-PONG"]]],
        ],
    ]

    func testAFailedAppServerTurnEndsWithItsError() throws {
        let turns = DeckAppServerClient.parseTurns(from: [Self.failedTurn])
        XCTAssertEqual(turns.map(\.kind), [.user, .system])
        let error = try XCTUnwrap(turns.last)
        XCTAssertEqual(error.id, "01a24f9c-f071-73b1-ad38-f859b375d8bc-error")
        XCTAssertTrue(error.text.contains("usage limit"))
        XCTAssertTrue(error.text.contains("try again at 4:45 PM"), "the reset time stays in the message")

        var ok = Self.failedTurn
        ok["status"] = "completed"
        ok["error"] = NSNull()
        XCTAssertEqual(DeckAppServerClient.parseTurns(from: [ok]).map(\.kind), [.user])
    }

    func testTurnErrorTextKeepsDetails() {
        XCTAssertEqual(DeckAppServerClient.turnErrorText(["message": "stream disconnected", "additionalDetails": "error sending request"]),
                       "stream disconnected\nerror sending request")
        XCTAssertNil(DeckAppServerClient.turnErrorText(["message": "  "]))
        XCTAssertNil(DeckAppServerClient.turnErrorText(nil))
    }

    /// A Codex / TRAE rollout (terminal tab): Codex 0.174 logs the failure on `task_complete`.
    func testACodexRolloutShowsTheTurnsError() throws {
        let lines: [[String: Any]] = [
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "event_msg", "payload": [
                "type": "item_completed", "thread_id": "th", "turn_id": "t1",
                "item": ["type": "UserMessage", "id": "u1", "content": [["type": "text", "text": "Reply with exactly: CX-PONG"]]],
            ] as [String: Any]],
            ["type": "event_msg", "payload": [
                "type": "task_complete", "turn_id": "t1", "last_agent_message": NSNull(),
                "error": [
                    "message": "You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 4:45 PM.",
                    "codex_error_info": "usage_limit_exceeded",
                ],
            ] as [String: Any]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t2", "last_agent_message": "fine", "error": NSNull()] as [String: Any]],
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        try lines.map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }
            .joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: url))
        XCTAssertEqual(turns.map(\.kind), [.user, .system])
        XCTAssertEqual(turns.last?.id, "codex-err-t1")
        XCTAssertTrue(turns.last?.text.contains("try again at 4:45 PM") == true)
        XCTAssertEqual(DeckLocalTrackAReader.settledActivity(.idle, turns: turns), .error)
        XCTAssertEqual(DeckLocalTrackAReader.settledActivity(.working, turns: turns), .working)
        XCTAssertEqual(DeckLocalTrackAReader.settledActivity(.idle, turns: Array(turns.dropLast())), .idle)
        XCTAssertEqual(DeckLocalTrackAReader.settledActivity(.done, turns: turns), .error)
    }

    /// Live: Codex's `error` notification and the failed `turn/completed` after it give one row,
    /// and the thread is in error. A retried error gives none.
    @MainActor
    func testAppServerErrorNotificationsMarkTheThreadFailed() throws {
        let control = NSTemporaryDirectory() + "deck-err-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "th1")
        let error: [String: Any] = [
            "message": "You’ve hit your usage limit. … try again at 4:45 PM.",
            "codexErrorInfo": "usageLimitExceeded",
        ]

        store.handleAppServerNotification(provider: .codex, method: "turn/started",
                                          params: ["threadId": "th1", "turn": ["id": "turn1", "status": "inProgress"]])
        store.handleAppServerNotification(provider: .codex, method: "error",
                                          params: ["threadId": "th1", "turnId": "turn1", "willRetry": true,
                                                   "error": ["message": "Reconnecting… 1/5"]])
        XCTAssertEqual(store.threadActivityByKey[key], .working)
        XCTAssertFalse(store.appServerTranscripts[key]?.turns.contains { $0.kind == .system } == true)

        store.handleAppServerNotification(provider: .codex, method: "error",
                                          params: ["threadId": "th1", "turnId": "turn1", "willRetry": false, "error": error])
        store.handleAppServerNotification(provider: .codex, method: "turn/completed",
                                          params: ["threadId": "th1", "turn": ["id": "turn1", "status": "failed", "error": error]])
        let turns = try XCTUnwrap(store.appServerTranscripts[key]?.turns)
        XCTAssertEqual(turns.filter { $0.kind == .system }.map(\.text), ["You’ve hit your usage limit. … try again at 4:45 PM."])
        XCTAssertEqual(turns.last?.id, "turn1-error")
        XCTAssertEqual(store.threadActivityByKey[key], .error)
        XCTAssertEqual(store.appServerTranscripts[key]?.activity, .error)
    }
}
