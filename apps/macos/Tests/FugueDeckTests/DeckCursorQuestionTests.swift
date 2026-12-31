import Foundation
import XCTest
@testable import FugueDeck

final class DeckCursorQuestionTests: XCTestCase {
    private let sampleMultiScreen = """
    ╭──────────────────────────────────────────────────────────────────────╮
    │ 确认性能优化目标与工作区策略                                          │
    │                                                                      │
    │ Question 1 of 2                                                      │
    │ 1. 你希望把哪一块做到极致提速？ (multi-select)                       │
    │                                                                      │
    │   › [ ] FugueDeck 运行时性能                                         │
    │     [ ] Fugue 终端与远程主机                                         │
    │     [ ] fugue-server Rust 服务端                                     │
    │     [ ] Other: (type to answer)                                      │
    │                                                                      │
    │ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
    ╰──────────────────────────────────────────────────────────────────────╯
    → Answer questions (Enter to select/next, Esc to skip)
    """

    private let sampleSingleScreenHighlightedSecond = """
    ╭──────────────────────────────────────────────────────────────────────╮
    │ Clarifying Questions                                                 │
    │                                                                      │
    │ Question 2 of 2                                                      │
    │ 2. 应该在哪里进行修改？                                              │
    │                                                                      │
    │     [ ] 直接在现有工作树中修改                                       │
    │   › [ ] 新建独立 worktree                                            │
    │     [ ] Other: (type to answer)                                      │
    │                                                                      │
    │ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
    ╰──────────────────────────────────────────────────────────────────────╯
    → Answer questions (Enter to select/next, Esc to skip)
    """

