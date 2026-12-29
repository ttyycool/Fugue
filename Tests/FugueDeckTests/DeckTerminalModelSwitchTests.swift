import XCTest
@testable import FugueDeck

/// An agent's terminal as a model or effort switch sees it: the input box (typed text, Enter
/// sends it), what Enter sent, and what it got in order. Behind a mock socket (`attach`), it gets
/// everything Deck types, through the socket or the input port alike. Like Claude Code, it can
/// ignore what comes while a slash command runs (`slashCommandTime`), its input box hidden.
final class FakeAgentTerminal: @unchecked Sendable {
    private let lock = NSLock()
    private var _text = ""
    private var _showsBox = true
    private var _writes: [String] = []
    private var _dropped: [String] = []
    private var _submitted: [String] = []
    private var busyUntil = Date.distantPast
    var writeDelay: TimeInterval = 0
    /// Enter on a slash command keeps the terminal deaf this long.
    var slashCommandTime: TimeInterval = 0
    /// Enter on this text brings up a dialog: no input box shows after it.
    var dialogAfter: String?
    private var forward: (@Sendable (String) -> Void)?

    var text: String {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue } }
    }
    var showsBox: Bool {
        get { lock.withLock { _showsBox } }
        set { lock.withLock { _showsBox = newValue } }
    }
    var writes: [String] { lock.withLock { _writes } }
    var dropped: [String] { lock.withLock { _dropped } }
    var submitted: [String] { lock.withLock { _submitted } }

    /// What the mock socket gets for `block:b-1` reaches this terminal, and the port writes there.
    func attach(_ server: MockLocalControlServer, socket: String) {
        server.inputHook = { [weak self] bytes in self?.receive(bytes) }
        forward = { bytes in try? MockControlSocketClient.send(socketPath: socket, blockID: "block:b-1", text: bytes) }
    }

    func receive(_ bytes: String) {
        lock.withLock {
            guard Date() >= busyUntil else {
                _dropped.append(bytes)
                return
            }
            _writes.append(bytes)
            if bytes == "\r" {
                _submitted.append(_text)
                if _text == dialogAfter { _showsBox = false }
                if _text.hasPrefix("/"), slashCommandTime > 0 { busyUntil = Date().addingTimeInterval(slashCommandTime) }
                _text = ""
            } else if bytes.allSatisfy({ $0 == "\u{7F}" }) {
                _text = String(_text.dropLast(bytes.count))
            } else {
                _text += bytes
            }
        }
    }

    var port: DeckTerminalInputPort {
        DeckTerminalInputPort(
            readBox: { [self] in
                lock.withLock {
                    _showsBox && Date() >= busyUntil ? DeckTerminalInputBox(text: _text, cursorAtEnd: true, hasTokens: false) : nil
                }
            },
            write: { [self] bytes in
                if writeDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(writeDelay * 1e9)) }
                if let forward { forward(bytes) } else { receive(bytes) }
            }
        )
    }
}

/// A model or reasoning level picked in Deck for an agent in a terminal tab takes effect at once:
/// Deck types `/model` / `/effort` (Claude Code) or `/model <id> --reasoning=<level>` (Codex,
/// TRAE) as soon as the agent is idle with an empty input box. While the agent works, shows a
/// dialog or holds typed text, the switch waits and goes in when it can, or just before the next
/// prompt; nothing tells the user it takes effect later.
@MainActor
final class DeckTerminalModelSwitchTests: XCTestCase {
    private let sessionID = "session:mmmmmmmm-mmmm-mmmm-mmmm-mmmmmmmmmmmm"
    private var savedConfirmReads: [TimeInterval] = []

    override func setUp() async throws {
        savedConfirmReads = DeckStore.terminalSettingsConfirmReads
        DeckStore.terminalSettingsConfirmReads = [0.15, 0.15]
    }

    override func tearDown() async throws {
        DeckStore.terminalSettingsConfirmReads = savedConfirmReads
    }

