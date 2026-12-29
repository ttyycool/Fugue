import XCTest
@testable import FugueDeck

/// Claude Code's `/btw` from Deck: the input box read right around its argument hint, the panel
/// its answer shows in, and the side question sent at once while Claude works.
final class DeckSideQuestionParsingTests: XCTestCase {
    typealias Screens = DeckSideQuestionScreens

    static let userQuestion = "字太小了看不清图表内容，有没有什么好的方式？另外这个页面能否接上通知栏？大概是 statusboard"

    /// The screen of the user's tab when Deck refused to send: `/btw ` typed (Deck's own synced
    /// draft), Claude Code's grey `[question]` hint after the cursor. The hint is not input, and
    /// the cursor is at the end of what is.
    func testTheArgumentHintIsNotTypedText() throws {
        for vt in [Screens.busyBtwHint, Screens.idleBtwHint] {
            let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt))
            XCTAssertEqual(box.text, "/btw")
            XCTAssertTrue(box.cursorAtEnd, "the grey hint after the cursor is not text after it")
            XCTAssertEqual(DeckTerminalInputBox.normalized(box.text), DeckTerminalInputBox.normalized("/btw "))
        }
    }

    /// Grey is only a hint after the cursor; before it, it is typed. Typed text after the cursor,
    /// in the terminal's own colour, still counts.
    func testGreyIsAHintOnlyAfterTheCursor() throws {
        let row = "\u{1B}[0m────────────────────\r\n❯ abc\u{1B}[38;2;153;153;153m def\u{1B}[0m ghi\r\n────────────────────\r\n"
        let atEnd = try XCTUnwrap(DeckTerminalInputBox.parse(vt: row + "\u{1B}[2;14H"))
        XCTAssertEqual(atEnd.text, "abc def ghi")
        XCTAssertTrue(atEnd.cursorAtEnd)
        let back = try XCTUnwrap(DeckTerminalInputBox.parse(vt: row + "\u{1B}[2;6H"))
        XCTAssertFalse(back.cursorAtEnd, "ghi is typed text after the cursor")
    }

    /// The user's question pasted at 80 columns wraps where a wide character did not fit: read
    /// back whole, with no space put in, and the cursor at its end.
    func testAWrappedCJKDraftReadsBackAsTyped() throws {
        let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: Screens.wrappedCJK))
        XCTAssertEqual(box.text, "/btw " + Self.userQuestion)
        XCTAssertTrue(box.cursorAtEnd)
    }

    func testSideQuestionIsOnlyBtwWithAQuestion() {
        XCTAssertEqual(DeckPromptDelivery.sideQuestion("/btw  what is 17×23? ", cli: .claude), "what is 17×23?")
        XCTAssertEqual(DeckPromptDelivery.sideQuestion("/btw\n两行\n问题", cli: .claude), "两行\n问题")
        XCTAssertNil(DeckPromptDelivery.sideQuestion("/btw", cli: .claude), "alone it opens Claude's history of side questions")
        XCTAssertNil(DeckPromptDelivery.sideQuestion("/btwx foo", cli: .claude))
        for cli in [DeckComposerCLI.codex, .trae, .cursor, .agy] {
            XCTAssertEqual(DeckPromptDelivery.sideQuestion("/btw foo", cli: cli), "foo")
        }
        XCTAssertNil(DeckPromptDelivery.sideQuestion("why /btw foo", cli: .claude))
        XCTAssertTrue(DeckComposerCommandCatalog.claudeBuiltIns.contains { $0.name == "btw" && $0.argumentHint != nil })
    }

    func testThePanelWhileTheMainTurnWrites() throws {
        let panel = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: Screens.panelAnsweringBusy))
        XCTAssertEqual(panel.questions, ["what is 17 times 23?"])
        XCTAssertEqual(panel.selectedQuestion, "what is 17 times 23?")
        XCTAssertFalse(panel.answering)
        XCTAssertEqual(panel.answerRows.first, "17 × 23 = 391.")
        XCTAssertTrue(panel.hasMoreBelow)
        XCTAssertFalse(panel.hasMoreAbove)
        XCTAssertEqual(panel.answerWidth, 74)
        XCTAssertFalse(panel.answerRows.contains { $0.contains("↓") || $0.contains("Esc to close") })
        // Not the input box: nothing to type into.
        XCTAssertNil(DeckTerminalInputBox.parse(vt: Screens.panelAnsweringBusy))
    }

    func testAnAnswerLongerThanThePanel() throws {
        let top = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: Screens.panelNumbersTop))
        XCTAssertEqual(top.questions, ["what is 17 times 23?", "list the numbers 1 to 40, one per line, nothing else"])
        XCTAssertEqual(top.selectedQuestion, "list the numbers 1 to 40, one per line, nothing else", "the bold one")
        XCTAssertEqual(top.answerRows, (1...9).map(String.init), "the footer on two rows is not answer")
        XCTAssertTrue(top.hasMoreBelow)
        XCTAssertFalse(top.hasMoreAbove)

        let end = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: Screens.panelNumbersScrolled))
        XCTAssertEqual(end.answerRows, (4...40).map(String.init))
        XCTAssertTrue(end.hasMoreAbove)
        XCTAssertFalse(end.hasMoreBelow)
    }

    func testALongQuestionAnsweringThenAnswered() throws {
        let full = Self.userQuestion + "。再补充一句很长的话让问题在终端里折行：这是第二句话，用来测试长问题在答案面板里怎么换行显示，请只用一句话回答。"
        let asking = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: Screens.panelLongQuestionAnswering))
        XCTAssertTrue(asking.answering)
        XCTAssertTrue(asking.answerRows.isEmpty)
        XCTAssertEqual(asking.questions.count, 3)
        let shown = try XCTUnwrap(asking.selectedQuestion)
        XCTAssertTrue(shown.hasSuffix("…"))
        XCTAssertTrue(DeckSideQuestion.sameQuestion(full, shownAs: shown))
        XCTAssertFalse(DeckSideQuestion.sameQuestion("另一个问题", shownAs: shown))

        var item = DeckSideQuestion(question: full)
        item.update(from: asking)
        XCTAssertEqual(item.state, .asking)
        XCTAssertTrue(item.panelOpen)

        let answered = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: Screens.panelLongQuestion))
        item.update(from: answered)
        XCTAssertEqual(item.state, .answered)
        XCTAssertFalse(item.answerIsPartial)
        XCTAssertEqual(item.answer, "这段对话里还没有打开任何图表或页面项目，所以具体情况我没法判断；看不清内容一般可以放大预览窗口、调大字号或缩放，或用手机扫码在真机上看，而这个页面能否接上通知栏（statusboard），需要回到主对话里先看它是什么类型的页面、Status Panel 是否为它提供 statusboard 支持，才能确定。")

        // Closed in the terminal: the answer stays, the panel is gone.
        item.update(from: nil)
        XCTAssertFalse(item.panelOpen)
        XCTAssertEqual(item.state, .answered)
    }

    /// Typed a moment ago, the panel may not show yet: not taken for closed until it did or a
    /// few seconds went by.
    func testAJustAskedQuestionIsNotClosedBeforeItsPanelShows() {
        let asked = Date()
        var item = DeckSideQuestion(question: "q", askedAt: asked)
        item.update(from: nil, now: asked.addingTimeInterval(1))
        XCTAssertTrue(item.panelOpen)
        XCTAssertEqual(item.state, .asking)
        item.update(from: nil, now: asked.addingTimeInterval(DeckSideQuestion.panelGrace + 1))
        XCTAssertFalse(item.panelOpen)
        XCTAssertEqual(item.state, .unanswered)
    }

    func testRowsSeenWhileScrollingArePutTogether() {
        XCTAssertEqual(DeckSideQuestion.merge(["1", "2", "3", "4"], ["3", "4", "5", "6"]), ["1", "2", "3", "4", "5", "6"])
        XCTAssertEqual(DeckSideQuestion.merge(["1", "2", "3", "4"], ["2", "3"]), ["1", "2", "3", "4"], "scrolled back up")
        XCTAssertEqual(DeckSideQuestion.merge(["a", "b"], ["c", "d"]), ["a", "b", "c", "d"], "a whole page down")
    }

    func testUnwrapKeepsLinesAndJoinsWraps() {
        let width = 20
        XCTAssertEqual(DeckClaudeSidePanel.unwrap(["one two three four", "five", "", "- item"], width: width),
                       "one two three four five\n\n- item")
        XCTAssertEqual(DeckClaudeSidePanel.unwrap(["short line", "next line"], width: width), "short line\nnext line")
        XCTAssertEqual(DeckClaudeSidePanel.unwrap(["一二三四五六七八九", "十"], width: width), "一二三四五六七八九十", "one column short, a wide character next")
    }
}