    func testParsesMultiSelectScreenExcludingBuiltInOtherRow() throws {
        let q = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(onScreen: sampleMultiScreen))
        XCTAssertTrue(q.isCursor)
        XCTAssertEqual(q.current_question, 0)
        XCTAssertEqual(q.total_questions, 2)
        XCTAssertEqual(q.highlighted_option, 0)
        XCTAssertEqual(q.questions.count, 1)
        let first = try XCTUnwrap(q.questions.first)
        XCTAssertTrue(first.multi_select)
        XCTAssertEqual(first.question, "你希望把哪一块做到极致提速？")
        XCTAssertEqual(first.options.map(\.label), [
            "FugueDeck 运行时性能",
            "Fugue 终端与远程主机",
            "fugue-server Rust 服务端"
        ])
    }

    func testParsesNonZeroHighlightedRowAndSingleSelectScreen() throws {
        let q = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(onScreen: sampleSingleScreenHighlightedSecond))
        XCTAssertEqual(q.current_question, 1)
        XCTAssertEqual(q.total_questions, 2)
        XCTAssertEqual(q.highlighted_option, 1)
        let first = try XCTUnwrap(q.questions.first)
        XCTAssertFalse(first.multi_select)
        XCTAssertEqual(first.question, "应该在哪里进行修改？")
        XCTAssertEqual(first.options.count, 2)
    }

    func testStaleScrollbackBoxAboveIdleComposerIsIgnored() {
        let stale = sampleMultiScreen + "\n→ Add a follow-up — /plan to review and build\n"
        XCTAssertNil(DeckCursorQuestion.pendingQuestion(onScreen: stale))
    }

    func testStorePendingQuestionStripsTrailingOtherAndClearsOnToolResult() throws {
        let askMsg: [String: Any] = [
            "role": "assistant",
            "content": [[
                "type": "tool-call",
                "toolCallId": "call_ask_1",
                "toolName": "AskQuestion",
                "args": [
                    "title": "选择策略",
                    "questions": [[
                        "id": "q1",
                        "prompt": "要怎么做？",
                        "allow_multiple": false,
                        "options": [
                            ["id": "a", "label": "方案 A"],
                            ["id": "b", "label": "方案 B"],
                            ["id": "other", "label": "Other"]
                        ]
                    ]]
                ]
            ]]
        ]
        let pending = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(inCursorMessages: [askMsg]))
        XCTAssertTrue(pending.isCursor)
        XCTAssertEqual(pending.tool_use_id, "call_ask_1")
        XCTAssertEqual(pending.questions.first?.options.map(\.label), ["方案 A", "方案 B"])

        let resultMsg: [String: Any] = [
            "role": "tool",
            "content": [[
                "type": "tool-result",
                "toolCallId": "call_ask_1",
                "toolName": "AskQuestion",
                "result": "User questions responses:\nQuestion q1: Selected option(s) a"
            ]]
        ]
        XCTAssertNil(DeckCursorQuestion.pendingQuestion(inCursorMessages: [askMsg, resultMsg]))
    }

    func testPickerActionsMatchCursorKeySemantics() throws {
        // Multi-select: pick index 0 and 2 from cursor 0 -> Space, Down, Down, Enter (no extra Review Enter!)
        let multiQ = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(onScreen: sampleMultiScreen))
        let multiActions = DeckCursorQuestion.pickerActions(
            for: multiQ,
            answer: DeckClaudeQuestionAnswer(selected: [[0, 2]])
        )
        XCTAssertEqual(multiActions, [.key("space"), .key("down"), .key("down"), .key("enter")])

        // Multi-select with custom text: pick index 1 + custom -> Down, Space, Down, Down (to Other at idx 3), text, Enter
        let multiCustom = DeckCursorQuestion.pickerActions(
            for: multiQ,
            answer: DeckClaudeQuestionAnswer(selected: [[1]], custom: ["还有网络层"])
        )
        XCTAssertEqual(multiCustom, [.key("down"), .key("space"), .key("down"), .key("down"), .text("还有网络层"), .key("enter")])

        // Single-select starting from highlighted=1 choosing option 0 -> Up, Enter
        let singleQ = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(onScreen: sampleSingleScreenHighlightedSecond))
        let singleActions = DeckCursorQuestion.pickerActions(
            for: singleQ,
            answer: DeckClaudeQuestionAnswer(selected: [[0]])
        )
        XCTAssertEqual(singleActions, [.key("up"), .key("enter")])

        // Skip -> Escape
        let skipActions = DeckCursorQuestion.pickerActions(
            for: singleQ,
            answer: DeckClaudeQuestionAnswer(selected: []),
            skip: true
        )
        XCTAssertEqual(skipActions, [.key("escape")])
    }

    func testDeliverTypesExpectedSequenceIntoCursorPicker() async throws {
        let q = try XCTUnwrap(DeckCursorQuestion.pendingQuestion(onScreen: sampleSingleScreenHighlightedSecond))
        final class Recorder: @unchecked Sendable {
            var events: [String] = []
        }
        let rec = Recorder()
        let screen = sampleSingleScreenHighlightedSecond
        let driver = DeckStore.ClaudeTerminalDriver(
            key: { rec.events.append("key:\($0)") },
            raw: { rec.events.append("raw:\($0)") },
            screen: { screen }
        )
        try await DeckCursorQuestion.deliver(
            DeckClaudeQuestionAnswer(selected: [[]], custom: ["自定义路径"]),
            to: q,
            driver: driver,
            stillPending: { true },
            pause: { _ in }
        )
        // Starting on highlighted=1, Other row is index 2 -> Down, type text, Enter.
        XCTAssertEqual(rec.events, ["key:down", "raw:自定义路径", "key:enter"])
    }

    func testCursorQueuedMessagesShowAsQueuedAndUpdateAfterInlineEdit() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cursor-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // User sent "first prompt" (in store.db) and queued "old queued text" (in prompt_history.json).
        let history = ["old queued text", "first prompt"]
        try JSONSerialization.data(withJSONObject: history)
            .write(to: folder.appendingPathComponent("prompt_history.json"))
        let existingTurns = [DeckTranscriptTurn(id: "cursor-u-1", kind: .user, text: "first prompt")]

        // 1. Live `┌─ follow-ups ───┐` banner shows the queued message -> tagged with `deck-queued-` ("排队中").
        let screenBeforeEdit = """
        ┌─ follow-ups ──────────────────────────────────────────────────────────┐
        │ ○ old queued text                                                     │
        │ enter send now · ↑ select/edit · esc cancel                           │
        └───────────────────────────────────────────────────────────────────────┘
        → Add a follow-up                                          ctrl+c to stop
        """
        let before = DeckLocalTrackAReader.cursorTypedPrompts(
            chat: folder,
            turns: existingTurns,
            agentStarted: Date().addingTimeInterval(-10),
            screen: screenBeforeEdit,
            isWorking: true
        )
        XCTAssertEqual(before.map(\.text), ["old queued text"])
        XCTAssertTrue(DeckPendingPrompt.isQueuedTurnID(before[0].id))

        // 2. User edits the queued message via `↑` in Cursor (`prompt_history.json` still has "old queued text"!).
        let screenAfterEdit = """
        ┌─ follow-ups ──────────────────────────────────────────────────────────┐
        │ ○ updated queued message · steering                                   │
        │ enter send now · ↑ select/edit · esc cancel                           │
        └───────────────────────────────────────────────────────────────────────┘
        → Add a follow-up                                          ctrl+c to stop
        """
        let after = DeckLocalTrackAReader.cursorTypedPrompts(
            chat: folder,
            turns: existingTurns,
            agentStarted: Date().addingTimeInterval(-10),
            screen: screenAfterEdit,
            isWorking: true
        )
        XCTAssertEqual(after.map(\.text), ["updated queued message"])
        XCTAssertTrue(DeckPendingPrompt.isQueuedTurnID(after[0].id))
        XCTAssertNotEqual(before[0].id, after[0].id)
    }

    func testAntigravityAndCodexTerminalQuestionsAreDetectedAndCleared() throws {
        // Antigravity `ask_question` in transcript.jsonl
        let agyLine = #"{"step_index":12,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"ask_question","args":{"questions":[{"question":"用哪种渲染管线？","options":["(Recommended) Metal","OpenGL","Other"],"is_multi_select":false}]}}]}"#
        let agyQ = try XCTUnwrap(DeckAntigravityQuestion.pendingQuestion(inLogLines: [agyLine]))
        XCTAssertEqual(agyQ.picker_kind, "agy")
        XCTAssertEqual(agyQ.agentDisplayName, "Antigravity")
        XCTAssertEqual(agyQ.questions.first?.options.map(\.label), ["(Recommended) Metal", "OpenGL"])
        let agyDone = #"{"step_index":13,"type":"GENERIC","content":"A1: (Recommended) Metal"}"#
        XCTAssertNil(DeckAntigravityQuestion.pendingQuestion(inLogLines: [agyLine, agyDone]))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try agyLine.write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(DeckAntigravityQuestion.pendingQuestion(inLogFile: path), agyQ)
        XCTAssertEqual(DeckAntigravityQuestion.pendingQuestion(inLogFile: path), agyQ)
        try (agyLine + "\n" + agyDone).write(to: path, atomically: true, encoding: .utf8)
        XCTAssertNil(DeckAntigravityQuestion.pendingQuestion(inLogFile: path))
        // The questions are a list in the full log (above); the compact log JSON-encodes them into
        // a string. Either reads the same question, with the same id.
        let agyCompactLine = #"{"step_index":12,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"ask_question","args":{"questions":"[{\"question\":\"用哪种渲染管线？\",\"options\":[\"(Recommended) Metal\",\"OpenGL\",\"Other\"],\"is_multi_select\":false}]"}}]}"#
        XCTAssertEqual(DeckAntigravityQuestion.pendingQuestion(inLogLines: [agyCompactLine]), agyQ)
        XCTAssertEqual(agyQ.tool_use_id, "agy-ask-12-用哪种渲染管线？")

        // Codex/TRAE `request_user_input` in rollout JSONL + live screen
        let codexCall = #"{"type":"response_item","payload":{"type":"function_call","call_id":"call_r1","name":"request_user_input","arguments":"{\"questions\":[{\"id\":\"q1\",\"header\":\"Target\",\"question\":\"选哪个环境？\",\"options\":[{\"label\":\"Dev\"},{\"label\":\"Prod\"}]}]}"}}"#
        let codexQ = try XCTUnwrap(DeckCodexTerminalQuestion.pendingQuestion(inRolloutLines: [codexCall], pickerKind: "codex"))
        XCTAssertEqual(codexQ.picker_kind, "codex")
        XCTAssertEqual(codexQ.questions.first?.options.map(\.label), ["Dev", "Prod"])
        let codexDone = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_r1","output":"Dev"}}"#
        XCTAssertNil(DeckCodexTerminalQuestion.pendingQuestion(inRolloutLines: [codexCall, codexDone], pickerKind: "codex"))

        // Codex picker key sequence for custom text ("None of the above" row at index 2)
        let actions = DeckCodexTerminalQuestion.pickerActions(
            for: codexQ,
            answer: DeckClaudeQuestionAnswer(selected: [[]], custom: ["Staging"])
        )
        XCTAssertEqual(actions, [.key("down"), .key("down"), .key("enter"), .text("Staging"), .key("enter")])
    }
}
