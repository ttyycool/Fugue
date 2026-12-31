import XCTest
@testable import FugueDeck

/// Claude Code's input box and its queue of prompts typed while it works, as probed with Claude
/// Code 2.1.346 (2026-12-13): ↑ on an empty box moves every queued prompt into it, joined by line
/// breaks; with nothing queued it recalls the prompt history ("─── History 2/2 ───" on the box,
/// `recalledHistory`), whose latest entry is the prompt just delivered; with text in the box the
/// queue goes in front of it. Enter queues the box while Claude works; Enter on the empty box
/// sends the whole queue now (2.1.345+: "Press up to edit queued messages, Enter to send them
/// now", shown under the box while anything is queued). `beforeUp` / `beforeEnter` run as the
/// key arrives: the agent taking its queue at that very moment.
final class FakeClaudeQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var _text = ""
    private var _recalled = false
    private var _queue: [String] = []
    private var _history: [String] = []
    private var _writes: [String] = []
    private var _keys: [String] = []
    var beforeUp: (@Sendable () -> Void)?
    var beforeEnter: (@Sendable () -> Void)?
    private var _sentNow: [[String]] = []
    /// Each queue sent at once with Enter on the empty box.
    var sentNow: [[String]] { lock.withLock { _sentNow } }
    /// Whether the screen shows the queue line (an older Claude Code, a narrow terminal: not).
    var showsQueueLine = true
    /// 2.1.358: Ctrl+Enter sends the queue, and Enter on the empty box does nothing.
    var sendsOnCtrlEnter = false
    /// What the box shows for a pulled-back text the screen does not spell out (a long paste).
    var shownAs: [String: String] = [:]

    var text: String {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue } }
    }
    var queue: [String] {
        get { lock.withLock { _queue } }
        set { lock.withLock { _queue = newValue } }
    }
    var history: [String] {
        get { lock.withLock { _history } }
        set { lock.withLock { _history = newValue } }
    }
    var recalled: Bool { lock.withLock { _recalled } }
    var writes: [String] { lock.withLock { _writes } }
    var keys: [String] { lock.withLock { _keys } }

    /// Claude Code ends its turn: the queue goes to the agent.
    func deliverQueue() {
        lock.withLock {
            _history.append(contentsOf: _queue)
            _queue = []
        }
    }

    private func box(showingHistory: Bool) -> DeckTerminalInputBox? {
        lock.withLock {
            if _recalled && !showingHistory { return nil }
            let shown = shownAs[_text] ?? _text
            return DeckTerminalInputBox(text: shown, cursorAtEnd: true, hasTokens: shown.contains("[Pasted text"),
                                        recalledHistory: _recalled)
        }
    }

    private func sendQueueNow() {
        guard !_queue.isEmpty else { return }
        _sentNow.append(_queue)
        _history.append(contentsOf: _queue)
        _queue = []
    }

    private func submit() {
        guard !_text.isEmpty else { return }
        _queue.append(_text)
        _text = ""
        _recalled = false
    }

    var port: DeckTerminalInputPort {
        DeckTerminalInputPort(
            readBox: { [self] in box(showingHistory: false) },
            write: { [self] bytes in
                lock.withLock {
                    _writes.append(bytes)
                    if bytes == "\u{1B}[13;5u" {
                        if sendsOnCtrlEnter { sendQueueNow() }
                        return
                    }
                    for c in bytes {
                        if c == "\u{7F}" {
                            // A token goes with one Backspace, as the box shows it.
                            if !_text.isEmpty { _text = shownAs[_text] != nil ? "" : String(_text.dropLast()) }
                            if _text.isEmpty { _recalled = false }
                        } else if c == "\r" {
                            submit()
                        } else {
                            _text.append(c)
                        }
                    }
                }
            },
            pressKey: { [self] key in
                if key == "up" { beforeUp?() }
                if key == "enter" { beforeEnter?() }
                lock.withLock {
                    _keys.append(key)
                    switch key {
                    case "up":
                        if !_queue.isEmpty {
                            _text = _text.isEmpty ? _queue.joined(separator: "\n") : _queue.joined(separator: "\n") + "\n" + _text
                            _queue = []
                        } else if _text.isEmpty, let last = _history.last {
                            _text = last
                            _recalled = true
                        }
                    case "enter":
                        if _text.isEmpty {
                            // Send now: the queue goes to the agent at once.
                            if !sendsOnCtrlEnter { sendQueueNow() }
                        } else {
                            submit()
                        }
                    default:
                        break
                    }
                }
            },
            readBoxShowingHistory: { [self] in box(showingHistory: true) },
            readScreen: { [self] in
                lock.withLock {
                    let line = !_queue.isEmpty && showsQueueLine
                        ? sendsOnCtrlEnter ? "  Queued · ctrl+enter to\n  send now\n" : "  Press up to edit queued messages, Enter to send them\n  now\n" : ""
                    return "⏺ Writing the essay…\n" + _queue.map { "  ❯ \($0)\n" }.joined() + "────\n❯ \(_text)\n────\n" + line
                }
            }
        )
    }
}