/// `/btw` sent from the composer of a busy Claude Code tab.
@MainActor
final class DeckSideQuestionSendTests: XCTestCase {
    /// A terminal that shows Claude Code's input box, or its /btw panel once a side question
    /// is typed; Space closes the panel.
    final class FakeClaude: @unchecked Sendable {
        let input = FakeAgentInput()
        private let lock = NSLock()
        private var _panel: DeckClaudeSidePanel?
        private var _keys: [String] = []
        /// Panels shown after each ↓, in order.
        var scrolled: [DeckClaudeSidePanel] = []
        /// The side chat of newer versions; it has the keys while its `focused`.
        private var _chat: DeckClaudeSideChatPane?
        var chat: DeckClaudeSideChatPane? {
            get { lock.withLock { _chat } }
            set { lock.withLock { _chat = newValue } }
        }
        /// What was typed while the side chat had the keys.
        private var _typedIntoChat: [String] = []
        var typedIntoChat: [String] { lock.withLock { _typedIntoChat } }
        /// The key that gives the keys back; nil: none does.
        var leavesWith: String? = "\u{1B}"
        var panel: DeckClaudeSidePanel? {
            get { lock.withLock { _panel } }
            set { lock.withLock { _panel = newValue } }
        }
        var keys: [String] { lock.withLock { _keys } }

