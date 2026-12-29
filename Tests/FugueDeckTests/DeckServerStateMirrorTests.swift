import Foundation
import XCTest
@testable import FugueDeck

/// Deck keeps each host's `server.state` and applies the server's events to it
/// (`DeckServerStateMirror`) instead of taking the whole state after every event. What it keeps
/// must be what a new `server.state` lists.
@MainActor
final class DeckServerStateMirrorTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    // MARK: Applying events

    private func block(_ id: String, window: String, title: String = "zsh") -> DeckBlockSnapshot {
        DeckBlockSnapshot(block_id: id, window_id: window, session_id: "s1", title: title, label: nil, program_name: "zsh",
                          cwd: "/tmp", cols: 80, rows: 24, pid: 10, foreground_group: 10, starting: false, exited: nil,
                          output_seq: 1, statuses: [:])
    }

    private func listing() -> [DeckSessionSnapshot] {
        [DeckSessionSnapshot(session_id: "s1", label: "one", cwd: "/tmp", active_window_id: "w1", revision: 1, windows: [
            DeckWindowSnapshot(window_id: "w1", session_id: "s1", label: "first", focused_block_id: "b1", blocks: [block("b1", window: "w1")]),
            DeckWindowSnapshot(window_id: "w2", session_id: "s1", label: "second", focused_block_id: "b2",
                               blocks: [block("b2", window: "w2"), block("b3", window: "w2")]),
        ], host_id: nil, host_name: nil)]
    }

    private func event(_ name: String, seq: UInt64?, session: String? = "s1", window: String? = nil, block: String? = nil,
                       payload: String = "{}") -> DeckServerEventFrame {
        var fields: [String] = ["\"event\":\"\(name)\""]
        if let seq { fields.append("\"seq\":\(seq)") }
        if let session { fields.append("\"session_id\":\"\(session)\"") }
        if let window { fields.append("\"window_id\":\"\(window)\"") }
        if let block { fields.append("\"block_id\":\"\(block)\"") }
        fields.append("\"payload\":\(payload)")
        return DeckServerEventFrame.parse(Data(("{" + fields.joined(separator: ",") + "}").utf8))!
    }

    func testEventFramesAreReadWithoutTheirPayloadParsed() {
        let frame = Data(#"{"seq":17,"event":"window.label_changed","session_id":"s1","window_id":"w\"2","payload":{"label":"x \"y\""}}"#.utf8)
        let event = DeckServerEventFrame.parse(frame)
        XCTAssertEqual(event?.name, "window.label_changed")
        XCTAssertEqual(event?.seq, 17)
        XCTAssertEqual(event?.sessionID, "s1")
        XCTAssertEqual(event?.windowID, "w\"2")
        XCTAssertNil(event?.blockID)
        XCTAssertEqual(event.map { String(decoding: $0.payload, as: UTF8.self) }, #"{"label":"x \"y\""}"#)
        // A scalar or missing payload reads as `{}`; a frame without a name is not an event.
        XCTAssertEqual(DeckServerEventFrame.parse(Data(#"{"event":"a","payload":null}"#.utf8)).map { String(decoding: $0.payload, as: UTF8.self) }, "{}")
        XCTAssertNil(DeckServerEventFrame.parse(Data(#"{"seq":1,"payload":{}}"#.utf8)))
        XCTAssertNil(DeckServerEventFrame.parse(Data("not json".utf8)))
    }

    func testEachEventChangesOnlyWhatItCarries() {
        var listed = listing()
        let meta = #"{"block_id":"b2","title":"claude","label":null,"program_name":"2.1.345","cwd":"/repo","pid":42,"foreground_group":43,"exited":null,"statuses":{},"agent":"claude","agent_title":"Fix the build"}"#
        XCTAssertEqual(DeckServerStateMirror.apply(event("block.meta_changed", seq: 1, window: "w2", block: "b2", payload: meta), to: &listed), .changed)
        var expected = listing()
        expected[0].windows[1].blocks[0].title = "claude"
        expected[0].windows[1].blocks[0].program_name = "2.1.345"
        expected[0].windows[1].blocks[0].cwd = "/repo"
        expected[0].windows[1].blocks[0].pid = 42
        expected[0].windows[1].blocks[0].foreground_group = 43
        expected[0].windows[1].blocks[0].agent = "claude"
        expected[0].windows[1].blocks[0].agent_title = "Fix the build"
        XCTAssertEqual(listed, expected)
        // The same metadata again changes nothing.
        XCTAssertEqual(DeckServerStateMirror.apply(event("block.meta_changed", seq: 2, window: "w2", block: "b2", payload: meta), to: &listed), .unchanged)

        XCTAssertEqual(DeckServerStateMirror.apply(event("window.label_changed", seq: 3, window: "w1", payload: #"{"label":"  renamed "}"#), to: &listed), .changed)
        expected[0].windows[0].label = "renamed"
        XCTAssertEqual(DeckServerStateMirror.apply(event("session.label_changed", seq: 4, payload: #"{"label":"project"}"#), to: &listed), .changed)
        expected[0].label = "project"
        XCTAssertEqual(DeckServerStateMirror.apply(event("window.muted_changed", seq: 5, window: "w2", payload: #"{"window_id":"w2","muted":true}"#), to: &listed), .changed)
        expected[0].windows[1].muted = true
        XCTAssertEqual(DeckServerStateMirror.apply(event("block.focused", seq: 6, window: "w2", block: "b3"), to: &listed), .changed)
        expected[0].windows[1].focused_block_id = "b3"
        expected[0].active_window_id = "w2"
        XCTAssertEqual(DeckServerStateMirror.apply(event("window.focused", seq: 7, window: "w1"), to: &listed), .changed)
        expected[0].active_window_id = "w1"
        XCTAssertEqual(listed, expected)

        let activity = #"{"block_id":"b3","session_id":"s1","window_id":"w2","activity":{"phase":"working","since_ms":5,"seen":true},"window_activity":{"phase":"working","since_ms":5,"seen":true,"block_id_of_best":"b3"},"prev":null,"todos_changed":false}"#
        XCTAssertEqual(DeckServerStateMirror.apply(event("block.activity_changed", seq: 8, window: "w2", block: "b3", payload: activity), to: &listed), .changed)
        XCTAssertEqual(listed[0].windows[1].blocks[1].activity?.phase, .working)
        XCTAssertEqual(listed[0].windows[1].activity?.block_id_of_best, "b3")
        XCTAssertEqual(listed[0].windows[1].blocks[0], expected[0].windows[1].blocks[0], "another terminal of the tab is left as it was")

        for name in ["terminal.bell", "terminal.progress_report", "terminal.child_exited", "settings.changed", "ui.reveal"] {
            XCTAssertEqual(DeckServerStateMirror.apply(event(name, seq: 9, window: "w1", block: "b1"), to: &listed), .unchanged, name)
        }
        for name in ["window.created", "window.closed", "block.created", "block.closed", "session.created", "session.closed",
                     "window.reordered", "session.reordered", "window.layout_changed", "some.future_event"] {
            var copy = listed
            XCTAssertEqual(DeckServerStateMirror.apply(event(name, seq: 9, window: "w1", block: "b1"), to: &copy), .needsFullState, name)
        }
        // A terminal or tab the kept state does not list: take it whole.
        XCTAssertEqual(DeckServerStateMirror.apply(event("block.meta_changed", seq: 10, block: "b9", payload: meta.replacingOccurrences(of: "b2", with: "b9")), to: &listed), .needsFullState)
        XCTAssertEqual(DeckServerStateMirror.apply(event("window.label_changed", seq: 10, window: "w9", payload: #"{"label":"x"}"#), to: &listed), .needsFullState)
    }

    func testAMissedEventOrAServerWithoutACounterDropsTheKeptState() {
        var mirror = DeckServerStateMirror()
        mirror.beginFetch()
        XCTAssertEqual(mirror.finishFetch(listing()), listing())
        XCTAssertEqual(mirror.current(), listing())
        XCTAssertFalse(mirror.receive(event("terminal.bell", seq: 1)))
        XCTAssertTrue(mirror.receive(event("window.label_changed", seq: 2, window: "w1", payload: #"{"label":"a"}"#)))
        XCTAssertEqual(mirror.current()?[0].windows[0].label, "a")
        // Event 3 never came.
        XCTAssertTrue(mirror.receive(event("terminal.bell", seq: 4)))
        XCTAssertNil(mirror.current())

        mirror.beginFetch()
        _ = mirror.finishFetch(listing())
        XCTAssertNotNil(mirror.current())
        XCTAssertTrue(mirror.receive(event("window.label_changed", seq: nil, window: "w1", payload: #"{"label":"a"}"#)))
        XCTAssertNil(mirror.current(), "without a counter a missed event cannot be told")

        // Too old to stand for the server's state.
        mirror.beginFetch()
        _ = mirror.finishFetch(listing(), at: Date().addingTimeInterval(-DeckServerStateMirror.maxAge - 1))
        XCTAssertNil(mirror.current())
    }

    func testEventsHeardWhileTheStateIsTakenApplyOnTopOfIt() {
        var mirror = DeckServerStateMirror()
        mirror.beginFetch()
        XCTAssertTrue(mirror.receive(event("window.label_changed", seq: 1, window: "w2", payload: #"{"label":"later"}"#)))
        let taken = mirror.finishFetch(listing())
        XCTAssertEqual(taken?[0].windows[1].label, "later")
        XCTAssertEqual(mirror.current()?[0].windows[1].label, "later")

        // One that cannot be applied: the state taken is returned, but not kept.
        mirror.beginFetch()
        XCTAssertTrue(mirror.receive(event("window.created", seq: 2, window: "w3")))
        XCTAssertNotNil(mirror.finishFetch(listing()))
        XCTAssertNil(mirror.current())
    }

    // MARK: Against a real server

    /// Prints its input back; "S…" sets the title, "R<state>" reports a status as an agent does.
    private static let script =
        "$| = 1; while (my $l = <STDIN>) { $l =~ s/[\\r\\n]//g; print \"\\e]2;$l\\a\" if $l =~ /^S/; " +
        "print \"\\e]7501;state=$1:app=claude-code\\a\" if $l =~ /^R(\\w+)/; print \"got-$l\\r\\n\"; }"

    /// What the mirror keeps and a new `server.state` must agree on: what Deck reads. The
    /// terminal's size, whether it is starting, its output counter and the session's revision
    /// change without an event and Deck reads none of them.
    private func comparable(_ sessions: [DeckSessionSnapshot]) -> [DeckSessionSnapshot] {
        sessions.map { session in
            var s = session
            s.revision = 0
            s.windows = s.windows.map { window in
                var w = window
                w.blocks = w.blocks.map { block in
                    var b = block
                    b.cols = 0; b.rows = 0; b.starting = false; b.output_seq = 0
                    return b
                }
                return w
            }
            return s
        }
    }

    /// Random changes of every kind against a scratch server; after each burst the kept state
    /// equals a new `server.state`, and it was taken whole only after the changes that need it.
    func testTheKeptStateEqualsTheServersAfterRandomChanges() async throws {
        let server = try Server.startServer()
        defer { server.stop() }
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let actor = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await actor.connect()
        defer { actor.disconnect() }
        let watcher = try await Server.connectedClient(server)  // over the WebSocket, as a remote host
        defer { watcher.disconnect() }
        let local = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await local.connect()
        defer { local.disconnect() }

        var sessionIDs: [String] = []
        for s in 0..<3 {
            sessionIDs.append(try await actor.createSession(label: "p\(s)", cwd: server.dir, command: Server.rawInput(["/usr/bin/perl", "-e", Self.script])).sessionID)
        }
        for t in 0..<6 {
            _ = try await actor.newWindow(sessionID: sessionIDs[t % 3], cwd: server.dir, label: "t\(t)", command: Server.rawInput(["/usr/bin/perl", "-e", Self.script]))
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = try await local.currentSessions()
        _ = try await watcher.currentSessions()

        var rng = SystemRandomNumberGenerator()
        var structural = 0
        var retried = 0
        let steps = Int(ProcessInfo.processInfo.environment["FUGUE_DECK_MIRROR_STEPS"] ?? "") ?? 60
        for step in 0..<steps {
            let state = try await actor.fetchState()
            let windows = state.sessions.flatMap(\.windows)
            let blocks = windows.flatMap(\.blocks)
            guard let window = windows.randomElement(using: &rng), let block = blocks.randomElement(using: &rng) else { continue }
            switch Int.random(in: 0..<12, using: &rng) {
            case 0: try await actor.renameWindow(windowID: window.window_id, label: "w-\(step)")
            case 1: try await actor.renameSession(sessionID: window.session_id, label: " s-\(step) ")
            case 2: try await actor.setWindowMuted(windowID: window.window_id, muted: !(window.muted ?? false))
            case 3: try await actor.writeBlock(blockID: block.block_id, text: "S-title-\(step)\r")
            case 4: try await actor.writeBlock(blockID: block.block_id, text: "R\(["working", "done", "idle", "blocked"].randomElement(using: &rng)!)\r")
            case 5: _ = try await actor.rpcRaw(method: "window.focus", params: ["window_id": window.window_id])
            case 6: _ = try await actor.rpcRaw(method: "block.focus", params: ["block_id": block.block_id])
            case 7: _ = try await actor.rpcRaw(method: "block.rename", params: ["block_id": block.block_id, "label": step % 2 == 0 ? "pane-\(step)" : ""])
            case 8: try await actor.markBlockSeen(blockID: block.block_id)
            case 9:
                structural += 1
                _ = try await actor.newWindow(sessionID: window.session_id, cwd: server.dir, label: "n\(step)", command: Server.rawInput(["/usr/bin/perl", "-e", Self.script]))
            case 10:
                structural += 1
                _ = try await actor.splitBlock(anchorBlockID: block.block_id, cwd: server.dir, command: Server.rawInput(["/usr/bin/perl", "-e", Self.script]))
            default:
                if windows.count > 4 {
                    structural += 1
                    try await actor.closeWindow(windowID: window.window_id)
                }
            }
            // Let the events arrive and the server's 500 ms activity poll settle.
            try await Task.sleep(nanoseconds: UInt64.random(in: 50_000_000..<700_000_000, using: &rng))
            if step % 5 == 4 {
                try await Task.sleep(nanoseconds: 900_000_000)
                let truth = comparable(try await actor.fetchState().sessions)
                for (name, client) in [("local socket", local), ("WebSocket", watcher)] {
                    let kept = comparable(try await client.currentSessions())
                    if kept != truth {
                        retried += 1
                        // A change still on its way: once more, after it came.
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        let again = comparable(try await actor.fetchState().sessions)
                        let keptAgain = comparable(try await client.currentSessions())
                        XCTAssertEqual(keptAgain, again, "\(name), step \(step)")
                    }
                }
            }
        }
        // Whole states were taken for the connect and after structural changes, not per event.
        for (name, client) in [("local socket", local), ("WebSocket", watcher)] {
            print("[deck-mirror] \(name): \(client.fullStateFetches) whole states for \(steps) changes, \(structural) structural, \(retried) checks retried")
            XCTAssertLessThanOrEqual(client.fullStateFetches, 1 + structural + steps / 5, name)
        }
    }
}
