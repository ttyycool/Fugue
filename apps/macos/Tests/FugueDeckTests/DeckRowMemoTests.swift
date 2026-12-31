import Foundation
import XCTest
@testable import FugueDeck

/// The store derives each tab's row again only when the tab changed (`DeckRowMemo`), and writes
/// transports, thread ids and activity rows only where they change. What it shows must be what a
/// derivation of every tab on every refresh shows (`rowMemo.isOn = false`, the old path).
@MainActor
final class DeckRowMemoTests: XCTestCase {
    private typealias Server = DeckTestFugueServer
    private let local = DeckHostConfig.localMac.id

    // MARK: The memo

    private func block(_ id: String, program: String, title: String = "", statuses: [String: DeckProgramStatus] = [:]) -> DeckBlockSnapshot {
        DeckBlockSnapshot(block_id: id, window_id: "w", session_id: "s", title: title, label: nil, program_name: program, cwd: "/tmp",
                          cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false, exited: nil, output_seq: 0, statuses: statuses)
    }

    func testARowIsDerivedAgainOnlyWhenItsTabChanged() {
        let memo = DeckRowMemo()
        let status = DeckProgramStatus(id: "", state: 1, kind: 0, progress: 0, app: "claude-code", message: "", title: "", updated_at_ms: 1)
        var window = DeckWindowSnapshot(window_id: "w", session_id: "s", label: "", focused_block_id: "b1",
                                        blocks: [block("b1", program: "zsh"), block("b2", program: "claude", title: "✳ Claude Code", statuses: ["": status])])
        _ = memo.beginPass()
        let first = memo.row(window, host: "h")
        XCTAssertEqual(first.hasActiveAgent, window.hasActiveAgent)
        XCTAssertEqual(first.panes, window.splitIntoAgentPanes())
        XCTAssertEqual(first.activityBlockID, window.activityBlock?.block_id)
        XCTAssertEqual(first.agentOrFocusedBlock, window.activeAgentBlock ?? window.focusedBlock)
        _ = memo.row(window, host: "h")
        XCTAssertEqual(memo.derived, 1)
        XCTAssertEqual(memo.reused, 1)
        // Another host's tab of the same id is its own row.
        _ = memo.row(window, host: "other")
        XCTAssertEqual(memo.derived, 2)
        // A change of any terminal of the tab derives it again.
        window.blocks[0].program_name = "codex"
        let changed = memo.row(window, host: "h")
        XCTAssertEqual(memo.derived, 3)
        XCTAssertEqual(changed.panes, window.splitIntoAgentPanes())
        XCTAssertEqual(memo.keyed(window, host: "h", sessionID: "s").key, DeckStore.threadKey(hostID: "h", sessionID: "s", windowID: "w"))
        // A tab not seen in a pass is forgotten after it.
        let pass = memo.beginPass()
        memo.sweep(host: "h", since: pass)
        _ = memo.row(window, host: "h")
        XCTAssertEqual(memo.derived, 4)
    }

    /// `DeckRowMemo.same` compares a tab's own fields by name: a field added to the tab must be
    /// added there too.
    func testTheCheapTabComparisonCoversEveryField() {
        let window = DeckWindowSnapshot(window_id: "w", session_id: "s", label: "", focused_block_id: "b", blocks: [block("b", program: "zsh")])
        XCTAssertEqual(Mirror(reflecting: window).children.compactMap(\.label),
                       ["window_id", "session_id", "label", "focused_block_id", "blocks", "fugue_window_id", "muted", "web_shell", "activity"])
        var other = window
        XCTAssertTrue(DeckRowMemo.same(window, other))
        other.label = "x"
        XCTAssertFalse(DeckRowMemo.same(window, other))
        other = window
        other.blocks[0].title = "changed"
        XCTAssertFalse(DeckRowMemo.same(window, other), "other storage: compared whole")
    }

    // MARK: Against a scratch server

    /// Prints its input back; "S…" sets the title, "R<state>" reports a status as Claude Code does.
    private static let script =
        "$| = 1; while (my $l = <STDIN>) { $l =~ s/[\\r\\n]//g; print \"\\e]2;$l\\a\" if $l =~ /^S/; " +
        "print \"\\e]7501;state=$1:app=claude-code\\a\" if $l =~ /^R(\\w+)/; print \"got-$l\\r\\n\"; }"

    private struct Shown: Equatable {
        var sessions: [String: [DeckSessionSnapshot]]
        var allSessions: [String: [DeckSessionSnapshot]]
        var rows: [String: DeckServerActivityRow]
        var activity: [String: DeckActivityState]
        var serverActivity: [String: DeckServerActivity]
        var unread: Set<String>
        var todos: [String: DeckRowTodos]
        var blockTransports: [String: DeckTerminalTransport]
        var sessionTransports: [String: DeckTerminalTransport?]
        var threadIDs: [String: String]
        var held: Set<String>
        var features: [String: [String]?]
        var activityBlocks: Set<String>
    }

