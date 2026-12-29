import Foundation
import XCTest
@testable import FugueDeck

/// A tab's fugue-server as Deck asks it for the agent's queue (`block.agent_queue`): what it was
/// asked, and the answers it gives.
final class FakeAgentQueueServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [String] = []
    private var _answers: [String: DeckAgentQueueAnswer] = [:]

    var asked: [String] { lock.withLock { _asked } }

    func answer(_ op: String, _ answer: DeckAgentQueueAnswer) { lock.withLock { _answers[op] = answer } }

    var call: DeckAgentQueueCall {
        { [self] op, text in
            lock.withLock {
                _asked.append(text.isEmpty ? op : "\(op):\(text)")
                return _answers[op] ?? DeckAgentQueueAnswer()
            }
        }
    }
}

/// The queue of a tab's agent worked by its server (`DeckStore+AgentQueue`): what the bubbles
/// offer, what the server is asked, and what becomes of the prompts. Deck presses no key itself.
@MainActor
final class DeckAgentQueueTests: XCTestCase {
    private var savedSettle: TimeInterval = 0

    override func setUp() async throws {
        savedSettle = DeckStore.promptEditTypedSettle
        DeckStore.promptEditTypedSettle = 0
    }

    override func tearDown() async throws {
        DeckStore.promptEditTypedSettle = savedSettle
    }

    /// A tab of `agent` on another host, at work.
    private func tab(program: String, agent: String, source: String, server: FakeAgentQueueServer?) throws -> (DeckStore, String) {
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
        store.agentQueueOverride = { _ in server?.call }
        return (store, key)
    }

    private func agyTab(_ server: FakeAgentQueueServer?) throws -> (DeckStore, String) {
        try tab(program: "agy", agent: "Antigravity", source: "track_a_antigravity", server: server)
    }

    private func queue(_ texts: [String], _ store: DeckStore, _ key: String) {
        for text in texts {
            store.notePendingPrompt(text, threadKey: key, transcript: store.activeTranscript, agentBusy: true,
                                    draft: DeckPromptDraft(text: text, chips: [], quotes: [], images: []))
        }
    }

    private func pending(_ store: DeckStore, _ key: String) -> [DeckPendingPrompt] {
        store.undeliveredPrompts(for: key, in: store.activeTranscript)
    }

    private func buttons(_ store: DeckStore, _ key: String) -> [String: DeckQueuedPromptButtons] {
        let waiting = pending(store, key)
        return store.queuedPromptButtons(threadKey: key, waiting: waiting, turns: store.activeTranscript?.turns ?? [],
                                         editOffers: store.promptEditOffers(threadKey: key, waiting: waiting))
    }

    // MARK: Antigravity

    func testAntigravitysQueueCanBeSentNowAndTakenBackThroughItsServer() throws {
        let (store, key) = try agyTab(FakeAgentQueueServer())
        queue(["fix the login page", "then the header"], store, key)
        XCTAssertEqual(Set(buttons(store, key).values), [DeckQueuedPromptButtons(editRefusal: nil, sendNow: .wholeQueue(count: 2))])

        let (older, olderKey) = try agyTab(nil)
        queue(["fix the login page"], older, olderKey)
        let shown = try XCTUnwrap(buttons(older, olderKey).values.first)
        XCTAssertFalse(shown.sendNow.isAvailable, "an older server cannot")
        XCTAssertNotNil(shown.editRefusal)
    }

    func testSendNowSendsTheWholeQueueOnce() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try agyTab(server)
        queue(["fix the login page", "then the header"], store, key)
        server.answer("sendNow", DeckAgentQueueAnswer(sent: true))

        await store.sendQueuedPromptNowNow(id: try XCTUnwrap(pending(store, key).last).id)