/// 编辑 on a prompt Deck shows as sent that the agent has not taken up: one Claude Code queued is
/// pulled back with ↑ into Deck's composer; one that went to the agent meanwhile is not, and says
/// so; the box's own text and Deck's composer lose nothing.
@MainActor
final class DeckPromptEditTests: XCTestCase {
    private var savedSettle: TimeInterval = 0
    private var savedPullWait: TimeInterval = 0

    override func setUp() async throws {
        savedSettle = DeckStore.promptEditTypedSettle
        savedPullWait = DeckStore.promptEditPullWait
        DeckStore.promptEditTypedSettle = 0
        DeckStore.promptEditPullWait = 0.6
    }

    override func tearDown() async throws {
        DeckStore.promptEditTypedSettle = savedSettle
        DeckStore.promptEditPullWait = savedPullWait
    }

    /// A Claude Code tab (or `program` / `agent`) at work, its input box `terminal`.
    private func tab(_ terminal: FakeClaudeQueue, program: String = "claude", agent: String = "Claude Code") throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: agent, label: nil,
                                  program_name: program, cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: agent, activity: .working, source: program == "claude" ? "track_a_claude" : "track_a_codex",
            source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "write the essay")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        return (store, key)
    }

    /// Sends `text` from the composer while the agent works, and has the agent queue it, as
    /// Claude Code does with a prompt typed during its turn.
    private func sendQueued(_ text: String, store: DeckStore, key: String, terminal: FakeClaudeQueue) async throws {
        let before = store.pendingPromptsByThread[key]?.count ?? 0
        store.setDraftText(text, for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { (store.pendingPromptsByThread[key]?.count ?? 0) == before + 1 }
        terminal.queue.append(text)
        store.toastMessage = nil
    }

    private func pending(_ store: DeckStore, _ key: String) -> [DeckPendingPrompt] {
        store.undeliveredPrompts(for: key, in: store.activeTranscript)
    }

    // MARK: Pulled back from Claude Code's queue

    func testAQueuedPromptComesBackIntoTheComposerAndLeavesClaudesQueue() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertTrue(prompt.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "排队中")
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [prompt.id: .pullBack(count: 1)])

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["up"], "↑, as the user would press it")
        XCTAssertEqual(terminal.queue, [], "no longer queued in Claude Code")
        XCTAssertEqual(terminal.text, "", "Claude Code's input box emptied again")
        XCTAssertEqual(store.draftText(for: key), "fix the login")
        XCTAssertTrue(pending(store, key).isEmpty, "the bubble is gone")
        XCTAssertNil(store.toastMessage, store.toastMessage ?? "")
        XCTAssertTrue(store.promptEditsInFlight.isEmpty)
    }

    /// ↑ takes every queued prompt at once: editing one brings back all of them, which 编辑 says
    /// beforehand.
    func testSeveralQueuedPromptsComeBackTogether() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("first", store: store, key: key, terminal: terminal)
        try await sendQueued("second\nwith a line", store: store, key: key, terminal: terminal)
        let waiting = pending(store, key)
        XCTAssertEqual(Set(store.promptEditOffers(threadKey: key, waiting: waiting).values), [.pullBack(count: 2)])
        XCTAssertTrue(DeckTimelineTurnRow.editHelp(.pullBack(count: 2), agentName: "Claude Code").contains("2 条消息会一起取回"))

        await store.editPendingPromptNow(id: waiting[0].id)

        XCTAssertEqual(store.draftText(for: key), "first\n\nsecond\nwith a line", "both, oldest first")
        XCTAssertTrue(pending(store, key).isEmpty)
        XCTAssertEqual(terminal.queue, [])
        XCTAssertEqual(terminal.text, "")
        XCTAssertTrue(store.toastMessage?.contains("2 条") == true, store.toastMessage ?? "")
    }

    /// The prompt went to Claude Code as 编辑 was clicked: ↑ recalled it from the history, word
    /// for word. Emptied again, the bubble stays, and Deck says it was too late.
    func testAPromptDeliveredAsUpIsPressedIsNotTakenBack() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)
        terminal.beforeUp = { [terminal] in terminal.deliverQueue() }

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["up"])
        XCTAssertEqual(terminal.text, "", "the recalled history emptied again")
        XCTAssertFalse(terminal.recalled)
        XCTAssertEqual(terminal.queue, [], "nothing put into the queue")
        XCTAssertEqual(pending(store, key).map(\.id), [prompt.id], "the bubble stays until the agent's log shows it")
        XCTAssertEqual(store.draftText(for: key), "", "nothing put into the composer")
        XCTAssertEqual(store.toastMessage, DeckStore.promptEditTooLateMessage(agent: "Claude Code"))
    }

    /// Already in the agent's log when 编辑 is clicked, or the agent no longer in its turn: refused
    /// before anything is typed.
    func testAPromptAlreadyDeliveredIsRefusedWithoutTouchingTheTerminal() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)

        store.threadActivityByKey[key] = .idle
        await store.editPendingPromptNow(id: prompt.id)
        XCTAssertEqual(store.toastMessage, DeckStore.promptEditTooLateMessage(agent: "Claude Code"), "the agent ended its turn")
        XCTAssertEqual(terminal.keys, [])

        store.threadActivityByKey[key] = .working
        store.toastMessage = nil
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "u2", kind: .user, text: "fix the login"))
        await store.editPendingPromptNow(id: prompt.id)
        XCTAssertEqual(store.toastMessage, DeckStore.promptEditTooLateMessage(agent: "Claude Code"))
        XCTAssertEqual(terminal.keys, [], "no ↑")
        XCTAssertEqual(terminal.writes, [], "nothing typed")
        XCTAssertEqual(store.draftText(for: key), "")
    }

    /// Delivered while Deck waited to press ↑ (a prompt typed a moment ago): the check right
    /// before ↑ refuses it.
    func testAPromptDeliveredWhileWaitingToPressUpIsRefused() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)
        DeckStore.promptEditTypedSettle = 0.5
        let edit = Task { await store.editPendingPromptNow(id: prompt.id) }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [:], "no second 编辑 meanwhile")
        terminal.deliverQueue()
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "u2", kind: .user, text: "fix the login"))
        await edit.value
        XCTAssertEqual(terminal.keys, [], "no ↑")
        XCTAssertEqual(store.toastMessage, DeckStore.promptEditTooLateMessage(agent: "Claude Code"))
    }

    /// Text typed in Claude Code's own box would end up behind the queue and be lost: refused,
    /// left as it is.
    func testTextInClaudesInputBoxIsLeftAlone() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)
        terminal.text = "typed there"

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(terminal.text, "typed there")
        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(terminal.writes, [])
        XCTAssertEqual(terminal.queue, ["fix the login"], "still queued")
        XCTAssertEqual(pending(store, key).map(\.id), [prompt.id])
        XCTAssertTrue(store.toastMessage?.contains("输入框里有未发送的内容") == true, store.toastMessage ?? "")
    }

    /// Something typed in Deck's composer since stays: the prompt comes back in front of it.
    func testTextInDecksComposerIsKeptAfterThePromptThatComesBack() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)
        store.setDraftText("and the logout", for: key)

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(store.draftText(for: key), "fix the login\n\nand the logout")
        XCTAssertTrue(pending(store, key).isEmpty)
    }

    /// The queue held more than Deck's prompts (one typed in the terminal): put back as it was,
    /// with Enter, and nothing taken.
    func testAQueueWithAnotherPromptIsPutBack() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        terminal.queue.append("typed in the terminal")
        let prompt = try XCTUnwrap(pending(store, key).first)

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["up", "enter"])
        XCTAssertEqual(terminal.queue, ["fix the login\ntyped in the terminal"], "queued again, as Claude Code joined it")
        XCTAssertEqual(terminal.text, "")
        XCTAssertEqual(pending(store, key).map(\.id), [prompt.id])
        XCTAssertEqual(store.draftText(for: key), "")
        XCTAssertTrue(store.toastMessage?.contains("已原样放回队列") == true, store.toastMessage ?? "")
    }

    /// A long prompt comes back as Claude Code's paste token: taken as the prompt, the composer
    /// gets Deck's own copy.
    func testALongPromptShownAsAPasteTokenComesBack() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal)
        let long = (1...12).map { "LONG LINE \($0): the quick brown fox" }.joined(separator: "\n")
        terminal.shownAs = [long: "[Pasted text #1 +11 lines]"]
        try await sendQueued(long, store: store, key: key, terminal: terminal)
        let prompt = try XCTUnwrap(pending(store, key).first)

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(store.draftText(for: key), long)
        XCTAssertEqual(terminal.text, "")
        XCTAssertTrue(pending(store, key).isEmpty)
    }

    func testWhatUpBroughtBackIsToldApart() {
        func box(_ text: String, history: Bool = false) -> DeckTerminalInputBox {
            DeckTerminalInputBox(text: text, cursorAtEnd: true, hasTokens: text.contains("[Pasted text") || text.contains("[Image"),
                                 recalledHistory: history)
        }
        XCTAssertEqual(DeckStore.pulledBack(box("a b\nc"), queued: ["a\nb", "c"]), .theseOnly, "rows wrapped or joined otherwise")
        XCTAssertEqual(DeckStore.pulledBack(box("a"), queued: ["a"]), .theseOnly)
        XCTAssertEqual(DeckStore.pulledBack(box("a", history: true), queued: ["a"]), .history, "word for word, but history")
        XCTAssertEqual(DeckStore.pulledBack(box("a\nmine"), queued: ["a"]), .other)
        XCTAssertEqual(DeckStore.pulledBack(box("[Image #1] look"), queued: ["look"]), .theseOnly)
        XCTAssertEqual(DeckStore.pulledBack(box("[Pasted text #1 +11 lines]\nshort"), queued: ["long\ntext", "short"]), .theseOnly)
        XCTAssertEqual(DeckStore.pulledBack(box("[Pasted text #1 +11 lines]\nmine"), queued: ["long\ntext", "short"]), .other)
    }

    // MARK: Held by Deck, never typed

    /// A prompt Deck holds while a model switch goes in first: 编辑 withdraws it, the composer
    /// gets back its text, quotes and pasted image, and it is never typed, also once the switch
    /// is in.
    func testAHeldPromptIsWithdrawnWithAllItHeld() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        server.seedSession(id: sessionID, label: "repo", windows: [.init(
            id: "window:w-1", label: "w", blockID: "block:b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        let terminal = FakeAgentTerminal()
        terminal.attach(server, socket: server.socketPath)
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        store.threadActivityByKey[key] = .working

        store.selectComposerModel("opus")
        store.addQuote("the paragraph", author: "Claude Code", isExcerpt: false)
        let image = DeckPastedImages.shared.add(DeckTurnImageTests.png(width: 8, height: 6, color: .red))
        store.contextChipsByThread[key] = [image]
        store.setDraftText("go on", for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { store.pendingPromptsByThread[key]?.count == 1 }
        let held = try XCTUnwrap(store.pendingPromptsByThread[key]?.first)
        XCTAssertTrue(store.heldPromptIDs.contains(held.id))
        XCTAssertEqual(store.draftText(for: key), "")
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [held.id: .withdraw])

        await store.editPendingPromptNow(id: held.id)

        XCTAssertEqual(store.draftText(for: key), "go on")
        XCTAssertEqual(store.quotesByThread[key]?.map(\.text), ["the paragraph"])
        XCTAssertEqual(store.contextChipsByThread[key], [image])
        XCTAssertNotNil(DeckPastedImages.shared.png(for: image.path), "the pasted image is back in the composer")
        XCTAssertNil(store.pendingPromptsByThread[key], "no bubble")
        XCTAssertFalse(store.heldPromptIDs.contains(held.id))

        // The switch still goes in once Claude is idle; the prompt does not.
        store.threadActivityByKey[key] = .idle
        try await waitUntil(8) { terminal.submitted.count >= 1 }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(terminal.submitted, ["/model opus"])
        XCTAssertFalse(terminal.writes.contains { $0.contains("go on") }, "never typed")
        XCTAssertEqual(store.draftText(for: key), "go on", "not put back a second time")
        XCTAssertNil(store.pendingPromptsByThread[key])
    }

    // MARK: Agents that give nothing back

    /// Codex and TRAE take a prompt typed during their turn into it at once: once typed, there is
    /// no 编辑. One Deck still holds keeps it.
    func testAgentsWithoutPullBackOfferEditOnlyWhileDeckHoldsThePrompt() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(terminal, program: "codex", agent: "Codex")
        try await sendQueued("fix the login", store: store, key: key, terminal: terminal)
        let typed = try XCTUnwrap(pending(store, key).first)
        XCTAssertTrue(typed.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix))
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [:], "no 编辑 once typed")
        await store.editPendingPromptNow(id: typed.id)
        XCTAssertEqual(terminal.keys, [], "no ↑")
        XCTAssertEqual(pending(store, key).map(\.id), [typed.id])

        store.notePendingPrompt("held", threadKey: key, transcript: store.activeTranscript,
                                draft: DeckPromptDraft(text: "held", chips: [], quotes: [], images: []))
        let held = try XCTUnwrap(pending(store, key).last)
        store.heldPromptIDs.insert(held.id)
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [held.id: .withdraw])
    }

    /// Claude Code 2.1.346 showing a history entry recalled with ↑ (as `tmux capture-pane -e`
    /// showed it): the top rule carries a faint "History 2/2". Read as such only when asked;
    /// the readers that keep the box empty for a send still see no box, as before.
    func testClaudesHistoryBoxIsReadOnlyWhenAsked() throws {
        let titled = "\u{1B}[38;5;244m───\u{1B}[39m \u{1B}[2mHistory 2/2\u{1B}[0m \u{1B}[38;5;244m"
            + String(repeating: "─", count: 40) + "\u{1B}[39m"
        let rule = "\u{1B}[38;5;244m" + String(repeating: "─", count: 56) + "\u{1B}[39m"
        let vt = "earlier output\n" + titled + "\n❯ QUEUED THREE: say cherry\n" + rule + "\n\u{1B}[3;27H"
        XCTAssertNil(DeckTerminalInputBox.parse(vt: vt), "unchanged for the existing readers")
        let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt, acceptingHistory: true))
        XCTAssertEqual(box.text, "QUEUED THREE: say cherry")
        XCTAssertTrue(box.recalledHistory)
        XCTAssertTrue(box.cursorAtEnd)

        let pulled = "earlier output\n" + rule + "\n❯ QUEUED ONE: say the word apple\n  QUEUED TWO: say banana\n" + rule + "\n\u{1B}[4;25H"
        let queued = try XCTUnwrap(DeckTerminalInputBox.parse(vt: pulled, acceptingHistory: true))
        XCTAssertEqual(queued.text, "QUEUED ONE: say the word apple\nQUEUED TWO: say banana")
        XCTAssertFalse(queued.recalledHistory)
        XCTAssertEqual(DeckTerminalInputBox.parse(vt: pulled), queued)
    }

    func testTheButtonsUnderAPrompt() {
        let turn = DeckTranscriptTurn(id: DeckPendingPrompt.queuedIDPrefix + "x", kind: .user, text: "t")
        XCTAssertEqual(DeckTimelineTurnRow.promptActions(for: turn), [.copy("t")])
        XCTAssertEqual(DeckTimelineTurnRow.promptActions(for: turn, edit: .withdraw), [.edit(.withdraw), .copy("t")])
        XCTAssertFalse(DeckTimelineTurnRow.editHelp(.pullBack(count: 1), agentName: "Claude Code").contains("一起"))
    }
}
