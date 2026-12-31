import Foundation
import XCTest
@testable import FugueDeck

/// Rollout step 8 of the server-state design: Deck renders the activity fugue-server resolves for
/// every terminal (`activity.v1`), as Fugue passes it on (each block's `activity`, each tab's
/// `window_activity`, the relayed `block.activity_changed`), and tells the server what only Deck
/// knows (a prompt on its way, a reply shown, an App-Server thread's turn). A host whose server
/// does not publish it keeps Deck's own reading.
@MainActor
final class DeckServerActivityTests: XCTestCase {
    private static let sessionID = "session:acac0000-0000-0000-0000-000000000001"
    private static let features = ["activity.v1", "activity.prompt_sent", "activity.report", "activity.ack", "activity.interrupt"]
    private let local = DeckHostConfig.localMac.id
    private let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

    /// fugue-server's `BlockActivity` JSON.
    private func activity(_ phase: String, rev: Int, sinceAgo seconds: Int64 = 60, turn: Int = 1, seen: Bool = true,
                          working: [String: Any]? = nil, blocked: [String: Any]? = nil,
                          background: [String: Any]? = nil) -> [String: Any] {
        var a: [String: Any] = [
            "v": 1, "rev": rev, "agent": "claude", "phase": phase, "since_ms": nowMs - seconds * 1000,
            "turn": turn, "seen": seen, "source": "native", "confidence": "native",
        ]
        let group = ["blocked": "blocked", "error": "failed", "working": "working", "done": "done"][phase]
        if let group { a["group"] = group }
        if phase == "working" { a["working"] = working ?? ["sub": "turn", "message": ""] }
        if let blocked { a["blocked"] = blocked }
        if let background { a["background"] = background }
        return a
    }

    private func window(_ id: String, _ label: String, record: String?, activity: [String: Any]?) -> MockLocalControlServer.WindowEntry {
        .init(id: "window:\(id)", label: label, blockID: "block:\(id)", programName: "claude", title: "Claude Code", cwd: "/tmp",
              statusState: record, activity: activity)
    }

