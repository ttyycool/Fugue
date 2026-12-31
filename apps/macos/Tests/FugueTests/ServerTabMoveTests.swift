import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Move Tab to with sessions whose terminals run in `fugue-server`: the server moves the window
/// too. Moved only in Fugue, the next rebuild of the old session from the server (any structural
/// event in it) brought the tab back, so it was listed in both sessions; and a tab moved to a new
/// session landed in a session the server did not know.
final class ServerTabMoveTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func resolveServerBinary() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private func windowIDs(_ client: FugueServerClient) throws -> [String: [UUID]] {
        Dictionary(uniqueKeysWithValues: try client.fetchState().sessions.map { ($0.session_id, $0.windows.map(\.uuid)) })
    }

    @MainActor
    func testMovingATabKeepsTheServerAndEverySessionInStep() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let stateDir = URL(fileURLWithPath: "/tmp/fg-mv-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5) { client.tryConnect() })
        defer { client.disconnect() }

        let suite = TestDefaults.name("fugue-server-move-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceSessionStore()
        func attach(_ label: String) throws -> WorkspaceModel {
            let dto = try client.createSession(label: label, cwd: "/tmp", command: ["/bin/sh"])
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                       controlID: dto.uuid, serverClient: client)
            model.terminalSession.startupCommand = "/bin/sh"
            model.attachToServerSession(dto, client: client)
            return model
        }
        let main = try attach("qa-main")
        let other = try attach("other")
        var made: [WorkspaceModel] = []
        defer { (made + [main, other]).forEach { $0.closeAll() } }
        main.newTab()
        main.newTab()
        XCTAssertEqual(main.tabs.count, 3)
        let ids = main.tabs.map(\.id)
        XCTAssertEqual(main.selectedTab, ids[2])

        // Move Tab to ▸ New Session, as Fugue Agents asks (no selection change).
        let fresh = try XCTUnwrap(main.moveTabToNewSession(ids[1], select: false))
        made.append(fresh)
        XCTAssertNotNil(fresh.serverClient, "the new session follows the server")
        XCTAssertEqual(fresh.tabs.map(\.id), [ids[1]])
        XCTAssertEqual(main.tabs.map(\.id), [ids[0], ids[2]])
        XCTAssertEqual(main.selectedTab, ids[2], "the old session keeps its selected tab")
        var server = try windowIDs(client)
        XCTAssertEqual(server[main.serverSessionID], [ids[0], ids[2]])
        XCTAssertEqual(server[fresh.serverSessionID], [ids[1]])
        XCTAssertEqual(fresh.serverSessionID, "session:" + fresh.controlID.uuidString)
        let movedPane = try XCTUnwrap(fresh.tabs.first?.paneIDs.first.flatMap { fresh.panes[$0] })
        XCTAssertTrue(movedPane.isServerBacked)
        XCTAssertFalse(movedPane.isClosed, "the moved terminal keeps running")

        // Something happens in the old session (a new tab), so Fugue rebuilds it from the server:
        // the moved tab stays out of it.
        main.newTab()
        XCTAssertTrue(runLoop(until: 3) { main.tabs.count == 3 })
        _ = runLoop(until: 0.5) { false }
        let rebuilt = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                               params: ["session_id": main.serverSessionID])
        main.reconcileServerSession(rebuilt, client: client)
        XCTAssertFalse(main.tabs.contains { $0.id == ids[1] }, "the moved tab came back into its old session")
        XCTAssertEqual(store.sessions.filter { $0.tabs.contains { $0.id == ids[1] } }.map(\.controlID), [fresh.controlID])

        // Move Tab to another session on the same server.
        XCTAssertTrue(main.moveTab(ids[2], to: other))
        server = try windowIDs(client)
        XCTAssertFalse(server[main.serverSessionID]?.contains(ids[2]) ?? true)
        XCTAssertEqual(server[other.serverSessionID]?.last, ids[2])
        let otherRebuilt = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                    params: ["session_id": other.serverSessionID])
        other.reconcileServerSession(otherRebuilt, client: client)
        XCTAssertEqual(other.tabs.last?.id, ids[2])
        XCTAssertEqual(store.sessions.filter { $0.tabs.contains { $0.id == ids[2] } }.count, 1)

        // A session of Fugue's own terminals takes no server tab (the server could not carry it),
        // and Move Tab to does not list it.
        let local = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        local.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        made.append(local)
        XCTAssertFalse(main.canMoveTabs(to: local))
        XCTAssertFalse(main.moveTab(ids[0], to: local))
        XCTAssertFalse(main.tabMoveDestinations.here.contains { $0 === local })
        XCTAssertTrue(main.tabMoveDestinations.here.contains { $0 === other })
        XCTAssertTrue(main.tabs.contains { $0.id == ids[0] })
    }

    /// Move Tab Up / Down, a dragged tab, Move Session Up / Down and a dragged session change the
    /// order on fugue-server too: Fugue rebuilds a session from the server after any change in it
    /// (and lists the server's sessions in its order when it attaches), and the tabs used to jump
    /// back to the server's order then.
    @MainActor
    func testReorderingTabsAndSessionsSticksOnTheServer() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let stateDir = URL(fileURLWithPath: "/tmp/fg-ro-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5) { client.tryConnect() })
        defer { client.disconnect() }

        let suite = TestDefaults.name("fugue-server-reorder-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceSessionStore()
        func attach(_ label: String) throws -> WorkspaceModel {
            let dto = try client.createSession(label: label, cwd: "/tmp", command: ["/bin/sh"])
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                       controlID: dto.uuid, serverClient: client)
            model.terminalSession.startupCommand = "/bin/sh"
            model.attachToServerSession(dto, client: client)
            return model
        }
        let main = try attach("main")
        let second = try attach("second")
        let third = try attach("third")
        // A session of Fugue's own terminals, between the server's in the sidebar.
        let local = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        defer { [main, second, third, local].forEach { $0.closeAll() } }
        main.newTab()
        main.newTab()
        let ids = main.tabs.map(\.id)
        XCTAssertEqual(ids.count, 3)

        func serverWindows(_ model: WorkspaceModel) throws -> [UUID] {
            try client.fetchState().sessions.first { $0.uuid == model.controlID }?.windows.map(\.uuid) ?? []
        }
        func rebuild(_ model: WorkspaceModel) throws {
            let snapshot = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                    params: ["session_id": model.serverSessionID])
            model.reconcileServerSession(snapshot, client: client)
        }

        // Move Tab Up on the last tab, then a rebuild from the server.
        XCTAssertTrue(main.moveTab(-1, tab: ids[2]))
        XCTAssertEqual(main.tabs.map(\.id), [ids[0], ids[2], ids[1]])
        XCTAssertEqual(try serverWindows(main), [ids[0], ids[2], ids[1]])
        try rebuild(main)
        XCTAssertEqual(main.tabs.map(\.id), [ids[0], ids[2], ids[1]], "Move Tab Up was undone by a rebuild")

        // A tab dragged to the front; then something happens in the session (a new tab), and the
        // rebuild it brings keeps the order.
        XCTAssertTrue(main.applyTabOrder([ids[1], ids[0], ids[2]]))
        XCTAssertEqual(try serverWindows(main), [ids[1], ids[0], ids[2]])
        main.newTab()
        XCTAssertTrue(runLoop(until: 3) { main.tabs.count == 4 })
        _ = runLoop(until: 0.5) { false }
        try rebuild(main)
        XCTAssertEqual(Array(main.tabs.map(\.id).prefix(3)), [ids[1], ids[0], ids[2]], "the dragged order was undone by a rebuild")

        // Sessions: Move Session Up on the last, a session dragged; the server lists its own
        // sessions in Fugue's order, Fugue's own session aside.
        func serverSessions() throws -> [UUID] {
            let known = Set([main, second, third].map(\.controlID))
            return try client.fetchState().sessions.map(\.uuid).filter { known.contains($0) }
        }
        XCTAssertEqual(store.sessions.map(\.controlID), [main, second, third, local].map(\.controlID))
        XCTAssertTrue(store.moveSession(third.controlID, direction: -1))
        XCTAssertEqual(store.sessions.map(\.controlID), [main, third, second, local].map(\.controlID))
        XCTAssertEqual(try serverSessions(), [main, third, second].map(\.controlID))
        XCTAssertTrue(store.moveSession(local.controlID, direction: -1))
        XCTAssertEqual(store.sessions.map(\.controlID), [main, third, local, second].map(\.controlID))
        XCTAssertEqual(try serverSessions(), [main, third, second].map(\.controlID), "a move past Fugue's own session changes no server order")
        main.applySessionOrder([second, local, main, third].map(\.controlID))
        XCTAssertEqual(store.sessions.map(\.controlID), [second, local, main, third].map(\.controlID))
        XCTAssertEqual(try serverSessions(), [second, main, third].map(\.controlID))

        // A server that will not take the order refuses the move, as an older server without
        // the methods does: nothing moves. Here it no longer has the session, then it is gone.
        let before = main.tabs.map(\.id)
        try client.callRaw(method: "session.destroy", params: ["session_id": main.serverSessionID])
        XCTAssertFalse(main.moveTab(1, tab: before[0]))
        XCTAssertFalse(main.applyTabOrder(before.reversed()))
        XCTAssertEqual(main.tabs.map(\.id), before)
        client.disconnect()
        let order = store.sessions.map(\.controlID)
        XCTAssertFalse(store.moveSession(third.controlID, direction: -1))
        XCTAssertEqual(store.sessions.map(\.controlID), order)
    }
}
