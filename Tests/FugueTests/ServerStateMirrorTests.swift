import Foundation
import FugueRPCWire
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Terminal app keeps its server's state from the server's events (`FugueServerStateMirror`
/// over `ServerSessionSnapshotDTO`): what it keeps must be what a new `session.view` lists, a
/// session an event changed the structure of is taken again, and nothing else is.
final class ServerStateMirrorTests: XCTestCase {
    private typealias Mirror = FugueServerStateMirror<ServerSessionSnapshotDTO>

    // MARK: Applying events

    private func block(_ id: String, window: String, session: String) -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(block_id: id, window_id: window, session_id: session, title: "zsh", label: nil, program_name: "zsh",
                               cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 10, foreground_group: 10,
                               starting: false, exited: nil, output_seq: 1, statuses: [:])
    }

    private func session(_ id: String, windows: [String]) -> ServerSessionSnapshotDTO {
        ServerSessionSnapshotDTO(session_id: id, label: id, cwd: "/tmp", active_window_id: windows.first, revision: 1, windows: windows.map { w in
            ServerWindowSnapshotDTO(window_id: w, session_id: id, label: w, focused_block_id: "b-" + w, layout: .terminal(blockID: "b-" + w),
                                    floating: [], zoomed_block_id: nil, blocks: [block("b-" + w, window: w, session: id)])
        })
    }

    private func event(_ name: String, seq: UInt64?, session: String? = "s1", window: String? = nil, block: String? = nil,
                       payload: String = "{}") -> FugueServerEventFrame {
        var fields: [String] = ["\"event\":\"\(name)\""]
        if let seq { fields.append("\"seq\":\(seq)") }
        if let session { fields.append("\"session_id\":\"\(session)\"") }
        if let window { fields.append("\"window_id\":\"\(window)\"") }
        if let block { fields.append("\"block_id\":\"\(block)\"") }
        fields.append("\"payload\":\(payload)")
        return FugueServerEventFrame.parse(Data(("{" + fields.joined(separator: ",") + "}").utf8))!
    }

    func testAStructuralEventMakesOnlyItsSessionBeTakenAgain() {
        var mirror = Mirror()
        let listed = [session("s1", windows: ["w1", "w2"]), session("s2", windows: ["w3"])]
        mirror.beginFetch()
        XCTAssertEqual(mirror.finishFetch(listed), listed)
        XCTAssertEqual(mirror.current(), listed)

        // A label is applied: both sessions stand.
        XCTAssertTrue(mirror.receive(event("window.label_changed", seq: 1, window: "w2", payload: #"{"label":" two "}"#)))
        XCTAssertEqual(mirror.session("s1")?.windows[1].label, "two")
        let meta = #"{"block_id":"b-w3","title":"claude","label":null,"program_name":"2.1","cwd":"/r","pid":4,"foreground_group":5,"exited":null,"statuses":{},"agent":"claude","agent_title":"Fix it"}"#
        XCTAssertTrue(mirror.receive(event("block.meta_changed", seq: 2, session: "s2", window: "w3", block: "b-w3", payload: meta)))
        XCTAssertEqual(mirror.session("s2")?.windows[0].blocks[0].agent_title, "Fix it")
        XCTAssertFalse(mirror.receive(event("block.meta_changed", seq: 3, session: "s2", window: "w3", block: "b-w3", payload: meta)),
                       "the same metadata again changes nothing")

        // A new tab in s1: s1 is taken again, s2 still stands; no whole state.
        XCTAssertTrue(mirror.receive(event("window.created", seq: 4, window: "w4", block: "b-w4")))
        XCTAssertNil(mirror.session("s1"))
        XCTAssertNotNil(mirror.session("s2"))
        XCTAssertNil(mirror.current())
        // Events about s1 heard while it is taken apply on top of it.
        mirror.beginSessionFetch("s1")
        XCTAssertTrue(mirror.receive(event("window.focused", seq: 5, window: "w2")))
        let taken = mirror.finishSessionFetch("s1", session("s1", windows: ["w1", "w2", "w4"]))
        XCTAssertEqual(taken?.active_window_id, "w2")
        XCTAssertEqual(mirror.session("s1"), taken)
        XCTAssertNotNil(mirror.current(), "every session stands again and none came or went")

        // A session created: each kept session stands, the list is no longer whole.
        XCTAssertTrue(mirror.receive(event("session.created", seq: 6, session: "s3")))
        XCTAssertNil(mirror.current())
        XCTAssertNotNil(mirror.session("s1"))
        XCTAssertNil(mirror.session("s3"))
        mirror.beginSessionFetch("s3")
        XCTAssertNotNil(mirror.finishSessionFetch("s3", session("s3", windows: ["w5"])))
        XCTAssertNotNil(mirror.session("s3"))
        XCTAssertNil(mirror.current())

        // A structural event during a session's fetch: the session taken is not kept.
        XCTAssertTrue(mirror.receive(event("block.closed", seq: 7, session: "s2", window: "w3", block: "b-w3")))
        mirror.beginSessionFetch("s2")
        XCTAssertTrue(mirror.receive(event("window.created", seq: 8, session: "s2", window: "w6")))
        XCTAssertNotNil(mirror.finishSessionFetch("s2", session("s2", windows: ["w3"])))
        XCTAssertNil(mirror.session("s2"))

        // An unknown event, a gap, an event without a counter: nothing kept stands.
        XCTAssertTrue(mirror.receive(event("some.future_event", seq: 9)))
        XCTAssertNil(mirror.session("s1"))
        mirror.beginFetch()
        _ = mirror.finishFetch(listed)
        XCTAssertTrue(mirror.receive(event("terminal.bell", seq: 11)))
        XCTAssertNil(mirror.session("s1"), "event 10 never came")
        mirror.beginFetch()
        _ = mirror.finishFetch(listed)
        XCTAssertTrue(mirror.receive(event("window.focused", seq: nil, window: "w2")))
        XCTAssertNil(mirror.session("s1"))
        // A Feishu inbound frame carries no counter and changes nothing.
        mirror.beginFetch()
        _ = mirror.finishFetch(listed)
        XCTAssertFalse(mirror.receive(FugueServerEventFrame(name: "feishu.inbound")))
        XCTAssertNotNil(mirror.session("s1"))
        // Too old.
        mirror.beginFetch()
        _ = mirror.finishFetch(listed, at: Date().addingTimeInterval(-Mirror.maxAge - 1))
        XCTAssertNil(mirror.session("s1"))
        XCTAssertNil(mirror.current())
    }

    /// Random event sequences, fetches of sessions and of the whole state in between: a mirror
    /// that defers terminal changes gives what one that applies each event at once gives, and both
    /// give the reference state for every session they keep.
    func testDeferringTerminalChangesGivesWhatApplyingThemAtOnceGives() throws {
        var r = ServerDTODecodingTests.Rand(state: 0xD1FF)
        var truth = [session("s1", windows: ["w1", "w2", "w3"]), session("s2", windows: ["w4", "w5"]), session("s3", windows: ["w6"])]
        var eager = Mirror()
        var deferring = Mirror(defersTerminalChanges: true)
        for mirror in [0, 1] {
            if mirror == 0 { eager.beginFetch(); _ = eager.finishFetch(truth) } else { deferring.beginFetch(); _ = deferring.finishFetch(truth) }
        }
        var seq: UInt64 = 0
        var nextWindow = 7
        var reads = 0, kept = 0
        // A session being taken: the snapshot the server answers with, events heard since.
        var inFlight: (id: String, snapshot: ServerSessionSnapshotDTO)?
        func send(_ frame: FugueServerEventFrame) {
            _ = eager.receive(frame)
            _ = deferring.receive(frame)
        }
        func randomEvent() -> FugueServerEventFrame {
            seq += 1
            let s = r.int(truth.count)
            let w = r.int(truth[s].windows.count)
            let sid = truth[s].session_id, window = truth[s].windows[w], block = window.blocks[0]
            switch r.int(9) {
            case 0, 1:
                let statuses: [String: Any] = r.chance(0.5) ? [:] : ["": ServerDTODecodingTests.status(&r, rate: 0)]
                var meta = ServerDTODecodingTests.meta(&r, rate: 0)
                meta["block_id"] = block.block_id
                meta["statuses"] = statuses
                meta.removeValue(forKey: "pty_size")
                let frame = FugueServerEventFrame(name: "block.meta_changed", seq: seq, sessionID: sid, windowID: window.window_id,
                                                  blockID: block.block_id, payload: ServerDTODecodingTests.data(meta))
                _ = Mirror.apply(frame, to: &truth)
                return frame
            case 2, 3:
                let payload: [String: Any] = [
                    "block_id": block.block_id, "session_id": sid, "window_id": window.window_id,
                    "activity": ServerDTODecodingTests.activity(&r, rate: 0), "window_activity": ServerDTODecodingTests.windowActivity(&r, rate: 0),
                    "prev": ["phase": "idle", "since_ms": 1, "turn": 0],
                ]
                let frame = FugueServerEventFrame(name: "block.activity_changed", seq: seq, sessionID: sid, windowID: window.window_id,
                                                  blockID: block.block_id, payload: ServerDTODecodingTests.data(payload))
                _ = Mirror.apply(frame, to: &truth)
                return frame
            case 4:
                let frame = FugueServerEventFrame(name: "window.label_changed", seq: seq, sessionID: sid, windowID: window.window_id,
                                                  payload: Data(#"{"label":"l\#(seq)"}"#.utf8))
                _ = Mirror.apply(frame, to: &truth)
                return frame
            case 5:
                let frame = FugueServerEventFrame(name: "block.focused", seq: seq, sessionID: sid, windowID: window.window_id, blockID: block.block_id)
                _ = Mirror.apply(frame, to: &truth)
                return frame
            case 6:
                let frame = FugueServerEventFrame(name: "window.muted_changed", seq: seq, sessionID: sid, windowID: window.window_id,
                                                  payload: Data(#"{"window_id":"\#(window.window_id)","muted":\#(r.chance(0.5))}"#.utf8))
                _ = Mirror.apply(frame, to: &truth)
                return frame
            case 7:
                // A new tab: the session must be taken again.
                let id = "w\(nextWindow)"
                nextWindow += 1
                truth[s].windows.append(self.session(sid, windows: [id]).windows[0])
                return FugueServerEventFrame(name: "window.created", seq: seq, sessionID: sid, windowID: id, blockID: "b-" + id)
            default:
                return FugueServerEventFrame(name: "terminal.bell", seq: seq, sessionID: sid, windowID: window.window_id, blockID: block.block_id)
            }
        }
        for step in 0..<4000 {
            switch r.int(10) {
            case 0:
                // Read every session from both.
                for s in truth {
                    reads += 1
                    let a = eager.session(s.session_id), b = deferring.session(s.session_id)
                    XCTAssertEqual(a, b, "step \(step), \(s.session_id)")
                    if let a {
                        kept += 1
                        XCTAssertEqual(a, s, "step \(step): the kept session is the server's")
                    }
                }
                XCTAssertEqual(eager.current(), deferring.current(), "step \(step)")
            case 1 where inFlight == nil:
                let s = truth[r.int(truth.count)]
                eager.beginSessionFetch(s.session_id)
                deferring.beginSessionFetch(s.session_id)
                inFlight = (s.session_id, s)
            case 2 where inFlight != nil:
                let (id, snapshot) = inFlight!
                inFlight = nil
                XCTAssertEqual(eager.finishSessionFetch(id, snapshot), deferring.finishSessionFetch(id, snapshot), "step \(step)")
            case 3 where r.chance(0.2) && inFlight == nil:
                let snapshot = truth
                eager.beginFetch()
                deferring.beginFetch()
                for _ in 0..<r.int(4) { send(randomEvent()) }
                XCTAssertEqual(eager.finishFetch(snapshot), deferring.finishFetch(snapshot), "step \(step)")
            default:
                send(randomEvent())
            }
        }
        print("[terminal-mirror] deferring vs eager: \(reads) reads, \(kept) from a kept session")
        XCTAssertGreaterThan(kept, reads / 4)
    }

    // MARK: Against a real server

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Prints its input back; "S…" sets the title, "R<state>" reports a status as an agent does.
    private static let script =
        "$| = 1; while (my $l = <STDIN>) { $l =~ s/[\\r\\n]//g; print \"\\e]2;$l\\a\" if $l =~ /^S/; " +
        "print \"\\e]7501;state=$1:app=claude-code\\a\" if $l =~ /^R(\\w+)/; print \"got-$l\\r\\n\"; }"

    /// What the kept state and a new `session.view` must agree on: everything the Terminal reads.
    /// A terminal's size, whether it is starting, its output counter and the session's revision
    /// change without an event, and the Terminal reads them only from a fresh `session.view` (a
    /// new terminal comes with a structural event).
    private func comparable(_ session: ServerSessionSnapshotDTO) -> ServerSessionSnapshotDTO {
        var s = session
        s.revision = 0
        s.windows = s.windows.map { window in
            var w = window
            w.blocks = w.blocks.map { block in
                var b = block
                b.cols = 0; b.rows = 0; b.cell_width = 0; b.cell_height = 0; b.starting = false; b.output_seq = 0
                return b
            }
            return w
        }
        return s
    }

    /// Random changes of every kind, by another client and by this one; after each burst every
    /// session as this client gives it equals a new `session.view`, and `session.view` was taken
    /// only for sessions whose structure changed.
    func testTheKeptSessionsEqualTheServersAfterRandomChanges() throws {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else { throw XCTSkip("fugue-server binary not built yet") }
        let dir = URL(fileURLWithPath: "/tmp/fg-mir-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir.path, "--socket", dir.appendingPathComponent("server.sock").path,
                          "--control-socket", dir.appendingPathComponent("control.sock").path,
                          "--http-bind", "127.0.0.1:0", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            proc.terminate()
            proc.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }
        let watched = FugueServerClient(stateDirectory: dir)
        XCTAssertTrue(runLoop(until: 5) { watched.tryConnect() })
        defer { watched.disconnect() }
        let other = FugueServerClient(stateDirectory: dir)
        XCTAssertTrue(runLoop(until: 5) { other.tryConnect() })
        defer { other.disconnect() }

        let command = rawInputCommand(["/usr/bin/perl", "-e", Self.script])
        var sessionIDs: [String] = []
        for s in 0..<3 {
            sessionIDs.append(try other.createSession(label: "p\(s)", cwd: "/tmp", command: command).session_id)
        }
        for t in 0..<6 {
            _ = try other.newWindow(sessionID: sessionIDs[t % 3], label: "t\(t)", cwd: "/tmp", command: command, focus: false)
        }
        _ = runLoop(until: 0.6) { false }
        _ = try watched.fetchState()

        var rng = SystemRandomNumberGenerator()
        var structural = 0, retried = 0, checks = 0, keptChecks = 0
        let steps = Int(ProcessInfo.processInfo.environment["FUGUE_MIRROR_STEPS"] ?? "") ?? 80
        for step in 0..<steps {
            let state = try other.fetchState()
            let windows = state.sessions.flatMap(\.windows)
            let blocks = windows.flatMap(\.blocks)
            guard let window = windows.randomElement(using: &rng), let block = blocks.randomElement(using: &rng) else { continue }
            // Half of the changes are this client's own (as the Terminal renames, mutes, focuses).
            let actor = Bool.random(using: &rng) ? other : watched
            switch Int.random(in: 0..<13, using: &rng) {
            case 0: _ = try actor.callRaw(method: "window.rename", params: ["window_id": window.window_id, "label": "w-\(step) "])
            case 1: _ = try actor.callRaw(method: "session.set_label", params: ["session_id": window.session_id, "label": " s-\(step)"])
            case 2: _ = try actor.callRaw(method: "window.set_muted", params: ["window_id": window.window_id, "muted": !(window.muted ?? false)])
            case 3: _ = try actor.callRaw(method: "block.write", params: ["block_id": block.block_id, "data": "S-title-\(step)\r"])
            case 4:
                let state = ["working", "done", "idle", "blocked"].randomElement(using: &rng)!
                _ = try actor.callRaw(method: "block.write", params: ["block_id": block.block_id, "data": "R\(state)\r"])
            case 5: _ = try actor.callRaw(method: "window.focus", params: ["window_id": window.window_id])
            case 6: _ = try actor.callRaw(method: "block.focus", params: ["block_id": block.block_id])
            case 7: _ = try actor.callRaw(method: "block.rename", params: ["block_id": block.block_id, "label": step % 2 == 0 ? "pane-\(step)" : ""])
            case 8: _ = try actor.callRaw(method: "block.mark_seen", params: ["block_id": block.block_id])
            case 9:
                structural += 1
                _ = try actor.newWindow(sessionID: window.session_id, label: "n\(step)", cwd: "/tmp", command: command, focus: Bool.random(using: &rng))
            case 10:
                structural += 1
                _ = try actor.splitBlock(anchorBlockID: block.block_id, direction: "right", cwd: "/tmp", command: command)
            case 11:
                structural += 1
                _ = try actor.callRaw(method: "block.zoom", params: ["block_id": block.block_id])
            default:
                if windows.count > 5 {
                    structural += 1
                    actor.closeWindow(windowID: window.window_id)
                }
            }
            _ = runLoop(until: Double.random(in: 0.05..<0.6, using: &rng)) { false }
            if step % 5 == 4 {
                _ = runLoop(until: 0.9) { false }
                func compare(final: Bool) throws -> Bool {
                    let truth = try other.fetchState().sessions
                    var equal = true
                    for session in truth {
                        let fresh = try other.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                            params: ["session_id": session.session_id])
                        let given = try watched.sessionSnapshot(session.session_id)
                        if comparable(given) != comparable(fresh) {
                            equal = false
                            if final { XCTAssertEqual(comparable(given), comparable(fresh), "step \(step), \(session.session_id)") }
                        }
                    }
                    if let kept = watched.keptState, kept.map(comparable) != truth.map(comparable) {
                        equal = false
                        if final { XCTAssertEqual(kept.map(comparable), truth.map(comparable), "step \(step): the whole kept state") }
                    }
                    return equal
                }
                checks += 1
                let before = watched.stateFetchCounts.sessions
                if try !compare(final: false) {
                    retried += 1
                    // A change still on its way: once more, after it came.
                    _ = runLoop(until: 1.0) { false }
                    _ = try compare(final: true)
                }
                if watched.stateFetchCounts.sessions == before { keptChecks += 1 }
            }
        }
        let counts = watched.stateFetchCounts
        print("[terminal-mirror] \(steps) changes (\(structural) structural): \(counts.whole) whole states, \(counts.sessions) session.view, \(checks) checks (\(keptChecks) answered from the kept state alone), \(retried) retried")
        XCTAssertEqual(counts.whole, 1, "only the first state was taken whole")
        XCTAssertGreaterThan(keptChecks, 0, "some checks were answered from the kept state alone")
    }
}
