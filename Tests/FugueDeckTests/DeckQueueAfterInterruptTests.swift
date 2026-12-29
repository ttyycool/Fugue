import XCTest
@testable import FugueDeck

/// A Codex terminal with prompts in its own queue: the queue drawn above its input box, the box's
/// text, and what Enter does there. With the box empty and the agent resting, Enter starts the
/// queue (`startsQueueOnEnter`); with text in the box, that text goes.
final class FakeCodexQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var _queue: [String] = []
    private var _typed = ""
    private var _interrupted = false
    private var _keys: [String] = []
    private var _started: [String] = []
    var startsQueueOnEnter = true
    /// The input box's width: a longer text reads back over several rows (cut inside words too).
    var boxWidth = 200

    var queue: [String] {
        get { lock.withLock { _queue } }
        set { lock.withLock { _queue = newValue } }
    }
    var typed: String {
        get { lock.withLock { _typed } }
        set { lock.withLock { _typed = newValue } }
    }
    var interrupted: Bool {
        get { lock.withLock { _interrupted } }
        set { lock.withLock { _interrupted = newValue } }
    }
    var keys: [String] { lock.withLock { _keys } }
    var started: [String] { lock.withLock { _started } }

    /// Enter as Codex takes it (also another client's, `fromElsewhere`).
    func enter(fromElsewhere: Bool = false) {
        lock.withLock {
            if !fromElsewhere { _keys.append("enter") }
            if !_typed.isEmpty {
                _started.append(_typed)
                _typed = ""
                _interrupted = false
            } else if startsQueueOnEnter, !_queue.isEmpty {
                _started += _queue
                _queue = []
                _interrupted = false
            }
        }
    }

    /// Codex puts its queue back into the input box on the interrupt, after `extra` (what the
    /// user had typed there).
    func restore(extra: String = "") {
        lock.withLock {
            _typed = _queue.joined(separator: "\n") + extra
            _queue = []
        }
    }

    /// The box's text as read off the screen: one row per `boxWidth` characters.
    var boxText: String {
        let chars = Array(typed)
        return stride(from: 0, to: chars.count, by: boxWidth)
            .map { String(chars[$0..<min($0 + boxWidth, chars.count)]) }
            .joined(separator: "\n")
    }

    var screen: String {
        lock.withLock {
            var rows = ["• Read the build log"]
            if _interrupted { rows.append("■ Conversation interrupted - tell the model what to do differently.") }
            if !_queue.isEmpty {
                rows.append("  Queued follow-up inputs")
                rows += _queue.map { "    ↳ \($0)" }
                rows.append("      ⌥ + ↑ edit last queued message")
            }
            rows += ["", "› \(_typed)", "", "  gpt-5.5 high · 62% left · ~/w"]
            return rows.joined(separator: "\n")
        }
    }

    var port: DeckTerminalInputPort {
        DeckTerminalInputPort(
            readBox: { [self] in DeckTerminalInputBox(text: boxText, cursorAtEnd: true, hasTokens: false) },
            write: { _ in },
            pressKey: { [self] key in
                if key == "enter" { enter() } else { lock.withLock { _keys.append(key) } }
            },
            readScreen: { [self] in screen }
        )
    }
}

/// A prompt Deck handed to Codex's queue that an interrupted turn left there: Deck sends it once
/// the agent rests (Enter on the empty box), never over text in the box, once per interrupt, and
/// leaves a normal end to Codex (`DeckStore+QueueAfterInterrupt`).
@MainActor
final class DeckQueueAfterInterruptTests: XCTestCase {
    private var savedSettle: TimeInterval = 0
    private var savedSendNowWait: TimeInterval = 0

    override func setUp() async throws {
        savedSettle = DeckStore.interruptSendSettle
        savedSendNowWait = DeckStore.sendNowWait
        DeckStore.interruptSendSettle = 0
        DeckStore.sendNowWait = 0.5
    }

    override func tearDown() async throws {
        DeckStore.interruptSendSettle = savedSettle
        DeckStore.sendNowWait = savedSendNowWait
    }