    /// The fields that differ, terminal by terminal (for a failure's message).
    private static func diff(_ a: [String: [DeckSessionSnapshot]], _ b: [String: [DeckSessionSnapshot]]) -> String {
        var out: [String] = []
        for (host, sessions) in a {
            let other = b[host] ?? []
            if sessions.map(\.session_id) != other.map(\.session_id) { out.append("\(host): sessions \(sessions.map(\.session_id)) vs \(other.map(\.session_id))"); continue }
            for (x, y) in zip(sessions, other) {
                for field in ["label", "active_window_id", "revision"] where "\(Mirror(reflecting: x).children.first { $0.label == field }!.value)" != "\(Mirror(reflecting: y).children.first { $0.label == field }!.value)" {
                    out.append("\(host) \(x.session_id) \(field)")
                }
                if x.windows.map(\.window_id) != y.windows.map(\.window_id) { out.append("\(host) \(x.session_id) windows differ"); continue }
                for (v, w) in zip(x.windows, y.windows) {
                    for c in Mirror(reflecting: v).children where c.label != "blocks" {
                        let other = Mirror(reflecting: w).children.first { $0.label == c.label }!.value
                        if "\(c.value)" != "\(other)" { out.append("\(host) \(v.window_id) \(c.label ?? "") \(c.value) vs \(other)") }
                    }
                    for (p, q) in zip(v.blocks, w.blocks) {
                        for c in Mirror(reflecting: p).children {
                            let other = Mirror(reflecting: q).children.first { $0.label == c.label }!.value
                            if "\(c.value)" != "\(other)" { out.append("\(host) \(p.block_id) \(c.label ?? "") \(String(describing: c.value).prefix(160)) vs \(String(describing: other).prefix(160))") }
                        }
                    }
                }
            }
        }
        return out.joined(separator: "\n")
    }

    private func shown(_ store: DeckStore) -> Shown {
        var sessionTransports: [String: DeckTerminalTransport?] = [:]
        for host in store.hosts { for s in host.allSessions { sessionTransports[s.session_id] = store.terminalTransport(session: s.session_id) } }
        return Shown(
            sessions: Dictionary(uniqueKeysWithValues: store.hosts.map { ($0.id, $0.sessions) }),
            allSessions: Dictionary(uniqueKeysWithValues: store.hosts.map { ($0.id, $0.allSessions) }),
            rows: store.serverActivityRows, activity: store.threadActivityByKey, serverActivity: store.serverActivityByKey,
            unread: store.unreadCompletedThreads, todos: store.serverTodosByKey, blockTransports: store.blockTransportByID,
            sessionTransports: sessionTransports, threadIDs: store.appServerThreadIDByTerminalBlockID,
            held: Set(store.heldServerActivity.keys), features: store.serverFeaturesByBlockID, activityBlocks: store.activityBlockIDs)
    }

