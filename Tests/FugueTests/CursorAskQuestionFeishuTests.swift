import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue

final class CursorAskQuestionFeishuTests: XCTestCase {
    private let singleScreen = """
    ╭──────────────────────────────────────────────────────────────────────╮
    │ 选择分支策略                                                          │
    │                                                                      │
    │ Question 1 of 2                                                      │
    │ 1. 应该在哪里进行修改？                                              │
    │                                                                      │
    │   › [ ] 直接在现有工作树中修改                                       │
    │     [ ] 新建独立 worktree                                            │
    │     [ ] Other: (type to answer)                                      │
    │                                                                      │
    │ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
    ╰──────────────────────────────────────────────────────────────────────╯
    → Answer questions (Enter to select/next, Esc to skip)
    """

    private let multiScreen = """
    ╭──────────────────────────────────────────────────────────────────────╮
    │ 确认优化目标                                                          │
    │                                                                      │
    │ Question 1 of 1                                                      │
    │ 1. 要优化哪些模块？ (multi-select)                                   │
    │                                                                      │
    │   › [ ] FugueDeck                                                    │
    │     [ ] fugue-server                                                 │
    │     [ ] build.sh                                                     │
    │     [ ] Other: (type to answer)                                      │
    │                                                                      │
    │ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
    ╰──────────────────────────────────────────────────────────────────────╯
    → Answer questions (Enter to select/next, Esc to skip)
    """

