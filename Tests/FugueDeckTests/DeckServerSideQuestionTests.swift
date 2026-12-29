import Foundation
import XCTest
@testable import FugueDeck

/// `/btw` from Deck: sent at once, its answer as the terminal's server tells it
/// (`block.side_question`), the keys back before the next prompt; a side chat shows as long as the
/// terminal shows it, is asked on in and closed from its card.
@MainActor
final class DeckServerSideQuestionTests: XCTestCase {
    /// The server's side: what it tells next, and what Deck asked it for.
    final class FakeServer: @unchecked Sendable {
        private let lock = NSLock()
        private var _told: DeckServerSideQuestion?
        private var _ops: [String] = []
        private var _keeps = false
        private var _refuses: String?
        private var _requests: [DeckSideQuestionRequest] = []
        /// It has `side_chats.v1`.
        let chats: Bool
        init(chats: Bool = false) { self.chats = chats }
        var told: DeckServerSideQuestion? {
            get { lock.withLock { _told } }
            set { lock.withLock { _told = newValue } }
        }
        /// The agent does not give the keys back.
        var keeps: Bool {
            get { lock.withLock { _keeps } }
            set { lock.withLock { _keeps = newValue } }
        }
        var refuses: String? {
            get { lock.withLock { _refuses } }
            set { lock.withLock { _refuses = newValue } }
        }
        var ops: [String] { lock.withLock { _ops } }
        var requests: [DeckSideQuestionRequest] { lock.withLock { _requests } }

        var route: DeckSideQuestionRoute {
            DeckSideQuestionRoute(call: { [self] request in
                try lock.withLock {
                    _ops.append(request.op)
                    if request.op != "read" {
                        _requests.append(request)
                        if _keeps { throw DeckTerminalError.remoteError("stays") }
                        _told?.panel_open = false
                    }
                    if let _refuses, ["ask", "dismiss"].contains(request.op) { return DeckSideQuestionReply(side_question: _told, refused: _refuses) }
                    if request.op == "dismiss", request.id == _told?.id { _told = nil }
                    if request.op == "ask", let was = _told {
                        _told?.exchanges = (was.exchanges ?? []) + [.init(question: request.text, state: "asking", answer: "")]
                        _told?.question = request.text
                        _told?.state = "asking"
                        _told?.answer = ""
                    }
                    return DeckSideQuestionReply(side_question: _told)
                }
            }, chats: chats)
        }
    }

    private func told(_ question: String, id: String = "btw-1", state: String = "answered", answer: String = "", markdown: Bool = false,
                      streaming: Bool = false, open: Bool = true, followed: Bool = false) -> DeckServerSideQuestion {
        DeckServerSideQuestion(id: id, question: question, state: state, answer: answer, markdown: markdown, partial: false,
                               streaming: streaming, panel_open: open, followed: followed)
    }

    /// A side chat with these questions and answers; an empty answer is still to come.
    private func chat(_ exchanges: [(String, String)], id: String = "btw-1", waits: String? = nil, asks: Bool = true) -> DeckServerSideQuestion {
        let all = exchanges.map { DeckServerSideQuestion.Exchange(question: $0.0, state: $0.1.isEmpty ? "asking" : "answered", answer: $0.1) }
        var one = told(all.last!.question, id: id, state: all.last!.state, answer: all.last!.answer, markdown: true, streaming: all.last!.answer.isEmpty, open: false)
        (one.chat, one.asks, one.waits, one.exchanges) = (true, asks, waits, all)
        return one
    }

    private func shown(_ store: DeckStore) -> [String]? {
        store.activeSideQuestion?.exchanges.map { "\($0.question) \($0.answer)" }
    }