        var port: DeckTerminalInputPort {
            let inner = input.port
            return DeckTerminalInputPort(
                readBox: { [self] in
                    guard self.panel == nil, self.chat?.focused != true else { return nil }
                    // `/btw ` shows as Claude Code draws it: its grey hint after the cursor.
                    if self.input.text == "/btw " { return DeckTerminalInputBox.parse(vt: DeckSideQuestionScreens.busyBtwHint) }
                    return await inner.readBox()
                },
                write: { [self] bytes in
                    if self.chat?.focused == true {
                        self.lock.withLock { self._typedIntoChat.append(bytes) }
                        if bytes == self.leavesWith { self.chat?.focused = false }
                        return
                    }
                    if self.panel != nil {
                        if bytes == " " { self.panel = nil }
                        return
                    }
                    try await inner.write(bytes)
                },
                readSidePanel: { [self] in self.panel },
                readSideChat: { [self] in self.chat },
                pressKey: { [self] key in
                    self.lock.withLock {
                        self._keys.append(key)
                        if key == "down", self._panel != nil, !self.scrolled.isEmpty { self._panel = self.scrolled.removeFirst() }
                    }
                }
            )
        }
    }

    private func busyClaudeStore(port: DeckTerminalInputPort) throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "Claude Code", label: nil,
                                  program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "write the essay")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.terminalInputPortOverride = { _ in port }
        return (store, key)
    }

    private func settle(_ seconds: Double = 0.6) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// `/btw ` already sits in the terminal's input, where Claude Code shows its hint after it
    /// (typed there; until 2026-12-13 it was the composer's draft, mirrored). Sending clears it
    /// and goes, at once, while Claude works.
    func testBtwGoesAtOnceWhileClaudeWorksOverTextInItsInput() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        let workingSince = Date().addingTimeInterval(-120)
        store.workingSinceByThread[key] = workingSince
        claude.input.text = "/btw "
        // A model switch waits for the turn to end; the side question does not wait for it.
        store.pendingTerminalSettingsByThread[key] = DeckPendingTerminalSettings(model: "sonnet")

        store.setDraftText("/btw " + DeckSideQuestionParsingTests.userQuestion, for: key)
        store.sendComposerMessage()
        await settle()

        XCTAssertFalse(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
        XCTAssertEqual(claude.input.text, "", "the input emptied before /btw is typed")
        XCTAssertEqual(store.draftText(for: key), "")
        XCTAssertTrue(store.undeliveredPrompts(for: key, in: store.activeTranscript).isEmpty, "never a queued bubble")
        XCTAssertTrue(store.heldPromptIDs.isEmpty, "not held for the switch")
        XCTAssertEqual(store.pendingTerminalSettingsByThread[key]?.model, "sonnet", "the switch still waits")
        XCTAssertEqual(store.workingSinceByThread[key], workingSince, "the turn's clock goes on")
        XCTAssertEqual(store.activeSideQuestion?.question, DeckSideQuestionParsingTests.userQuestion)
        XCTAssertEqual(store.activeSideQuestion?.state, .asking)
    }

    /// `/btw` typed in the Terminal app, not in Deck: its panel holds the tab's input box, and
    /// Deck shows the question and its answer in the card as for one sent from the composer.
    /// Closed and opened again in the terminal, it is the same card, not a second one.
    func testAPanelOpenedInTheTerminalShowsInDeck() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        let panel = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: DeckSideQuestionScreens.panelAnsweringBusy))
        let shown = try XCTUnwrap(panel.selectedQuestion)
        XCTAssertNil(store.activeSideQuestion)

        claude.panel = panel
        await store.terminalInputTick()
        let side = try XCTUnwrap(store.activeSideQuestion, "a panel Deck did not open still shows")
        XCTAssertTrue(DeckSideQuestion.sameQuestion(side.question, shownAs: shown))
        XCTAssertEqual(side.state, .answered)
        XCTAssertTrue(side.answer.hasPrefix("17 × 23 = 391."), side.answer)
        XCTAssertTrue(side.panelOpen)

        claude.panel = nil
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.panelOpen, false, "closed in the terminal")

        claude.panel = panel
        await store.terminalInputTick()
        XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1, "opened again: the same card")
        XCTAssertEqual(store.activeSideQuestion?.panelOpen, true)
        XCTAssertEqual(store.activeSideQuestion?.state, .answered)
    }

    /// The answer shows from Claude Code's panel; the panel is closed before the next prompt is
    /// typed, so it does not take the prompt's keys.
    func testTheAnswerIsReadFromThePanelWhichClosesBeforeTheNextPrompt() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        store.noteSideQuestion("what is 17 times 23?", threadKey: key, readable: true)
        claude.panel = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: DeckSideQuestionScreens.panelAnsweringBusy))
        await store.terminalInputTick()
        let side = try XCTUnwrap(store.activeSideQuestion)
        XCTAssertEqual(side.state, .answered)
        XCTAssertTrue(side.answer.hasPrefix("17 × 23 = 391."), side.answer)
        XCTAssertTrue(side.panelOpen)
        XCTAssertFalse(claude.keys.isEmpty, "scrolled down to read the rest")

        store.setDraftText("next prompt", for: key)
        store.sendComposerMessage()
        await settle()
        XCTAssertNil(claude.panel, "closed with Space first")
        XCTAssertEqual(store.activeSideQuestion?.panelOpen, false)
        XCTAssertEqual(store.activeSideQuestion?.state, .answered, "the card keeps its answer")
        XCTAssertFalse(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["next prompt"])
    }

    /// An answer longer than the panel: read by scrolling the panel down until its end.
    func testALongAnswerIsReadByScrollingThePanel() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        let question = "list the numbers 1 to 40, one per line, nothing else"
        store.noteSideQuestion(question, threadKey: key, readable: true)
        let top = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: DeckSideQuestionScreens.panelNumbersTop))
        var middle = top
        middle.answerRows = (4...12).map(String.init)
        middle.hasMoreAbove = true
        var end = top
        end.answerRows = (7...15).map(String.init)
        end.hasMoreAbove = true
        end.hasMoreBelow = false
        claude.panel = top
        claude.scrolled = [middle, end]
        await store.terminalInputTick()
        XCTAssertEqual(claude.keys, ["down", "down"], "stops at the end")
        let side = try XCTUnwrap(store.activeSideQuestion)
        XCTAssertEqual(side.answer, (1...15).map(String.init).joined(separator: "\n"))
        XCTAssertFalse(side.answerIsPartial)
    }

    // MARK: The side chat (Claude Code 2.1.354)

    private func answeringPane(_ question: String) -> DeckClaudeSideChatPane {
        DeckClaudeSideChatPane(question: question, answering: true, unanswered: false, focused: true, escLeaves: false)
    }

    /// Asked from Deck: "回答中" for as long as the side chat takes, its pane open or not, then the
    /// answer from the log, whole.
    func testASideChatQuestionWaitsForItsAnswerInTheLog() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        let earlier = DeckSideChat(question: "what is a daemon?", answer: "an older answer", count: 1, followed: true)
        store.activeTranscript?.side_chat = earlier
        store.noteSideQuestion("what is a daemon?", threadKey: key, readable: true)
        claude.chat = answeringPane("what is a daemon?")
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.inSideChat, true)
        XCTAssertEqual(store.activeSideQuestion?.panelOpen, false, "no panel to close")
        claude.chat = nil
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.state, .asking, "its pane closed: it answers all the same")

        var read = try XCTUnwrap(store.activeTranscript)
        store.noteLoggedSideChat(read, threadKey: key)
        XCTAssertEqual(store.activeSideQuestion?.state, .asking, "the same question's earlier answer is not this one's")
        read.side_chat = DeckSideChat(question: "what is a daemon?", answer: "A **background** process.", count: 2, followed: false)
        store.noteLoggedSideChat(read, threadKey: key)
        XCTAssertEqual(store.activeSideQuestion?.state, .answered)
        XCTAssertEqual(store.activeSideQuestion?.answer, "A **background** process.")
        XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1)
    }

    /// While the main turn runs the log has no answer: the card says when it comes. However long
    /// that turn is, the question does not count as one without an answer.
    func testASideChatQuestionWaitsForTheTurn() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        store.threadActivityByKey[key] = .working
        store.noteSideQuestion("why?", threadKey: key, readable: true)
        XCTAssertEqual(store.activeSideQuestion?.waitsForTurn, false, "not known yet to be a side chat")
        claude.chat = DeckClaudeSideChatPane(question: "why?", answering: false, unanswered: false, focused: false, escLeaves: false)
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.waitsForTurn, true)
        store.threadActivityByKey[key] = .idle
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.waitsForTurn, false)
        XCTAssertEqual(store.activeSideQuestion?.state, .asking)

        let start = Date()
        var long = DeckSideQuestion(question: "why?", askedAt: start)
        long.follow(nil, busy: true, now: start.addingTimeInterval(3000))
        XCTAssertEqual(long.state, .asking)
        long.follow(nil, now: start.addingTimeInterval(3002))
        XCTAssertEqual(long.state, .asking, "the log is read after the turn")
        long.follow(nil, now: start.addingTimeInterval(3010 + DeckSideQuestion.sideChatLimit))
        XCTAssertEqual(long.state, .unanswered)
    }

    /// Asked in the terminal while the card's question still waits: the log will have the later one's
    /// answer only, so the card goes on to it.
    func testTheCardGoesOnToALaterSideChatQuestion() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        func ask(_ question: String, ago: TimeInterval) {
            var item = DeckSideQuestion(question: question, askedAt: Date().addingTimeInterval(-ago))
            item.loggedBefore = store.activeTranscript?.side_chat
            store.sideQuestionsByThread[key] = [item]
        }
        ask("first?", ago: 1)
        claude.chat = answeringPane("before it?")
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.question, "first?", "just sent: the pane may not show it yet")
        ask("first?", ago: 60)
        claude.chat = answeringPane("second?")
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.question, "second?")
        claude.chat = answeringPane("first?")
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.question, "second?", "not back to an earlier one")

        // Asked and answered unseen: the log has it by the time its pane is read.
        ask("first?", ago: 60)
        store.activeTranscript?.side_chat = DeckSideChat(question: "second?", answer: "Yes.", count: 2, followed: false)
        claude.chat = DeckClaudeSideChatPane(question: "second?", answering: false, unanswered: false, focused: true, escLeaves: true)
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.answer, "Yes.")
        // One the log had before the question was asked is no later one.
        ask("third?", ago: 60)
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.question, "third?")
    }

    func testASideChatThatGivesNoAnswerIsSaid() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        store.noteSideQuestion("why?", threadKey: key, readable: true)
        claude.chat = DeckClaudeSideChatPane(question: "why?", answering: false, unanswered: true, focused: true, escLeaves: true)
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.state, .unanswered)
    }

    /// Asked in the terminal: a card while it is answered, and one from the log alone (the
    /// session read later), until the user writes in the conversation again. A card taken away
    /// stays away until the next question.
    func testASideChatAskedInTheTerminalShowsInDeck() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        var read = try XCTUnwrap(store.activeTranscript)
        let chat = DeckSideChat(question: "what does this do?", answer: "It builds.", count: 1, followed: false)

        read.side_chat = DeckSideChat(question: chat.question, answer: chat.answer, count: 1, followed: true)
        store.noteLoggedSideChat(read, threadKey: key)
        XCTAssertNil(store.activeSideQuestion, "the conversation went on since")
        read.side_chat = chat
        store.noteLoggedSideChat(read, threadKey: key)
        store.noteLoggedSideChat(read, threadKey: key)
        XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1)
        let card = try XCTUnwrap(store.activeSideQuestion)
        XCTAssertEqual(card.state, .answered)
        XCTAssertEqual(card.answer, "It builds.")

        store.activeTranscript = read
        store.dismissSideQuestion(id: card.id)
        store.noteLoggedSideChat(read, threadKey: key)
        claude.chat = DeckClaudeSideChatPane(question: chat.question, answering: false, unanswered: false, focused: true, escLeaves: true)
        await store.terminalInputTick()
        XCTAssertNil(store.activeSideQuestion, "taken away")
        XCTAssertTrue(claude.typedIntoChat.isEmpty, "the terminal's side chat is left as it is")

        claude.chat = answeringPane("and that?")
        await store.terminalInputTick()
        XCTAssertEqual(store.activeSideQuestion?.question, "and that?")
        XCTAssertEqual(store.activeSideQuestion?.state, .asking)
        read.side_chat = DeckSideChat(question: "and that?", answer: "It tests.", count: 2, followed: false)
        store.noteLoggedSideChat(read, threadKey: key)
        XCTAssertEqual(store.activeSideQuestion?.answer, "It tests.")
        XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1)
    }

    /// While the side chat has the keys, a prompt goes to the conversation: Esc first, as its pane
    /// says, ⌃X Tab while Esc would stop its answer; not sent at all when it keeps them.
    func testAPromptLeavesTheSideChatFirst() async throws {
        let pane = DeckClaudeSideChatPane(question: "q", answering: false, unanswered: false, focused: true, escLeaves: true)
        for (escLeaves, leaves, typed) in [(true, "\u{1B}", ["\u{1B}"]), (false, "\t", ["\u{18}", "\t"])] {
            let claude = FakeClaude()
            let (store, key) = try busyClaudeStore(port: claude.port)
            claude.leavesWith = leaves
            var shown = pane
            shown.escLeaves = escLeaves
            claude.chat = shown
            store.setDraftText("next prompt", for: key)
            store.sendComposerMessage()
            await settle()
            XCTAssertEqual(claude.typedIntoChat, typed)
            XCTAssertFalse(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
            XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["next prompt"])
        }
        let stuck = FakeClaude()
        stuck.leavesWith = nil
        stuck.chat = pane
        let (store, key) = try busyClaudeStore(port: stuck.port)
        store.setDraftText("next prompt", for: key)
        store.sendComposerMessage()
        await settle(3.5)
        XCTAssertEqual(stuck.typedIntoChat, ["\u{1B}", "\u{18}", "\t"], "one Esc only")
        XCTAssertTrue(store.toastMessage?.contains("侧栏") == true, store.toastMessage ?? "")
        XCTAssertEqual(store.draftText(for: key), "next prompt")

        // The keys are the conversation's: Esc would interrupt its turn.
        let away = FakeClaude()
        var unfocused = pane
        unfocused.focused = false
        away.chat = unfocused
        let (other, _) = try busyClaudeStore(port: away.port)
        let cleared = await other.clearTerminalInputBeforeSending()
        XCTAssertTrue(cleared)
        XCTAssertTrue(away.typedIntoChat.isEmpty)
    }

    /// Against a real Claude Code in a fugue-server terminal (a throwaway tab; set
    /// FUGUE_DECK_BTW_SERVER_SOCKET (the server's `server.sock`), FUGUE_DECK_BTW_BLOCK): a
    /// `/btw ` typed in the terminal, the side question typed as Deck types it, its answer read from the
    /// panel, and the panel closed before the next prompt.
    func testBtwAgainstARealClaude() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let socket = env["FUGUE_DECK_BTW_SERVER_SOCKET"],
              let block = env["FUGUE_DECK_BTW_BLOCK"] else { throw XCTSkip("FUGUE_DECK_BTW_* not set") }
        let server = DeckServerClient(host: .localMac, localSocketPath: socket)
        try await server.connect()
        defer { server.disconnect() }
        let port = DeckStore.terminalInputPort(server: server, blockID: block)
        let (store, key) = try busyClaudeStore(port: port)
        func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

        try await port.write("/btw ")
        await pause(1.5)
        let hintedRead = await port.readBox()
        let hinted = try XCTUnwrap(hintedRead)
        XCTAssertEqual(hinted.text, "/btw")
        XCTAssertTrue(hinted.cursorAtEnd, "Claude's [question] hint is not text after the cursor")
        await store.terminalInputTick()
        XCTAssertNil(store.toastMessage, store.toastMessage ?? "")

        let question = "what is 6 times 7? Reply with the number only."
        try await port.write(question)
        await pause(1.5)
        let typed = await port.readBox()
        XCTAssertEqual(typed?.text, "/btw " + question)
        // What sendComposerMessage does for a terminal tab, typed here (the test host has no
        // transport of its own): empty the input, type, Enter.
        let cleared = await store.clearTerminalInputBeforeSending()
        XCTAssertTrue(cleared)
        try await port.write("/btw " + question)
        await pause(0.3)
        try await port.write("\r")
        store.setDraftText("", for: key)
        store.noteSideQuestion(question, threadKey: key, readable: true)

        var answered: DeckSideQuestion?
        for _ in 0..<60 {
            await pause(1)
            await store.terminalInputTick()
            if let side = store.activeSideQuestion, side.state == .answered { answered = side; break }
        }
        let side = try XCTUnwrap(answered, "no answer read: \(String(describing: store.activeSideQuestion))")
        XCTAssertTrue(side.answer.contains("42"), side.answer)
        XCTAssertTrue(side.panelOpen)
        let shownPanel = await port.readSidePanel()
        XCTAssertNotNil(shownPanel)

        // The next prompt from Deck closes the panel first.
        let closed = await store.clearTerminalInputBeforeSending()
        XCTAssertTrue(closed)
        let panelAfter = await port.readSidePanel()
        let boxAfter = await port.readBox()
        XCTAssertNil(panelAfter)
        XCTAssertEqual(boxAfter?.text, "")
        XCTAssertEqual(store.activeSideQuestion?.panelOpen, false)
        XCTAssertEqual(store.activeSideQuestion?.state, .answered)
    }

    func testDismissingTheCardClosesThePanel() async throws {
        let claude = FakeClaude()
        let (store, key) = try busyClaudeStore(port: claude.port)
        store.noteSideQuestion("what is 17 times 23?", threadKey: key, readable: true)
        claude.panel = try XCTUnwrap(DeckClaudeSidePanel.parse(vt: DeckSideQuestionScreens.panelAnsweringBusy))
        await store.terminalInputTick()
        let id = try XCTUnwrap(store.activeSideQuestion?.id)
        store.dismissSideQuestion(id: id)
        XCTAssertNil(store.activeSideQuestion)
        await settle(0.4)
        XCTAssertNil(claude.panel)
    }
}