    func testParsesScreenAndTextRepliesAndDetectsInteractivePromptLines() throws {
        let single = try XCTUnwrap(CursorAskQuestionParser.parseScreen(singleScreen))
        XCTAssertEqual(single.title, "选择分支策略")
        XCTAssertEqual(single.questionIndex, 0)
        XCTAssertEqual(single.totalQuestions, 2)
        XCTAssertFalse(single.allowMultiple)
        XCTAssertEqual(single.options.map(\.label), ["直接在现有工作树中修改", "新建独立 worktree"])

        XCTAssertEqual(CursorAskQuestionParser.parseTextReply("2", for: single), .pick([1]))
        XCTAssertEqual(CursorAskQuestionParser.parseTextReply("跳过", for: single), .skip)
        XCTAssertEqual(CursorAskQuestionParser.parseTextReply("用新分支 feat/perf", for: single), .custom("用新分支 feat/perf"))

        let multi = try XCTUnwrap(CursorAskQuestionParser.parseScreen(multiScreen))
        XCTAssertTrue(multi.allowMultiple)
        XCTAssertEqual(CursorAskQuestionParser.parseTextReply("1, 3", for: multi), .pick([0, 2]))
        XCTAssertEqual(CursorAskQuestionParser.parseTextReply("1、2", for: multi), .pick([0, 1]))

        // Feishu Track B prompt detector recognizes Cursor's live AskQuestion lines.
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isInteractivePromptLine(trimmed: "│ Question 1 of 2 │"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isInteractivePromptLine(trimmed: "│   › [ ] FugueDeck │"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isInteractivePromptLine(trimmed: "→ Answer questions (Enter to select/next, Esc to skip)"))
    }

    func testFeishuCardBuilderRendersSingleSelectButtonsAndMultiSelectForm() throws {
        let single = try XCTUnwrap(CursorAskQuestionParser.parseScreen(singleScreen))
        let singleCard = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Cursor",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .blocked,
            terminalText: "请先确认策略",
            blockID: "block:11111111-1111-1111-1111-111111111111",
            allowInboundControl: true,
            cursorQuestion: single
        )
        let singleJSON = String(decoding: try JSONSerialization.data(withJSONObject: singleCard), as: UTF8.self)
        XCTAssertTrue(singleJSON.contains("cursor_question_pick"))
        XCTAssertTrue(singleJSON.contains("cursor_question_submit"))
        XCTAssertTrue(singleJSON.contains("直接在现有工作树中修改"))
        XCTAssertTrue(singleJSON.contains("跳过 (Esc)"))

        let multi = try XCTUnwrap(CursorAskQuestionParser.parseScreen(multiScreen))
        let multiCard = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Cursor",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .blocked,
            terminalText: "",
            blockID: "block:11111111-1111-1111-1111-111111111111",
            allowInboundControl: true,
            cursorQuestion: multi
        )
        let multiJSON = String(decoding: try JSONSerialization.data(withJSONObject: multiCard), as: UTF8.self)
        XCTAssertTrue(multiJSON.contains("cursor_q_multi_form"))
        XCTAssertTrue(multiJSON.contains("opt_0"))
        XCTAssertTrue(multiJSON.contains("opt_2"))
        XCTAssertTrue(multiJSON.contains("custom_answer"))
        XCTAssertTrue(multiJSON.contains("cursor_question_submit"))
    }

    func testUnifiedParserHandlesClaudeCodexAndAntigravityQuestionsForFeishu() throws {
        // 1. Claude Code AskUserQuestion multi-select picker
        let claudeScreen = """
        ──────────────────────────────────────────────────────────
        请选择要启用的功能？
        ❯ 1. ☐ Auth
          2. ☐ Metrics
          3. Type something.
          4. Next
        Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        let claudeQ = try XCTUnwrap(AgentInteractiveQuestionParser.parseScreen(claudeScreen, agentHint: .claude))
        XCTAssertEqual(claudeQ.pickerKind, .claude)
        XCTAssertTrue(claudeQ.allowMultiple)
        XCTAssertEqual(claudeQ.options.map(\.label), ["Auth", "Metrics"])
        // Pick Auth (0) and Metrics (1): Space, Down, Space, Down (Type something=2), Down (Next=3), Enter.
        let claudeKeys = AgentInteractiveQuestionParser.keyActions(for: claudeQ, selectedIndices: [0, 1], customText: nil)
        XCTAssertEqual(claudeKeys, [.key("space"), .key("down"), .key("space"), .key("down"), .key("down"), .key("enter")])

        // 2. Codex / TRAE request_user_input picker
        let codexScreen = """
        Question 1/2 (2 unanswered)
        应该修改哪个目录？
        ❯ 1. Sources/Fugue
          2. Sources/FugueDeck
          3. None of the above
        Optionally, add details in notes (tab) · Enter to submit
        """
        let codexQ = try XCTUnwrap(AgentInteractiveQuestionParser.parseScreen(codexScreen, agentHint: .codex))
        XCTAssertEqual(codexQ.pickerKind, .codex)
        XCTAssertEqual(codexQ.questionIndex, 0)
        XCTAssertEqual(codexQ.totalQuestions, 2)
        XCTAssertEqual(codexQ.options.map(\.label), ["Sources/Fugue", "Sources/FugueDeck"])
        let codexCustomKeys = AgentInteractiveQuestionParser.keyActions(for: codexQ, selectedIndices: [], customText: "server/")
        XCTAssertEqual(codexCustomKeys, [.key("down"), .key("down"), .key("enter"), .text("server/"), .key("enter")])

        // 3. Antigravity ask_question picker
        let agyScreen = """
        Question 1/2: 想要哪种风格？
          1. 现代极简
        ❯ 2. 霓虹赛博
          3. 其他
        Enter to select · Esc to cancel
        """
        let agyQ = try XCTUnwrap(AgentInteractiveQuestionParser.parseScreen(agyScreen, agentHint: .agy))
        XCTAssertEqual(agyQ.pickerKind, .agy)
        XCTAssertEqual(agyQ.highlightedIndex, 1)
        XCTAssertEqual(agyQ.options.map(\.label), ["现代极简", "霓虹赛博"])
        // Pick option 0 from highlighted 1 -> Up, Enter
        let agyKeys = AgentInteractiveQuestionParser.keyActions(for: agyQ, selectedIndices: [0], customText: nil)
        XCTAssertEqual(agyKeys, [.key("up"), .key("enter")])
    }

    /// Claude Code 2.1.340's multi-select picker (tmux capture-pane): no "Enter to select" in
    /// its footer, "[ ]"/"[✔]" boxes, "Type something else", an unnumbered "Submit".
    func testClaude2_1_340MultiSelectPickerIsAnsweredFromFeishu() throws {
        let screen = """
        ────────────────────────────────────────────────────────────────────────────────
          Ask · Sound

          Which sounds should change?
            1. [✔] Reveal
                   when the wheel stops
          ❯ 2. [ ] Correct
                   stamp and confetti
            3. [ ] Wrong
                   card shake
            4. [ ] Type something else
               Submit

          ↑/↓ to navigate · Space to toggle · Esc to cancel
        """
        let q = try XCTUnwrap(AgentInteractiveQuestionParser.parseScreen(screen, agentHint: .claude))
        XCTAssertEqual(q.pickerKind, .claude)
        XCTAssertTrue(q.allowMultiple)
        XCTAssertEqual(q.prompt, "Which sounds should change?")
        XCTAssertEqual(q.options.map(\.label), ["Reveal", "Correct", "Wrong"])
        XCTAssertEqual(q.options.map(\.isSelected), [true, false, false])
        XCTAssertEqual(q.highlightedIndex, 1)
        // Wrong (2) and text of the user's own, from the cursor on row 1: Down, Space, Down,
        // type (which checks the row), Down to "Submit", Enter.
        XCTAssertEqual(
            AgentInteractiveQuestionParser.keyActions(for: q, selectedIndices: [2], customText: "finger rests"),
            [.key("down"), .key("space"), .key("down"), .text("finger rests"), .key("down"), .key("enter")]
        )
        XCTAssertTrue(AgentInteractiveQuestionParser.isAgentQuestionLine("↑/↓ to navigate · Space to toggle · Esc to cancel"))
        XCTAssertTrue(AgentInteractiveQuestionParser.isAgentQuestionLine("4. [ ] Type something else"))
    }
}
