import Foundation
import FugueStatusGlyphs
import XCTest
@testable import FugueDeck

/// An agent's to-do list as fugue-server publishes it (`activity.todos`): decoding, what a list
/// shows (order, progress, the item worked on, cancelled items left out), when Deck's card shows
/// and folds, and the rows' "3/7" and the history Deck asks Fugue for (`block.todos`).
@MainActor
final class DeckTodosTests: XCTestCase {
    private static let sessionID = "session:7d000000-0000-0000-0000-000000000001"
    private static let features = ["activity.v1", "activity.prompt_sent", "activity.todos"]
    private let local = DeckHostConfig.localMac.id
    private let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

    // MARK: Fixtures

    private func todos(_ items: [(String, String)], turn: Int = 2, rev: Int = 1, active: [String: String] = [:],
                       explanation: String? = nil) -> [String: Any] {
        let list = items.map { text, status -> [String: Any] in
            var item: [String: Any] = ["text": text, "status": status, "since_ms": nowMs - 30_000]
            if let a = active[text] { item["active_text"] = a }
            return item
        }
        let done = items.filter { $0.1 == "completed" }.count
        let total = items.filter { $0.1 != "cancelled" }.count
        var t: [String: Any] = ["items": list, "done": done, "total": total, "updated_ms": nowMs - 1_000,
                                "source": "claude_todowrite", "turn": turn, "rev": rev]
        if let current = items.first(where: { $0.1 == "in_progress" }) { t["current"] = active[current.0] ?? current.0 }
        if let explanation { t["explanation"] = explanation }
        return t
    }

    private func activity(_ phase: String, rev: Int, turn: Int = 2, todos: [String: Any]? = nil) -> [String: Any] {
        var a: [String: Any] = ["v": 1, "rev": rev, "agent": "claude", "phase": phase, "since_ms": nowMs - 60_000,
                                "turn": turn, "seen": true, "source": "native", "confidence": "native"]
        if let group = ["working": "working", "done": "done"][phase] { a["group"] = group }
        if phase == "working" { a["working"] = ["sub": "turn", "message": ""] }
        if let todos { a["todos"] = todos }
        return a
    }

    private func list(_ items: [(String, String)], turn: Int = 2) -> AgentTodoList {
        try! XCTUnwrap(AgentTodoList.parse(todos(items, turn: turn)))
    }

    private func window(_ id: String, _ activity: [String: Any]) -> MockLocalControlServer.WindowEntry {
        .init(id: "window:\(id)", label: id, blockID: "block:\(id)", programName: "claude", title: "Claude Code", cwd: "/tmp",
              statusState: "working", activity: activity)
    }

