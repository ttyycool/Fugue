import Foundation
import XCTest
@testable import FugueDeck

/// A conversation handed to another agent (user report 2026-12-13): the prompt names the agent
/// and conversation it comes from, so the new agent can read all of it, and Deck shows the
/// user's request alone, not the whole handoff.
final class DeckHandoffPromptTests: XCTestCase {
    private let turns = [
        DeckTranscriptTurn(id: "u-1", kind: .user, text: "想做一个设计"),
        DeckTranscriptTurn(id: "a-1", kind: .assistant, text: "已完成「登录页面」设计。"),
    ]

    func testTheHandoffNamesTheAgentAndConversationItComesFrom() {
        let prompt = DeckStore.buildHandoffPrompt(
            userText: "之前是 gpt 写的水纹，你来改一下",
            sourceAgent: "Codex",
            sourceTitle: "Codex · Effects",
            sourceConversationID: "019b2f6e-1111-7222-8333-444455556666",
            sourceLogPath: "/Users/me/.codex/sessions/2026/12/13/rollout-2026-12-13T09-10-11-019b2f6e-1111-7222-8333-444455556666.jsonl",
            turns: turns
        )
        // English whatever the UI language (user decision 2026-12-19), the whole of it pinned: the
        // Web Shell page writes the same (palette.js `handoffPrompt`).
        XCTAssertEqual(prompt, """
        [Context handoff from Codex: Codex · Effects]
        Previous agent: Codex · Conversation ID: 019b2f6e-1111-7222-8333-444455556666 · Full log: /Users/me/.codex/sessions/2026/12/13/rollout-2026-12-13T09-10-11-019b2f6e-1111-7222-8333-444455556666.jsonl
        Below is a summary of the last few turns. If you need more context, read the conversation identified above.
        User: 想做一个设计
        Assistant: 已完成「登录页面」设计。

        [Current request]
        之前是 gpt 写的水纹，你来改一下
        """)

        // An id alone (a thread on the app-server has no log Deck knows), and neither; no title.
        let idOnly = DeckStore.buildHandoffPrompt(userText: "go", sourceAgent: "Codex", sourceTitle: "", sourceConversationID: "th-1", turns: turns)
        XCTAssertEqual(idOnly, """
        [Context handoff from Codex]
        Previous agent: Codex · Conversation ID: th-1
        Below is a summary of the last few turns. If you need more context, read the conversation identified above.
        User: 想做一个设计
        Assistant: 已完成「登录页面」设计。

        [Current request]
        go
        """)
        let neither = DeckStore.buildHandoffPrompt(userText: "go", sourceAgent: "Codex", sourceTitle: "  ", turns: turns)
        XCTAssertEqual(neither, "[Context handoff from Codex]\nUser: 想做一个设计\nAssistant: 已完成「登录页面」设计。\n\n[Current request]\ngo")
        XCTAssertEqual(DeckStore.buildHandoffPrompt(userText: "go", sourceAgent: "Codex", sourceTitle: "", sourceConversationID: "th-1", turns: []), "go",
                       "nothing to hand over: the request as typed")
    }

    func testTheConversationShowsTheRequestOfAHandoffPrompt() {
        let prompt = DeckStore.buildHandoffPrompt(userText: "你来改一下\n\n先看水纹", sourceAgent: "Codex", sourceTitle: "Effects",
                                                  sourceConversationID: "th-1", turns: turns)
        XCTAssertEqual(DeckHandoffPrompt.request(in: prompt), "你来改一下\n\n先看水纹")
        XCTAssertEqual(DeckHandoffPrompt.request(in: "\n" + prompt + "\n"), "你来改一下\n\n先看水纹", "as an agent's log pads it")
        XCTAssertNil(DeckHandoffPrompt.request(in: "你来改一下"))
        XCTAssertNil(DeckHandoffPrompt.request(in: "说明一下 [Current request] 这个标记"), "only a prompt that starts as a handoff")
        XCTAssertNil(DeckHandoffPrompt.request(in: "Explain this:\n[Current request]\ngo"), "only a prompt that starts as a handoff")

        // The row of the turn, written by the agent or still waiting, shows the request.
        let rows = DeckConversationRow.rows(for: [
            DeckTranscriptTurn(id: "u-9", kind: .user, text: prompt),
            DeckTranscriptTurn(id: "u-10", kind: .user, text: "普通消息"),
        ], lastTurnIsWorking: false)
        let shown = rows.compactMap { row -> String? in
            if case .turn(let turn) = row.content { return turn.text }
            return nil
        }
        XCTAssertEqual(shown, ["你来改一下\n\n先看水纹", "普通消息"])
        XCTAssertEqual(rows.map(\.id), ["u-9", "u-10"])
        // An assistant message that quotes a handoff is shown as written.
        let quoted = DeckTranscriptTurn(id: "a-9", kind: .assistant, text: prompt)
        XCTAssertEqual(DeckHandoffPrompt.shown(quoted).text, prompt)
    }