        XCTAssertEqual(server.asked, ["sendNow"])
        XCTAssertEqual(pending(store, key).map(\.text), ["fix the login page", "then the header"])
        XCTAssertFalse(pending(store, key).contains { DeckPendingPrompt.isQueuedTurnID($0.id) })
        XCTAssertEqual(store.toastMessage, "已立即发送排队中的 2 条消息")
    }

    func testARefusedSendNowLeavesThePromptsWaitingAndSaysWhy() async throws {
        let said = ["queue": "已经收到", "input": "未发送的内容", "unsent": "还在它的队列里", "busy": "这一轮结束后", "gone": "没能操作"]
        for (why, words) in said {
            let server = FakeAgentQueueServer()
            let (store, key) = try agyTab(server)
            queue(["fix the login page"], store, key)
            let before = pending(store, key)
            server.answer("sendNow", DeckAgentQueueAnswer(refused: why))
            await store.sendQueuedPromptNowNow(id: before[0].id)
            XCTAssertEqual(pending(store, key), before, why)
            XCTAssertTrue(store.toastMessage?.contains(words) == true, "\(why): \(store.toastMessage ?? "")")
        }
    }

    func testTheQueueTakenBackIsInTheComposer() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try agyTab(server)
        queue(["fix the login page", "then the header"], store, key)
        store.setDraftText("typed since", for: key)
        // The terminal wraps and joins the lines its own way.
        server.answer("edit", DeckAgentQueueAnswer(text: "fix the login\npage\nthen the header"))

        await store.editPendingPromptNow(id: pending(store, key)[0].id)

        XCTAssertEqual(server.asked, ["edit"])
        XCTAssertEqual(store.draftText(for: key), "fix the login page\n\nthen the header\n\ntyped since")
        XCTAssertTrue(pending(store, key).isEmpty)
    }

    /// The first prompt went to the agent as 编辑 was clicked, and one typed in the terminal was
    /// queued as well: what came back is in the composer whole, what went still waits for the log.
    func testAMessageQueuedInTheTerminalComesBackToo() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try agyTab(server)
        queue(["fix the login page", "then the header"], store, key)
        server.answer("edit", DeckAgentQueueAnswer(text: "then the header\nand the footer"))

        await store.editPendingPromptNow(id: pending(store, key)[1].id)

        XCTAssertEqual(store.draftText(for: key), "then the header\nand the footer")
        XCTAssertEqual(pending(store, key).map(\.text), ["fix the login page"])
    }

    func testAQueueThatCannotBeTakenBackStays() async throws {
        for (why, words) in ["queue": "无法编辑", "input": "未发送的内容", "unread": "太长", "gone": "没能操作"] {
            let server = FakeAgentQueueServer()
            let (store, key) = try agyTab(server)
            queue(["fix the login page"], store, key)
            let before = pending(store, key)
            server.answer("edit", DeckAgentQueueAnswer(refused: why))
            await store.editPendingPromptNow(id: before[0].id)
            XCTAssertEqual(pending(store, key), before, why)
            XCTAssertEqual(store.draftText(for: key), "", why)
            XCTAssertTrue(store.toastMessage?.contains(words) == true, "\(why): \(store.toastMessage ?? "")")
        }
    }

    // MARK: The other agents

    /// Claude Code on another host, whose input box Deck does not read: its server does it.
    func testClaudesQueueOnAnotherHost() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try tab(program: "claude", agent: "Claude Code", source: "track_a_claude", server: server)
        queue(["fix the login page"], store, key)
        let id = pending(store, key)[0].id
        XCTAssertEqual(buttons(store, key), [id: DeckQueuedPromptButtons(editRefusal: nil, sendNow: .wholeQueue(count: 1))])
        server.answer("sendNow", DeckAgentQueueAnswer(sent: true))
        await store.sendQueuedPromptNowNow(id: id)
        XCTAssertEqual(server.asked, ["sendNow"])
        XCTAssertEqual(store.toastMessage, "已立即发送")
    }

    func testCursorsFirstFollowUpGoesWithItsText() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try tab(program: "cursor-agent", agent: "Cursor", source: "track_a_cursor", server: server)
        let ids = [0, 1].map { "\(DeckPendingPrompt.terminalQueuedIDPrefix)cursor-\($0)" }
        store.activeTranscript?.turns += [DeckTranscriptTurn(id: ids[0], kind: .user, text: "fix the login page"),
                                          DeckTranscriptTurn(id: ids[1], kind: .user, text: "then the header")]
        XCTAssertEqual(buttons(store, key)[ids[0]]?.sendNow, .cursorFirstFollowUp)
        XCTAssertEqual(buttons(store, key)[ids[1]]?.sendNow.isAvailable, false)
        server.answer("sendNow", DeckAgentQueueAnswer(sent: true))
        await store.sendQueuedPromptNowNow(id: ids[0])
        XCTAssertEqual(server.asked, ["sendNow:fix the login page"])
        XCTAssertEqual(store.toastMessage, "已立即发送")
    }

    /// Codex holds a prompt of its queue until the turn ends; one an interrupt left there is sent
    /// by the server, which Deck does not do a second time, or now by 立即发送.
    func testAPromptAnInterruptLeftInCodexIsTheServers() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try tab(program: "codex", agent: "Codex", source: "track_a_codex", server: server)
        queue(["fix the login page"], store, key)
        store.noteAgentQueueDelivery("fix the login page", threadKey: key)
        let id = pending(store, key)[0].id
        guard case .unavailable(let why)? = buttons(store, key)[id]?.sendNow else { return XCTFail("offered while Codex works") }
        XCTAssertTrue(why.contains("这一轮结束后"), why)

        store.activeTranscript?.turns.append(DeckTranscriptTurn(id: "n1", kind: .notice, text: DeckStore.interruptedNotice))
        store.threadActivityByKey[key] = .idle
        XCTAssertEqual(buttons(store, key)[id]?.sendNow, .agentQueueAfterInterrupt)
        for _ in 0..<3 {
            let drove = await store.sendPromptsLeftByInterruptIfDue(threadKey: key)
            XCTAssertFalse(drove)
        }
        XCTAssertEqual(server.asked, [])

        server.answer("sendNow", DeckAgentQueueAnswer(sent: true))
        await store.sendQueuedPromptNowNow(id: id)
        XCTAssertEqual(server.asked, ["sendNow:fix the login page"])
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(try XCTUnwrap(pending(store, key).first).id))
    }

    // MARK: Before a prompt

    func testTheInputBoxIsEmptiedByTheServerBeforeAPrompt() async throws {
        let server = FakeAgentQueueServer()
        let (store, key) = try agyTab(server)
        store.setDraftText("fix the login page", for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { !self.pending(store, key).isEmpty }
        XCTAssertEqual(server.asked, ["clear"])

        // Text that does not go: the prompt is back in the composer, not typed behind it.
        server.answer("clear", DeckAgentQueueAnswer(refused: "input"))
        store.setDraftText("then the header", for: key)
        store.sendComposerMessage()
        try await waitUntil(3) { store.draftText(for: key) == "then the header" }
        XCTAssertEqual(pending(store, key).map(\.text), ["fix the login page"])
        XCTAssertTrue(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