    private func connectedStore(_ server: MockLocalControlServer, windows: [MockLocalControlServer.WindowEntry]) async -> DeckStore {
        server.setListedFeatures(Self.features)
        server.seedSession(id: Self.sessionID, label: "Work", windows: windows, captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        await store.connectHost(id: local)
        return store
    }

    private func key(_ id: String) -> String {
        DeckStore.threadKey(hostID: local, sessionID: Self.sessionID, windowID: "window:\(id)")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 4, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: Decoding

    func testDecodingIsForgiving() throws {
        let raw: [String: Any] = [
            "items": [
                ["id": "1", "text": "Read the crate", "status": "completed", "since_ms": 5],
                ["text": "Run tests", "active_text": "Running tests", "status": "in_progress", "since_ms": 6],
                ["text": "Ship", "status": "blocked_on_review"],
                ["text": "Old idea", "status": "cancelled", "since_ms": 7],
                ["status": "pending"],
            ],
            "source": "grok_plan", "turn": 4, "rev": 9,
        ]
        let decoded = try XCTUnwrap(AgentTodoList.parse(raw))
        XCTAssertEqual(decoded.items.map(\.status), [.completed, .in_progress, .pending, .cancelled, .pending],
                       "an unknown status reads as pending")
        XCTAssertEqual(decoded.items[0].id, "1")
        XCTAssertNil(decoded.items[1].id)
        XCTAssertEqual(decoded.items[4].text, "", "a missing text is empty")
        XCTAssertEqual(decoded.done, 1, "counted here when the server sends no counts")
        XCTAssertEqual(decoded.total, 4, "cancelled items do not count")
        XCTAssertEqual(decoded.source, "grok_plan", "an unknown source is kept")
        XCTAssertEqual(decoded.turn, 4)
        XCTAssertEqual(decoded.rev, 9)
        XCTAssertNil(AgentTodoList.parse(["done": 1]), "not a list without items")
        XCTAssertNil(AgentTodoList.parse("nope"))

        // Inside the activity, as the server sends it; absent from an older server.
        let withList = try XCTUnwrap(DeckServerActivity.parse(activity("working", rev: 3, todos: todos([("A", "completed"), ("B", "in_progress")]))))
        XCTAssertEqual(withList.todos?.progressText, "1/2")
        XCTAssertEqual(withList.todos?.current, "B")
        XCTAssertNil(try XCTUnwrap(DeckServerActivity.parse(activity("working", rev: 3))).todos)
        // A malformed list does not lose the activity.
        var broken = activity("done", rev: 4)
        broken["todos"] = ["items": "not a list"]
        let parsed = try XCTUnwrap(DeckServerActivity.parse(broken))
        XCTAssertEqual(parsed.phase, .done)
        XCTAssertEqual(parsed.todos?.items, [])

        // `block.todos`.
        let result = try XCTUnwrap(AgentTodosResult.parse([
            "block_id": "b1", "agent": "claude", "supported": true, "todos": todos([("A", "completed")]),
            "history": [
                ["at_ms": 10, "text": "A", "to": "pending", "turn": 1],
                ["at_ms": 20, "text": "A", "from": "pending", "to": "in_progress", "turn": 1],
                ["at_ms": 30, "text": "A", "from": "in_progress", "to": "completed", "turn": 1],
                ["at_ms": 40, "text": "B", "from": "pending", "turn": 2],
                ["at_ms": 50, "text": "C", "from": "completed", "to": "pending", "turn": 2],
                ["at_ms": 60, "text": "D", "from": "pending", "to": "cancelled", "turn": 2],
            ],
        ]))
        XCTAssertTrue(result.supported)
        XCTAssertEqual(result.history.map(\.summary), ["新增", "开始", "完成", "移除", "重新打开", "取消"])
        XCTAssertEqual(AgentTodosResult.parse(["block_id": "b", "supported": false])?.history, [])
    }

    // MARK: What a list shows

    func testProgressHeadlineAndOrder() {
        let l = list([("Read", "completed"), ("Old", "cancelled"), ("Port", "in_progress"), ("Test", "pending"), ("Ship", "pending")])
        XCTAssertEqual(l.shownItems.map(\.text), ["Read", "Port", "Test", "Ship"], "the agent's order, cancelled left out")
        XCTAssertEqual(l.cancelledCount, 1)
        XCTAssertEqual(l.progressText, "1/4")
        XCTAssertEqual(l.rowProgressText, "1/4")
        XCTAssertEqual(l.fraction, 0.25, accuracy: 0.001)
        XCTAssertEqual(l.headline, "Port")

        // The active text while an item is worked on.
        let active = try! XCTUnwrap(AgentTodoList.parse(todos([("Run tests", "in_progress")], active: ["Run tests": "Running tests"])))
        XCTAssertEqual(active.shownItems[0].shownText, "Running tests")
        XCTAssertEqual(active.headline, "Running tests")
        // Nothing worked on: the next one to do.
        XCTAssertEqual(list([("A", "completed"), ("B", "pending")]).headline, "B")

        let done = list([("A", "completed"), ("B", "completed"), ("C", "cancelled")])
        XCTAssertTrue(done.isComplete)
        XCTAssertEqual(done.progressText, "2/2")
        XCTAssertNil(done.rowProgressText, "a finished list leaves the rows")
        XCTAssertNil(done.headline)
        XCTAssertNil(list([("Gone", "cancelled")]).rowProgressText, "nothing that counts")
    }

    func testACompactListKeepsTheItemWorkedOnInView() {
        let items = (1...12).map { ("Step \($0)", $0 <= 6 ? "completed" : $0 == 7 ? "in_progress" : "pending") }
        let w = list(items).window(limit: 8)
        XCTAssertEqual(w.skippedDone, 4, "completed items at the top go first")
        XCTAssertEqual(w.items.map(\.text), ["Step 5", "Step 6", "Step 7", "Step 8", "Step 9", "Step 10", "Step 11"],
                       "one line goes to the skipped count; a done item stays above the current one")
        XCTAssertEqual(w.more, 1)

        let early = list((1...10).map { ("Step \($0)", $0 == 1 ? "in_progress" : "pending") }).window(limit: 8)
        XCTAssertEqual(early.skippedDone, 0)
        XCTAssertEqual(early.items.count, 8)
        XCTAssertEqual(early.more, 2)

        let short = list([("A", "completed"), ("B", "pending")]).window(limit: 8)
        XCTAssertEqual(short.items.count, 2)
        XCTAssertEqual(short.skippedDone + short.more, 0)
    }

    // MARK: The card's rules

    func testWhenTheCardShowsAndFolds() {
        typealias R = AgentTodoCardRule
        XCTAssertEqual(R.visibility(nil, blockTurn: 2), .hidden)
        XCTAssertEqual(R.visibility(list([]), blockTurn: 2), .hidden)
        XCTAssertEqual(R.visibility(list([("Gone", "cancelled")]), blockTurn: 2), .hidden)
        let open = list([("A", "completed"), ("B", "in_progress"), ("C", "pending")], turn: 2)
        XCTAssertEqual(R.visibility(open, blockTurn: 2), .open)
        XCTAssertEqual(R.visibility(open, blockTurn: 5), .open, "a list with items left stays")
        let finished = list([("A", "completed"), ("B", "completed")], turn: 2)
        XCTAssertEqual(R.visibility(finished, blockTurn: 2), .allDone, "全部完成 for the rest of the turn")
        XCTAssertEqual(R.visibility(finished, blockTurn: 3), .hidden, "gone once the next turn starts")

        XCTAssertFalse(R.folded(open, blockTurn: 2, crowded: false, userExpanded: nil), "a short list starts open")
        XCTAssertTrue(R.folded(open, blockTurn: 2, crowded: true, userExpanded: nil), "folded while a question needs the room")
        XCTAssertTrue(R.folded(open, blockTurn: 3, crowded: false, userExpanded: nil), "a list left from an earlier turn")
        XCTAssertTrue(R.folded(finished, blockTurn: 2, crowded: false, userExpanded: nil), "a finished list is one line")
        let long = list((1...6).map { ("Step \($0)", $0 == 1 ? "in_progress" : "pending") })
        XCTAssertTrue(R.folded(long, blockTurn: 2, crowded: false, userExpanded: nil), "more than five items start folded")
        XCTAssertFalse(R.folded(long, blockTurn: 2, crowded: true, userExpanded: true), "the user's choice wins")
        XCTAssertTrue(R.folded(open, blockTurn: 2, crowded: false, userExpanded: false))
    }

    // MARK: The store

    /// Rows read the list from the server's activity: the card, the rows' "3/7", and a row whose
    /// server publishes no list shows nothing.
    func testRowsCarryTheirAgentsList() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            window("plan", activity("working", rev: 4, todos: todos([("Read", "completed"), ("Port", "in_progress"), ("Test", "pending")]))),
            window("none", activity("working", rev: 2)),
            window("done", activity("done", rev: 6, turn: 3, todos: todos([("A", "completed"), ("B", "completed")], turn: 3))),
        ])
        defer { store.shutdownAllTransports() }

