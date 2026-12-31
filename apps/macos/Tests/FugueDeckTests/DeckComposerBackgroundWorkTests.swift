import XCTest
@testable import FugueDeck

/// The composer while Claude Code has background work running: send, not stop, once its own turn
/// is over (as its own input box takes a prompt then), stop only while the agent itself works.
@MainActor
final class DeckComposerBackgroundWorkTests: XCTestCase {
    private static let sessionID = "session:dddddddd-dddd-dddd-dddd-dddddddddddd"

    private func status(_ id: String, msg: String = "", title: String = "") -> DeckProgramStatus {
        DeckProgramStatus(id: id, state: 1, kind: 0, progress: 0, app: "claude-code", message: msg, title: title, updated_at_ms: 1)
    }

    private func subagents() -> [String: DeckProgramStatus] {
        ["a04b8b6ac2e4becff": status("a04b8b6ac2e4becff", title: "Fix Deck extra tab"),
         "a1c264860f0c4b966": status("a1c264860f0c4b966", title: "Show pasted images")]
    }

    /// A store whose selected terminal tab runs Claude Code with `statuses`, its tab `.working`
    /// (as Fugue reports it while subagents run) and its log saying `ownTurnOver`.
    private func store(statuses: [String: DeckProgramStatus], ownTurnOver: Bool?) throws -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-composer-bg-\(UUID().uuidString)")
        let block = DeckBlockSnapshot(
            block_id: "block:w", window_id: "window:w", session_id: Self.sessionID, title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
        let window = DeckWindowSnapshot(window_id: "window:w", session_id: Self.sessionID, label: "Claude", focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: Self.sessionID, label: "Work", cwd: "/tmp", active_window_id: "window:w", revision: 1, windows: [window])
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = Self.sessionID
        store.selectedWindowID = "window:w"
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = block.statusActivity ?? .idle
        var transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                                  source_path: nil, approval: nil, turns: [], viewport_tail: "")
        transcript.own_turn_over = ownTurnOver
        store.activeTranscript = transcript
        return store
    }

    func testWaitingOnlyForBackgroundSubagentsShowsSend() throws {
        var statuses = subagents()
        statuses[""] = status("")
        let store = try store(statuses: statuses, ownTurnOver: true)
        XCTAssertEqual(store.activeBackgroundWork?.phase, .waitingForAgents)
        XCTAssertEqual(store.threadActivityByKey[store.activeThreadKey!], .working, "the tab and the sidebar still show the wait")
        XCTAssertEqual(store.activeComposerActivity, .idle)
    }

    func testTheTurnEndedWithBackgroundWorkShowsSendEvenIfTheTabSaysWorking() throws {
        let store = try store(statuses: ["": status("", msg: "1 shell still running"), "bqi5xuk3r": status("bqi5xuk3r", title: "sleep 90")],
                              ownTurnOver: true)
        XCTAssertEqual(store.activeBackgroundWork?.phase, .turnEnded)
        store.threadActivityByKey[store.activeThreadKey!] = .working
        XCTAssertEqual(store.activeComposerActivity, .idle)
    }

    func testTheAgentWorkingBesideItsSubagentsShowsStop() throws {
        var statuses = subagents()
        statuses[""] = status("", msg: "Reading the Lark comment reference")
        let store = try store(statuses: statuses, ownTurnOver: false)
        XCTAssertEqual(store.activeBackgroundWork?.phase, .alongside)
        XCTAssertEqual(store.activeComposerActivity, .working)
    }

    func testALogStillInTheTurnShowsStopThoughTheStatusLooksLikeWaiting() throws {
        var statuses = subagents()
        statuses[""] = status("")
        let store = try store(statuses: statuses, ownTurnOver: false)
        XCTAssertEqual(store.activeBackgroundWork?.phase, .alongside)
        XCTAssertEqual(store.activeComposerActivity, .working)
    }

    func testAnOrdinaryWorkingTurnShowsStop() throws {
        let store = try store(statuses: ["": status("", msg: "Thinking")], ownTurnOver: nil)
        XCTAssertNil(store.activeBackgroundWork)
        XCTAssertEqual(store.activeComposerActivity, .working)
    }

    /// A prompt sent while Claude Code waits on its subagents is typed and submitted as usual, is
    /// not shown as queued (the CLI starts a turn with it at once), and the stop button comes back
    /// for the turn it starts.
    func testAPromptSentWhileWaitingIsDeliveredAtOnceAndNotQueued() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: Self.sessionID, label: "Work",
            windows: [.init(id: "window:w", label: "Claude", blockID: "block:w", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "working")],
            captureText: "✻ Waiting for 2 background agents to finish\n\n❯ \n────\n  ⏵⏵ auto mode on"
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionID, windowID: "window:w")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)

        // Fugue's records while Claude Code waits: the main one working with no message, one per subagent.
        let hostIdx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        var statuses = subagents()
        statuses[""] = status("")
        for (sIdx, session) in store.hosts[hostIdx].sessions.enumerated() where session.session_id == Self.sessionID {
            store.hosts[hostIdx].sessions[sIdx].windows[0].blocks[0].statuses = statuses
        }
        store.threadActivityByKey[key] = .working
        var transcript = try XCTUnwrap(store.activeTranscript)
        transcript.own_turn_over = true
        store.activeTranscript = transcript
        XCTAssertEqual(store.activeBackgroundWork?.phase, .waitingForAgents)
        XCTAssertEqual(store.activeComposerActivity, .idle)

        store.setDraftText("合并之前先跑一下测试", for: store.activeComposerKey)
        store.sendComposerMessage()
        func typed() -> [String] {
            server.recordedOps.compactMap { op -> String? in
                switch op["op"] as? String {
                case "send": return op["text"] as? String
                case "send-key": return "key:" + ((op["text"] as? String) ?? "")
                default: return nil
                }
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !typed().contains("key:enter") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(typed().filter { $0 != "\u{15}" }.suffix(2), ["合并之前先跑一下测试", "key:enter"], "\(typed())")
        let pending = store.undeliveredPrompts(for: key, in: store.activeTranscript)
        XCTAssertEqual(pending.map(\.text), ["合并之前先跑一下测试"])
        XCTAssertFalse(pending[0].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "not shown as 排队中")
        XCTAssertEqual(store.activeComposerActivity, .working, "the turn it starts can be stopped")
    }
}