    private func connectedStore(_ server: MockLocalControlServer, windows: [MockLocalControlServer.WindowEntry],
                                features: [String]? = DeckServerActivityTests.features, screen: String = "❯ \n") async -> DeckStore {
        server.setListedFeatures(features)
        server.seedSession(id: Self.sessionID, label: "Work", windows: windows, captureText: screen)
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

    // MARK: Rows, Activity, strip, composer

    /// Every row's state, since, unseen dot and Activity group are the server's. The records say
    /// otherwise on purpose: Deck's own fold of them would give other answers.
    func testRowsAndActivityFollowTheServer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let bg: [String: Any] = ["phase": "waiting_for_agents", "own_turn_over": true, "agents": 1, "shells": 0, "other": 0,
                                 "tasks": [["id": "a04b8b6ac2e4becff", "kind": "agent", "title": "Explore", "since_ms": nowMs - 30_000]]]
        let store = await connectedStore(server, windows: [
            window("work", "Work", record: "done", activity: activity("working", rev: 4, sinceAgo: 120)),
            window("ask", "Ask", record: "working", activity: activity("blocked", rev: 2, seen: false,
                                                                        blocked: ["kind": "question", "detail": "ask_user_question", "message": ""])),
            window("unseen", "Unseen", record: "working", activity: activity("done", rev: 7, sinceAgo: 300, seen: false)),
            window("seen", "Seen", record: "working", activity: activity("done", rev: 9, sinceAgo: 600, seen: true)),
            window("err", "Err", record: "idle", activity: activity("error", rev: 3, seen: false)),
            window("bg", "Background", record: "idle", activity: activity("working", rev: 5, sinceAgo: 45,
                                                                            working: ["sub": "background_only", "message": ""], background: bg)),
            window("idle", "Idle", record: "done", activity: activity("idle", rev: 1)),
        ])
        defer { store.shutdownAllTransports() }

        XCTAssertEqual(store.threadActivityByKey[key("work")], .working, "the records say done; the server says working")
        XCTAssertEqual(store.threadActivityByKey[key("ask")], .waiting_for_user)
        XCTAssertEqual(store.threadActivityByKey[key("unseen")], .done)
        XCTAssertEqual(store.threadActivityByKey[key("seen")], .done, "a done row stays done once seen (D1)")
        XCTAssertEqual(store.threadActivityByKey[key("err")], .error)
        XCTAssertEqual(store.threadActivityByKey[key("bg")], .working, "background work alone is working (D5)")
        XCTAssertEqual(store.threadActivityByKey[key("idle")], .idle)
        XCTAssertEqual(store.serverActivityByKey.count, 7)

        let since = try XCTUnwrap(store.workingSinceByThread[key("work")])
        XCTAssertEqual(since.timeIntervalSince1970, Double(nowMs - 120_000) / 1000, accuracy: 0.01, "the server's since")
        XCTAssertNil(store.workingSinceByThread[key("unseen")])

        XCTAssertEqual(store.unreadCompletedThreads.intersection([key("work"), key("ask"), key("unseen"), key("seen"), key("err"), key("bg"), key("idle")]),
                       [key("ask"), key("unseen"), key("err")], "the unseen dot is the server's !seen on an attention phase")

        // The row's dots stand for the background work, and what it is (D5).
        let work = try XCTUnwrap(store.backgroundWork(forThreadKey: key("bg"), block: nil))
        XCTAssertEqual(work.phase, .waitingForAgents)
        XCTAssertEqual(work.tasks.map(\.id), ["a04b8b6ac2e4becff"])
        XCTAssertNotNil(work.rowNote)
        XCTAssertNil(store.backgroundWork(forThreadKey: key("work"), block: nil))

        let sections = DeckSidebarView.activitySections(store: store)
        let byGroup = Dictionary(uniqueKeysWithValues: sections.map { ($0.group, $0.rows.map(\.id)) })
        XCTAssertEqual(sections.map(\.group), [.blocked, .failed, .working, .done], "Blocked > Error > Working > Done (D3)")
        XCTAssertEqual(byGroup[.blocked], [key("ask")])
        XCTAssertEqual(byGroup[.failed], [key("err")])
        XCTAssertEqual(byGroup[.working], [key("work"), key("bg")])
        XCTAssertEqual(byGroup[.done], [key("unseen"), key("seen")])
        let seenRow = try XCTUnwrap(sections.last?.rows.first { $0.id == key("seen") })
        XCTAssertEqual(seenRow.since.timeIntervalSince1970, Double(nowMs - 600_000) / 1000, accuracy: 0.01)
        XCTAssertEqual(seenRow.age(now: Date(timeIntervalSince1970: Double(nowMs) / 1000)), "10m")
    }