    /// A Codex tab at work, its terminal `terminal`, with `text` sent while it works and handed to
    /// its queue (`viaQueue`; typed otherwise).
    private func codexTab(_ terminal: FakeCodexQueue, sending text: String, viaQueue: Bool = true) async throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "Codex", label: nil,
                                  program_name: "codex", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Codex", activity: .working, source: "track_a_codex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "write the essay")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.terminalInputPortOverride = { _ in terminal.port }
        store.setDraftText(text, for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { !(store.pendingPromptsByThread[key] ?? []).isEmpty }
        if viaQueue {
            store.noteAgentQueueDelivery(text, threadKey: key)
            terminal.queue.append(text)
        }
        store.toastMessage = nil
        return (store, key)
    }

    /// Esc in the terminal: the turn ends interrupted, the agent rests.
    private func interrupt(_ store: DeckStore, _ key: String, _ terminal: FakeCodexQueue) {
        terminal.interrupted = true
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "codex-n-9", kind: .notice, text: "已中断"))
        store.activeTranscript?.activity = .idle
        store.threadActivityByKey[key] = .idle
    }

    /// Deck's terminal ticks, `n` of them.
    private func ticks(_ store: DeckStore, _ key: String, _ n: Int = 3) async {
        for _ in 0..<n { _ = await store.sendPromptsLeftByInterruptIfDue(threadKey: key) }
    }

    private func pending(_ store: DeckStore, _ key: String) -> [DeckPendingPrompt] {
        store.undeliveredPrompts(for: key, in: store.activeTranscript)
    }

    private func buttons(_ store: DeckStore, _ key: String) -> [String: DeckQueuedPromptButtons] {
        let waiting = pending(store, key)
        let offers = store.promptEditOffers(threadKey: key, waiting: waiting)
        return store.queuedPromptButtons(threadKey: key, waiting: waiting, turns: store.activeTranscript?.turns ?? [], editOffers: offers)
    }

    func testAnInterruptSendsTheQueuedPromptOnce() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertTrue(prompt.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "排队中")
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [], "working: nothing")

        interrupt(store, key, terminal)
        XCTAssertEqual(buttons(store, key)[prompt.id]?.interrupted, true, "says it has not gone")
        await ticks(store, key)

        XCTAssertEqual(terminal.keys, ["enter"], "one Enter on the empty box")
        XCTAssertEqual(terminal.started, ["fix the login page"])
        let after = try XCTUnwrap(pending(store, key).first, "the bubble stays until the log shows it")
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(after.id), "no longer 排队中")
        XCTAssertEqual(buttons(store, key), [:])
        XCTAssertNil(store.toastMessage, "sent on its own: no toast")

        // Interrupted again before its log was read: nothing more is pressed.
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"])
    }

    func testRedrawDoesNotConsumeTheOnlyAttempt() async throws {
        let terminal = FakeCodexQueue()
        let text = "finish this job"
        let (store, key) = try await codexTab(terminal, sending: text)
        interrupt(store, key, terminal)
        terminal.queue = []
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        terminal.queue = [text]
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.started, [text])
    }

    func testSystemInterruptAndRestoredDraft() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "finish this job")
        interrupt(store, key, terminal)
        store.activeTranscript?.turns.removeLast()
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "codex-n-11", kind: .system, text: "已中断"))
        terminal.restore()
        await ticks(store, key)
        XCTAssertEqual(terminal.started, ["finish this job"])
    }

    func testFirstPromptQueuedWhileAgentLookedIdleSurvivesAnInterrupt() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "finish this job")
        store.pendingPromptsByThread[key]?[0].id = "deck-pending-idle"
        interrupt(store, key, terminal)
        await ticks(store, key)
        XCTAssertEqual(terminal.started, ["finish this job"])
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"])
    }

    func testInterruptedQueueRechecksAfterReadingTheScreen() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "finish this job")
        interrupt(store, key, terminal)
        store.terminalInputPortOverride = { _ in
            DeckTerminalInputPort(readBox: { await terminal.port.readBox() }, write: { _ in },
                pressKey: terminal.port.pressKey, readScreen: {
                    let screen = terminal.screen
                    terminal.typed = "my separate message"
                    return screen
                })
        }
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(terminal.typed, "my separate message")
    }

    /// A normal end: Codex starts its queue itself; Deck presses nothing and says nothing new.
    func testANormalEndIsLeftToCodex() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "a1", kind: .assistant, text: "done"))
        store.threadActivityByKey[key] = .idle
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertEqual(buttons(store, key)[prompt.id]?.interrupted, false)
    }

    /// Text in Codex's input box: never Enter, automatically or on 立即发送; the bubble says the
    /// prompt has not gone and keeps 立即发送.
    func testTextInTheBoxIsNeverSent() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        terminal.typed = "my own words"
        interrupt(store, key, terminal)
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(terminal.typed, "my own words")

        let prompt = try XCTUnwrap(pending(store, key).first)
        let shown = try XCTUnwrap(buttons(store, key)[prompt.id])
        XCTAssertTrue(shown.interrupted)
        XCTAssertEqual(shown.sendNow, .agentQueueAfterInterrupt)
        XCTAssertNotNil(shown.editRefusal)

        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertTrue(store.toastMessage?.contains("输入框里有未发送的内容") == true, store.toastMessage ?? "")
        XCTAssertTrue(DeckPendingPrompt.isQueuedTurnID(try XCTUnwrap(pending(store, key).first).id))

        // Emptied by the user: 立即发送 now goes.
        terminal.typed = ""
        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.started, ["fix the login page"])
        XCTAssertEqual(store.toastMessage, "已立即发送")
    }

    /// Another client's Enter (the server's, for a prompt it queued) took the queue first: Deck reads
    /// the screen again, finds its prompt gone from the queue, and presses nothing.
    func testASecondActorFindsTheQueueTaken() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        interrupt(store, key, terminal)
        _ = await store.sendPromptsLeftByInterruptIfDue(threadKey: key)
        terminal.enter(fromElsewhere: true)
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [], "Deck pressed nothing")
        XCTAssertEqual(terminal.started, ["fix the login page"], "sent once")
    }

    /// Enter that did not start the queue: not pressed again for the same interrupt.
    func testAPressThatDidNothingIsNotRepeated() async throws {
        let terminal = FakeCodexQueue()
        terminal.startsQueueOnEnter = false
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        interrupt(store, key, terminal)
        await ticks(store, key, 5)
        XCTAssertEqual(terminal.keys, ["enter"])
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertEqual(buttons(store, key)[prompt.id]?.sendNow, .agentQueueAfterInterrupt, "立即发送 stays for the user")
    }

    /// A prompt Deck typed (not handed to the queue): Codex steered it into the turn, and Esc sends
    /// a steer itself. Not Deck's to send.
    func testOnlyPromptsDeckQueuedAreSent() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page", viaQueue: false)
        interrupt(store, key, terminal)
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertEqual(buttons(store, key)[prompt.id]?.interrupted, false)
    }

    func testReadingTheScreenAndTheTurn() {
        let screen = "• Ran tests\n■ Conversation interrupted - tell the model what to do differently.\n  Queued follow-up inputs\n    ↳ 顺便修一下登录页的样式，然后跑一遍测试\n\n› \n"
        XCTAssertTrue(DeckStore.agentQueueShows("顺便修一下登录页的样式，然后跑一遍测试", onScreen: screen))
        XCTAssertFalse(DeckStore.agentQueueShows("another message", onScreen: screen))
        let cut = "  Queued follow-up inputs\n    ↳ please refactor the parser and keep the old te…\n› "
        XCTAssertTrue(DeckStore.agentQueueShows("please refactor the parser and keep the old tests passing", onScreen: cut))
        let wrapped = "  Messages to be submitted at end of turn\n    ↳ please refactor the parser and\n      keep the old tests\n› "
        XCTAssertTrue(DeckStore.agentQueueShows("please refactor the parser and keep the old tests", onScreen: wrapped))
        XCTAssertFalse(DeckStore.agentQueueShows("fix the build", onScreen: "› fix the build\n• Done\n■ Conversation interrupted\n\n› "),
                       "above the interrupt: the conversation")
        XCTAssertFalse(DeckStore.agentQueueShows("x", onScreen: "no input box"))

        let empty = DeckTerminalInputBox(text: "", cursorAtEnd: true, hasTokens: false)
        let typed = DeckTerminalInputBox(text: "my words", cursorAtEnd: true, hasTokens: false)
        let pasted = DeckTerminalInputBox(text: "", cursorAtEnd: true, hasTokens: true)
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: empty, shown: true, auto: true, prompt: "p"), .enter)
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: typed, shown: true, auto: false, prompt: "p"), .leaveInput)
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: pasted, shown: true, auto: false, prompt: "p"), .leaveInput)
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: nil, shown: true, auto: false, prompt: "p"), .leaveInput, "a dialog or menu")
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: empty, shown: false, auto: true, prompt: "p"), .leaveQueue)
        let box = { (t: String) in DeckTerminalInputBox(text: t, cursorAtEnd: true, hasTokens: false) }
        let prompt = "fix the login page"
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: box("fix the login page"), shown: false, auto: true, prompt: prompt), .enter, "put back")
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: box("fix the lo\ngin page"), shown: false, auto: true, prompt: prompt), .enter, "wrapped")
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: box("fix the login page"), shown: true, auto: true, prompt: prompt), .leaveInput,
                       "still queued too: typed by the user")
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: box("fix the login page and more"), shown: false, auto: false, prompt: prompt), .leaveInput)
        XCTAssertEqual(DeckStore.interruptedQueuePress(box: empty, shown: false, auto: false, prompt: "p"), .enter, "立即发送 clicked")

        let turns = { (t: [DeckTranscriptTurn]) in
            DeckStructuredTranscript(agent_name: "Codex", activity: .idle, source: "track_a_codex", source_path: nil, approval: nil, turns: t, viewport_tail: "")
        }
        XCTAssertTrue(DeckStore.turnEndedByInterrupt(turns([DeckTranscriptTurn(id: "n", kind: .notice, text: "已中断")])))
        XCTAssertFalse(DeckStore.turnEndedByInterrupt(turns([DeckTranscriptTurn(id: "n", kind: .notice, text: "已中断"),
                                                            DeckTranscriptTurn(id: "a", kind: .assistant, text: "b")])))
        XCTAssertFalse(DeckStore.turnEndedByInterrupt(nil))

        XCTAssertTrue(DeckTimelineTurnRow.sendNowHelp(.agentQueueAfterInterrupt, agentName: "Codex").contains("中断"))
        XCTAssertEqual(DeckTimelineTurnRow.interruptedQueuedNote(agentName: "Codex"), "Codex 已中断，这条消息还没发出")
    }

    // MARK: Put back into the input box

    /// Codex put the queued prompt back into its input box on the interrupt: sent once, as it is.
    func testAPromptPutBackInTheBoxIsSent() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        interrupt(store, key, terminal)
        terminal.restore()
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.started, ["fix the login page"])
        XCTAssertEqual(terminal.typed, "")
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(try XCTUnwrap(pending(store, key).first).id))
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"], "once")
    }

    /// The prompt put back with the user's own words after it: never Enter.
    func testAPutBackPromptWithTheUsersWordsIsNotSent() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        interrupt(store, key, terminal)
        terminal.restore(extra: "\nand also the header")
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        let prompt = try XCTUnwrap(pending(store, key).first)
        XCTAssertEqual(buttons(store, key)[prompt.id]?.interrupted, true, "还没发出")
        await store.sendQueuedPromptNowNow(id: prompt.id)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertTrue(store.toastMessage?.contains("输入框里有未发送的内容") == true, store.toastMessage ?? "")
    }

    /// A long prompt put back reads over several rows of the box: still the prompt, sent.
    func testAWrappedLongPromptPutBackIsSent() async throws {
        let terminal = FakeCodexQueue()
        terminal.boxWidth = 23
        let long = "please refactor the configuration parser so that nested tables keep their order, then run the whole test suite"
        let (store, key) = try await codexTab(terminal, sending: long)
        interrupt(store, key, terminal)
        terminal.restore()
        XCTAssertGreaterThan(terminal.boxText.split(separator: "\n").count, 3)
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, ["enter"])
        XCTAssertEqual(terminal.started, [long])
    }

    /// Another client's Enter submitted the put-back prompt first: Deck reads again, finds the box
    /// empty and nothing queued, and presses nothing.
    func testASecondActorFindsThePutBackPromptGone() async throws {
        let terminal = FakeCodexQueue()
        let (store, key) = try await codexTab(terminal, sending: "fix the login page")
        interrupt(store, key, terminal)
        terminal.restore()
        _ = await store.sendPromptsLeftByInterruptIfDue(threadKey: key)
        terminal.enter(fromElsewhere: true)
        await ticks(store, key)
        XCTAssertEqual(terminal.keys, [])
        XCTAssertEqual(terminal.started, ["fix the login page"], "sent once")
    }
}
