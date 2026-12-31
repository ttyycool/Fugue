import Foundation
import XCTest
@testable import FugueDeck

/// Another agent picked on the page of a new conversation ("新的 Cursor 对话": an agent started in
/// a tab, nothing sent to it yet) keeps using that tab (user report 2026-12-09: every switch opened
/// a new tab, and the session filled up with them). Against the mock of Fugue's control socket:
/// the idle agent's block is replaced by one running the new agent, in the same window.
@MainActor
final class DeckAgentSwitchSameTabTests: XCTestCase {
    private let sessionID = "session:abababab-abab-abab-abab-abababababab"

    private func makeStore(_ server: MockLocalControlServer, window: MockLocalControlServer.WindowEntry,
                           hostID: String? = nil) async throws -> DeckStore {
        server.seedSession(id: sessionID, label: "设计", windows: [window], captureText: "", hostID: hostID,
                           hostName: hostID == nil ? nil : "devbox")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.carriedHistoryStoreURL = URL(fileURLWithPath: server.dir).appendingPathComponent("carried-history.json")
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: window.id)
        await store.refreshActiveBlockDetails()
        return store
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 6, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func splitCommand(_ ops: [[String: Any]]) throws -> (args: [String: Any], options: [String: Any]) {
        let split = try XCTUnwrap(ops.first(where: { ($0["method"] as? String) == "session.new_split" }), "the tab's block is replaced")
        let args = try XCTUnwrap(split["args"] as? [String: Any])
        let block = try XCTUnwrap((args["layout"] as? [String: Any])?["block"] as? [String: Any])
        return (args, (block["options"] as? [String: Any]) ?? [:])
    }

