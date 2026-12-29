import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Deck opens on the thread selected when it last ran (live QA 2026-12-07: after a relaunch it
/// showed another tab, the first working one, not the qa tab last looked at).
@MainActor
final class DeckSelectionRestoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = TestDefaults.name("deck-selection-\(UUID().uuidString)")
        defaults = TestDefaults.suite(suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func seeded() throws -> MockLocalControlServer {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:shop", label: "SHOP",
            windows: [.init(id: "window:shop", label: "login-page-animation-fix", blockID: "block:shop", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "working")]
        )
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [
                .init(id: "window:qa-claude", label: "qa-claude", blockID: "block:qa-claude", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle"),
                .init(id: "window:qa-codex", label: "qa-codex", blockID: "block:qa-codex", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle"),
            ]
        )
        return server
    }

    /// Deck as launched again: a new store reading what the last one remembered.
    private func relaunch(_ server: MockLocalControlServer, setUp: (DeckStore) -> Void = { _ in }) async -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.selectionDefaults = defaults
        setUp(store)
        await store.connectAllInitialHosts()
        return store
    }

    func testDeckReopensOnTheTabLastSelected() async throws {
        let server = try seeded()
        defer { server.stop() }
        let localID = DeckHostConfig.localMac.id
        let first = await relaunch(server)
        XCTAssertEqual(first.selectedWindowID, "window:shop", "nothing remembered: the working tab, as before")
        first.selectThread(hostID: localID, sessionID: "session:qa", windowID: "window:qa-codex")
        first.shutdownAllTransports()

        let second = await relaunch(server)
        defer { second.shutdownAllTransports() }
        XCTAssertEqual(second.activeThreadKey, DeckStore.threadKey(hostID: localID, sessionID: "session:qa", windowID: "window:qa-codex"))
    }

    func testATabMovedToAnotherSessionIsFoundThere() async throws {
        let server = try seeded()
        defer { server.stop() }
        let localID = DeckHostConfig.localMac.id
        let first = await relaunch(server)
        first.selectThread(hostID: localID, sessionID: "session:qa", windowID: "window:qa-codex")
        first.shutdownAllTransports()

        // Moved to a session of its own while Deck was closed.
        var sessions = server.snapshotSessions()
        let moved = try XCTUnwrap(sessions[1].windows.popLast())
        sessions.append(.init(id: "session:moved", label: "qa-codex-sess", windows: [moved], captureText: ""))
        server.replaceSessions(sessions)

        let second = await relaunch(server)
        defer { second.shutdownAllTransports() }
        XCTAssertEqual(second.activeThreadKey, DeckStore.threadKey(hostID: localID, sessionID: "session:moved", windowID: "window:qa-codex"))
    }

    func testAClosedTabFallsBackToTheWorkingOne() async throws {
        let server = try seeded()
        defer { server.stop() }
        let localID = DeckHostConfig.localMac.id
        let first = await relaunch(server)
        first.selectThread(hostID: localID, sessionID: "session:qa", windowID: "window:qa-codex")
        first.shutdownAllTransports()
        server.replaceSessions(server.snapshotSessions().filter { $0.id != "session:qa" })

        let second = await relaunch(server)
        defer { second.shutdownAllTransports() }
        XCTAssertEqual(second.selectedWindowID, "window:shop")
    }

    func testADeckThreadIsSelectedAgain() async throws {
        let server = try seeded()
        defer { server.stop() }
        let thread = DeckAppServerThreadSummary(provider: .codex, threadID: "0199aaaa-0000-0000-0000-000000000001", name: "Fix RPC", preview: "",
                                                cwd: "/tmp", model: nil, updatedAt: Date().timeIntervalSince1970, statusType: "idle")
        defaults.set(thread.id, forKey: DeckStore.lastSelectedThreadKey)
        let store = await relaunch(server) { store in
            store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/true", isAvailable: true, isConnected: true, threads: [thread])]
            store.deckOwnedAppServerKeys.insert(thread.id)
        }
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.selectedAppServerThreadKey, thread.id)
    }
}