    private func busyStore(agent: String, name: String, title: String, server: DeckSideQuestionRoute?, input: FakeAgentInput = FakeAgentInput()) throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        var block = DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: title, label: nil,
                                      program_name: agent, cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                      exited: nil, output_seq: 0, statuses: [:])
        block.agent = agent
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [block])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: name, activity: .working, source: "track_a_codex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "write the essay")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.terminalInputPortOverride = { _ in input.port }
        if let server { store.sideQuestionRouteOverride = { _ in server } }
        return (store, key)
    }

    private func settle(_ seconds: Double = 0.6) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func tick(_ store: DeckStore) async {
        store.lastServerSideQuestionRead = nil
        store.terminalInputPause = nil
        await store.terminalInputTick()
    }

    /// Sent while the agent works: no queued bubble, a card that waits, then the answer as it
    /// comes, and the panel closed before the next prompt.
    func testEveryAgentsBtwGoesAtOnceAndItsAnswerShows() async throws {
        for (agent, name) in [("codex", "Codex"), ("traex", "TRAE"), ("cursor", "Cursor"), ("agy", "Antigravity")] {
            let server = FakeServer(), input = FakeAgentInput()
            let (store, key) = try busyStore(agent: agent, name: name, title: name, server: server.route, input: input)
            input.text = "left over"
            store.setDraftText("/btw what is 6 times 7?", for: key)
            store.sendComposerMessage()
            await settle()
            XCTAssertTrue(store.undeliveredPrompts(for: key, in: store.activeTranscript).isEmpty, "\(agent): never a queued bubble")
            XCTAssertEqual(server.ops.first, "leave", "\(agent): the keys back before its input is emptied")
            XCTAssertEqual(input.text, "", agent)
            var side = try XCTUnwrap(store.activeSideQuestion, agent)
            XCTAssertEqual(side.question, "what is 6 times 7?")
            XCTAssertEqual(side.state, .asking)
            let card = side.id

            // The server has nothing of it yet.
            await tick(store)
            XCTAssertEqual(store.activeSideQuestion?.state, .asking, agent)
            server.told = told("what is 6 times 7?", state: "asking", streaming: true)
            await tick(store)
            server.told = told("what is 6 times 7?", answer: "**42**", markdown: agent == "codex", open: agent != "codex")
            await tick(store)
            side = try XCTUnwrap(store.activeSideQuestion)
            XCTAssertEqual(side.id, card, "the same card")
            XCTAssertEqual(side.answer, "**42**")
            XCTAssertEqual(side.state, .answered)
            XCTAssertEqual(side.isMarkdown, agent == "codex")
            XCTAssertEqual(side.panelOpen, agent != "codex")
            XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1)

            store.setDraftText("next prompt", for: key)
            store.sendComposerMessage()
            await settle()
            XCTAssertEqual(store.activeSideQuestion?.panelOpen, false, agent)
            XCTAssertEqual(store.activeSideQuestion?.answer, "**42**", "the card keeps its answer")
            XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["next prompt"], agent)
        }
    }

    /// One asked in the terminal gets a card; taken away it stays away, and the next one shows.
    /// One the conversation has gone past does not come up.
    func testOneAskedInTheTerminalShowsUntilItIsTakenAway() async throws {
        let server = FakeServer()
        let (store, key) = try busyStore(agent: "cursor", name: "Cursor", title: "Cursor", server: server.route)
        server.told = told("old one", answer: "gone", open: false, followed: true)
        await tick(store)
        XCTAssertNil(store.activeSideQuestion)

        server.told = told("typed there", answer: "yes")
        await tick(store)
        let id = try XCTUnwrap(store.activeSideQuestion?.id)
        store.dismissSideQuestion(id: id)
        await settle(0.3)
        XCTAssertTrue(server.ops.contains("close"), "its panel closes with it")
        await tick(store)
        XCTAssertNil(store.activeSideQuestion, "not shown again")

        server.told = told("typed there", id: "btw-2", state: "asking", streaming: true)
        await tick(store)
        XCTAssertEqual(store.activeSideQuestion?.state, .asking, "asked again: another one")
        server.told = nil
        await tick(store)
        XCTAssertEqual(store.sideQuestionsByThread[key]?.last?.state, .unanswered)
    }

    /// The same text asked twice: the first one's answer does not go into the second card.
    func testAnotherQuestionsAnswerStaysOutOfTheNewCard() async throws {
        let server = FakeServer()
        let (store, key) = try busyStore(agent: "codex", name: "Codex", title: "Codex", server: server.route)
        server.told = told("first", answer: "1", markdown: true, open: false)
        await tick(store)
        store.noteServerSideQuestion("second", agent: "Codex", threadKey: key, readable: true)
        await tick(store)
        XCTAssertEqual(store.sideQuestionsByThread[key]?.map(\.state), [.answered, .asking], "still the first, just sent")
        server.told = told("second", id: "btw-2", answer: "2", markdown: true, open: false)
        await tick(store)
        XCTAssertEqual(store.sideQuestionsByThread[key]?.map(\.answer), ["1", "2"])
    }

    /// The agent keeps the keys: nothing is sent, the text stays in the composer.
    func testNothingIsSentIntoASideChatThatKeepsTheKeys() async throws {
        let server = FakeServer(), input = FakeAgentInput()
        server.keeps = true
        let (store, key) = try busyStore(agent: "codex", name: "Codex", title: "Codex", server: server.route, input: input)
        store.setDraftText("next prompt", for: key)
        store.sendComposerMessage()
        await settle()
        XCTAssertEqual(store.draftText(for: key), "next prompt")
        XCTAssertTrue(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
        XCTAssertTrue(input.writes.isEmpty)
    }

    /// An older server cannot tell the answer: the card says where it shows.
    func testAnOlderServerLeavesTheAnswerInTheTerminal() async throws {
        let (store, key) = try busyStore(agent: "agy", name: "Antigravity", title: "Antigravity", server: nil)
        store.setDraftText("/btw hi there", for: key)
        store.sendComposerMessage()
        await settle()
        XCTAssertEqual(store.activeSideQuestion?.state, .terminalOnly)
        await tick(store)
        XCTAssertEqual(store.activeSideQuestion?.state, .terminalOnly)
    }

    /// Claude Code's and Codex's side chats, of a server that tells them whole: the card shows what
    /// the terminal shows, with several chats the one in front, and goes with it.
    func testASideChatShowsAsLongAsTheTerminalShowsIt() async throws {
        for (agent, name) in [("claude", "Claude Code"), ("codex", "Codex")] {
            let server = FakeServer(chats: true)
            let (store, key) = try busyStore(agent: agent, name: name, title: name, server: server.route)
            store.setDraftText("/btw why?", for: key)
            store.sendComposerMessage()
            await settle()
            let card = try XCTUnwrap(store.activeSideQuestion?.id, agent)
            await tick(store)
            XCTAssertEqual(store.activeSideQuestion?.state, .asking, "\(agent): the terminal has it soon")
            server.told = chat([("why?", "")], waits: "turn")
            await tick(store)
            XCTAssertEqual(store.activeSideQuestion?.waitsForTurn, true)
            // Asked on in the terminal.
            server.told = chat([("why?", "So."), ("and then?", "Then.")])
            await tick(store)
            XCTAssertEqual(store.activeSideQuestion?.id, card, agent)
            XCTAssertEqual(shown(store), ["why? So.", "and then? Then."], agent)
            // Another chat opened there, then closed: the first is in front again.
            server.told = chat([("other", "Yes.")], id: "btw-2")
            await tick(store)
            XCTAssertEqual(shown(store), ["other Yes."], agent)
            server.told = chat([("why?", "So."), ("and then?", "Then.")])
            await tick(store)
            XCTAssertEqual(shown(store)?.count, 2, agent)
            // The log tells nothing beside it, and a prompt to the conversation leaves it.
            store.noteLoggedSideChat(DeckStructuredTranscript(agent_name: name, activity: .idle, source: "", source_path: nil, approval: nil, turns: [], viewport_tail: "",
                                                              side_chat: DeckSideChat(question: "old", answer: "gone", count: 1, followed: false)), threadKey: key)
            XCTAssertEqual(store.sideQuestionsByThread[key]?.count, 1, agent)
            server.told = nil
            await tick(store)
            XCTAssertNil(store.activeSideQuestion, "\(agent): closed in the terminal")
        }
    }

    /// ✕ closes it in the terminal; where that does not take it, the card is back.
    func testClosingTheCardClosesTheSideChatInTheTerminal() async throws {
        let server = FakeServer(chats: true)
        let (store, key) = try busyStore(agent: "claude", name: "Claude Code", title: "Claude Code", server: server.route)
        server.told = chat([("why?", "So.")])
        await tick(store)
        server.refuses = "blocked"
        store.dismissSideQuestion(id: try XCTUnwrap(store.activeSideQuestion?.id))
        XCTAssertNil(store.activeSideQuestion, "gone at once")
        await settle(0.2)
        XCTAssertEqual(shown(store), ["why? So."])
        XCTAssertTrue(store.toastMessage?.contains("等你确认") == true, store.toastMessage ?? "")

        server.refuses = nil
        store.dismissSideQuestion(id: try XCTUnwrap(store.activeSideQuestion?.id))
        await settle(0.2)
        XCTAssertEqual(server.requests.last, DeckSideQuestionRequest(op: "dismiss", id: "btw-1"))
        XCTAssertNil(server.told)
        await tick(store)
        XCTAssertNil(store.activeSideQuestion)

        // Taken away before the terminal had it: closed as soon as it has.
        store.noteServerSideQuestion("quick", agent: "Claude Code", threadKey: key, readable: true)
        store.dismissSideQuestion(id: try XCTUnwrap(store.activeSideQuestion?.id))
        server.told = chat([("quick", "")], id: "btw-3")
        await tick(store)
        await settle(0.2)
        XCTAssertNil(store.activeSideQuestion)
        XCTAssertNil(server.told, "closed there")
    }

    /// Asked on from the card: its question shows at once, and is back in the field when the
    /// terminal did not take it.
    func testAskingOnFromTheCard() async throws {
        let server = FakeServer(chats: true)
        let (store, _) = try busyStore(agent: "codex", name: "Codex", title: "Codex", server: server.route)
        server.told = chat([("why?", "So.")])
        await tick(store)
        let card = try XCTUnwrap(store.activeSideQuestion?.id)
        store.sideQuestionDraft = "  "
        store.askOnInSideQuestion(id: card)
        XCTAssertTrue(server.requests.isEmpty)

        store.sideQuestionDraft = "and then?"
        store.askOnInSideQuestion(id: card)
        XCTAssertEqual(shown(store), ["why? So.", "and then? "])
        XCTAssertEqual(store.sideQuestionDraft, "")
        await settle(0.2)
        XCTAssertEqual(server.requests, [DeckSideQuestionRequest(op: "ask", id: "btw-1", text: "and then?")])
        XCTAssertEqual(shown(store), ["why? So.", "and then? "], "once")
        XCTAssertNil(store.activeSideQuestion?.sending)
        server.told = chat([("why?", "So."), ("and then?", "Then.")])
        await tick(store)
        XCTAssertEqual(store.activeSideQuestion?.id, card)

        server.refuses = "unsent"
        store.sideQuestionDraft = "once more"
        store.askOnInSideQuestion(id: card)
        await settle(0.2)
        XCTAssertEqual(store.sideQuestionDraft, "once more")
        XCTAssertEqual(shown(store), ["why? So.", "and then? Then."])
        XCTAssertTrue(store.toastMessage?.contains("没有发出") == true, store.toastMessage ?? "")

        // Without its input in the terminal there is none here.
        server.told = chat([("why?", "So.")], asks: false)
        await tick(store)
        store.askOnInSideQuestion(id: card)
        XCTAssertEqual(server.requests.count, 2)
    }

    /// The panels of a newer server: closed in the terminal its card is gone, ✕ closes it there, an
    /// answer whose panel a prompt from here closed stays, and one the conversation went past does
    /// not come up.
    func testAPanelAndItsCardGoTogether() async throws {
        let server = FakeServer(chats: true)
        let (store, _) = try busyStore(agent: "agy", name: "Antigravity", title: "Antigravity", server: server.route)
        server.told = told("old one", answer: "gone", open: false, followed: true)
        await tick(store)
        XCTAssertNil(store.activeSideQuestion)
        server.told = told("why?", answer: "So.")
        await tick(store)
        let card = try XCTUnwrap(store.activeSideQuestion)
        XCTAssertFalse(card.isChat || card.asksOn)
        XCTAssertTrue(card.panelOpen)
        server.told = nil
        await tick(store)
        XCTAssertNil(store.activeSideQuestion, "closed in the terminal")

        server.told = told("why?", id: "btw-2", answer: "So.")
        await tick(store)
        let again = try XCTUnwrap(store.activeSideQuestion)
        store.dismissSideQuestion(id: again.id)
        XCTAssertNil(store.activeSideQuestion, "at once")
        await settle(0.2)
        XCTAssertNil(server.told)
        XCTAssertEqual(server.requests.last?.op, "dismiss")

        server.told = told("and this?", id: "btw-9", answer: "So.")
        await tick(store)
        let kept = try XCTUnwrap(store.activeSideQuestion)
        server.told = told("and this?", id: "btw-9", answer: "So.", open: false, followed: true)
        await tick(store)
        XCTAssertEqual(store.activeSideQuestion?.id, kept.id)
    }

    /// Against real agents in a scratch fugue-server (FUGUE_DECK_BTW_STATE_DIR, its state folder;
    /// FUGUE_DECK_BTW_AGENTS, `block id,…` of tabs with a conversation): `/btw` from the composer,
    /// its answer in the card, where it can be asked on, then a prompt with the panel still open, which
    /// must arrive; a side chat's card closes the chat in the terminal.
    func testBtwAgainstRealAgents() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FUGUE_DECK_BTW_STATE_DIR"], let blocks = env["FUGUE_DECK_BTW_AGENTS"] else { throw XCTSkip("FUGUE_DECK_BTW_* not set") }
        let store = DeckStore(autoStart: false, localControlDirectory: dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        let server = try XCTUnwrap(store.localServer)
        for id in blocks.split(separator: ",").map(String.init) {
            await store.refreshHostState(id: local)
            let sessions = store.hosts.first { $0.id == local }?.allSessions ?? []
            let window = try XCTUnwrap(sessions.flatMap(\.windows).first { $0.blocks.contains { $0.block_id == id } }, id)
            store.selectThread(hostID: local, sessionID: window.session_id, windowID: window.window_id)
            await store.refreshActiveBlockDetails(silent: true)
            let agent = store.activeThreadAgentName, key = try XCTUnwrap(store.activeThreadKey)
            XCTAssertNotNil(store.serverSideQuestionTarget()?.route.call, agent)

            store.setDraftText("/btw what is 6 times 7? Reply with the number only", for: key)
            store.sendComposerMessage()
            await settle(1)
            let asked = try XCTUnwrap(store.activeSideQuestion, "\(agent): \(store.toastMessage ?? "")")
            for _ in 0..<90 where store.activeSideQuestion?.state != .answered || store.activeSideQuestion?.streaming == true {
                await settle(1)
                await store.terminalInputTick()
            }
            let side = try XCTUnwrap(store.activeSideQuestion)
            print("btw live:", agent, side.state, side.answer.prefix(60), "panel:", side.panelOpen, "markdown:", side.isMarkdown)
            XCTAssertEqual(side.id, asked.id, agent)
            XCTAssertEqual(side.state, .answered, agent)
            XCTAssertTrue(side.answer.contains("42") || side.answer.contains("6 times 7"), "\(agent): \(side.answer)")

            if side.asksOn {
                store.sideQuestionDraft = "And that plus one? Reply with the number only"
                store.askOnInSideQuestion(id: side.id)
                for _ in 0..<60 where store.activeSideQuestion?.exchanges.count != 2 || store.activeSideQuestion?.exchanges.last?.state != .answered {
                    await settle(1)
                    await store.terminalInputTick()
                }
                XCTAssertEqual(store.activeSideQuestion?.exchanges.map(\.state), [.answered, .answered], "\(agent): \(store.toastMessage ?? "")")
                XCTAssertTrue(store.activeSideQuestion?.answer.contains("43") == true, "\(agent): \(store.activeSideQuestion?.answer ?? "")")
                XCTAssertEqual(store.activeSideQuestion?.id, asked.id, agent)
            }

            let prompt = "Reply with only the word pineapple"
            store.setDraftText(prompt, for: key)
            store.sendComposerMessage()
            var arrived = false
            for _ in 0..<60 where !arrived {
                await settle(1)
                let turns = try await server.fetchTranscript(blockID: id).turns
                arrived = turns.contains { $0.kind == .user && $0.text == prompt }
                XCTAssertFalse(turns.contains { $0.text.contains("6 times 7") }, "\(agent): the side question stays out of the conversation")
            }
            XCTAssertTrue(arrived, "\(agent): \(store.toastMessage ?? "")")
            XCTAssertFalse(store.sideQuestionsByThread[key]?.contains { $0.panelOpen && agent != "Antigravity" } ?? true, agent)
            if side.asksOn {
                store.dismissSideQuestion(id: side.id)
                XCTAssertNil(store.activeSideQuestion, agent)
                await settle(5)
                await store.terminalInputTick()
                XCTAssertNil(store.activeSideQuestion, "\(agent): \(store.toastMessage ?? "")")
                let call = try XCTUnwrap(store.serverSideQuestionTarget()?.route.call, agent)
                let left = try await call(DeckSideQuestionRequest(op: "read"))
                XCTAssertNil(left.side_question, "\(agent): closed in the terminal too")
            }
        }
    }
}
