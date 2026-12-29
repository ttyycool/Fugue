import XCTest
@testable import FugueDeck

/// Cursor CLI's queue of follow-ups as cursor-agent 2026.12.14 draws and handles it: a
/// `follow-ups` box above its prompt bar; with the bar empty its tip row says "enter send now",
/// and Enter sends the first follow-up at once (`onSendQueuedNow`); with text in the bar the row
/// says "↑ to edit" and Enter sends that text.
final class FakeCursorQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var _queue: [String] = []
    private var _bar = ""
    private var _keys: [String] = []
    private var _sentNow: [String] = []
    var beforeEnter: (@Sendable () -> Void)?
    /// The tip row's word for what Enter does ("send now", "steer", "interrupt and send").
    var enterAction = "send now"

    var queue: [String] {
        get { lock.withLock { _queue } }
        set { lock.withLock { _queue = newValue } }
    }
    var bar: String {
        get { lock.withLock { _bar } }
        set { lock.withLock { _bar = newValue } }
    }
    var keys: [String] { lock.withLock { _keys } }
    var sentNow: [String] { lock.withLock { _sentNow } }

    var screen: String {
        lock.withLock {
            var lines = ["  正在执行第一条命令。"]
            if !_queue.isEmpty {
                lines.append(" ┌─ follow-ups " + String(repeating: "─", count: 50) + "┐")
                for item in _queue { lines.append(" │ ○ \(item)" + String(repeating: " ", count: max(1, 60 - item.count)) + "│") }
                let tip = _bar.isEmpty ? "enter \(enterAction) · ↑ select/edit · esc cancel" : "↑ to edit"
                lines.append(" │ \(tip)" + String(repeating: " ", count: max(1, 60 - tip.count)) + "│")
                lines.append(" └" + String(repeating: "─", count: 64) + "┘")
            }
            lines.append(" ⠠⠛ Running  174.01k tokens")
            lines.append("  → " + (_bar.isEmpty ? "Add a follow-up" : _bar) + "        ctrl+c to stop")
            return lines.joined(separator: "\n")
        }
    }

    var port: DeckTerminalInputPort {
        DeckTerminalInputPort(
            readBox: { [self] in
                DeckTerminalInputBox(text: bar, cursorAtEnd: true, hasTokens: false, recalledHistory: false)
            },
            write: { _ in },
            pressKey: { [self] key in
                if key == "enter" { beforeEnter?() }
                lock.withLock {
                    _keys.append(key)
                    guard key == "enter" else { return }
                    if _bar.isEmpty {
                        if !_queue.isEmpty { _sentNow.append(_queue.removeFirst()) }
                    } else {
                        _bar = ""
                    }
                }
            },
            readScreen: { [self] in screen }
        )
    }

    /// The turns Deck reads from the box (`DeckLocalTrackAReader.cursorTypedPrompts`).
    func turns() -> [DeckTranscriptTurn] {
        queue.enumerated().map { index, text in
            DeckTranscriptTurn(id: "\(DeckPendingPrompt.terminalQueuedIDPrefix)cursor-\(index)-\(text.count)", kind: .user, text: text)
        }
    }
}

/// 立即发送 under a prompt waiting behind the agent's step, and 编辑 beside it: what each agent
/// allows, what Deck presses, and the prompt that went out just before the click.
@MainActor
final class DeckQueuedSendNowTests: XCTestCase {
    private var savedSettle: TimeInterval = 0
    private var savedPullWait: TimeInterval = 0
    private var savedSendNowWait: TimeInterval = 0

    override func setUp() async throws {
        savedSettle = DeckStore.promptEditTypedSettle
        savedPullWait = DeckStore.promptEditPullWait
        savedSendNowWait = DeckStore.sendNowWait
        DeckStore.promptEditTypedSettle = 0
        DeckStore.promptEditPullWait = 0.6
        DeckStore.sendNowWait = 0.6
    }

