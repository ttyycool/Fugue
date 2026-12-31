import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// A tab pulled out of a window opens a mirror window (user decision, 2026-12-14): the same
/// sessions and tabs, the same terminals live in both, each window with its own selection. Runs
/// against a real debug fugue-server (`cargo build --bin fugue-server` in server/).
final class MirrorWindowTests: XCTestCase {
    private var server: Process?
    private var stateDir: URL?
    private var clients: [FugueServerClient] = []
    private let sh = TerminalLaunchCommand(arguments: ["/bin/sh"])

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
    private func startServer() throws -> (fugue: FugueServerClient, other: FugueServerClient) {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let dir = URL(fileURLWithPath: "/tmp/fg-mirror-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        let other = FugueServerClient(stateDirectory: dir)
        clients = [fugue, other]
        XCTAssertTrue(runLoop(until: 5.0) { fugue.tryConnect() })
        XCTAssertTrue(runLoop(until: 5.0) { other.tryConnect() })
        return (fugue, other)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-mirror-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// A Fugue on `client`: a window on session "work" with two tabs, and a second session
    /// "docs" in the same window. Returns the delegate, the window and its two models.
    @MainActor
    private func makeFugue(_ client: FugueServerClient, other: FugueServerClient, defaults: UserDefaults)
        throws -> (delegate: AppDelegate, window: WorkspaceWindow, work: WorkspaceModel, docs: WorkspaceModel) {
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        ServerSessionFollower.shared.start(delegate: delegate)
        NotificationCenter.default.post(name: FugueServerRuntime.didConnectNotification, object: client)
        let work = try client.createSession(label: "work", cwd: "/tmp", command: ["/bin/sh"])
        let model = delegate.makeServerModel(work, client: client, store: WorkspaceSessionStore(), cwd: "/tmp")
        let window = WorkspaceWindow(model: model)
        delegate.register(window)
        addTeardownBlock { @MainActor in
            delegate.sessionAutosave.stop()
            for window in Array(delegate.windows) { window.close() }
        }
        _ = try other.newWindow(sessionID: work.session_id, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        XCTAssertTrue(runLoop(until: 3.0) { model.tabs.count == 2 }, "the second tab arrives")
        model.selectTab(model.tabs[0].id)
        let docs = try other.createSession(label: "docs", cwd: "/tmp", command: ["/bin/sh"])
        XCTAssertTrue(runLoop(until: 3.0) { model.sessionStore.session(for: docs.uuid) != nil }, "the second session is listed")
        let docsModel = try XCTUnwrap(model.sessionStore.session(for: docs.uuid))
        return (delegate, window, model, docsModel)
    }

    private func tabIDs(_ store: WorkspaceSessionStore) -> [[UUID]] {
        store.sessions.filter { !$0.isClosed }.map { $0.tabs.map(\.id) }
    }

    private func paneIDs(_ store: WorkspaceSessionStore) -> [Set<UUID>] {
        store.sessions.filter { !$0.isClosed }.map { Set($0.panes.keys) }
    }

    // MARK: - Opening

    /// Pulling a tab out opens a second window with the same sessions, tabs and terminals, the
    /// pulled tab selected there; the source window keeps every tab and its own selection.
    @MainActor
    func testTearOffOpensAMirrorWindowWithTheSameContent() throws {
        let (fugue, other) = try startServer()
        let (delegate, window, work, _) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        let store = work.sessionStore
        let pulled = work.tabs[1].id
        XCTAssertTrue(work.canTearOffTab(pulled))

        let mirror = try XCTUnwrap(work.tearOffTab(pulled, placement: nil), "a mirror window opens")

        XCTAssertEqual(delegate.windows.count, 2)
        let mirrorStore = mirror.model.sessionStore
        XCTAssertFalse(mirrorStore === store, "each window has models of its own")
        XCTAssertTrue(mirrorStore.mirrorStores.first === store)
        XCTAssertTrue(store.mirrorStores.first === mirrorStore)
        XCTAssertEqual(mirrorStore.sessions.map(\.controlID), store.sessions.map(\.controlID), "the same sessions, in order")
        XCTAssertEqual(mirrorStore.sessions.map(\.workspaceName), ["work", "docs"])
        XCTAssertEqual(tabIDs(mirrorStore), tabIDs(store), "the same tabs")
        XCTAssertEqual(paneIDs(mirrorStore), paneIDs(store), "the same terminals")
        let mirrorWork = try XCTUnwrap(mirrorStore.session(for: work.controlID))
        XCTAssertTrue(mirror.model === mirrorWork, "the mirror shows the pulled tab's session")
        XCTAssertEqual(mirrorWork.selectedTab, pulled, "the pulled tab is selected in the mirror")
        XCTAssertEqual(work.tabs.count, 2, "nothing left the source window")
        XCTAssertEqual(work.selectedTab, work.tabs[0].id, "the source keeps its own selection")
        XCTAssertTrue(window.model === work)
        for id in work.panes.keys {
            XCTAssertFalse(work.panes[id] === mirrorWork.panes[id], "each window draws its own view of the terminal")
            XCTAssertNotNil(mirrorWork.panes[id]?.serverBlockID)
        }
        // The app speaks for one model per session.
        XCTAssertFalse(work.isMirrorReplica)
        XCTAssertTrue(mirrorWork.isMirrorReplica)
        XCTAssertEqual(delegate.allLiveModels.count, 2)
        XCTAssertEqual(delegate.allWindowModels.count, 4)
        // The tab menu's and palette's Move Tab to ▸ New Window still move the tab.
        XCTAssertTrue(work.canPresentTab(pulled))
    }

    /// A window's only tab can be pulled out of a server session's window: it opens a mirror and
    /// the tab stays. Without a server nothing can mirror: a lone tab stays put, and two tabs move.
    @MainActor
    func testTheOnlyTabOpensAMirrorAndLocalSessionsStillMove() throws {
        let (fugue, _) = try startServer()
        let defaults = try makeDefaults()
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let solo = try fugue.createSession(label: "solo", cwd: "/tmp", command: ["/bin/sh"])
        let model = delegate.makeServerModel(solo, client: fugue, store: WorkspaceSessionStore(), cwd: "/tmp")
        delegate.register(WorkspaceWindow(model: model))
        defer { for window in Array(delegate.windows) { window.close() } }
        let only = try XCTUnwrap(model.tabs.first?.id)
        XCTAssertFalse(model.canPresentTab(only), "a move would leave the window empty")
        XCTAssertTrue(model.canTearOffTab(only))
        let mirror = try XCTUnwrap(model.tearOffTab(only))
        XCTAssertEqual(mirror.model.tabs.map(\.id), [only])
        XCTAssertEqual(model.tabs.map(\.id), [only], "the tab stays in its window")

        let local = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { local.closeAll() }
        local.onMirrorTab = { _, _ in XCTFail("a local session cannot mirror"); return nil }
        var presented: UUID?
        local.onPresentTab = { tab, _ in presented = tab; return nil }
        _ = local.newTab()
        let lone = try XCTUnwrap(local.tabs.first?.id)
        XCTAssertFalse(local.canMirrorTab(lone))
        XCTAssertFalse(local.canTearOffTab(lone), "a local window's only tab stays")
        _ = local.newTab()
        XCTAssertTrue(local.canTearOffTab(lone))
        local.tearOffTab(lone)
        XCTAssertEqual(presented, lone, "a local tab moves to a window of its own, as before")
    }

    // MARK: - Following

    /// Changes made in either window show in the other: tabs added, closed, renamed and
    /// reordered, splits, sessions made, renamed and closed, and what is typed.
    @MainActor
    func testChangesInEitherWindowShowInTheOther() throws {
        let (fugue, other) = try startServer()
        let (_, _, work, docs) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        let store = work.sessionStore
        let mirror = try XCTUnwrap(work.tearOffTab(work.tabs[1].id))
        let mirrorStore = mirror.model.sessionStore
        let mirrorWork = try XCTUnwrap(mirrorStore.session(for: work.controlID))
        let mirrorDocs = try XCTUnwrap(mirrorStore.session(for: docs.controlID))
        func same() -> Bool { tabIDs(store) == tabIDs(mirrorStore) && paneIDs(store) == paneIDs(mirrorStore) }

        // A tab made in the source shows in the mirror, not selected there.
        let shownInMirror = mirrorWork.selectedTab
        _ = try XCTUnwrap(work.newTab(cwd: "/tmp", command: sh))
        XCTAssertTrue(runLoop(until: 3.0) { mirrorWork.tabs.count == 3 && same() }, "a new tab shows in the mirror")
        XCTAssertEqual(mirrorWork.selectedTab, shownInMirror, "the mirror keeps its selection")

        // A split made in the mirror shows in the source.
        _ = try XCTUnwrap(mirrorWork.split(.right, command: sh, cwd: "/tmp"))
        XCTAssertTrue(runLoop(until: 3.0) { work.panes.count == 4 && same() }, "a split shows in the source")

        // Renamed and reordered in the source; closed in the mirror.
        let first = work.tabs[0].id
        _ = try work.setTabLabel(first, label: "renamed")
        XCTAssertTrue(runLoop(until: 3.0) { mirrorWork.tabs.first { $0.id == first }?.label == "renamed" }, "a tab label follows")
        let reversed = Array(work.tabs.map(\.id).reversed())
        XCTAssertTrue(work.reorderTabs(reversed))
        XCTAssertTrue(runLoop(until: 3.0) { mirrorWork.tabs.map(\.id) == reversed }, "the tab order follows")
        mirrorWork.closeTab(first)
        XCTAssertTrue(runLoop(until: 3.0) { !work.tabs.contains { $0.id == first } && same() }, "a tab closed in the mirror leaves the source")

        // Sessions: made in the source, renamed in the mirror, reordered in the source. The app's
        // New Session makes it on this Mac's server (`sessionFactory`, `FugueServerRuntime`), which
        // a test has none of: it is made on the session's own server instead, as the factory would.
        work.sessionFactory = nil
        let made = work.createSession(name: "made-here", cwd: "/tmp", select: false)
        XCTAssertNotNil(made.serverClient)
        XCTAssertTrue(runLoop(until: 3.0) { mirrorStore.session(for: made.controlID) != nil }, "a new session shows in the mirror")
        XCTAssertEqual(mirrorStore.sessions.map(\.controlID), store.sessions.map(\.controlID))
        XCTAssertTrue(mirror.model === mirrorWork, "the mirror keeps showing its session")
        _ = try mirrorDocs.setWorkspaceName("docs-renamed")
        XCTAssertTrue(runLoop(until: 3.0) { docs.workspaceName == "docs-renamed" }, "a session's name follows")
        XCTAssertTrue(store.moveSession(made.controlID, direction: -1))
        XCTAssertTrue(runLoop(until: 3.0) { mirrorStore.sessions.map(\.controlID) == store.sessions.map(\.controlID) },
                      "the session order follows: \(mirrorStore.sessions.map(\.workspaceName))")

        // Closed in the mirror: it leaves both windows and the server.
        mirrorStore.session(for: made.controlID)?.closeSession(made.controlID)
        XCTAssertTrue(runLoop(until: 3.0) { made.isClosed && store.session(for: made.controlID) == nil }, "a session closed in the mirror leaves the source")
        XCTAssertFalse(try fugue.fetchState().sessions.contains { $0.uuid == made.controlID })

        // Typed in the mirror, shown in the source, and the other way round.
        let paneID = try XCTUnwrap(work.tabs.last?.paneIDs.first)
        let here = try XCTUnwrap(work.panes[paneID]), there = try XCTUnwrap(mirrorWork.panes[paneID])
        XCTAssertTrue(there.send(Data("echo from-mirror-$((6*7))\n".utf8), userInitiated: false))
        XCTAssertTrue(runLoop(until: 5.0) { here.viewportText().contains("from-mirror-42") }, "the source shows what the mirror typed")
        XCTAssertTrue(here.send(Data("echo from-source-$((5*5))\n".utf8), userInitiated: false))
        XCTAssertTrue(runLoop(until: 5.0) { there.viewportText().contains("from-source-25") }, "the mirror shows what the source typed")
    }

    /// Each window selects on its own: tabs and sessions chosen in one leave the other as it was.
    @MainActor
    func testEachWindowKeepsItsOwnSelection() throws {
        let (fugue, other) = try startServer()
        let (_, window, work, docs) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        let mirror = try XCTUnwrap(work.tearOffTab(work.tabs[1].id))
        let mirrorWork = try XCTUnwrap(mirror.model.sessionStore.session(for: work.controlID))
        let mirrorDocs = try XCTUnwrap(mirror.model.sessionStore.session(for: docs.controlID))

        mirrorWork.selectTab(work.tabs[0].id)
        XCTAssertEqual(mirrorWork.selectedTab, work.tabs[0].id)
        work.selectTab(work.tabs[1].id)
        _ = runLoop(until: 0.5) { false }
        XCTAssertEqual(mirrorWork.selectedTab, work.tabs[0].id, "the mirror keeps its tab")
        XCTAssertEqual(work.selectedTab, work.tabs[1].id, "the source keeps its tab")

        mirror.setActiveSession(mirrorDocs)
        XCTAssertTrue(mirror.model === mirrorDocs)
        XCTAssertTrue(window.model === work, "the source keeps showing its session")
        mirror.model.sessionStore.setCollapsed(true, for: work.controlID)
        XCTAssertFalse(work.sessionStore.isCollapsed(work.controlID), "collapsing is the window's own")
    }

    // MARK: - Terminal size

    /// The window used last sets the PTY size; the other draws the terminal at that size, as it
    /// does when the Web Shell resized it, until it is used again (typed into, resized or made key).
    @MainActor
    func testTheWindowUsedLastSetsTheTerminalSize() throws {
        let (fugue, other) = try startServer()
        let (delegate, window, work, _) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        // Kept off screen, so no view lays the terminals out but the steps below.
        let mirror = try XCTUnwrap(delegate.openMirrorWindow(of: window, showing: work.tabs[1].id, reveal: false))
        let mirrorWork = try XCTUnwrap(mirror.model.sessionStore.session(for: work.controlID))
        // A tab neither window shows, so no view lays it out but the steps below.
        let block = try other.newWindow(sessionID: work.serverSessionID, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        let paneID = try XCTUnwrap(WorkspaceModel.serverUUID(block.block_id, prefix: "block"))
        XCTAssertTrue(runLoop(until: 3.0) { work.panes[paneID] != nil && mirrorWork.panes[paneID] != nil })
        let big = try XCTUnwrap(work.panes[paneID]), small = try XCTUnwrap(mirrorWork.panes[paneID])
        // Each window lays its view out at its own size (TerminalView.resizeGrid).
        func layOut(_ pane: TerminalPane, _ columns: UInt16, _ rows: UInt16) {
            pane.recordDesktopSize(columns: columns, rows: rows, cellWidth: 18, cellHeight: 40)
            if pane.gridOwner == .desktop { pane.resize(columns: columns, rows: rows, cellWidth: 18, cellHeight: 40) }
        }
        func ptySize() -> (UInt16, UInt16)? {
            guard let block = try? fugue.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks).first(where: { $0.uuid == paneID }) else { return nil }
            return (block.cols, block.rows)
        }
        layOut(big, 120, 40)
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (120, 40) } ?? false })
        layOut(small, 70, 20)
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (70, 20) } ?? false }, "the mirror, used last, sets the size")
        XCTAssertTrue(runLoop(until: 3.0) { big.gridOwner == .server && big.currentGridSize == (70, 20) },
                      "the source draws the mirror's size: \(big.currentGridSize), \(big.gridOwner)")
        XCTAssertEqual(small.gridOwner, .desktop)

        // The source made key again (`WorkspaceWindow.claimTerminalSizes`) takes its size back;
        // the mirror then draws it.
        big.claimServerResizedGrid()
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (120, 40) } ?? false }, "the source, made key, sets the size")
        XCTAssertTrue(runLoop(until: 3.0) { small.gridOwner == .server && small.currentGridSize == (120, 40) })
        XCTAssertEqual(big.gridOwner, .desktop)
        small.claimServerResizedGrid()
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (70, 20) } ?? false })
        XCTAssertTrue(runLoop(until: 3.0) { big.gridOwner == .server && big.currentGridSize == (70, 20) })
        big.claimServerResizedGrid()
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (120, 40) } ?? false })
        XCTAssertTrue(runLoop(until: 3.0) { small.gridOwner == .server })
        big.claimServerResizedGrid()
        XCTAssertEqual(big.gridOwner, .desktop, "claiming a size it has already changes nothing")

        // Typing in the mirror takes it back again.
        small.markDesktopInteraction()
        XCTAssertTrue(runLoop(until: 3.0) { ptySize().map { $0 == (70, 20) } ?? false }, "typing in the mirror sets the size")
        XCTAssertTrue(runLoop(until: 3.0) { big.gridOwner == .server })
    }

    // MARK: - Closing

    /// Closing one of two mirror windows ends nothing: the other keeps every session, tab and
    /// terminal. Closing the last window detaches its server sessions, as closing a window does.
    @MainActor
    func testClosingOneMirrorEndsNothing() throws {
        let (fugue, other) = try startServer()
        let (delegate, window, work, docs) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        let blocks = try fugue.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks).count
        let before = tabIDs(work.sessionStore)

        // The mirror closes: the source is as it was.
        let mirror = try XCTUnwrap(work.tearOffTab(work.tabs[1].id))
        let mirrorWork = try XCTUnwrap(mirror.model.sessionStore.session(for: work.controlID))
        XCTAssertTrue(mirror.windowShouldClose(mirror), "nothing to ask: no terminal ends")
        mirror.close()
        XCTAssertTrue(mirrorWork.isClosed)
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertNil(work.sessionStore.mirrorGroup, "the source shows its sessions alone again")
        XCTAssertFalse(work.isClosed); XCTAssertFalse(docs.isClosed)
        XCTAssertEqual(tabIDs(work.sessionStore), before)
        XCTAssertTrue(work.panes.values.allSatisfy { !$0.isClosed && $0.serverBlockID != nil })
        _ = runLoop(until: 0.3) { false }
        XCTAssertEqual(try fugue.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks).count, blocks, "the server ends nothing")

        // The source closes: the mirror keeps everything and still follows the server.
        let second = try XCTUnwrap(work.tearOffTab(work.tabs[0].id))
        let secondStore = second.model.sessionStore
        window.close()
        XCTAssertTrue(work.isClosed)
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertEqual(tabIDs(secondStore), before)
        XCTAssertTrue(secondStore.sessions.allSatisfy { !$0.isClosed && !$0.isMirrorReplica })
        let secondWork = try XCTUnwrap(secondStore.session(for: work.controlID))
        _ = try other.newWindow(sessionID: secondWork.serverSessionID, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        XCTAssertTrue(runLoop(until: 3.0) { secondWork.tabs.count == 3 }, "the mirror left alone still follows")

        // The last window closes: its server sessions detach and go on, as before.
        second.close()
        XCTAssertTrue(delegate.windows.isEmpty)
        _ = runLoop(until: 0.3) { false }
        XCTAssertEqual(Set(try fugue.fetchState().sessions.map(\.label)), ["work", "docs"])
    }

    /// A session closed elsewhere (the CLI, Deck) leaves both windows.
    @MainActor
    func testASessionClosedElsewhereLeavesBothWindows() throws {
        let (fugue, other) = try startServer()
        let (_, _, work, docs) = try makeFugue(fugue, other: other, defaults: try makeDefaults())
        let mirror = try XCTUnwrap(work.tearOffTab(work.tabs[1].id))
        let mirrorDocs = try XCTUnwrap(mirror.model.sessionStore.session(for: docs.controlID))
        other.destroySession(sessionID: docs.serverSessionID)
        XCTAssertTrue(runLoop(until: 3.0) { docs.isClosed && mirrorDocs.isClosed }, "both windows let it go")
        XCTAssertEqual(work.sessionStore.sessions.map(\.controlID), [work.controlID])
        XCTAssertEqual(mirror.model.sessionStore.sessions.map(\.controlID), [work.controlID])
    }

    // MARK: - Restore

    /// The snapshot saves the sessions once, and the mirror as a window naming the one it mirrors
    /// with what it showed. Restored, the sessions are made once on the server and the mirror opens
    /// on them again, with its own selection.
    @MainActor
    func testRestoreReopensTheMirrorWithoutDuplicatingSessions() throws {
        let (fugue, other) = try startServer()
        let defaults = try makeDefaults()
        let (delegate, _, work, docs) = try makeFugue(fugue, other: other, defaults: defaults)
        let mirror = try XCTUnwrap(work.tearOffTab(work.tabs[1].id))
        let mirrorStore = mirror.model.sessionStore
        mirror.setActiveSession(try XCTUnwrap(mirrorStore.session(for: docs.controlID)))

        let snapshot = delegate.sessionRestoreSnapshot()
        XCTAssertEqual(snapshot.windows.count, 2)
        let saved = snapshot.windows.filter { $0.mirrorOf == nil }
        XCTAssertEqual(saved.count, 1, "the sessions are saved once")
        XCTAssertEqual(saved[0].sessions.map(\.name), ["work", "docs"])
        let mirrorRecord = try XCTUnwrap(snapshot.windows.first { $0.mirrorOf != nil })
        XCTAssertTrue(mirrorRecord.sessions.isEmpty)
        XCTAssertEqual(snapshot.windows.firstIndex(of: saved[0]), mirrorRecord.mirrorOf)
        XCTAssertEqual(mirrorRecord.activeSession, 1, "the mirror showed docs")
        XCTAssertEqual(mirrorRecord.mirrorSelectedTabs, [1, 0], "the mirror showed work's second tab")
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(SessionRestoreSnapshot.self, from: data), snapshot)
        let plain = try JSONEncoder().encode(saved[0])
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("mirrorOf"), "a plain window's record is unchanged")

        // A fresh server: everything ended. Restoring makes each session once.
        for window in Array(delegate.windows) { window.close() }
        for session in try fugue.fetchState().sessions { fugue.destroySession(sessionID: session.session_id) }
        XCTAssertTrue(runLoop(until: 3.0) { ((try? fugue.fetchState().sessions.count) ?? 1) == 0 })

        XCTAssertEqual(delegate.restoreSessionsOnServer(snapshot, client: fugue), 2)
        XCTAssertEqual(try fugue.fetchState().sessions.map(\.label).sorted(), ["docs", "work"], "no session is made twice")
        XCTAssertEqual(delegate.windows.count, 2)
        let restored = delegate.windows[0], restoredMirror = delegate.windows[1]
        XCTAssertTrue(restored.model.sessionStore.mirrorStores.first === restoredMirror.model.sessionStore, "restored as a mirror")
        XCTAssertEqual(restoredMirror.model.sessionStore.sessions.map(\.controlID), restored.model.sessionStore.sessions.map(\.controlID))
        XCTAssertEqual(restoredMirror.model.workspaceName, "docs", "the mirror shows what it showed")
        let restoredWork = try XCTUnwrap(restoredMirror.model.sessionStore.sessions.first)
        XCTAssertEqual(restoredWork.tabs.count, 2)
        XCTAssertEqual(restoredWork.selectedTab, restoredWork.tabs[1].id, "with its own tab")
        XCTAssertEqual(restored.model.workspaceName, "work")
    }
}
