import XCTest
@testable import FugueDeck

/// "思考中" after a prompt sent from Deck stays on until the turn ends. Readings of the tab taken
/// before the agent took the prompt (its records still say the last turn is done) used to put
/// the tab back to done for a moment, and the working strip, the sidebar's dots and the
/// header's state went away and came back (user report 2026-12-08).
@MainActor
final class DeckSentPromptActivityTests: XCTestCase {
    private static let sessionID = "session:eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
    private static let idleScreen = "❯ \n────────\n  ⏵⏵ auto mode on (shift+tab to cycle)"

    private func setStatus(_ state: String?, on server: MockLocalControlServer) {
        var sessions = server.snapshotSessions()
        for s in sessions.indices {
            for w in sessions[s].windows.indices where sessions[s].windows[w].blockID == "block:c" {
                sessions[s].windows[w].statusState = state
            }
        }
        server.replaceSessions(sessions)
    }

    private func connectedStore(_ server: MockLocalControlServer, statusState: String) async throws -> (DeckStore, String) {
        server.seedSession(
            id: Self.sessionID, label: "Work",
            windows: [.init(id: "window:c", label: "Claude", blockID: "block:c", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: statusState)],
            captureText: Self.idleScreen
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshActiveBlockDetails()
        return (store, try XCTUnwrap(store.activeThreadKey))
    }

    private func send(_ text: String, in store: DeckStore, server: MockLocalControlServer) async throws {
        let before = server.recordedOps.count
        store.setDraftText(text, for: store.activeComposerKey)
        store.sendComposerMessage()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let entered = server.recordedOps.dropFirst(before).contains {
                ($0["op"] as? String) == "send-key" && ($0["text"] as? String) == "enter"
                    || (($0["op"] as? String) == "send" && (($0["text"] as? String) ?? "").hasSuffix("\r"))
            }
            if entered { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The sequence the conversation's working strip follows: on as the prompt goes, and on
    /// through every reading until the agent says the turn is over. Before, the readings taken
    /// before Claude Code took the prompt gave done, done, then working again.
    func testWorkingStaysOnFromThePromptUntilTheTurnEnds() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let (store, key) = try await connectedStore(server, statusState: "done")
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.threadActivityByKey[key], .done, "the last turn is over")

        var seen: [DeckActivityState?] = []
        try await send("把测试跑一遍", in: store, server: server)
        seen.append(store.threadActivityByKey[key])

        // Fugue still has the record of the last turn: Claude Code has not taken the prompt yet.
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        seen.append(store.threadActivityByKey[key])
        await store.refreshActiveBlockDetails(silent: true, background: true)
        seen.append(store.threadActivityByKey[key])

        // It has: working, then done when the turn ends.
        setStatus("working", on: server)
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        seen.append(store.threadActivityByKey[key])
        await store.refreshActiveBlockDetails(silent: true, background: true)
        seen.append(store.threadActivityByKey[key])
        setStatus("done", on: server)
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        seen.append(store.threadActivityByKey[key])
        await store.refreshActiveBlockDetails(silent: true, background: true)
        seen.append(store.threadActivityByKey[key])

        XCTAssertEqual(seen, [.working, .working, .working, .working, .working, .done, .done])
    }

    /// The same before the first turn of a new conversation, where Fugue has only an idle record.
    func testWorkingStaysOnForTheFirstPromptOfANewConversation() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let (store, key) = try await connectedStore(server, statusState: "idle")
        defer { store.shutdownAllTransports() }

        try await send("你好", in: store, server: server)
        XCTAssertEqual(store.threadActivityByKey[key], .working)
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        XCTAssertEqual(store.threadActivityByKey[key], .working)
        XCTAssertNotNil(store.workingSinceByThread[key], "the elapsed time goes on, not from 0s again")
    }

    /// An agent that never takes the prompt (it went into a dialog, the terminal was not the
    /// agent's) is not shown working for ever: the tab's own state comes back after a while.
    func testAPromptTheAgentNeverTakesGivesWayAfterAWhile() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let (store, key) = try await connectedStore(server, statusState: "done")
        defer { store.shutdownAllTransports() }

        try await send("把测试跑一遍", in: store, server: server)
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        XCTAssertEqual(store.threadActivityByKey[key], .working)

        store.sentPromptsAwaitingStart[key]?.sentAt = Date().addingTimeInterval(-(DeckStore.sentPromptStartWait + 1))
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        XCTAssertEqual(store.threadActivityByKey[key], .done)
        XCTAssertNil(store.sentPromptsAwaitingStart[key])
    }

    /// A turn over before Deck saw it working (its answer is already in the log): done at once,
    /// not after the wait.
    func testATurnAlreadyAnsweredInTheLogEndsTheWait() throws {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-sent-\(UUID().uuidString)")
        let key = "local|s|w"
        store.sentPromptsAwaitingStart[key] = .init(promptID: "deck-pending-1", sentAt: Date())
        let waiting = DeckStructuredTranscript(agent_name: "Claude Code", activity: .done, source: "track_a_claude", source_path: nil,
                                               approval: nil, turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "hi")], viewport_tail: "")
        XCTAssertEqual(store.activityAfterSentPrompt(.done, threadKey: key, transcript: waiting), .working, "the prompt only, no answer yet")

        var answered = waiting
        answered.turns.append(DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Hello"))
        XCTAssertEqual(store.activityAfterSentPrompt(.done, threadKey: key, transcript: answered), .done)
        XCTAssertNil(store.sentPromptsAwaitingStart[key])
    }

    /// Stopping the agent ends the wait: the tab is what the agent says right away.
    func testStoppingEndsTheWait() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let (store, key) = try await connectedStore(server, statusState: "done")
        defer { store.shutdownAllTransports() }

        try await send("把测试跑一遍", in: store, server: server)
        store.interruptAgent()
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        XCTAssertEqual(store.threadActivityByKey[key], .done)
    }
}