/// Claude Code 2.1.354's side chat, on a screen drawn here as it draws it.
final class DeckClaudeSideChatPaneTests: XCTestCase {
    /// A screen 90 wide, the side chat's pane at column 50.
    static func screen(pane: [String], footer: String, cursor: String, input: String = "") -> String {
        let left = ["Hello there", "⏺ 你好，这是回答", "", "  a longer reply of the conversation"]
        var rows: [String] = []
        let side = [String(repeating: " ", count: 37) + "✕"] + pane + ["", String(repeating: "─", count: 39), " ❯ Ask a side question ⏎", String(repeating: "─", count: 39), footer, ""]
        for (index, text) in side.enumerated() {
            let main = index < left.count ? left[index] : ""
            let gap = 50 - DeckVTScreen.width(of: main)
            rows.append(main + "\u{1B}[\(gap)C\u{1B}[48;2;245;245;245m│" + text + "\u{1B}[0m")
        }
        rows += [String(repeating: "─", count: 90), "❯ " + input, String(repeating: "─", count: 90), "  status"]
        return rows.joined(separator: "\r\n") + "\u{1B}[" + cursor + "H"
    }

    func testAnAnsweredPaneWithTheKeys() throws {
        let vt = Self.screen(pane: ["", " ❯ an older question", "", " ⏺ older", "", " ❯ what does this", "   project do?", "", " ⏺ It draws │ and ✕."],
                             footer: "   esc to go back · ctrl+x c/f/s to copy/fork/send", cursor: "13;55")
        let pane = try XCTUnwrap(DeckClaudeSideChatPane.parse(vt: vt))
        XCTAssertEqual(pane, DeckClaudeSideChatPane(question: "what does this project do?", answering: false, unanswered: false,
                                                    focused: true, escLeaves: true))
        XCTAssertNil(DeckTerminalInputBox.parse(vt: vt), "the conversation's input has not the cursor")
    }

