import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Fugue follows this Mac's fugue-server's sessions while it runs (`ServerSessionFollower`): a
/// session another client makes (Fugue Agents' New Session, `fugue session new`, an agent or a
/// Feishu schedule through the server) is listed, one closed elsewhere leaves, the server's order
/// is kept, and Deck's "Show in Terminal" (`ui.reveal`) shows a terminal of such a session. Before,
/// Fugue took the server's sessions only at launch. Runs against a real debug fugue-server
/// (`cargo build --bin fugue-server` in server/).
final class ServerSessionFollowerTests: XCTestCase {
    private var server: Process?
    private var stateDir: URL?
    private var clients: [FugueServerClient] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    override func tearDown() {
        clients.forEach { $0.disconnect() }
        clients.removeAll()
        if let server, server.isRunning { server.terminate(); server.waitUntilExit() }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        super.tearDown()
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Starts a scratch server; returns Fugue's connection and another client's (Deck's).
    private func startServer() throws -> (fugue: FugueServerClient, deck: FugueServerClient) {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let dir = URL(fileURLWithPath: "/tmp/fg-follow-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stateDir = dir
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", dir.path,
            "--socket", dir.appendingPathComponent("server.sock").path,
            "--control-socket", dir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        server = proc
        let fugue = FugueServerClient(stateDirectory: dir)
        let deck = FugueServerClient(stateDirectory: dir)
        clients = [fugue, deck]
        XCTAssertTrue(runLoop(until: 5.0) { fugue.tryConnect() })
        XCTAssertTrue(runLoop(until: 5.0) { deck.tryConnect() })
        return (fugue, deck)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-follow-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// Fugue listening on `client`, as when the app connects to its server.
    @MainActor
    private func follow(_ client: FugueServerClient, delegate: AppDelegate) {
        ServerSessionFollower.shared.start(delegate: delegate)
        ServerRevealRequests.shared.start(delegate: delegate)
        NotificationCenter.default.post(name: FugueServerRuntime.didConnectNotification, object: client)
        _ = runLoop(until: 0.2) { false }
    }

    @MainActor
    func testSessionsMadeReorderedAndClosedElsewhereFollowTheServer() throws {
        let (fugue, deck) = try startServer()
        let defaults = try makeDefaults()
        let mine = try fugue.createSession(label: "mine", cwd: "/tmp", command: ["/bin/sh"])
        let store = WorkspaceSessionStore()
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                   controlID: mine.uuid, serverClient: fugue)
        first.attachToServerSession(mine, client: fugue)
        let window = WorkspaceWindow(model: first)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer {
            store.sessions.forEach { $0.detachAll() }
            window.close()
        }
        follow(fugue, delegate: delegate)

        // Deck's New Session: listed after Fugue's, with the server's label and folder, not selected.
        let made = try deck.createSession(label: "from-deck", cwd: "/usr", command: ["/bin/sh"])
        XCTAssertTrue(runLoop(until: 3.0) { store.session(for: made.uuid) != nil }, "a session made elsewhere is listed")
        let adopted = try XCTUnwrap(store.session(for: made.uuid))
        XCTAssertEqual(adopted.workspaceName, "from-deck")
        XCTAssertEqual(adopted.initialDirectory, "/usr")
        XCTAssertEqual(adopted.serverSessionID, made.session_id)
        XCTAssertEqual(adopted.tabs.count, 1, "its tab and terminal come with it")
        XCTAssertEqual(store.sessions.map(\.controlID), [mine.uuid, made.uuid])
        XCTAssertTrue(window.model === first, "the window keeps showing what it showed")

        // A session Fugue makes itself is listed once, whichever of its reply and the event comes first.
        let own = first.createSession(name: "own", cwd: "/tmp", select: false)
        _ = runLoop(until: 0.5) { false }
        XCTAssertNotNil(own.serverClient)
        XCTAssertEqual(store.sessions.map(\.controlID), [mine.uuid, made.uuid, own.controlID])
        XCTAssertEqual(delegate.allLiveModels.filter { $0.controlID == own.controlID }.count, 1)

        // Moved elsewhere: the sidebar takes the server's order.
        try deck.reorderSessions(sessionIDs: [made.session_id, own.serverSessionID, mine.session_id])
        XCTAssertTrue(runLoop(until: 3.0) { store.sessions.map(\.controlID) == [made.uuid, own.controlID, mine.uuid] },
                      "the server's order: \(store.sessions.map(\.workspaceName))")

        // A tab opened elsewhere in the adopted session appears, and "Show in Terminal" selects it.
        let block = try deck.newWindow(sessionID: made.session_id, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        let paneID = try XCTUnwrap(WorkspaceModel.serverUUID(block.block_id, prefix: "block"))
        XCTAssertTrue(runLoop(until: 3.0) { adopted.tabs.count == 2 && adopted.panes[paneID] != nil })
        _ = try deck.callRaw(method: "ui.reveal", params: ["block_id": block.block_id, "client": "deck"])
        XCTAssertTrue(runLoop(until: 3.0) { window.model === adopted }, "the session shows in the window")
        let tab = try XCTUnwrap(adopted.tabs.first { $0.paneIDs.contains(paneID) }?.id)
        XCTAssertEqual(adopted.selectedTab, tab)
        XCTAssertEqual(adopted.focusedPane?.id, paneID)

        // Closed elsewhere: it leaves, the server keeps nothing of it.
        deck.destroySession(sessionID: own.serverSessionID)
        XCTAssertTrue(runLoop(until: 3.0) { store.session(for: own.controlID) == nil }, "a session closed elsewhere leaves")
        XCTAssertTrue(own.isClosed)

        // Its last tabs closed elsewhere: it leaves too, and the window shows another session.
        for win in adopted.tabs.map(\.id) { deck.closeWindow(windowID: "window:" + win.uuidString) }
        XCTAssertTrue(runLoop(until: 3.0) { store.session(for: made.uuid) == nil }, "a session whose last tab closed elsewhere leaves")
        XCTAssertTrue(window.model === first)
        XCTAssertTrue(window.isVisible || !window.model.isClosed)

        // Fugue's last session closed elsewhere: its window closes, Fugue keeps running.
        deck.destroySession(sessionID: mine.session_id)
        XCTAssertTrue(runLoop(until: 3.0) { first.isClosed })
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp),
                       "another client closing a session does not quit Fugue")
        let names = try fugue.fetchState().sessions.map(\.label)
        XCTAssertEqual(names, [], "nothing was made again or left behind")
    }

    @MainActor
    func testARevealOfASessionNoWindowListsOpensIt() throws {
        let (fugue, deck) = try startServer()
        let delegate = AppDelegate()
        follow(fugue, delegate: delegate)
        defer { delegate.windows.forEach { $0.model.sessionStore.sessions.forEach { $0.detachAll() }; $0.close() } }

        // Made while Fugue has no window: nothing opens.
        let made = try deck.createSession(label: "while-closed", cwd: "/tmp", command: ["/bin/sh"])
        _ = runLoop(until: 0.5) { false }
        XCTAssertTrue(delegate.windows.isEmpty, "a session made elsewhere opens no window")

        // "Show in Terminal" asks for it: a window shows it.
        let blockID = try XCTUnwrap(made.windows.first?.focused_block_id)
        _ = try deck.callRaw(method: "ui.reveal", params: ["block_id": blockID, "client": "deck"])
        XCTAssertTrue(runLoop(until: 3.0) { delegate.windows.first?.model.controlID == made.uuid })
        let model = try XCTUnwrap(delegate.windows.first?.model)
        XCTAssertEqual(model.workspaceName, "while-closed")
        XCTAssertEqual(model.focusedPane?.id, WorkspaceModel.serverUUID(blockID, prefix: "block"))
    }

    /// A remote host's session closed on the host leaves the window (`RemoteHostManager` hands the
    /// host's `session.closed` to the follower). Before, it waited for a `session.destroyed` the
    /// server never sends, so the session stayed listed until Fugue relaunched.
    @MainActor
    func testARemoteHostsSessionClosedOnTheHostLeavesTheWindow() throws {
        let (fugue, remote) = try startServer()
        let defaults = try makeDefaults()
        let delegate = AppDelegate()
        follow(fugue, delegate: delegate)
        let keep = try remote.createSession(label: "remote-keep", cwd: "/tmp", command: ["/bin/sh"])
        let gone = try remote.createSession(label: "remote-gone", cwd: "/tmp", command: ["/bin/sh"])
        let store = WorkspaceSessionStore()
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                   controlID: keep.uuid, serverClient: remote)
        first.attachToServerSession(keep, client: remote)
        let window = WorkspaceWindow(model: first)
        delegate.register(window)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                    controlID: gone.uuid, serverClient: remote)
        second.attachToServerSession(gone, client: remote)
        delegate.configureModel(second)
        defer { store.sessions.forEach { $0.detachAll() }; window.close() }
        XCTAssertEqual(store.sessions.filter { !$0.isClosed }.count, 2)

        ServerSessionFollower.shared.remoteSessionClosed(gone.session_id, client: remote)

        XCTAssertTrue(runLoop(until: 3.0) { second.isClosed }, "the session closed on the host leaves")
        XCTAssertFalse(first.isClosed)
        XCTAssertFalse(window.model.isClosed, "the window stays with the host's other session")
        let left = try remote.fetchState().sessions.map(\.label)
        XCTAssertEqual(Set(left), ["remote-keep", "remote-gone"], "nothing is sent back to the host")
    }
}