    override func tearDown() async throws {
        DeckStore.promptEditTypedSettle = savedSettle
        DeckStore.promptEditPullWait = savedPullWait
        DeckStore.sendNowWait = savedSendNowWait
    }

    /// A tab of `agent` at work, its terminal `port` (nil: one Deck cannot read).
    private func tab(program: String, agent: String, source: String, port: DeckTerminalInputPort?) throws -> (DeckStore, String) {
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
            agent_name: agent, activity: .working, source: source, source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "write the essay")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.terminalInputPortOverride = { _ in port }
        return (store, key)
    }

    private func claudeTab(_ terminal: FakeClaudeQueue, readable: Bool = true) throws -> (DeckStore, String) {
        try tab(program: "claude", agent: "Claude Code", source: "track_a_claude", port: readable ? terminal.port : nil)
    }

    /// Sends `text` from the composer while the agent works; `queueIn` gets it as the agent
    /// queues it.
    private func sendQueued(_ text: String, store: DeckStore, key: String, queueIn: (String) -> Void) async throws {
        let before = store.pendingPromptsByThread[key]?.count ?? 0
        store.setDraftText(text, for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { (store.pendingPromptsByThread[key]?.count ?? 0) == before + 1 }
        queueIn(text)
        store.toastMessage = nil
    }

    private func pending(_ store: DeckStore, _ key: String) -> [DeckPendingPrompt] {
        store.undeliveredPrompts(for: key, in: store.activeTranscript)
    }

    private func buttons(_ store: DeckStore, _ key: String) -> [String: DeckQueuedPromptButtons] {
        let waiting = pending(store, key)
        let offers = store.promptEditOffers(threadKey: key, waiting: waiting)
        return store.queuedPromptButtons(threadKey: key, waiting: waiting, turns: store.activeTranscript?.turns ?? [], editOffers: offers)
    }

    // MARK: Claude Code

    func testClaudeQueueThenSendNowPressesEnterOnTheEmptyBox() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertTrue(prompt.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "排队中")
        XCTAssertEqual(buttons(store, key), [prompt.id: DeckQueuedPromptButtons(editRefusal: nil, sendNow: .wholeQueue(count: 1))],
                       "编辑 (↑) and 立即发送 both offered")

        await store.sendQueuedPromptNowNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["enter"], "Enter on the empty box, as in the terminal")
        XCTAssertEqual(terminal.writes, [], "nothing typed")
        XCTAssertEqual(terminal.sentNow, [["fix the login"]])
        XCTAssertEqual(terminal.queue, [])
        let after = try XCTUnwrap(pending(store, key).first, "the bubble stays until the agent's log shows the prompt")
        XCTAssertEqual(after.text, "fix the login")
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(after.id), "no longer 排队中")
        XCTAssertEqual(store.toastMessage, "已立即发送")
        XCTAssertTrue(store.promptEditsInFlight.isEmpty)
    }

    /// Enter sends Claude Code's whole queue: 立即发送 on any of them says so and sends all.
    func testSeveralQueuedPromptsGoNowTogether() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("first", store: store, key: key) { terminal.queue.append($0) }
        try await sendQueued("second", store: store, key: key) { terminal.queue.append($0) }
        let waiting = pending(store, key)
        XCTAssertEqual(Set(buttons(store, key).values.map(\.sendNow)), [.wholeQueue(count: 2)])
        XCTAssertTrue(DeckTimelineTurnRow.sendNowHelp(.wholeQueue(count: 2), agentName: "Claude Code").contains("2 条消息会一起发出"))
        XCTAssertFalse(DeckTimelineTurnRow.sendNowHelp(.wholeQueue(count: 1), agentName: "Claude Code").contains("一起"))

        await store.sendQueuedPromptNowNow(id: waiting[1].id)

        XCTAssertEqual(terminal.sentNow, [["first", "second"]])
        XCTAssertTrue(pending(store, key).allSatisfy { !DeckPendingPrompt.isQueuedTurnID($0.id) })
        XCTAssertEqual(store.toastMessage, "已立即发送排队中的 2 条消息")
    }

    /// Claude Code 2.1.358 sends its queue on Ctrl+Enter, as its line says.
    func testTheKeyClaudeNamesIsPressed() async throws {
        let terminal = FakeClaudeQueue()
        terminal.sendsOnCtrlEnter = true
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }

        await store.sendQueuedPromptNowNow(id: try XCTUnwrap(pending(store, key).first).id)

        XCTAssertEqual(terminal.keys, [], "no Enter")
        XCTAssertEqual(terminal.sentNow, [["fix the login"]])
        XCTAssertEqual(store.toastMessage, "已立即发送")
    }

    /// Queued, then 编辑: still the ↑ pull-back, unchanged by 立即发送 being there.
    func testClaudeQueueThenEditStillPullsBack() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertEqual(store.promptEditOffers(threadKey: key, waiting: pending(store, key)), [prompt.id: .pullBack(count: 1)])

        await store.editPendingPromptNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["up"])
        XCTAssertEqual(store.draftText(for: key), "fix the login")
        XCTAssertTrue(pending(store, key).isEmpty)
        XCTAssertEqual(buttons(store, key), [:])
    }

    /// Already in the agent's log when 立即发送 is clicked, or the agent's turn over: refused, no key.
    func testAPromptAlreadyDeliveredIsNotSentAgain() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)

        store.threadActivityByKey[key] = .idle
        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(store.toastMessage, DeckStore.sendNowTooLateMessage(agent: "Claude Code"), "the agent ended its turn")

        store.threadActivityByKey[key] = .working
        store.toastMessage = nil
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "u2", kind: .user, text: "fix the login"))
        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(store.toastMessage, DeckStore.sendNowTooLateMessage(agent: "Claude Code"))
        XCTAssertEqual(terminal.keys, [], "no Enter")
        XCTAssertEqual(terminal.sentNow, [])
    }

    /// The queue went to Claude just before the click, its log not read yet: the screen shows no
    /// queue line any more, so nothing is pressed, and Deck says it went.
    func testAQueueThatJustWentIsNotPressedFor() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        terminal.deliverQueue()

        await store.sendQueuedPromptNowNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(store.toastMessage, DeckStore.sendNowTooLateMessage(agent: "Claude Code"))
        XCTAssertEqual(pending(store, key).map(\.id), [prompt.id], "left as it is until the log shows it")
    }

    /// The queue went to Claude as Enter arrived: Enter on the empty box with nothing queued does
    /// nothing in Claude Code, and the prompt has gone either way.
    func testAQueueThatGoesAsEnterArrivesIsHarmless() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        terminal.beforeEnter = { [terminal] in terminal.deliverQueue() }

        await store.sendQueuedPromptNowNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.sentNow, [], "nothing left to send")
        XCTAssertEqual(terminal.history, ["fix the login"], "sent once, by the agent itself")
        XCTAssertEqual(terminal.text, "")
    }

    /// Text typed in Claude Code's own box would go with Enter: refused, left as it is.
    func testTextInClaudesInputBoxIsLeftAlone() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        terminal.text = "typed there"

        await store.sendQueuedPromptNowNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(terminal.text, "typed there")
        XCTAssertEqual(terminal.queue, ["fix the login"])
        XCTAssertTrue(store.toastMessage?.contains("输入框里有未发送的内容") == true, store.toastMessage ?? "")
        XCTAssertTrue(DeckPendingPrompt.isQueuedTurnID(try XCTUnwrap(pending(store, key).first).id))
    }

    /// Claude Code not showing its queue line (an older version): not pressed, said why.
    func testNoQueueLineOnScreenIsRefused() async throws {
        let terminal = FakeClaudeQueue()
        terminal.showsQueueLine = false
        let (store, key) = try claudeTab(terminal)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)

        await store.sendQueuedPromptNowNow(id: prompt.id)

        XCTAssertEqual(terminal.keys, [])
        XCTAssertNotNil(store.toastMessage)
        XCTAssertEqual(terminal.queue, ["fix the login"])
    }

    /// A Claude Code terminal Deck cannot read (on another host): both buttons greyed out, with why.
    func testAnUnreadableClaudeTerminalGreysBothOut() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try claudeTab(terminal, readable: false)
        try await sendQueued("fix the login", store: store, key: key) { terminal.queue.append($0) }
        let prompt = try XCTUnwrap(pending(store, key).first)
        let shown = try XCTUnwrap(buttons(store, key)[prompt.id])
        XCTAssertFalse(shown.sendNow.isAvailable)
        XCTAssertTrue(shown.editRefusal?.contains("读不到") == true)

        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertTrue(store.toastMessage?.contains("不支持立即发送") == true, store.toastMessage ?? "")
    }

    // MARK: Codex and TRAE

    /// Codex takes a prompt sent during its turn into it at once (steer): nothing to hurry, and
    /// nothing to take back.
    func testCodexOffersNeitherAndSaysWhy() async throws {
        let terminal = FakeClaudeQueue()
        let (store, key) = try tab(program: "codex", agent: "Codex", source: "track_a_codex", port: terminal.port)
        try await sendQueued("fix the login", store: store, key: key) { _ in }
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertTrue(prompt.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix))
        let shown = try XCTUnwrap(buttons(store, key)[prompt.id])
        guard case .unavailable(let why) = shown.sendNow else { return XCTFail("立即发送 greyed out for Codex") }
        XCTAssertTrue(why.contains("并入当前轮次"), why)
        XCTAssertTrue(shown.editRefusal?.contains("无法取回") == true)

        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertTrue(store.toastMessage?.contains("不支持立即发送") == true, store.toastMessage ?? "")
    }

    // MARK: Cursor CLI

    private func cursorTab(_ terminal: FakeCursorQueue) throws -> (DeckStore, String) {
        let result = try tab(program: "cursor-agent", agent: "Cursor", source: "track_a_cursor", port: terminal.port)
        result.0.activeTranscript?.turns += terminal.turns()
        return result
    }

    func testCursorSendsItsFirstFollowUpNow() async throws {
        let terminal = FakeCursorQueue()
        terminal.queue = ["顺便修一下卡片", "再看看测试"]
        let (store, key) = try cursorTab(terminal)
        let turns = terminal.turns()
        let shown = buttons(store, key)
        XCTAssertEqual(shown[turns[0].id]?.sendNow, .cursorFirstFollowUp)
        guard case .unavailable(let why)? = shown[turns[1].id]?.sendNow else { return XCTFail("only the first can go now") }
        XCTAssertTrue(why.contains("最前"), why)
        XCTAssertNotNil(shown[turns[0].id]?.editRefusal, "编辑 greyed out: Cursor edits its queue in its own box")

        await store.sendQueuedPromptNowNow(id: turns[0].id)

        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.sentNow, ["顺便修一下卡片"])
        XCTAssertEqual(terminal.queue, ["再看看测试"])
        XCTAssertEqual(store.toastMessage, "已立即发送")
    }

    /// The follow-up went to Cursor just before the click: no box on screen, nothing pressed.
    func testCursorFollowUpThatWentIsNotPressedFor() async throws {
        let terminal = FakeCursorQueue()
        terminal.queue = ["顺便修一下卡片"]
        let (store, key) = try cursorTab(terminal)
        let first = try XCTUnwrap(terminal.turns().first)
        terminal.queue = []

        await store.sendQueuedPromptNowNow(id: first.id)

        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(store.toastMessage, DeckStore.sendNowTooLateMessage(agent: "Cursor"))
    }

    /// Another follow-up is first by now, or text sits in Cursor's bar: refused, nothing pressed.
    func testCursorRefusesWhenTheQueueOrBarChanged() async throws {
        let terminal = FakeCursorQueue()
        terminal.queue = ["顺便修一下卡片"]
        let (store, key) = try cursorTab(terminal)
        let first = try XCTUnwrap(terminal.turns().first)

        terminal.bar = "帮我看看测试"
        await store.sendQueuedPromptNowNow(id: first.id)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertTrue(store.toastMessage?.contains("输入框里有未发送的内容") == true, store.toastMessage ?? "")
        XCTAssertEqual(terminal.bar, "帮我看看测试")

        terminal.bar = ""
        terminal.queue = ["别的消息"]
        await store.sendQueuedPromptNowNow(id: first.id)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertTrue(store.toastMessage?.contains("已经变了") == true, store.toastMessage ?? "")
        _ = key
    }

    /// The follow-up went as Enter arrived: Enter on Cursor's empty bar with nothing queued does
    /// nothing; Deck says the queue did not change the way it pressed for.
    func testCursorFollowUpGoingAsEnterArrives() async throws {
        let terminal = FakeCursorQueue()
        terminal.queue = ["顺便修一下卡片"]
        let (store, _) = try cursorTab(terminal)
        let first = try XCTUnwrap(terminal.turns().first)
        terminal.beforeEnter = { [terminal] in terminal.queue = [] }

        await store.sendQueuedPromptNowNow(id: first.id)

        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.sentNow, [], "nothing sent twice")
        XCTAssertEqual(store.toastMessage, "已立即发送", "the box no longer holds it")
    }

    // MARK: Reading the screens

    func testCursorTipRowIsRead() {
        let box = { (tip: String) in
            """
            ┌─ follow-ups ──────────────────────────────────────────────────────────┐
            │ ○ old queued text                                                     │
            │ \(tip)                           │
            └───────────────────────────────────────────────────────────────────────┘
            → Add a follow-up                                          ctrl+c to stop
            """
        }
        XCTAssertEqual(DeckStore.cursorFollowUpsEnterAction(onScreen: box("enter send now · ↑ select/edit · esc cancel")), "send now")
        XCTAssertEqual(DeckStore.cursorFollowUpsEnterAction(onScreen: box("enter steer · ↑ select/edit · esc cancel")), "steer")
        XCTAssertEqual(DeckStore.cursorFollowUpsEnterAction(onScreen: box("+2 more lines · enter interrupt and send · ↑ select/edit · esc cancel")),
                       "interrupt and send")
        XCTAssertNil(DeckStore.cursorFollowUpsEnterAction(onScreen: box("↑ to edit")), "text in the bar")
        XCTAssertNil(DeckStore.cursorFollowUpsEnterAction(onScreen: "→ Add a follow-up"), "no box")
        XCTAssertNil(DeckStore.cursorFollowUpsEnterAction(onScreen: box("editing · enter done · esc close")))
    }

    func testClaudesQueueLineIsReadWrappedOrCut() {
        XCTAssertTrue(DeckStore.claudeShowsQueuedMessages("❯ \n  Press up to edit queued messages, Enter to send them now"))
        XCTAssertTrue(DeckStore.claudeShowsQueuedMessages("  Press up to edit queued\n  messages, Enter to send them now"))
        XCTAssertTrue(DeckStore.claudeShowsQueuedMessages("  Press up to edit queued messages, Ent"))
        XCTAssertFalse(DeckStore.claudeShowsQueuedMessages("❯ Try \"refactor\"\n  ? for shortcuts"))
    }

    func testQueuedTextMatching() {
        XCTAssertTrue(DeckStore.sameQueuedText("顺便修一下 卡片", "顺便修一下\n卡片"))
        XCTAssertTrue(DeckStore.sameQueuedText("[Pasted text #1 +30 lines]", "a very long paste"))
        XCTAssertFalse(DeckStore.sameQueuedText("别的消息", "顺便修一下卡片"))
    }
}