    func testAPaneThatAnswersOrLostTheKeysOrGaveNoAnswer() throws {
        let question = ["", " ❯ why?", ""]
        let answering = try XCTUnwrap(DeckClaudeSideChatPane.parse(vt: Self.screen(pane: question + [" ✻ Answering…"], footer: "   esc to stop", cursor: "9;55")))
        XCTAssertTrue(answering.answering && answering.focused)
        XCTAssertFalse(answering.escLeaves)
        let vt = Self.screen(pane: question + [" ⏺ Because."], footer: "   ctrl+x tab to type here · /btw to hide", cursor: "13;6", input: "typed")
        let away = try XCTUnwrap(DeckClaudeSideChatPane.parse(vt: vt))
        XCTAssertFalse(away.focused || away.answering || away.escLeaves)
        XCTAssertEqual(DeckTerminalInputBox.parse(vt: vt)?.text, "typed")
        let none = try XCTUnwrap(DeckClaudeSideChatPane.parse(vt: Self.screen(pane: question + [" No answer. Ask again to retry."], footer: "   esc to go back", cursor: "9;55")))
        XCTAssertTrue(none.unanswered)
    }

    /// A pane that holds more than it shows has its scroll bar in the ✕'s column, on blank rows too.
    func testAScrollBarIsNotReadAsText() throws {
        func read(_ rows: [String], more: String, footer: String) throws -> DeckClaudeSideChatPane {
            let barred = rows.enumerated().map { index, text in
                let bar = index == 0 ? "↑" : index == rows.count - 1 ? "↓" : "│"
                return text + String(repeating: " ", count: 37 - DeckVTScreen.width(of: text)) + bar + " "
            }
            return try XCTUnwrap(DeckClaudeSideChatPane.parse(vt: Self.screen(pane: barred + [more], footer: footer, cursor: "13;55")))
        }
        let pane = try read(["   an older answer", "", " ❯ 这个 key 是", "   what for?", "", " ✻ Answering…"],
                            more: " ↑ 48 more", footer: "   ctrl+x tab to type here · /btw to hide")
        XCTAssertEqual(pane.question, "这个 key 是 what for?")
        XCTAssertTrue(pane.answering)

        // Scrolled up while it answers: what shows is an earlier exchange.
        let earlier = [" ❯ an older question", "", " ⏺ older"]
        XCTAssertNil(try read(earlier, more: " ↑ 8 more · ↓ 30 more", footer: "   esc to stop").question)
        XCTAssertEqual(try read(earlier, more: " ↑ 8 more · ↓ 30 more", footer: "   esc to go back").question, "an older question")
    }