    /// Random changes of every kind (titles, labels, status reports, focus, seen, tabs opened,
    /// split into two agents, closed); after each burst both stores refresh both hosts and show the
    /// same, the one with the memo deriving few rows.
    func testTheStoreShowsWhatDerivingEveryRowShows() async throws {
        // This Mac's server and a remote host's: different terminals on each.
        let server = try Server.startServer()
        defer { server.stop() }
        let remoteServer = try Server.startServer()
        defer { remoteServer.stop() }
        var raws: [DeckServerClient] = []
        let command = Server.rawInput(["/usr/bin/perl", "-e", Self.script])
        for running in [server, remoteServer] {
            try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: running.dir + "/server.sock") }
            let raw = DeckServerClient(host: .localMac, localSocketPath: running.dir + "/server.sock")
            try await raw.connect()
            raws.append(raw)
            var sessionIDs: [String] = []
            for s in 0..<3 {
                sessionIDs.append(try await raw.createSession(label: "p\(s)", cwd: running.dir, command: command).sessionID)
            }
            for t in 0..<6 {
                _ = try await raw.newWindow(sessionID: sessionIDs[t % 3], cwd: running.dir, label: "t\(t)", command: command)
            }
        }
        defer { raws.forEach { $0.disconnect() } }
        try await Task.sleep(nanoseconds: 300_000_000)
        for raw in raws {
            for block in try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks) {
                try await raw.writeBlock(blockID: block.block_id, text: "Ridle\r")
            }
        }

        func makeStore(memo: Bool) async -> (DeckStore, String) {
            let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
            store.deckIsInFront = { false }
            store.rowMemo.isOn = memo
            await store.connectHost(id: local)
            // The same remote host id in both stores: rows are keyed by it.
            let remote = "remote-test-host"
            store.hosts.append(DeckHostRuntime(config: DeckHostConfig(id: remote, name: "remote", isLocal: false,
                                                                      url: "http://127.0.0.1:\(remoteServer.port)", token: "tok", kind: nil)))
            await store.connectHost(id: remote)
            return (store, remote)
        }
        let (fast, fastRemote) = await makeStore(memo: true)
        let (reference, referenceRemote) = await makeStore(memo: false)
        defer { fast.shutdownAllTransports(); reference.shutdownAllTransports() }

        var rng = SystemRandomNumberGenerator()
        var checks = 0
        let steps = Int(ProcessInfo.processInfo.environment["FUGUE_DECK_ROW_MEMO_STEPS"] ?? "") ?? 60
        for step in 0..<steps {
            let target = Int.random(in: 0..<2, using: &rng)
            let raw = raws[target]
            let dir = [server, remoteServer][target].dir
            let state = try await raw.fetchState()
            let windows = state.sessions.flatMap(\.windows)
            let blocks = windows.flatMap(\.blocks)
            guard let window = windows.randomElement(using: &rng), let block = blocks.randomElement(using: &rng) else { continue }
            switch Int.random(in: 0..<12, using: &rng) {
            case 0: try await raw.renameWindow(windowID: window.window_id, label: "w-\(step)")
            case 1: try await raw.writeBlock(blockID: block.block_id, text: "S-title-\(step)\r")
            case 2, 3:
                let report = ["working", "done", "idle", "blocked", "error"].randomElement(using: &rng)!
                try await raw.writeBlock(blockID: block.block_id, text: "R\(report)\r")
            case 4: _ = try await raw.rpcRaw(method: "block.focus", params: ["block_id": block.block_id])
            case 5: _ = try await raw.rpcRaw(method: "window.focus", params: ["window_id": window.window_id])
            case 6: try await raw.markBlockSeen(blockID: block.block_id)
            case 7: _ = try await raw.rpcRaw(method: "block.rename", params: ["block_id": block.block_id, "label": step % 2 == 0 ? "pane-\(step)" : ""])
            case 8:
                let made = try await raw.newWindow(sessionID: window.session_id, cwd: dir, label: "n\(step)", command: command)
                try await Task.sleep(nanoseconds: 200_000_000)
                try await raw.writeBlock(blockID: made.blockID, text: "Rworking\r")
            case 9:
                // A second agent in the tab: it is listed as one entry per agent pane.
                let made = try await raw.splitBlock(anchorBlockID: block.block_id, cwd: dir, command: command)
                try await Task.sleep(nanoseconds: 200_000_000)
                try await raw.writeBlock(blockID: made, text: "Rworking\r")
            case 10:
                if windows.count > 6 { try await raw.closeWindow(windowID: window.window_id) }
            default:
                try await raw.renameSession(sessionID: window.session_id, label: "s-\(step)")
            }
            try await Task.sleep(nanoseconds: UInt64.random(in: 50_000_000..<400_000_000, using: &rng))
            guard step % 3 == 2 else { continue }
            try await Task.sleep(nanoseconds: 900_000_000)
            func refreshBoth() async {
                for (store, remote) in [(fast, fastRemote), (reference, referenceRemote)] {
                    await store.refreshHostState(id: local, wholeState: false)
                    await store.refreshHostState(id: remote, wholeState: false)
                }
            }
            await refreshBoth()
            checks += 1
            var a = shown(fast), b = shown(reference)
            if a != b {
                // An event still on its way to one of them: once more, after it came.
                try await Task.sleep(nanoseconds: 1_000_000_000)
                await refreshBoth()
                a = shown(fast)
                b = shown(reference)
            }
            if a.allSessions != b.allSessions { print("[deck-row-memo] step \(step) allSessions differ:\n" + Self.diff(a.allSessions, b.allSessions)) }
            XCTAssertEqual(a.sessions, b.sessions, "step \(step)")
            XCTAssertEqual(a.allSessions, b.allSessions, "step \(step)")
            XCTAssertEqual(a.rows, b.rows, "step \(step)")
            XCTAssertEqual(a.activity, b.activity, "step \(step)")
            XCTAssertEqual(a.serverActivity, b.serverActivity, "step \(step)")
            XCTAssertEqual(a.unread, b.unread, "step \(step)")
            XCTAssertEqual(a.todos, b.todos, "step \(step)")
            XCTAssertEqual(a.blockTransports, b.blockTransports, "step \(step)")
            XCTAssertEqual(a.sessionTransports, b.sessionTransports, "step \(step)")
            XCTAssertEqual(a.threadIDs, b.threadIDs, "step \(step)")
            XCTAssertEqual(a.held, b.held, "step \(step)")
            XCTAssertEqual(a.features, b.features, "step \(step)")
            XCTAssertEqual(a.activityBlocks, b.activityBlocks, "step \(step)")
        }
        let agentRows = fast.hosts.flatMap(\.sessions).flatMap(\.windows).count
        print("[deck-row-memo] \(checks) checks; rows derived \(fast.rowMemo.derived), reused \(fast.rowMemo.reused) (reference derived \(reference.rowMemo.derived)); \(agentRows) rows listed")
        XCTAssertLessThan(fast.rowMemo.derived * 3, reference.rowMemo.derived, "rows are derived again only for changed tabs")
        XCTAssertGreaterThan(agentRows, 10)
    }
}
