import Foundation
import XCTest
@testable import FugueDeck

/// User report (Fugue's Show Activity): clicking a tab reordered the sidebar. Deck's eye is
/// Fugue's Show Activity now, so a click (which marks the reply seen) must leave every row where
/// it was, in the session list and in the Activity list alike; a row moves only when its agent's
/// state changes.
@MainActor
final class DeckSidebarStableOrderTests: XCTestCase {
    private func seed(_ server: MockLocalControlServer) {
        server.seedSession(id: "session:a", label: "A", windows: [
            .init(id: "window:a-done", label: "Done", blockID: "block:a-done", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: false),
            .init(id: "window:a-shell", label: "Shell", blockID: "block:a-shell", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: "idle"),
            .init(id: "window:a-failed", label: "Failed", blockID: "block:a-failed", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "error", statusSeen: false),
        ])
        server.seedSession(id: "session:b", label: "B", windows: [
            .init(id: "window:b-working", label: "Working", blockID: "block:b-working", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "working"),
            .init(id: "window:b-done", label: "Also done", blockID: "block:b-done", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: false),
        ])
    }

    private func markSeen(_ server: MockLocalControlServer, windowID: String) {
        server.replaceSessions(server.snapshotSessions().map { session in
            var copy = session
            copy.windows = session.windows.map { window in
                var w = window
                if w.id == windowID { w.statusSeen = true }
                return w
            }
            return copy
        })
    }

    func testSelectingAnUnreadRowKeepsTheListInPlace() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        seed(server)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        await store.refreshHostState(id: local)
        XCTAssertFalse(store.sidebarShowsActivity)
        func rows() -> [String] { DeckSidebarView.listedRows(store: store, hostID: local).map(\.key) }

        let before = rows()
        XCTAssertEqual(before.count, 4, "\(before)")
        let doneKey = DeckStore.threadKey(hostID: local, sessionID: "session:b", windowID: "window:b-done")
        XCTAssertTrue(before.contains(doneKey))
        store.selectThread(hostID: local, sessionID: "session:b", windowID: "window:b-done")
        XCTAssertEqual(rows(), before, "the click itself")
        // The server then reports the reply seen; refreshes follow.
        markSeen(server, windowID: "window:b-done")
        for _ in 0..<3 { await store.refreshHostState(id: local) }
        XCTAssertEqual(rows(), before, "after the seen report")
        XCTAssertEqual(DeckSidebarView.listedRows(store: store, hostID: local).first(where: \.selected)?.key, doneKey)
    }

    /// Fugue's `ActivitySidebarStableOrderTests` for Deck's Activity list: a click on a row in
    /// another session, and the seen report after it, leave every row in its group and place.
    /// A real change of state still moves the row to its new group.
    func testSelectingARowKeepsTheActivityListInPlace() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        seed(server)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: "session:a", windowID: "window:a-done")
        await store.refreshHostState(id: local)
        store.toggleSidebarActivity()
        XCTAssertTrue(store.sidebarShowsActivity)
        func key(_ session: String, _ window: String) -> String { DeckStore.threadKey(hostID: local, sessionID: session, windowID: window) }
        func rows() -> [String] { DeckSidebarView.listedActivityRows(store: store).map { "\($0.group.rawValue) \($0.key)" } }

        let before = rows()
        XCTAssertEqual(before, [
            "failed \(key("session:a", "window:a-failed"))",
            "working \(key("session:b", "window:b-working"))",
            "done \(key("session:a", "window:a-done"))",
            "done \(key("session:b", "window:b-done"))",
        ])

        // Click the other session's Done row: nothing moves, through the seen report and refreshes.
        store.selectThread(hostID: local, sessionID: "session:b", windowID: "window:b-done")
        XCTAssertEqual(rows(), before, "the click itself")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(rows(), before, "the selected tab's conversation loaded")
        markSeen(server, windowID: "window:b-done")
        for _ in 0..<3 { await store.refreshHostState(id: local) }
        XCTAssertEqual(rows(), before, "after the seen report")
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).first(where: \.selected)?.key, key("session:b", "window:b-done"))

        // And the Failed row: still in place.
        store.selectThread(hostID: local, sessionID: "session:a", windowID: "window:a-failed")
        await store.refreshActiveBlockDetails()
        await store.refreshHostState(id: local)
        XCTAssertEqual(rows(), before)

        // The working agent finishes: its row moves to Done, where its tab is in the session order.
        var sessions = server.snapshotSessions()
        sessions[1].windows[0].statusState = "done"
        server.replaceSessions(sessions)
        await store.refreshHostState(id: local)
        XCTAssertEqual(rows(), [
            "failed \(key("session:a", "window:a-failed"))",
            "done \(key("session:a", "window:a-done"))",
            "done \(key("session:b", "window:b-working"))",
            "done \(key("session:b", "window:b-done"))",
        ])
    }
}