    private let codexCatalog = [
        DeckAppServerModel(id: "gpt-6.2-sol", model: "gpt-6.2-sol", displayName: "GPT-6.2-Sol",
                           supportedEfforts: ["low", "medium", "high", "xhigh"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low", isDefault: true),
        DeckAppServerModel(id: "gpt-6.2-astra", model: "gpt-6.2-astra", displayName: "GPT-6.2-Astra",
                           supportedEfforts: ["low", "medium", "high"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low"),
    ]

    private func codexScreen(footer: String) -> String {
        """
        • Ran ls

        ────────────────────────────────────────────────────────────
        › Ask Codex to do anything
        ────────────────────────────────────────────────────────────
          \(footer) · /tmp · main · Context 3% used
        """
    }

    /// A local tab of `program` on a mock Fugue socket, its terminal `terminal`, idle.
    private func tab(_ server: MockLocalControlServer, program: String, capture: String = "",
                     terminal: FakeAgentTerminal) async throws -> (DeckStore, String) {
        server.seedSession(
            id: sessionID, label: "repo",
            windows: [.init(id: "window:w-1", label: "w", blockID: "block:b-1", programName: program,
                            title: program == "claude" ? "Claude Code" : "Codex", cwd: "/tmp", statusState: "idle")],
            captureText: capture
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.discoveredModelsByAgent[.codex] = codexCatalog
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .idle
        if var transcript = store.activeTranscript {
            transcript.activity = .idle
            store.activeTranscript = transcript
        }
        // The tab is on this Mac's (mock) server; its input reaches the fake terminal behind the mock.
        terminal.attach(server, socket: server.socketPath)
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        return (store, key)
    }

    private func settle(_ seconds: Double = 0.3) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    func testTheCommandsForEachAgent() {
        let both = DeckPendingTerminalSettings(model: "opus", effort: "high")
        XCTAssertEqual(both.commands(for: .claude), ["/model opus\r", "/effort high\r"], "model first")
        XCTAssertEqual(DeckPendingTerminalSettings(effort: "low").commands(for: .claude), ["/effort low\r"])
        XCTAssertEqual(DeckPendingTerminalSettings().commands(for: .claude), [])
        XCTAssertEqual(DeckPendingTerminalSettings(model: "gpt-6.2-astra", effort: "high").commands(for: .codex),
                       ["/model gpt-6.2-astra --reasoning=high\r"], "one /model takes both")
        XCTAssertEqual(DeckPendingTerminalSettings(effort: "xhigh").commands(for: .trae, runningModel: "GPT-6.2-Sol"),
                       ["/model GPT-6.2-Sol --reasoning=xhigh\r"], "the running model, with the new effort")
        XCTAssertEqual(DeckPendingTerminalSettings(effort: "xhigh").commands(for: .codex), [], "no model known")
        XCTAssertEqual(DeckPendingTerminalSettings(effort: "low").commands(for: .codex, runningModel: "GPT-6.1 Terra"), [],
                       "a footer's display name is not a model id")
        XCTAssertEqual(DeckStore.promptSequence("  hi \n"), "hi\r")
    }

    func testAnIdleClaudeTabTakesTheSwitchAtOnce() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.composerModelSwitch, .typedIntoTerminal)

        store.selectComposerEffort("xhigh")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh", "the chip shows it at once")
        try await waitUntil { terminal.submitted.count == 1 }
        XCTAssertEqual(terminal.submitted, ["/effort xhigh"])
        XCTAssertEqual(terminal.writes, ["/effort xhigh", "\r"], "the text, then Enter on its own")
        XCTAssertNil(store.pendingTerminalSettingsByThread[key])
        XCTAssertFalse(store.composerModelSwitchIsPending)
        XCTAssertNil(store.toastMessage, "no hint that it takes effect later")

        store.selectComposerModel("opus")
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted.last, "/model opus")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh", "the effort stays")
        XCTAssertNil(store.toastMessage)
    }

    func testABusyClaudeTabTakesTheSwitchOnceIdle() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working

        store.selectComposerModel("sonnet")
        store.selectComposerEffort("low")
        await settle()
        XCTAssertEqual(terminal.writes, [], "nothing typed while Claude works")
        XCTAssertEqual(store.pendingTerminalSettingsByThread[key], DeckPendingTerminalSettings(model: "sonnet", effort: "low"), "the last pick of each")
        XCTAssertTrue(store.composerModelSwitchIsPending)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "sonnet", "the chip shows the pick meanwhile")
        XCTAssertEqual(store.effectiveComposerEffort, "low")
        XCTAssertNil(store.toastMessage)

        // Claude is done: the next look at the terminal types it.
        store.threadActivityByKey[key] = .idle
        store.requestTerminalSettingsApply()
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted, ["/model sonnet", "/effort low"])
        XCTAssertFalse(store.composerModelSwitchIsPending)
    }

    func testNothingIsTypedIntoADialogOrOverTypedText() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }

        // A trust dialog: no input box, and Deck does not even look for one.
        let block = try XCTUnwrap(store.selectedBlock)
        let base = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: DeckAgentInterstitialTests.claudeTrust)
        store.activeTranscript = DeckAgentInterstitial.applied(to: base, screen: DeckAgentInterstitialTests.claudeTrust)
        XCTAssertNotNil(store.activeTranscript?.interstitial)
        store.selectComposerEffort("high")
        await settle()
        store.requestTerminalSettingsApply()
        await settle()
        XCTAssertEqual(terminal.writes, [], "no keys while the dialog is up")
        XCTAssertTrue(store.composerModelSwitchIsPending)

        // A dialog the box is not shown under (a permission prompt).
        store.activeTranscript?.interstitial = nil
        terminal.showsBox = false
        store.requestTerminalSettingsApply()
        await settle()
        XCTAssertEqual(terminal.writes, [])

        // Text in the input box (typed in the terminal).
        terminal.showsBox = true
        terminal.text = "half a prompt"
        store.requestTerminalSettingsApply()
        await settle()
        XCTAssertEqual(terminal.writes, [], "not typed after what is in the box")

        terminal.text = ""
        store.requestTerminalSettingsApply()
        try await waitUntil { !terminal.submitted.isEmpty }
        XCTAssertEqual(terminal.submitted, ["/effort high"])
        XCTAssertNil(store.pendingTerminalSettingsByThread[key])
    }

    /// `/model` brought up a dialog: `/effort` is not typed into it, and waits for the input box.
    func testACommandThatBringsUpADialogStopsTheRest() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.dialogAfter = "/model opus"
        let savedTimeout = DeckStore.terminalSettingsAckTimeout
        DeckStore.terminalSettingsAckTimeout = 0.8
        defer { DeckStore.terminalSettingsAckTimeout = savedTimeout }
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerModel("opus")
        store.selectComposerEffort("max")
        store.threadActivityByKey[key] = .idle
        store.requestTerminalSettingsApply()
        try await waitUntil { store.pendingTerminalSettingsByThread[key] != nil && !terminal.submitted.isEmpty }
        await settle(0.3)
        XCTAssertEqual(terminal.writes, ["/model opus", "\r"], "nothing after the dialog came up")
        XCTAssertEqual(store.pendingTerminalSettingsByThread[key], DeckPendingTerminalSettings(effort: "max"))

        terminal.showsBox = true
        store.requestTerminalSettingsApply()
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted, ["/model opus", "/effort max"])
    }

    /// A prompt sent while Claude works and a model switch waits: held in Deck (shown as waiting)
    /// until Claude is idle, then the switch, then the prompt. `/model` in a turn asks "Switch
    /// model?" and the prompt's keys would answer it.
    func testAPromptSentWhileAModelSwitchWaitsGoesAfterIt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerModel("opus")
        store.selectComposerEffort("high")
        await settle()
        XCTAssertEqual(terminal.writes, [])
        XCTAssertFalse(store.switchGoesIntoTheTurn(threadKey: key), "a model does not go into a turn")

        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        await settle(0.6)
        XCTAssertEqual(terminal.writes, [], "nothing typed into Claude's turn")
        XCTAssertEqual(store.pendingPromptsByThread[key]?.map(\.text), ["go on"], "shown as waiting")

        store.threadActivityByKey[key] = .idle
        try await waitUntil { terminal.submitted.count == 3 }
        XCTAssertEqual(terminal.submitted, ["/model opus", "/effort high", "go on"], "the switch, then the prompt")
        XCTAssertNil(store.pendingTerminalSettingsByThread[key])
    }

    /// Only a reasoning level waits and a prompt is sent while Claude works (2026-12-13: the
    /// prompt sat in Deck until the turn ended and Claude's own terminal showed nothing of it):
    /// `/effort` and the prompt are typed into the turn, each taken before the next, and Claude
    /// Code queues the prompt itself. A pick alone still waits for the turn to end.
    func testAnEffortSwitchAndItsPromptGoIntoClaudesTurn() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.slashCommandTime = 0.5
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerEffort("high")
        await settle()
        XCTAssertEqual(terminal.writes, [], "the pick alone is not typed into the turn")

        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(store.threadActivityByKey[key], .working, "Claude was working all along")
        XCTAssertEqual(terminal.submitted, ["/effort high", "go on"], "the switch, then the prompt, into the turn")
        XCTAssertEqual(terminal.dropped, [], "the prompt waited for Claude to take /effort")
        XCTAssertNil(store.pendingTerminalSettingsByThread[key])
        let sent = try XCTUnwrap(store.pendingPromptsByThread[key])
        XCTAssertEqual(sent.map(\.text), ["go on"], "one bubble")
        XCTAssertTrue(sent[0].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "behind Claude's step: 排队中")
    }

    /// While Claude asks something (a permission prompt, a question) nothing is typed, a reasoning
    /// level included: the keys would answer the dialog.
    func testAnEffortSwitchIsNotTypedWhileClaudeAsks() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .waiting_for_user
        store.selectComposerEffort("high")
        XCTAssertFalse(store.switchGoesIntoTheTurn(threadKey: key))
        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        await settle(0.6)
        XCTAssertEqual(terminal.writes, [], "nothing typed into the dialog")
        XCTAssertEqual(store.pendingPromptsByThread[key]?.map(\.text), ["go on"], "held, shown as waiting")

        store.threadActivityByKey[key] = .idle
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted, ["/effort high", "go on"])
    }

    /// Codex's switch is one `/model … --reasoning=…` command: not typed into its turn.
    func testACodexEffortSwitchStillWaitsForTheTurnToEnd() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "codex", capture: codexScreen(footer: "gpt-6.2-sol low"), terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerEffort("high")
        XCTAssertNotNil(store.pendingTerminalSettingsByThread[key])
        XCTAssertFalse(store.switchGoesIntoTheTurn(threadKey: key))
        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        await settle(0.6)
        XCTAssertEqual(terminal.writes, [], "nothing typed into Codex's turn")
    }

    /// The live incident (2026-12-08, 03:44:40): Opus + High picked while Claude worked, a prompt
    /// sent. Deck typed `/model`, `/effort` and the prompt 0.4 s apart into the turn; Claude Code
    /// ran `/model` and took no input while it did, so `/effort` and the prompt were lost. Now:
    /// only the last pick, nothing typed into the turn, each command taken before the next input.
    func testASwitchAndPromptSentWhileClaudeWorksLoseNothing() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.slashCommandTime = 1.0
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerModel("sonnet")
        store.selectComposerModel("opus")
        store.selectComposerEffort("high")
        store.setDraftText("第一句话", for: store.activeComposerKey)
        store.sendComposerMessage()
        await settle(0.6)
        store.threadActivityByKey[key] = .idle
        try await waitUntil(12) { terminal.submitted.count >= 3 }
        XCTAssertEqual(terminal.submitted, ["/model opus", "/effort high", "第一句话"])
        XCTAssertEqual(terminal.dropped, [], "nothing typed while Claude ran a command")
    }

    /// The switch was not taken (the agent stayed deaf): the prompt is not sent into it, and goes
    /// back to the composer.
    func testAPromptHeldForASwitchThatFailsGoesBackToTheComposer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.slashCommandTime = 30
        let savedTimeout = DeckStore.terminalSettingsAckTimeout
        DeckStore.terminalSettingsAckTimeout = 0.8
        defer { DeckStore.terminalSettingsAckTimeout = savedTimeout }
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerModel("opus")
        store.selectComposerEffort("max")
        store.setDraftText("keep me", for: store.activeComposerKey)
        store.sendComposerMessage()
        store.threadActivityByKey[key] = .idle
        try await waitUntil { store.draftText(for: key) == "keep me" }
        XCTAssertEqual(store.draftText(for: key), "keep me", "back in the composer")
        XCTAssertNotNil(store.toastMessage)
        XCTAssertEqual(terminal.submitted, ["/model opus"])
        XCTAssertFalse(terminal.writes.contains("keep me"), "not typed into a terminal that did not take the switch")
        XCTAssertNil(store.pendingPromptsByThread[key], "no bubble left waiting for it")
        XCTAssertEqual(store.pendingTerminalSettingsByThread[key], DeckPendingTerminalSettings(effort: "max"), "the rest still to switch")
    }

    /// A prompt held for a switch is one bubble from the send to its turn: not taken away while
    /// the switch is typed and shown again (a new row), never twice, and the agent's turn for it
    /// is found by its content (`DeckPendingPromptMatch`).
    func testAPromptHeldForASwitchShowsOnceUntilItsTurn() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.writeDelay = 0.1
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working
        store.selectComposerModel("opus")
        store.selectComposerEffort("high")
        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        await settle()
        let held = try XCTUnwrap(store.pendingPromptsByThread[key]?.first)
        XCTAssertEqual(store.pendingPromptsByThread[key]?.count, 1)

        XCTAssertTrue(held.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "waits for Claude's step: 排队中")

        store.threadActivityByKey[key] = .idle
        var seen: [[String]] = []
        let deadline = Date().addingTimeInterval(8)
        while terminal.submitted.count < 3, Date() < deadline {
            seen.append(store.pendingPromptsByThread[key]?.map(\.text) ?? [])
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        seen.append(store.pendingPromptsByThread[key]?.map(\.text) ?? [])
        XCTAssertEqual(terminal.submitted, ["/model opus", "/effort high", "go on"])
        XCTAssertTrue(seen.allSatisfy { $0 == ["go on"] }, "one bubble all along, never none or two: \(seen)")
        let sent = try XCTUnwrap(store.pendingPromptsByThread[key]?.first)
        XCTAssertFalse(sent.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "typed into an idle Claude: no longer 排队中")
        XCTAssertGreaterThanOrEqual(sent.sentAt, held.sentAt, "timed from when it was typed")

        var logged = try XCTUnwrap(store.activeTranscript)
        logged.turns.append(DeckTranscriptTurn(id: "claude-u-model", kind: .command, text: "/model opus"))
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: logged).map(\.id), [sent.id], "a command is not its turn")
        logged.turns.append(DeckTranscriptTurn(id: "claude-u-go", kind: .user, text: "go on"))
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: logged), [], "its turn, by content")
    }

    /// Claude Code waiting only on background subagents takes input at once (the composer shows
    /// send then, 189dd8a): a pick is typed then, not held until the subagents finish, and so is
    /// a prompt sent with a switch pending.
    func testAClaudeWaitingOnlyOnBackgroundAgentsTakesTheSwitchAndThePrompt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }
        func status(_ id: String, title: String = "") -> DeckProgramStatus {
            DeckProgramStatus(id: id, state: 1, kind: 0, progress: 0, app: "claude-code", message: "", title: title, updated_at_ms: 1)
        }
        let hostIdx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        for (sIdx, session) in store.hosts[hostIdx].sessions.enumerated() where session.session_id == sessionID {
            store.hosts[hostIdx].sessions[sIdx].windows[0].blocks[0].statuses =
                ["": status(""), "a04b8b6ac2e4becff": status("a04b8b6ac2e4becff", title: "Fix Deck extra tab")]
        }
        store.threadActivityByKey[key] = .working
        var transcript = try XCTUnwrap(store.activeTranscript)
        transcript.activity = .working
        transcript.own_turn_over = true
        store.activeTranscript = transcript
        XCTAssertEqual(store.activeBackgroundWork?.phase, .waitingForAgents)
        XCTAssertEqual(store.activeComposerActivity, .idle)

        store.selectComposerEffort("high")
        try await waitUntil(4) { terminal.submitted.count == 1 }
        XCTAssertEqual(terminal.submitted, ["/effort high"], "typed while only the subagents run")

        store.selectComposerModel("opus")
        store.setDraftText("go on", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil(4) { terminal.submitted.count == 3 }
        XCTAssertEqual(terminal.submitted, ["/effort high", "/model opus", "go on"])
        XCTAssertEqual(store.pendingPromptsByThread[key]?.map(\.text), ["go on"])
        XCTAssertFalse(store.pendingPromptsByThread[key]?.first?.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix) ?? true,
                       "taken up at once: not 排队中")
        XCTAssertTrue(store.heldPromptIDs.isEmpty)
    }

    /// The held bubble becomes the sent prompt in place: its id, its place among the prompts
    /// waiting, its images.
    func testAHeldPromptIsSentInPlaceWithItsImages() throws {
        let store = DeckStore(autoStart: false)
        let key = "local::s::w"
        let transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "screen", source_path: nil,
                                                  approval: nil, turns: [DeckTranscriptTurn(id: "u0", kind: .user, text: "earlier")],
                                                  viewport_tail: "")
        let image = try XCTUnwrap(DeckTurnImages.shared.image(data: DeckTurnImageTests.png(width: 8, height: 6, color: .blue)))
        store.notePendingPrompt("first", threadKey: key, transcript: transcript)
        store.notePendingPrompt("look", images: [image], threadKey: key, transcript: transcript)
        let held = try XCTUnwrap(store.pendingPromptsByThread[key]?.last)
        XCTAssertEqual(held.images, [image], "the held bubble shows its image")
        store.notePendingPrompt("after", threadKey: key, transcript: transcript)

        store.notePendingPrompt("look", images: [image], threadKey: key, transcript: transcript, replacing: held.id)
        let pending = try XCTUnwrap(store.pendingPromptsByThread[key])
        XCTAssertEqual(pending.map(\.text), ["first", "look", "after"])
        XCTAssertEqual(pending[1].id, held.id)
        XCTAssertEqual(pending[1].images, [image])

        // Nothing ahead of it and the agent idle: not queued, and the same row as it goes.
        let other = "local::s::other"
        store.notePendingPrompt("alone", threadKey: other, transcript: transcript)
        let alone = try XCTUnwrap(store.pendingPromptsByThread[other]?.first)
        XCTAssertFalse(alone.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix))
        store.notePendingPrompt("alone", threadKey: other, transcript: transcript, replacing: alone.id)
        XCTAssertEqual(store.pendingPromptsByThread[other]?.map(\.id), [alone.id])

        // A held bubble already gone (timed out) is noted anew.
        store.notePendingPrompt("gone", threadKey: key, transcript: transcript, replacing: "deck-pending-missing")
        XCTAssertEqual(store.pendingPromptsByThread[key]?.map(\.text), ["first", "look", "after", "gone"])
    }

    func testAPromptSentWhileTheSwitchIsTypedWaitsForIt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        terminal.writeDelay = 0.2
        let (store, _) = try await tab(server, program: "claude", terminal: terminal)
        defer { store.shutdownAllTransports() }

        store.selectComposerModel("opus")
        store.selectComposerEffort("max")
        // Sent at once, while `/model opus` is being typed.
        store.setDraftText("next", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { terminal.submitted.count == 3 }
        XCTAssertEqual(terminal.submitted, ["/model opus", "/effort max", "next"])
    }

    func testACodexTabSwitchesThroughItsModelCommand() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "codex", capture: codexScreen(footer: "GPT-6.2-Sol medium"), terminal: terminal)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.currentThreadAgentPreset, .codex)
        XCTAssertEqual(store.composerModelSwitch, .typedIntoTerminal)
        XCTAssertEqual(store.effectiveComposerEffort, "medium")

        store.selectComposerEffort("high")
        XCTAssertEqual(store.effectiveComposerEffort, "high", "the chip shows the pick before the footer does")
        try await waitUntil { !terminal.submitted.isEmpty }
        XCTAssertEqual(terminal.submitted, ["/model gpt-6.2-sol --reasoning=high"], "the model it runs, with the new effort")
        XCTAssertEqual(store.effectiveComposerEffort, "high")

        // Codex shows it in its footer: the footer is what the chip reads again.
        server.setCaptureText(blockID: "block:b-1", text: codexScreen(footer: "GPT-6.2-Sol high"))
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertNil(store.terminalSettingsAwaitingByThread[key])
        XCTAssertEqual(store.effectiveComposerEffort, "high")
        XCTAssertNil(store.toastMessage)

        // Another model keeps the effort it runs when the model has it.
        store.selectComposerModel("gpt-6.2-astra")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-astra")
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted.last, "/model gpt-6.2-astra --reasoning=high")
    }

    func testACodexSwitchTheAgentDidNotTakeIsShownAsItRuns() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "codex", capture: codexScreen(footer: "GPT-6.2-Sol medium"), terminal: terminal)
        defer { store.shutdownAllTransports() }

        store.selectComposerEffort("xhigh")
        try await waitUntil { !terminal.submitted.isEmpty }
        // The footer never changes.
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertEqual(store.effectiveComposerEffort, "medium", "the chip shows what Codex runs again")
        XCTAssertEqual(store.toastMessage, "Codex 没有切换过去，仍在用 gpt-6.2-sol medium")
    }

    /// Codex / TRAE threads Deck runs through their app-server: the pick is the next turn's, shown
    /// at once, with no hint about when it applies.
    func testAnAppServerThreadRecordsThePickSilently() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        XCTAssertEqual(store.composerModelSwitch, .withEachTurn)
        store.toastMessage = nil
        store.selectComposerEffort("xhigh")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh")
        store.selectComposerModel("gpt-6.2-max")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-max")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh")
        XCTAssertNil(store.toastMessage)
        XCTAssertTrue(store.pendingTerminalSettingsByThread.isEmpty)
    }

    /// The picker applies each click at once and stays open: a model, a level, the model in use
    /// again, a model without levels.
    func testThePickerAppliesEachClickAndStaysOpen() {
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .claude)
        store.modelPickerOpen = true
        store.pickModelInPicker(agent: .claude, modelID: "opus", alreadySelected: false)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        store.pickEffortInPicker("max")
        XCTAssertEqual(store.effectiveComposerEffort, "max")
        store.pickModelInPicker(agent: .claude, modelID: "opus", alreadySelected: true)
        XCTAssertEqual(store.effectiveComposerEffort, "max", "a second click on the model in use changes nothing")
        store.pickModelInPicker(agent: .claude, modelID: "haiku", alreadySelected: false)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "haiku")
        XCTAssertTrue(store.modelPickerOpen, "no pick closes it")
    }

    /// A Codex terminal tab Deck does not run through its app-server: the speeds show, not to
    /// be picked (nothing would carry them to the turn).
    func testACodexTerminalTabShowsItsSpeedsDisabled() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "codex", capture: codexScreen(footer: "GPT-6.2-Sol medium"), terminal: terminal)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.composerSpeedControl, .hidden, "the catalog lists no tier")
        store.discoveredModelsByAgent[.codex] = codexCatalog.map {
            DeckAppServerModel(id: $0.id, model: $0.model, displayName: $0.displayName, supportedEfforts: $0.supportedEfforts,
                               defaultEffort: $0.defaultEffort, isDefault: $0.isDefault,
                               serviceTiers: [DeckServiceTier(id: "priority", name: "Fast", description: "1.5x speed")])
        }
        XCTAssertEqual(store.composerSpeedControl, .disabled(DeckStore.speedUnavailableReason))
        store.selectComposerServiceTier("priority")
        XCTAssertNil(store.serviceTierByThread[key], "not picked")
        XCTAssertEqual(store.effectiveComposerServiceTier, "default")
    }
}