    func testOtherScreensAreNotASideChat() {
        XCTAssertNil(DeckClaudeSideChatPane.parse(vt: DeckSideQuestionScreens.panelAnsweringBusy))
        XCTAssertNil(DeckClaudeSideChatPane.parse(vt: "a │ b ✕\r\nplain\r\n❯ \u{1B}[3;3H"))
        XCTAssertNil(DeckClaudeSideChatPane.parse(vt: ""))
    }
}

/// The side chat's answers in Claude Code's log.
final class DeckClaudeSideChatLogTests: XCTestCase {
    static func record(_ exchanges: [[String: Any]], uuid: String = "s1", parent: String = "a1") -> [String: Any] {
        ["type": "system", "subtype": "informational", "content": "", "isSidechain": false, "isMeta": false, "uuid": uuid, "parentUuid": parent,
         "pluginRow": ["plugin": "cc-plugin-btw", "name": "state:kept", "data": ["key": "chat", "id": "btw-1", "value": exchanges]]]
    }

    private func read(_ records: [[String: Any]]) throws -> DeckParsedLog? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("side-chat-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return DeckLocalTrackAReader.parseClaudeLog(at: url)
    }

    func testTheLatestExchangeIsReadAndMakesNoTurn() throws {
        let user: [String: Any] = ["type": "user", "uuid": "u1", "message": ["role": "user", "content": "build it"]]
        let reply: [String: Any] = ["type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "Built."]]]]
        let first: [String: Any] = ["question": "one?", "calls": [], "answer": "1"]
        let second: [String: Any] = ["question": "two?", "calls": [["odd": 1]], "answer": "**2**\n"]
        var log = try XCTUnwrap(read([user, reply, Self.record([first]), Self.record([first, second], uuid: "s2", parent: "s1")]))
        XCTAssertEqual(log.sideChat, DeckSideChat(question: "two?", answer: "**2**", count: 2, followed: false))
        XCTAssertEqual(log.turns.map(\.kind), [.user, .assistant])

        // Written beside a prompt sent meanwhile: the prompt stays, and the exchange is an earlier one.
        let next: [String: Any] = ["type": "user", "uuid": "u2", "parentUuid": "a1", "message": ["role": "user", "content": "now test it"]]
        log = try XCTUnwrap(read([user, reply, next, Self.record([first])]))
        XCTAssertEqual(log.turns.filter { $0.kind == .user }.map(\.text), ["build it", "now test it"])
        log = try XCTUnwrap(read([user, reply, Self.record([first]), next]))
        XCTAssertEqual(log.sideChat?.followed, true)

        for odd in [["question": "", "answer": "x"], ["answer": "x"]] as [[String: Any]] {
            XCTAssertNil(try read([user, Self.record([odd])])?.sideChat)
        }
        XCTAssertEqual(try read([user, Self.record([["question": "q"]])])?.sideChat?.answer, "")
        XCTAssertNil(try read([user, reply])?.sideChat)
    }
}