    /// Handed on a second time, the earlier handoff is summarised by its request, and the
    /// request shown is the new one.
    func testAHandoffOfAHandoffKeepsToTheRequests() {
        let first = DeckStore.buildHandoffPrompt(userText: "你来改一下", sourceAgent: "Codex", sourceTitle: "", sourceConversationID: "th-1", turns: turns)
        let second = DeckStore.buildHandoffPrompt(
            userText: "再换个思路",
            sourceAgent: "Claude Code",
            sourceTitle: "",
            turns: [DeckTranscriptTurn(id: "u-1", kind: .user, text: first), DeckTranscriptTurn(id: "a-1", kind: .assistant, text: "改好了")]
        )
        XCTAssertTrue(second.contains("User: 你来改一下\nAssistant: 改好了"), second)
        XCTAssertEqual(second.components(separatedBy: "[Current request]").count, 2, second)
        XCTAssertEqual(DeckHandoffPrompt.request(in: second), "再换个思路")
    }

    /// Conversations on disk keep the Chinese handoffs Deck wrote before 2026-12-19: they still
    /// show as their request, and are summarised by it when handed on again. Each header is read
    /// with its own mark, so neither form's mark ends the other's request.
    func testAChineseHandoffFromBefore20261219IsStillReadAsItsRequest() {
        let legacy = """
        [上下文交接 · 来自 Codex「Codex · Effects」]
        之前的 agent：Codex · 会话 ID：th-1 · 完整记录：/tmp/rollout-th-1.jsonl
        以下是最近几轮的摘要，需要更多上下文时可查阅上面的会话。
        User: 想做一个设计
        Assistant: 已完成「登录页面」设计。

        [当前请求]
        你来改一下
        """
        XCTAssertEqual(DeckHandoffPrompt.request(in: legacy), "你来改一下")
        XCTAssertEqual(DeckHandoffPrompt.request(in: "\n" + legacy + "\n"), "你来改一下", "as an agent's log pads it")
        XCTAssertEqual(DeckHandoffPrompt.request(in: "[上下文交接 · 来自 Codex]\nUser: hi\n\n[当前请求]\n继续"), "继续", "no title, no origin line")
        XCTAssertNil(DeckHandoffPrompt.request(in: "[上下文交接 · 来自 Codex]\nUser: hi"), "no request")
        XCTAssertNil(DeckHandoffPrompt.request(in: "[上下文交接 · 来自 Codex]\nUser: hi\n\n[Current request]\ngo"), "the Chinese header takes its own mark")
        XCTAssertNil(DeckHandoffPrompt.request(in: "[Context handoff from Codex]\nUser: hi\n\n[当前请求]\ngo"), "the English header takes its own mark")
        XCTAssertEqual(DeckHandoffPrompt.shown(DeckTranscriptTurn(id: "u-1", kind: .user, text: legacy)).text, "你来改一下")

        // Handed on again: summarised by its request, under the English header and mark.
        let next = DeckStore.buildHandoffPrompt(
            userText: "再换个思路",
            sourceAgent: "Claude Code",
            sourceTitle: "",
            turns: [DeckTranscriptTurn(id: "u-1", kind: .user, text: legacy), DeckTranscriptTurn(id: "a-1", kind: .assistant, text: "改好了")]
        )
        XCTAssertEqual(next, "[Context handoff from Claude Code]\nUser: 你来改一下\nAssistant: 改好了\n\n[Current request]\n再换个思路")
        XCTAssertEqual(DeckHandoffPrompt.request(in: next), "再换个思路")
    }

    func testTheConversationIDIsReadOffTheAgentsLogPath() {
        XCTAssertEqual(DeckHandoffPrompt.conversationID(logPath: "/Users/me/.claude/projects/-Users-me-repo/c0e84b54-b239-4dbb-8a70-b415c7efda38.jsonl"),
                       "c0e84b54-b239-4dbb-8a70-b415c7efda38")
        XCTAssertEqual(DeckHandoffPrompt.conversationID(logPath: "/Users/me/.codex/sessions/2026/12/13/rollout-2026-12-13T09-10-11-019b2f6e-1111-7222-8333-444455556666.jsonl"),
                       "019b2f6e-1111-7222-8333-444455556666")
        XCTAssertEqual(DeckHandoffPrompt.conversationID(logPath: "/Users/me/.gemini/antigravity-cli/brain/0a1b2c3d-0000-4000-8000-123456789abc/.system_generated/logs/transcript_full.jsonl"),
                       "0a1b2c3d-0000-4000-8000-123456789abc")
        XCTAssertNil(DeckHandoffPrompt.conversationID(logPath: "/tmp/notes.jsonl"))
    }
}