        XCTAssertEqual(store.serverTodosByKey[key("plan")]?.list.progressText, "1/3")
        XCTAssertEqual(store.serverTodosByKey[key("plan")]?.blockID, "block:plan")
        XCTAssertEqual(store.todoProgressText(forThreadKey: key("plan")), "1/3")
        XCTAssertNil(store.serverTodosByKey[key("none")])
        XCTAssertNil(store.todoProgressText(forThreadKey: key("none")))
        XCTAssertNil(store.todoProgressText(forThreadKey: key("done")), "a finished list leaves the row")

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:plan")
        let shown = try XCTUnwrap(store.activeTodos)
        XCTAssertEqual(shown.list.headline, "Port")
        XCTAssertFalse(store.todoCardFolded(shown, crowded: false))
        XCTAssertTrue(store.todoCardFolded(shown, crowded: true))
        store.setTodoCardExpanded(false)
        XCTAssertTrue(store.todoCardFolded(shown, crowded: false), "the user folded it")
        store.setTodoCardExpanded(true)
        XCTAssertFalse(store.todoCardFolded(shown, crowded: true))

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:none")
        XCTAssertNil(store.activeTodos, "no list, no card")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:done")
        XCTAssertEqual(store.activeTodos?.visibility, .allDone, "全部完成 in the turn that finished it")
    }

    /// A list change alone is an activity change (a new rev): the relayed event moves the row's
    /// progress at once; the card goes once a new turn starts after the list is finished.
    func testRelayedListChangesMoveTheProgressAndAFinishedListGoesNextTurn() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            window("c", activity("working", rev: 3, todos: todos([("A", "in_progress"), ("B", "pending")], rev: 1))),
        ])
        defer { store.shutdownAllTransports() }
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        XCTAssertEqual(store.todoProgressText(forThreadKey: key("c")), "0/2")
        try await waitUntil("Deck subscribed to Fugue's events") { server.hasEventSubscriber }

        func relay(_ a: [String: Any], prev: [String: Any]) {
            server.pushEvent(["type": "session_event", "payload": ["session_id": Self.sessionID, "event": [
                "type": "block_event",
                "payload": ["block_id": "block:c", "name": "activity_changed", "payload": [
                    "block_id": "block:c", "session_id": Self.sessionID, "window_id": "window:c",
                    "activity": a, "prev": prev, "todos_changed": true,
                ] as [String: Any]] as [String: Any],
            ] as [String: Any]] as [String: Any]])
        }
        relay(activity("working", rev: 4, todos: todos([("A", "completed"), ("B", "in_progress")], rev: 2)),
              prev: ["phase": "working", "since_ms": nowMs - 60_000, "turn": 2, "todos": ["done": 0, "total": 2]])
        try await waitUntil("the progress moved") { store.todoProgressText(forThreadKey: key("c")) == "1/2" }
        XCTAssertEqual(store.activeTodos?.list.headline, "B")

        relay(activity("done", rev: 5, todos: todos([("A", "completed"), ("B", "completed")], rev: 3)),
              prev: ["phase": "working", "since_ms": nowMs - 60_000, "turn": 2, "todos": ["done": 1, "total": 2]])
        try await waitUntil("all done") { store.activeTodos?.visibility == .allDone }
        XCTAssertNil(store.todoProgressText(forThreadKey: key("c")))

        // The next turn starts: the finished list goes.
        relay(activity("working", rev: 6, turn: 3, todos: todos([("A", "completed"), ("B", "completed")], rev: 3)),
              prev: ["phase": "done", "since_ms": nowMs - 1_000, "turn": 2])
        try await waitUntil("the card went") { store.activeTodos == nil }
        XCTAssertNotNil(store.serverTodosByKey[key("c")], "the list is still the server's; only the card hides it")

        // An older listing does not bring the old list back.
        await store.refreshHostState(id: local)
        XCTAssertNil(store.activeTodos)
    }

    /// In a split tab the list may ride on a terminal that is not the one the row shows.
    func testASplitTabFindsTheListOnAnotherTerminal() throws {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-todos-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        let shell = try XCTUnwrap(DeckServerActivity.parse(activity("working", rev: 2)))
        let agent = try XCTUnwrap(DeckServerActivity.parse(activity("working", rev: 7, turn: 4, todos: todos([("A", "in_progress")], turn: 4))))
        store.heldServerActivity = ["block:shell": (shell, Date()), "block:agent": (agent, Date())]
        let row = DeckServerActivityRow(hostID: local, blockID: "block:shell", splitPane: false,
                                        blockIDs: ["block:shell", "block:agent"], windowSeen: true, unreadBlocks: [:])
        let found = try XCTUnwrap(store.rowTodos(row))
        XCTAssertEqual(found.blockID, "block:agent")
        XCTAssertEqual(found.blockTurn, 4)
        XCTAssertEqual(found.rowProgressText, "0/1")
    }

    /// "查看变更记录" asks the terminal's server through Fugue (`block.method` todos).
    func testTheHistoryIsAskedOfTheTerminalsServerThroughFugue() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.activityReply = { [nowMs] method, block, _ in
            guard method == "todos" else { return nil }
            return ["block_id": block, "agent": "claude", "supported": true, "history": [
                ["at_ms": nowMs - 5_000, "text": "Read", "from": "in_progress", "to": "completed", "turn": 2],
            ]]
        }
        let store = await connectedStore(server, windows: [
            window("c", activity("working", rev: 3, todos: todos([("Read", "completed"), ("Port", "in_progress")]))),
            window("none", activity("working", rev: 2)),
        ])
        defer { store.shutdownAllTransports() }
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        let result = try await store.fetchActiveTodoHistory()
        XCTAssertEqual(result.history.map(\.summary), ["完成"])
        let call = try XCTUnwrap(server.activityCalls().last)
        XCTAssertEqual(call.method, "todos")
        XCTAssertEqual(call.block, "block:c")

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:none")
        do {
            _ = try await store.fetchActiveTodoHistory()
            XCTFail("no list, nothing to ask")
        } catch {}
    }
}