    /// The conversation's strip and the composer's send-or-stop button read the server: its
    /// background-only work leaves the send button, its own turn shows the stop button, and
    /// compacting and an API retry are said as the server read them.
    func testStripAndComposerFollowTheServer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let bg: [String: Any] = ["phase": "turn_ended", "own_turn_over": true, "agents": 0, "shells": 1, "other": 0,
                                 "tasks": [["id": "bdcloxsg2", "kind": "shell", "title": "sleep 90", "since_ms": nowMs]]]
        let store = await connectedStore(server, windows: [
            window("turn", "Turn", record: "done", activity: activity("working", rev: 1)),
            window("bg", "Bg", record: "working", activity: activity("working", rev: 1, working: ["sub": "background_only", "message": "1 shell still running"], background: bg)),
            window("compact", "Compact", record: "done", activity: activity("working", rev: 1, working: ["sub": "compacting", "message": ""])),
            window("retry", "Retry", record: "done", activity: activity("working", rev: 1, working: ["sub": "api_retry", "retry": ["seconds": 7, "attempt": 3], "message": ""])),
        ])
        defer { store.shutdownAllTransports() }

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:turn")
        XCTAssertEqual(store.activeComposerActivity, .working, "the agent works on its turn: stop")
        XCTAssertFalse(store.isActiveThreadCompacting)

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:bg")
        XCTAssertEqual(store.threadActivityByKey[key("bg")], .working)
        XCTAssertEqual(store.activeComposerActivity, .idle, "only its background work runs: send")
        XCTAssertEqual(store.activeBackgroundWork?.phase, .turnEnded)

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:compact")
        XCTAssertTrue(store.isActiveThreadCompacting)

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:retry")
        XCTAssertEqual(store.activeThreadAPIRetry?.seconds, 7)
        XCTAssertEqual(store.activeThreadAPIRetry?.attempt, 3)
    }

    // MARK: Deck never overrides

    /// The selected tab's screen and log reads (an approval prompt on screen, "esc to interrupt",
    /// working records) no longer write its state: the server's done stands, read after read.
    func testDeckNeverOverridesServerActivity() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let screen = """
        ⏺ Bash(rm -rf build)
        ╭──────────────────────────────────────────╮
        │ Do you want to proceed?                  │
        │ ❯ 1. Yes                                 │
        │   2. No, and tell Claude what to do      │
        ╰──────────────────────────────────────────╯
        ✻ Working… (esc to interrupt)
        """
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "working", activity: activity("done", rev: 3))], screen: screen)
        defer { store.shutdownAllTransports() }
        let k = key("c")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        var seen: [DeckActivityState?] = []
        for _ in 0..<3 {
            await store.refreshActiveBlockDetails(silent: true, background: true)
            seen.append(store.threadActivityByKey[k])
            await store.refreshHostState(id: local)
            seen.append(store.threadActivityByKey[k])
        }
        XCTAssertEqual(seen, Array(repeating: .done, count: 6))
        XCTAssertNotEqual(store.activeTranscript?.activity, .done, "Deck's own reading says otherwise; it is not shown")
        XCTAssertNil(store.workingSinceByThread[k])

        // The same tab from a server without activity: Deck's reading decides, as before.
        let legacy = try MockLocalControlServer()
        defer { legacy.stop() }
        let old = await connectedStore(legacy, windows: [window("c", "Claude", record: "working", activity: nil)], features: nil, screen: screen)
        defer { old.shutdownAllTransports() }
        old.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await old.refreshActiveBlockDetails(silent: true, background: true)
        XCTAssertNotEqual(old.threadActivityByKey[k], .done)
        XCTAssertTrue(old.serverActivityByKey.isEmpty)
    }

    // MARK: Events

    /// Fugue's relay of `block.activity_changed` changes the row at once; a listing already on
    /// its way with an older `rev` does not take it back.
    func testRelayedActivityChangesTheRowAtOnceAndOlderRevsAreDropped() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "done", activity: activity("done", rev: 3))])
        defer { store.shutdownAllTransports() }
        let k = key("c")
        XCTAssertEqual(store.threadActivityByKey[k], .done)
        try await waitUntil("Deck subscribed to Fugue's events") { server.hasEventSubscriber }

        // As Fugue relays it: a block event of its session.
        server.pushEvent(["type": "session_event", "payload": ["session_id": Self.sessionID, "event": [
            "type": "block_event",
            "payload": ["block_id": "block:c", "name": "activity_changed", "payload": [
                "block_id": "block:c", "session_id": Self.sessionID, "window_id": "window:c",
                "activity": activity("working", rev: 5, sinceAgo: 2, turn: 2),
                "window_activity": ["phase": "working", "since_ms": nowMs - 2000, "group": "working", "seen": true, "block_id_of_best": "block:c"],
                "prev": ["phase": "done", "since_ms": nowMs - 60_000, "turn": 1],
            ] as [String: Any]] as [String: Any],
        ] as [String: Any]] as [String: Any]])
        try await waitUntil("the row works") { store.threadActivityByKey[k] == .working }
        XCTAssertEqual(store.serverActivityByKey[k]?.rev, 5)

        // The listing the event woke still has rev 3: dropped.
        await store.refreshHostState(id: local)
        XCTAssertEqual(store.threadActivityByKey[k], .working)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(store.threadActivityByKey[k], .working)

        // A newer one is taken; a flat `activity_changed` line too.
        server.setActivity(windowID: "window:c", activity("done", rev: 6, sinceAgo: 0, turn: 2, seen: false))
        await store.refreshHostState(id: local)
        XCTAssertEqual(store.threadActivityByKey[k], .done)
        XCTAssertTrue(store.unreadCompletedThreads.contains(k))
        server.pushEvent(["type": "activity_changed", "payload": [
            "block_id": "block:c", "activity": activity("done", rev: 7, sinceAgo: 0, turn: 2, seen: true),
        ] as [String: Any]])
        try await waitUntil("seen elsewhere") { !store.unreadCompletedThreads.contains(k) }
        XCTAssertEqual(store.threadActivityByKey[k], .done)
    }

    /// This Mac's terminals from its server, with its features; a remote host's terminal through
    /// the Terminal app's relay as step 7 ships it, with features per block (`server_features`).
    /// The rollup per window, and `block.activity_changed` changing the row at once.
    func testServerListingAndFuguesRelayShape() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let features = ["activity.ack", "activity.agent_hook", "activity.interrupt", "activity.prompt_sent", "activity.report", "activity.restored", "activity.v1"]
        var served = window("c", "Claude", record: "done", activity: activity("done", rev: 3))
        served.serverFeatures = features
        served.windowActivity = ["phase": "done", "since_ms": nowMs - 60_000, "group": "done", "seen": true, "block_id_of_best": "block:c"]
        var fugueRun = window("f", "Fugue's own", record: "done", activity: nil)
        fugueRun.statusSeen = false
        let store = await connectedStore(server, windows: [served, fugueRun], features: nil)
        defer { store.shutdownAllTransports() }

        XCTAssertNotNil(store.serverActivityByKey[key("c")])
        XCTAssertNil(store.serverActivityByKey[key("f")], "a terminal with no activity: Deck's own reading")
        XCTAssertTrue(store.unreadCompletedThreads.contains(key("f")), "its record's seen, as before")
        XCTAssertTrue(store.serverSupports(DeckServerFeature.promptSent, blockID: "block:c"))
        XCTAssertEqual(store.blockTransportByID["block:c"], .fugueServer(hostID: local),
                       "this Mac's terminal comes from its server, not the Terminal app")

        try await waitUntil("Deck subscribed to Fugue's events") { server.hasEventSubscriber }
        server.pushEvent(["type": "session_event", "payload": ["session_id": Self.sessionID, "event": [
            "type": "block_event",
            "payload": ["block_id": "block:c", "creator_name": "Fugue", "name": "activity_changed", "payload": [
                "block_id": "block:9f1c0000-0000-4000-8000-00000000000c", "session_id": "session:9f1c", "window_id": "window:9f1c",
                "activity": activity("working", rev: 4, sinceAgo: 1, turn: 2),
                "window_activity": ["phase": "working", "since_ms": nowMs - 1000, "group": "working", "seen": true,
                                    "block_id_of_best": "block:9f1c0000-0000-4000-8000-00000000000c"],
                "prev": ["phase": "done", "since_ms": nowMs - 60_000, "turn": 1],
            ] as [String: Any]] as [String: Any],
        ] as [String: Any]] as [String: Any]])
        try await waitUntil("the row works") { store.threadActivityByKey[key("c")] == .working }
        XCTAssertEqual(store.serverActivityByKey[key("c")]?.rev, 4)
    }

    // MARK: Sent prompts

    /// A prompt sent from Deck tells the server first (`block.prompt_sent`, before the text is
    /// typed), which holds the tab working; Deck no longer holds it itself.
    func testPromptSentGoesBeforeThePromptInsteadOfDecksHold() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "done", activity: activity("done", rev: 2))])
        defer { store.shutdownAllTransports() }
        let held = activity("working", rev: 3, sinceAgo: 0, turn: 2, working: ["sub": "pending_prompt", "message": ""])
        server.activityReply = { method, block, _ in
            method == "activity" ? ["block_id": block, "activity": held] : nil
        }
        let k = key("c")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshActiveBlockDetails()

        store.setDraftText("把测试跑一遍", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil("the prompt is typed") {
            server.recordedOps.contains { ($0["op"] as? String) == "send" && (($0["text"] as? String) ?? "").contains("把测试跑一遍") }
        }
        let ops = server.recordedOps
        let hint = try XCTUnwrap(ops.firstIndex { (($0["args"] as? [String: Any])?["method"] as? String) == "prompt_sent" })
        let typed = try XCTUnwrap(ops.firstIndex { ($0["op"] as? String) == "send" && (($0["text"] as? String) ?? "").contains("把测试跑一遍") })
        XCTAssertLessThan(hint, typed, "the server hears of the prompt before the agent gets it")
        let call = try XCTUnwrap(server.activityCalls().first { $0.method == "prompt_sent" })
        XCTAssertEqual(call.block, "block:c")
        XCTAssertEqual(call.args["text"] as? String, "把测试跑一遍")
        XCTAssertEqual(call.args["client"] as? String, "deck")
        XCTAssertFalse((call.args["prompt_id"] as? String ?? "").isEmpty)

        XCTAssertNil(store.sentPromptsAwaitingStart[k], "no hold of Deck's own")
        XCTAssertEqual(store.threadActivityByKey[k], .working)
        XCTAssertEqual(store.serverActivityByKey[k]?.working?.sub, .pending_prompt)
        // The agent was idle when the prompt was sent: it is not "排队中", though the server
        // holds the tab working for it by the time the bubble is noted (2026-12-13: it was).
        let sent = try XCTUnwrap(store.pendingPromptsByThread[k]?.first)
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(sent.id), "sent to an idle agent")
        // Nor later while the server only holds the tab for it.
        let savedWait = DeckStore.queuedAfterAllWait
        DeckStore.queuedAfterAllWait = 0
        defer { DeckStore.queuedAfterAllWait = savedWait }
        let shown = try XCTUnwrap(store.activeTranscript)
        store.pruneDeliveredPrompts(threadKey: k, transcript: shown)
        XCTAssertEqual(store.pendingPromptsByThread[k]?.map(\.id), [sent.id], "the hold is not the agent's own step")
        // A listing from before the prompt (rev 2, done) does not end it.
        await store.refreshHostState(id: local)
        XCTAssertEqual(store.threadActivityByKey[k], .working)
    }

    /// The agent looked idle when Deck sent the prompt but was in a turn after all (one started
    /// in the terminal): the prompt sits in the agent's own queue, and its bubble says "排队中"
    /// once the agent's own work shows with the prompt still out of its log, not before.
    func testAPromptThatWaitsAfterAllSaysSo() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "done", activity: activity("done", rev: 2))])
        defer { store.shutdownAllTransports() }
        let k = key("c")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshActiveBlockDetails()
        let shown = try XCTUnwrap(store.activeTranscript)
        let savedWait = DeckStore.queuedAfterAllWait
        defer { DeckStore.queuedAfterAllWait = savedWait }

        let sent = try XCTUnwrap(store.notePendingPrompt("继续", threadKey: k, transcript: shown, agentBusy: false))
        XCTAssertFalse(DeckPendingPrompt.isQueuedTurnID(sent))
        let own = try XCTUnwrap(DeckServerActivity.parse(activity("working", rev: 4, sinceAgo: 0, turn: 3)))
        store.applyActivityChanges([DeckActivityChange(blockID: "block:c", activity: own)])
        XCTAssertEqual(store.serverActivityByKey[k]?.working?.sub, .turn)

        DeckStore.queuedAfterAllWait = 60
        store.pruneDeliveredPrompts(threadKey: k, transcript: shown)
        XCTAssertEqual(store.pendingPromptsByThread[k]?.map(\.id), [sent], "an agent that takes a prompt logs it within moments: not yet")

        DeckStore.queuedAfterAllWait = 0
        store.pruneDeliveredPrompts(threadKey: k, transcript: shown)
        let waiting = try XCTUnwrap(store.pendingPromptsByThread[k])
        XCTAssertEqual(waiting.map(\.text), ["继续"], "the same one bubble")
        XCTAssertTrue(DeckPendingPrompt.isQueuedTurnID(waiting[0].id), "behind the agent's step after all: 排队中")
        let queuedID = waiting[0].id
        store.pruneDeliveredPrompts(threadKey: k, transcript: shown)
        XCTAssertEqual(store.pendingPromptsByThread[k]?.map(\.id), [queuedID], "marked once")
    }

    /// A Fugue that does not forward `prompt_sent`: Deck holds the tab working itself, as before.
    func testAPromptTheServerCannotHoldKeepsDecksOwnHold() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setForwardsActivityMethods(false)
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "done", activity: activity("done", rev: 2))])
        defer { store.shutdownAllTransports() }
        let k = key("c")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshActiveBlockDetails()
        store.setDraftText("再试一次", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil("the prompt is typed") {
            server.recordedOps.contains { ($0["op"] as? String) == "send" && (($0["text"] as? String) ?? "").contains("再试一次") }
        }
        XCTAssertNotNil(store.sentPromptsAwaitingStart[k])
        await store.refreshHostState(id: local)
        XCTAssertEqual(store.threadActivityByKey[k], .working, "held by Deck until the agent takes it")
    }

    // MARK: Seen

    /// Deck showing a tab while in front marks its reply seen on the server (`block.mark_seen`),
    /// once per turn and phase; not while Deck is behind.
    func testShowingATabMarksItsReplySeenOnTheServer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            window("c", "Claude", record: "done", activity: activity("done", rev: 2, turn: 4, seen: false)),
            window("o", "Other", record: "idle", activity: activity("idle", rev: 1)),
        ])
        defer { store.shutdownAllTransports() }
        func seenCalls() -> [String] { server.activityCalls().filter { $0.method == "mark_seen" }.map(\.block) }

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshHostState(id: local)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(seenCalls(), [], "Deck is behind: nobody looks")

        store.deckIsInFront = { true }
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:o")
        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        try await waitUntil("marked seen") { seenCalls() == ["block:c"] }
        await store.refreshHostState(id: local)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(seenCalls(), ["block:c"], "once for this turn's done")

        // The next turn's done, on screen: seen again.
        server.setActivity(windowID: "window:c", activity("done", rev: 5, turn: 5, seen: false))
        await store.refreshHostState(id: local)
        try await waitUntil("the next turn marked seen") { seenCalls() == ["block:c", "block:c"] }
    }

    // MARK: App-Server threads

    /// An App-Server thread linked to a terminal tab reports its turns to the tab's server, and
    /// renews the report while connected; a thread with no tab stays Deck's own (D8).
    func testLinkedAppServerThreadsReportTheirActivityWithLeases() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            .init(id: "window:cx", label: "Codex", blockID: "block:cx", programName: "codex", title: "codex", cwd: "/tmp",
                  statusState: "idle", activity: activity("idle", rev: 1)),
        ])
        defer { store.shutdownAllTransports() }
        let linked = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "thr-1")
        let unlinked = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "thr-2")
        store.linkedTerminalByAppServerKey[linked] = DeckTerminalLink(
            socketPath: server.socketPath, appPID: getpid(), sessionID: Self.sessionID, windowID: "window:cx", blockID: "block:cx")
        store.appServerReportRenewal = 0.25
        store.appServerReportLiveOverride = { $0 == linked }
        func reports() -> [[String: Any]] { server.activityCalls().filter { $0.method == "report_activity" }.map(\.args) }

        store.activeTurnIDByThread[linked] = "turn-1"
        store.threadActivityByKey[linked] = .working
        store.threadActivityByKey[unlinked] = .working
        try await waitUntil("reported") { !reports().isEmpty }
        let first = try XCTUnwrap(reports().first)
        XCTAssertEqual(first["source"] as? String, "app_server")
        XCTAssertEqual(first["provider"] as? String, "codex")
        XCTAssertEqual(first["thread_id"] as? String, "thr-1")
        XCTAssertEqual(first["turn_id"] as? String, "turn-1")
        XCTAssertEqual(first["phase"] as? String, "working")
        XCTAssertEqual(first["lease_ms"] as? Int, 30_000)
        XCTAssertTrue(server.activityCalls().filter { $0.method == "report_activity" }.allSatisfy { $0.block == "block:cx" },
                      "only the linked thread, for its tab")

        // The lease is renewed while its App-Server is connected.
        try await waitUntil("renewed twice", timeout: 3) { reports().count >= 3 }

        // An approval it waits on: blocked.
        store.threadActivityByKey[linked] = .waiting_for_user
        try await waitUntil("blocked reported") { (reports().last?["phase"] as? String) == "blocked" }
        XCTAssertEqual(reports().last?["blocked_kind"] as? String, "approval")
        store.threadActivityByKey[linked] = .done
        try await waitUntil("done reported") { (reports().last?["phase"] as? String) == "done" }

        // Its App-Server gone: no more renewals (the server's lease lapses).
        store.appServerReportLiveOverride = { _ in false }
        try await Task.sleep(nanoseconds: 400_000_000)
        let settled = reports().count
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(reports().count, settled)
    }

    /// Fugue's tab whose server takes no reports (no `activity.report`): nothing is sent.
    func testAServerWithoutReportsGetsNone() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            .init(id: "window:cx", label: "Codex", blockID: "block:cx", programName: "codex", title: "codex", cwd: "/tmp",
                  statusState: "idle", activity: activity("idle", rev: 1)),
        ], features: ["activity.v1"])
        defer { store.shutdownAllTransports() }
        let linked = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "thr-1")
        store.linkedTerminalByAppServerKey[linked] = DeckTerminalLink(
            socketPath: server.socketPath, appPID: getpid(), sessionID: Self.sessionID, windowID: "window:cx", blockID: "block:cx")
        store.threadActivityByKey[linked] = .working
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(server.activityCalls().filter { $0.method == "report_activity" }.isEmpty)
    }

    // MARK: Legacy

    /// A host whose server publishes no activity (a Fugue that lists no `features`, an old
    /// DevBox server): Deck's own reading, its unread rule and its own sent-prompt hold, as before.
    func testAHostWithoutActivityKeepsDecksOwnReading() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [
            window("c", "Claude", record: "done", activity: nil),
            .init(id: "window:w", label: "W", blockID: "block:w", programName: "claude", title: "Claude Code", cwd: "/tmp",
                  statusState: "done", statusSeen: false),
        ], features: nil)
        defer { store.shutdownAllTransports() }
        XCTAssertTrue(store.serverActivityByKey.isEmpty)
        XCTAssertEqual(store.threadActivityByKey[key("c")], .done)
        XCTAssertTrue(store.unreadCompletedThreads.contains(key("w")), "the record's seen, as before")

        store.selectThread(hostID: local, sessionID: Self.sessionID, windowID: "window:c")
        await store.refreshActiveBlockDetails()
        store.setDraftText("继续", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil("the prompt is typed") {
            server.recordedOps.contains { ($0["op"] as? String) == "send" && (($0["text"] as? String) ?? "").contains("继续") }
        }
        XCTAssertTrue(server.activityCalls().filter { $0.method == "prompt_sent" }.isEmpty, "no server to tell")
        XCTAssertNotNil(store.sentPromptsAwaitingStart[key("c")], "Deck's own hold")
    }

    /// Features that leave `activity.v1` out (a server Fugue names as older) keep the legacy
    /// path even for a block that carries an `activity`.
    func testFeaturesWithoutActivityKeepTheLegacyPath() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connectedStore(server, windows: [window("c", "Claude", record: "done", activity: activity("working", rev: 1))],
                                         features: ["something.else"])
        defer { store.shutdownAllTransports() }
        XCTAssertTrue(store.serverActivityByKey.isEmpty)
        XCTAssertEqual(store.threadActivityByKey[key("c")], .done, "the records, as before")
    }

    // MARK: Decoding

    /// Unknown values read as the protocol says: an unknown phase as idle, an unknown working
    /// sub as the agent's own turn, an unknown blocked kind kept as a generic wait.
    func testDecodingIsForgiving() throws {
        let a = try XCTUnwrap(DeckServerActivity.parse([
            "v": 2, "rev": 9, "phase": "pondering", "since_ms": 5, "turn": 1, "seen": false, "source": "x", "confidence": "y",
            "future_field": ["a": 1],
        ]))
        XCTAssertEqual(a.phase, .idle)
        XCTAssertFalse(a.isUnread)
        let w = try XCTUnwrap(DeckServerActivity.parse(["rev": 1, "phase": "working", "since_ms": 5, "turn": 1, "seen": true,
                                                        "working": ["sub": "dreaming"], "source": "", "confidence": ""]))
        XCTAssertEqual(w.working?.sub, .turn)
        let b = try XCTUnwrap(DeckServerActivity.parse(["rev": 1, "phase": "blocked", "since_ms": 5, "turn": 1, "seen": false,
                                                        "blocked": ["kind": "telepathy"], "source": "", "confidence": ""]))
        XCTAssertEqual(b.deckState, .waiting_for_user)
        XCTAssertEqual(b.activityGroup, .blocked)
        XCTAssertTrue(b.isUnread)
        XCTAssertNil(DeckServerActivity.parse(["rev": 1]), "no phase: not an activity")
        XCTAssertNil(DeckServerActivity.parse(NSNull()))
    }
}
