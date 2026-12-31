import XCTest
@testable import FugueDeck

/// 继续目标 on a paused goal's card. Codex and TRAE resume it with their own `/goal resume`, typed
/// into the agent's input box as a command: not a message of the conversation, not a turn on the
/// hosted app-server. The prompt Deck sent before ran one turn and left the goal paused (user report
/// 2026-12-19). Other agents still get the prompt, in English whatever the UI language.
@MainActor
final class DeckGoalResumeTests: XCTestCase {
    private let sessionID = "session:gggggggg-gggg-gggg-gggg-gggggggggggg"

    /// A local tab running `program` on a mock Fugue socket, idle, its input going to `terminal`,
    /// its conversation `agentName`'s with a paused goal.
    private func tab(_ server: MockLocalControlServer, program: String, title: String, agentName: String, source: String,
                     terminal: FakeAgentTerminal) async throws -> (DeckStore, String) {
        server.seedSession(
            id: sessionID, label: "repo",
            windows: [.init(id: "window:w-1", label: "w", blockID: "block:b-1", programName: program,
                            title: title, cwd: "/tmp", statusState: "idle")]
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .idle
        var transcript = DeckStructuredTranscript(
            agent_name: agentName, activity: .idle, source: source, source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "/goal ship the release")], viewport_tail: ""
        )
        transcript.goal_state = DeckGoalState(objective: "ship the release", status: .paused)
        store.activeTranscript = transcript
        terminal.attach(server, socket: server.socketPath)
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        XCTAssertEqual(store.visibleGoalState?.status, .paused, "the card offers 继续目标")
        return (store, key)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(condition(), "timed out")
    }

    private func settle(_ seconds: Double = 0.6) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    private static func calledAppServerPrompt(_ server: MockLocalControlServer) -> Bool {
        server.recordedOps.contains { ($0["server_rpc"] as? String) == "app_server.prompt" }
    }

    /// Codex and TRAE: the input box emptied, `/goal resume` typed and entered, nothing noted as
    /// a prompt or shown as sent, the composer's draft left alone.
    func testCodexAndTraeTypeGoalResume() async throws {
        for (program, title, name) in [("codex", "Codex", "Codex"), ("traex", "TRAE", "TRAE")] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            let terminal = FakeAgentTerminal()
            let (store, key) = try await tab(server, program: program, title: title, agentName: name,
                                             source: "track_a_codex", terminal: terminal)
            defer { store.shutdownAllTransports() }
            XCTAssertEqual(store.goalResumeCommand, "/goal resume", name)
            terminal.text = "half typed"
            store.setDraftText("my own draft", for: store.activeComposerKey)

            store.resumePausedGoal()
            try await waitUntil { terminal.submitted.count == 1 }
            XCTAssertEqual(terminal.submitted, ["/goal resume"], name)
            XCTAssertEqual(Array(terminal.writes.suffix(2)), ["/goal resume", "\r"], "\(name): the text, then Enter on its own")
            XCTAssertTrue(terminal.writes.first?.allSatisfy { $0 == "\u{7F}" } == true, "\(name): the input box emptied first: \(terminal.writes)")
            XCTAssertNil(store.pendingPromptsByThread[key], "\(name): no bubble, nothing queued")
            XCTAssertNil(store.sentPromptsAwaitingStart[key], name)
            XCTAssertNil(store.outgoingPrompt, name)
            XCTAssertEqual(store.draftText(for: store.activeComposerKey), "my own draft", name)
            XCTAssertFalse(Self.calledAppServerPrompt(server), name)
            XCTAssertNil(store.toastMessage, store.toastMessage ?? "")
        }
    }

    /// A Codex on this Mac's server's app-server (`codex --remote` in the tab): a prompt is a turn
    /// on its thread (`app_server.prompt`), but `/goal resume` is typed into its terminal UI.
    func testAHostedCodexGetsTheCommandTypedNotATurn() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, _) = try await tab(server, program: "codex", title: "Codex", agentName: "Codex",
                                       source: "track_a_codex", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.directServerFeatures[DeckHostConfig.localMac.id] = [DeckServerFeatureName.codexAppServer]
        XCTAssertTrue(store.thisMacHostsAppServer)

        store.resumePausedGoal()
        try await waitUntil { terminal.submitted.count == 1 }
        XCTAssertEqual(terminal.submitted, ["/goal resume"])
        await settle(0.4)
        XCTAssertFalse(Self.calledAppServerPrompt(server), "not sent to the model as a turn")

        // A prompt in the same tab does go to the hosted app-server (the mock refuses it, so it is
        // typed after): the tab is one the hosted path takes.
        store.setDraftText("next step", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { Self.calledAppServerPrompt(server) }
    }

    /// Not typed over text it cannot empty: said so, nothing typed, nothing put into the composer.
    func testNothingIsTypedWhenTheInputBoxCannotBeEmptied() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "codex", title: "Codex", agentName: "Codex",
                                         source: "track_a_codex", terminal: terminal)
        defer { store.shutdownAllTransports() }
        let box = FakeAgentInput()
        box.text = "half typed"
        box.stuck = true
        let port = box.port
        store.terminalInputPortOverride = { _ in port }

        store.resumePausedGoal()
        try await waitUntil { store.toastMessage != nil }
        XCTAssertEqual(box.text, "half typed")
        XCTAssertFalse(box.writes.contains { $0.contains("/goal") }, "\(box.writes)")
        XCTAssertTrue(terminal.writes.isEmpty, "\(terminal.writes)")
        XCTAssertTrue(store.toastMessage?.contains("没有输入 /goal resume") == true, store.toastMessage ?? "")
        XCTAssertEqual(store.draftText(for: key), "")
    }

    /// A screen only the user answers (trust, an update): nothing typed into it.
    func testNothingIsTypedIntoAScreenTheUserMustAnswer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, _) = try await tab(server, program: "codex", title: "Codex", agentName: "Codex",
                                       source: "track_a_codex", terminal: terminal)
        defer { store.shutdownAllTransports() }
        let block = try XCTUnwrap(store.selectedBlock)
        var gated = DeckAgentInterstitial.applied(
            to: DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: DeckAgentInterstitialTests.codexUpdate),
            screen: DeckAgentInterstitialTests.codexUpdate)
        XCTAssertNotNil(gated.interstitial)
        gated.goal_state = DeckGoalState(objective: "ship the release", status: .paused)
        store.activeTranscript = gated

        store.resumePausedGoal()
        await settle()
        XCTAssertTrue(terminal.writes.isEmpty, "\(terminal.writes)")
        XCTAssertTrue(store.toastMessage?.contains("没有输入 /goal resume") == true, store.toastMessage ?? "")
    }

    /// A model switch waiting for the tab goes in first, as before a command from the composer.
    func testAWaitingModelSwitchGoesFirst() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let saved = DeckStore.terminalSettingsConfirmReads
        DeckStore.terminalSettingsConfirmReads = [0.15, 0.15]
        defer { DeckStore.terminalSettingsConfirmReads = saved }
        let (store, key) = try await tab(server, program: "codex", title: "Codex", agentName: "Codex",
                                         source: "track_a_codex", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.pendingTerminalSettingsByThread[key] = DeckPendingTerminalSettings(model: "gpt-6.2-astra", effort: "high")

        store.resumePausedGoal()
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted, ["/model gpt-6.2-astra --reasoning=high", "/goal resume"])
        XCTAssertNil(store.pendingPromptsByThread[key])
    }

    /// Claude Code and Cursor have no such command: the prompt, in English (it was 继续完成目标).
    func testOtherAgentsGetThePrompt() async throws {
        for (program, title, name, source) in [("claude", "Claude Code", "Claude Code", "track_a_claude"),
                                               ("cursor-agent", "Cursor Agent", "Cursor", "track_a_cursor")] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            let terminal = FakeAgentTerminal()
            let (store, key) = try await tab(server, program: program, title: title, agentName: name,
                                             source: source, terminal: terminal)
            defer { store.shutdownAllTransports() }
            XCTAssertNil(store.goalResumeCommand, name)

            store.resumePausedGoal()
            try await waitUntil { terminal.submitted.count == 1 }
            XCTAssertEqual(DeckStore.goalResumePrompt, "Continue working toward the goal")
            XCTAssertEqual(terminal.submitted, ["Continue working toward the goal"], name)
            XCTAssertEqual(store.pendingPromptsByThread[key]?.map(\.text), ["Continue working toward the goal"], "\(name): a prompt, shown as sent")
        }
    }
}
