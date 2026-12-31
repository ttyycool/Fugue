import XCTest
@testable import FugueDeck

/// Codex's async tools (`request_user_input_async`, `send_message_to_user_async`, codex 0.179) in
/// synthetic rollouts: the question reads as Claude Code's AskUserQuestion row and waits as the
/// question card (`codex_async`) until the user's reply, which marks the row answered and reads as
/// the answer, never as its tagged JSON; the card's answer is Codex's own reply message, the same
/// bytes fugue-server writes (`fugue_agents::codex_ask`).
final class DeckCodexAsyncQuestionTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("codex-ask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func line(_ record: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: record), as: UTF8.self)
    }

    private func write(_ records: [[String: Any]], name: String = "rollout.jsonl") throws -> URL {
        let path = scratch.appendingPathComponent(name)
        try records.map(line).joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        return path
    }

    private func completed(_ item: [String: Any]) -> [String: Any] {
        ["type": "event_msg", "payload": ["type": "item_completed", "turn_id": "t1", "item": item]]
    }

    private func user(_ text: String, id: String = "u1") -> [String: Any] {
        completed(["type": "UserMessage", "id": id, "content": [["type": "text", "text": text]]])
    }

    private let questions: [[String: Any]] = [["title": "Which region should the demo run in?", "options": ["us-east", "eu-west"]]]

    private func asked() -> [[String: Any]] {
        let args = String(decoding: try! JSONSerialization.data(withJSONObject: ["questions": questions]), as: UTF8.self)
        return [
            user("Set up the demo environment", id: "u0"),
            ["type": "response_item", "payload": ["type": "function_call", "name": "request_user_input_async", "call_id": "call_ask1", "arguments": args]],
            completed(["type": "AgentMessage", "id": "call_ask1", "phase": "final_answer", "delivery": "async", "questions": questions,
                       "content": [["type": "Text", "text": "Which region should the demo run in?\n- us-east\n- eu-west"]]]),
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_ask1", "output": "{\"accepted\":true}"]],
            ["type": "response_item", "payload": ["type": "function_call", "name": "send_message_to_user_async", "call_id": "call_msg1",
                                                  "arguments": "{\"message\":\"Provisioning takes about 5 minutes.\"}"]],
            completed(["type": "AgentMessage", "id": "call_msg1", "phase": "final_answer", "delivery": "async",
                       "content": [["type": "Text", "text": "Provisioning takes about 5 minutes."]]]),
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_msg1", "output": "{\"accepted\":true}"]],
        ]
    }

    func testRepeatedQuestionChecksReuseAnUnchangedRolloutAndObserveWrites() throws {
        let path = scratch.appendingPathComponent("large.jsonl")
        let row = line(["type": "response_item", "payload": ["output": String(repeating: "x", count: 4096)]]) + "\n"
        try String(repeating: row, count: 512).write(to: path, atomically: true, encoding: .utf8)
        func check() {
            XCTAssertNil(DeckCodexTerminalQuestion.pendingQuestion(inRolloutFile: path))
            XCTAssertNil(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "codex"))
        }
        let start = CFAbsoluteTimeGetCurrent()
        check()
        let warm = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 { check() }
        let end = CFAbsoluteTimeGetCurrent()
        print("Question checks (ms), first: \((warm - start) * 1000), five repeats: \((end - warm) * 1000)")
        XCTAssertLessThan(end - warm, max(0.05, warm - start))
        let file = try FileHandle(forWritingTo: path)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(asked().map(line).joined(separator: "\n").utf8))
        for agent in ["codex", "traex"] {
            XCTAssertEqual(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: agent)?.picker_kind, agent + "_async")
        }
        try file.write(contentsOf: Data(("\n" + line(user("continue"))).utf8))
        check()
    }

    func testReplacingRolloutAtSamePathInvalidatesBothPickers() throws {
        let call: [String: Any] = ["type": "function_call", "name": "request_user_input", "call_id": "sync",
                                   "arguments": ["questions": [["question": "Where?"]]]]
        let path = try write([call])
        XCTAssertEqual(DeckCodexTerminalQuestion.pendingQuestion(inRolloutFile: path)?.tool_use_id, "sync")
        XCTAssertNil(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "codex"))
        _ = try write(asked())
        XCTAssertNil(DeckCodexTerminalQuestion.pendingQuestion(inRolloutFile: path))
        XCTAssertEqual(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "codex")?.tool_use_id, "call_ask1")
    }

    func testTheQuestionIsARowAndACardUntilTheReply() throws {
        var records = asked()
        var path = try write(records)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        let steps = turns[1].steps
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps[0].tool?.name, "AskUserQuestion")
        XCTAssertEqual(steps[0].tool?.detail, "Which region should the demo run in?")
        XCTAssertEqual(steps[0].tool?.output, "Which region should the demo run in?\n  · us-east\n  · eu-west",
                       "the call's {\"accepted\":true} is no answer")
        XCTAssertNil(steps[0].tool?.resultSummary)
        XCTAssertEqual(steps[1].kind, .text)
        XCTAssertEqual(steps[1].text, "Provisioning takes about 5 minutes.")

        let pending = try XCTUnwrap(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "codex"))
        XCTAssertEqual(pending.tool_use_id, "call_ask1")
        XCTAssertEqual(pending.picker_kind, "codex_async")
        XCTAssertTrue(pending.isAsyncQuestion)
        XCTAssertFalse(pending.supportsSkip)
        XCTAssertEqual(pending.agentDisplayName, "Codex")
        XCTAssertEqual(pending.questions[0].options.map(\.label), ["us-east", "eu-west"])

        let reply = DeckCodexAsyncQuestion.replyText(callID: "call_ask1", answers: [(0, "Which region should the demo run in?", "eu-west")])
        records += [
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": reply]]]],
            user(reply, id: "u2"),
            completed(["type": "AgentMessage", "id": "m2", "phase": "final_answer", "content": [["type": "Text", "text": "Using eu-west."]]]),
        ]
        path = try write(records, name: "rollout-answered.jsonl")
        XCTAssertNil(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "codex"))
        let answered = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: path))
        XCTAssertEqual(answered[1].steps[0].tool?.resultSummary, "eu-west")
        XCTAssertEqual(answered[2].kind, .user)
        XCTAssertEqual(answered[2].text, "eu-west")
        XCTAssertFalse(answered.contains { $0.text.contains("send_user_message_question_reply") })
    }

    /// A rollout without item events (an older CLI) shows the calls themselves; a plain prompt
    /// answers a question too; TRAE's card says TRAE.
    func testOlderRolloutsAndPlainPrompts() throws {
        let legacy = asked().filter { record in
            ((record["payload"] as? [String: Any])?["type"] as? String) != "item_completed"
        }
        let path = try write(legacy)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: path))
        let steps = turns.flatMap(\.steps)
        XCTAssertEqual(steps.compactMap(\.tool?.name), ["AskUserQuestion"])
        XCTAssertEqual(steps.compactMap(\.text).last, "Provisioning takes about 5 minutes.")
        let pending = try XCTUnwrap(DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: path, agent: "traex"))
        XCTAssertEqual(pending.picker_kind, "traex_async")
        XCTAssertEqual(pending.agentDisplayName, "TRAE")
        let lines = (asked() + [user("hold off, the VPN is down", id: "u9")]).map(line)
        XCTAssertNil(DeckCodexAsyncQuestion.pendingQuestion(inRolloutLines: lines, agent: "codex"))
    }

    /// The card's answer, and the reply format (the same bytes as fugue-server's `reply_text`):
    /// own words over an option, sorted keys, the question item id as Codex writes it.
    func testTheCardsAnswerIsCodexsReplyMessage() throws {
        let pending = DeckCodexAsyncQuestion.pendingQuestion(
            callID: "call_q1",
            questions: [.init(title: "Which one?", options: ["The first", "The second"]), .init(title: "Why?", options: [])],
            agent: "codex")
        let answer = DeckClaudeQuestionAnswer(selected: [[1], []], custom: [nil, "-because"])
        XCTAssertTrue(answer.isComplete(for: pending))
        let entries = answer.asyncReplyEntries(for: pending)
        let text = DeckCodexAsyncQuestion.replyText(callID: pending.tool_use_id, answers: entries)
        XCTAssertEqual(text, "<send_user_message_question_reply>\n"
            + "[{\"answer\":\"The second\",\"question\":\"Which one?\",\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_q1\\\",0]\"},"
            + "{\"answer\":\"-because\",\"question\":\"Why?\",\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_q1\\\",1]\"}]\n"
            + "</send_user_message_question_reply>")
        let parsed = try XCTUnwrap(DeckCodexAsyncQuestion.parseReply(text))
        XCTAssertEqual(parsed.map(\.callID), ["call_q1", "call_q1"])
        XCTAssertEqual(parsed.map(\.index), [0, 1])
        XCTAssertEqual(DeckCodexAsyncQuestion.replySummary(parsed), "Which one?: The second\nWhy?: -because")
        XCTAssertTrue(DeckPromptDelivery.canQueue(text), "the reply goes through Codex's queue like a prompt")
        // Codex's own reply, keys in another order, is read the same.
        let codexOwn = "<send_user_message_question_reply>\n[{\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_z\\\",0]\",\"question\":\"Q\",\"answer\":\"A\"}]\n</send_user_message_question_reply>"
        XCTAssertEqual(DeckCodexAsyncQuestion.parseReply(codexOwn)?.first?.answer, "A")
        XCTAssertNil(DeckCodexAsyncQuestion.parseReply("a plain prompt"))
    }
}