    private func assertNoNewTab(_ ops: [[String: Any]], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "new" }), "no new tab", file: file, line: line)
        XCTAssertFalse(ops.contains(where: { ($0["method"] as? String) == "session.new_window" }), "no new tab", file: file, line: line)
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "window-close" }), "the tab stays", file: file, line: line)
    }

    func testClaudeToCursorOnTheNewConversationPageRestartsTheSameTab() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-1", label: "Claude · tmp", blockID: "block:b-1", programName: "claude",
            title: "Claude", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.currentThreadAgentPreset, .claude)
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)
        store.setDraftText("你查一下这个设计", for: key)

        store.switchComposerAgent(to: .cursor)

        // From the moment it is picked, the page is the new agent's; nothing waits for a prompt.
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertNil(store.activePendingTab)
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertEqual(store.currentThreadAgentPreset, .cursor)

        try await waitFor("the restart") { server.snapshotSessions().flatMap(\.windows).first?.programName == "cursor-agent" && store.agentRestartingInTab.isEmpty }
        let ops = server.recordedOps
        let (args, options) = try splitCommand(ops)
        XCTAssertEqual(args["anchor_id"] as? String, "block:b-1")
        let command = try XCTUnwrap(options["command"] as? [String])
        XCTAssertEqual(Array(command.prefix(2)), ["/bin/zsh", "-lic"])
        XCTAssertTrue(command.last?.contains("'cursor-agent'") == true, "\(command)")
        XCTAssertEqual(options["cwd"] as? String, "/tmp")
        XCTAssertTrue(ops.contains(where: {
            ($0["method"] as? String) == "block.close" && (($0["args"] as? [String: Any])?["block_id"] as? String) == "block:b-1"
        }), "the idle agent's block is closed")
        assertNoNewTab(ops)
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "send" }), "nothing is typed: no prompt was sent")

        // Still one tab, the one row; Deck's name after the previous agent names the new one.
        let windows = server.snapshotSessions().flatMap(\.windows)
        XCTAssertEqual(windows.map(\.id), ["window:w-1"])
        XCTAssertEqual(windows.first?.label, "Cursor · tmp")
        XCTAssertEqual(store.hosts.flatMap(\.allSessions).flatMap(\.windows).map(\.window_id), ["window:w-1"])
        XCTAssertTrue(store.pendingTabs.isEmpty)
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertEqual(store.selectedBlock?.block_id, windows.first?.blockID)
        XCTAssertEqual(store.currentThreadAgentPreset, .cursor)
        XCTAssertEqual(store.draftText(for: key), "你查一下这个设计", "what was typed stays in the composer")
        XCTAssertTrue(store.carriedSegments(for: key).isEmpty, "an empty conversation leaves no record")
        XCTAssertEqual(store.activeTranscript?.turns.isEmpty, true, "the new agent's empty conversation, no spinner")
        XCTAssertEqual(store.activeThreadAgentName, DeckAgentPreset.cursor.shortName)
    }

    func testCursorToClaudeOnTheNewConversationPageRestartsTheSameTabAndKeepsTheUsersName() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-2", label: "设计调研", blockID: "block:b-2", programName: "cursor-agent",
            title: "Cursor Agent", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.currentThreadAgentPreset, .cursor)
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)

        store.switchComposerAgent(to: .claude)
        XCTAssertEqual(store.activeThreadAgentName, DeckAgentPreset.claude.shortName)

        try await waitFor("the restart") { server.snapshotSessions().flatMap(\.windows).first?.programName == "claude" && store.agentRestartingInTab.isEmpty }
        let ops = server.recordedOps
        let (args, options) = try splitCommand(ops)
        XCTAssertEqual(args["anchor_id"] as? String, "block:b-2")
        XCTAssertTrue((options["command"] as? [String])?.last?.contains("'claude'") == true)
        assertNoNewTab(ops)
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "window-rename" }), "a name the user gave stays")
        XCTAssertEqual(server.snapshotSessions().flatMap(\.windows).map(\.label), ["设计调研"])
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertEqual(store.currentThreadAgentPreset, .claude)
        XCTAssertTrue(store.pendingTabs.isEmpty)
    }

    /// An agent at work is not restarted on its own: the switch waits for the prompt (and the
    /// composer says the reply will be stopped), then happens in the same tab.
    func testABusyAgentIsSwitchedOnlyWithThePromptInTheSameTab() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-4", label: "", blockID: "block:b-4", programName: "claude",
            title: "Claude", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        XCTAssertFalse(store.isActiveThreadEmptyForDirectSwitch)

        store.switchComposerAgent(to: .cursor)

        XCTAssertNotNil(store.pendingAgentSwitch)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(server.recordedOps.contains(where: { ($0["method"] as? String) == "session.new_split" }), "nothing restarts before the prompt")
        XCTAssertNil(store.activePendingTab)
    }

    /// A host Deck reaches itself (a fugue-server, the debug build in `server/target/debug`): the
    /// tab's block is split and closed on that server, the window stays.
    func testOnAHostDeckReachesItselfTheSameWindowRunsTheNewAgent() async throws {
        let server = try DeckTestFugueServer.startServer()
        defer { server.stop() }
        let empty = "/tmp/fg-swst-ctl-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: empty) }
        let store = DeckStore(autoStart: false, localControlDirectory: empty)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }

        // An idle Claude Code, as its hook reports it.
        let client = try await DeckTestFugueServer.connectedClient(server)
        defer { client.disconnect() }
        let script = "$| = 1; print \"\\e]7501;state=idle:app=claude-code\\a\"; sleep 600;"
        let created = try await client.rpcRaw(method: "session.create", params: ["cwd": server.dir, "command": DeckTestFugueServer.rawInput(["/usr/bin/perl", "-e", script])])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let sid = try XCTUnwrap(session["session_id"] as? String)
        let window = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first)
        let wid = try XCTUnwrap(window["window_id"] as? String)
        let oldBlock = try XCTUnwrap((window["blocks"] as? [[String: Any]])?.first?["block_id"] as? String)

        let hostID = await store.attachTestRemoteHost(name: "swst", url: "http://127.0.0.1:\(server.port)", token: "tok")
        try await DeckTestFugueServer.waitUntil("Claude listed") {
            await store.refreshHostState(id: hostID)
            return store.hosts.first { $0.id == hostID }?.allSessions.flatMap(\.windows).flatMap(\.blocks)
                .first { $0.block_id == oldBlock }?.detectedAgentName != nil
        }
        store.selectThread(hostID: hostID, sessionID: sid, windowID: wid)
        let key = try XCTUnwrap(store.activeThreadKey)
        await store.refreshActiveBlockDetails()
        XCTAssertNotNil(store.activeTranscript)
        XCTAssertEqual(store.currentThreadAgentPreset, .claude)
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)

        store.switchComposerAgent(to: .cursor)

        try await DeckTestFugueServer.waitUntil("restarted") { store.agentRestartingInTab.isEmpty }
        let state = try await client.fetchState()
        let windows = state.sessions.first { $0.session_id == sid }?.windows ?? []
        XCTAssertEqual(windows.map(\.window_id), [wid], "the same tab, no other")
        let blocks = windows.first?.blocks ?? []
        XCTAssertEqual(blocks.count, 1)
        XCTAssertNotEqual(blocks.first?.block_id, oldBlock, "the idle agent's block is closed")
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertNil(store.activePendingTab)
    }

    private func makeCodexAvailable(_ store: DeckStore) {
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].isAvailable = true
            store.appServerRuntimes[idx].executablePath = "/usr/bin/false"
        }
    }

    /// Codex picked for an empty conversation (Claude Code right after `/clear`, user report
    /// 2026-12-13): with this Mac's server hosting the app-server, Codex is a CLI in a tab like
    /// any other agent, so the tab is restarted on the spot. It was taken for an agent on Deck's
    /// own App-Server: the switch waited for a prompt and the composer offered a handoff
    /// ("上下文交接 Claude → Codex · 携带摘要") from a conversation with nothing in it.
    func testCodexHostedByTheServerRestartsAnEmptyConversationOnTheSpot() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-6", label: "", blockID: "block:b-6", programName: "claude",
            title: "Claude", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        makeCodexAvailable(store)
        store.directServerFeatures[DeckHostConfig.localMac.id] = [DeckServerFeatureName.codexAppServer]
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)

        store.switchComposerAgent(to: .codex)

        XCTAssertNil(store.pendingAgentSwitch, "nothing is staged for a prompt")
        XCTAssertFalse(store.pendingAgentSwitchHandsOver)
        XCTAssertEqual(store.currentThreadAgentPreset, .codex)
        try await waitFor("the restart") {
            store.agentRestartingInTab.isEmpty && server.recordedOps.contains(where: { ($0["method"] as? String) == "session.new_split" })
        }
        assertNoNewTab(server.recordedOps)
    }

    /// With Deck's own App-Server the thread starts with its first prompt, so the switch is
    /// staged; an empty conversation still has nothing to hand over, and the composer shows no
    /// handoff. One with turns, or not read yet, does.
    func testAStagedSwitchOffersAHandoffOnlyWhenThereIsAConversationToHandOver() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-7", label: "", blockID: "block:b-7", programName: "claude",
            title: "Claude", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        makeCodexAvailable(store)
        XCTAssertNotNil(store.activeTranscript)
        XCTAssertEqual(store.activeTranscript?.turns.isEmpty, true)

        store.switchComposerAgent(to: .codex)

        XCTAssertEqual(store.pendingAgentSwitch?.targetAgent, .codex, "the thread starts with the first prompt")
        XCTAssertEqual(store.pendingAgentSwitch?.carryContextSummary, false)
        XCTAssertFalse(store.pendingAgentSwitchHandsOver, "nothing to hand over: no handoff in the composer")

        store.activeTranscript?.turns = [DeckTranscriptTurn(id: "u-1", kind: .user, text: "hi")]
        XCTAssertTrue(store.pendingAgentSwitchHandsOver)
        store.activeTranscript = nil
        XCTAssertTrue(store.pendingAgentSwitchHandsOver, "not read yet: it may have turns")
        store.cancelPendingAgentSwitch()
        XCTAssertFalse(store.pendingAgentSwitchHandsOver)
    }

    /// The prompt a switch is sent with shows at once, in the tab it is sent from, and stays
    /// while the new agent starts: it used to show only once that agent had started, taken it
    /// and written it to its log, seconds later (user report 2026-12-13).
    func testThePromptSentWithASwitchShowsAtOnceAndStaysWhileTheAgentStarts() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await makeStore(server, window: .init(
            id: "window:w-8", label: "", blockID: "block:b-8", programName: "claude",
            title: "Claude", cwd: "/tmp", statusState: "idle"))
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.switchComposerAgent(to: .cursor)
        store.pendingAgentSwitch?.carryContextSummary = false
        store.setDraftText("接着把测试补上", for: key)

        store.sendComposerMessage()

        // Before anything was asked of the terminal.
        let bubble = try XCTUnwrap(store.shownOutgoingTurn, "shown as sent at once")
        XCTAssertEqual(bubble.text, "接着把测试补上")
        XCTAssertEqual(bubble.kind, .user)
        XCTAssertEqual(store.draftText(for: key), "")

        // The tab takes it over as a prompt its agent has not written yet: the same row.
        try await waitFor("the tab's waiting prompt") {
            store.outgoingPrompt == nil && !(store.pendingPromptsByThread[key] ?? []).isEmpty
        }
        let waiting = store.undeliveredPrompts(for: key, in: store.activeTranscript)
        XCTAssertEqual(waiting.map(\.text), ["接着把测试补上"])
        XCTAssertEqual(waiting.first?.id, bubble.id, "the bubble does not change rows")
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(waiting.first?.id ?? ""), "the new agent has nothing ahead of it")
        XCTAssertEqual(store.activeThreadKey, key)
    }

    /// The bubble of a prompt on its way, and the first prompt of an agent just started.
    func testAnOutgoingPromptShowsWhereItWasSentFromUntilItsTabTakesItOver() throws {
        let store = DeckStore(autoStart: false)
        XCTAssertNotNil(store.draftHero, "nothing selected: the draft page")

        XCTAssertNil(store.showOutgoingPrompt("/clear"), "a command is not a message")
        XCTAssertNil(store.shownOutgoingTurn)
        let id = try XCTUnwrap(store.showOutgoingPrompt("  查一下这个设计\n"))
        XCTAssertEqual(store.shownOutgoingTurn?.text, "查一下这个设计")
        XCTAssertEqual(store.shownOutgoingTurn?.id, id)
        XCTAssertNil(store.draftHero, "the prompt shows as the conversation it starts")

        XCTAssertNil(store.takeOutgoingPrompt(text: "another prompt"))
        XCTAssertEqual(store.takeOutgoingPrompt(text: "查一下这个设计"), id)
        XCTAssertNil(store.shownOutgoingTurn)
        XCTAssertNotNil(store.draftHero)

        // Noted for its tab while the tab is already "working" (it is, from the launch): not queued.
        store.threadActivityByKey["t"] = .working
        XCTAssertEqual(store.noteFirstPrompt("查一下这个设计", images: [], threadKey: "t", id: id), id)
        let empty = DeckStore.newConversation(of: .codex)
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: empty).map(\.id), [id])
        var written = empty
        written.source_path = "/r/new.jsonl"
        written.turns = [DeckTranscriptTurn(id: "u-1", kind: .user, text: "查一下这个设计")]
        XCTAssertTrue(store.undeliveredPrompts(for: "t", in: written).isEmpty, "the agent wrote it")

        // A prompt that never reached the terminal is no longer shown as sent.
        store.dropPendingPrompt(sequence: "查一下这个设计", threadKey: "t")
        XCTAssertNil(store.pendingPromptsByThread["t"])
        XCTAssertNil(store.noteFirstPrompt("/model", images: [], threadKey: "t", id: nil))
    }

    /// A tab whose conversation has not been read yet may have turns: it is not restarted on the
    /// spot; the switch waits for the prompt (with the conversation handed over) in the same tab.
    func testATabNotReadYetIsNotRestartedOnTheSpot() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        let key = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = nil
        store.threadActivityByKey[key] = .idle
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)

        store.switchComposerAgent(to: .agy)

        XCTAssertNil(store.activePendingTab)
        XCTAssertEqual(store.pendingAgentSwitch?.targetAgent, .agy)
        XCTAssertEqual(store.pendingAgentSwitch?.carryContextSummary, true)
        XCTAssertTrue(store.agentRestartingInTab.isEmpty)
    }
}
