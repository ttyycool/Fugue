import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Zoom and divider ratios of a session whose terminals run in `fugue-server` are the server's
/// too, so the Web Shell shows what the app shows and the app shows what the Web Shell changes
/// (`WorkspaceServerLayoutSync.swift`).
final class ServerLayoutSyncTests: XCTestCase {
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

    private func serverWindow(_ client: FugueServerClient, _ model: WorkspaceModel) throws -> ServerWindowSnapshotDTO {
        let view = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": model.serverSessionID])
        return try XCTUnwrap(view.windows.first)
    }

    private func rootSplit(_ layout: ServerLayoutNodeDTO) -> (id: String, ratio: Double)? {
        if case let .split(id, _, ratio, _, _) = layout { return (id, ratio) }
        return nil
    }

    @MainActor
    func testZoomAndRatiosGoBothWays() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let stateDir = URL(fileURLWithPath: "/tmp/fg-ls-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        let suite = TestDefaults.name("fugue-server-layout-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dto = try client.createSession(label: "layout", cwd: "/tmp", command: ["/bin/sh"])
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: dto.uuid, serverClient: client)
        model.terminalSession.startupCommand = "/bin/sh"
        model.attachToServerSession(dto, client: client)
        defer { model.closeAll() }
        let first = try XCTUnwrap(model.focusedPane?.id)

        // A split made here: the server's split has the divider's id.
        let added = try XCTUnwrap(model.split(.right))
        guard case let .split(divider, _, _, _, _)? = model.currentTab?.layout else { return XCTFail("no split") }
        XCTAssertEqual(rootSplit(try serverWindow(client, model).layout)?.id, divider.uuidString)

        // Zoom Pane here: the server's window has it zoomed.
        model.zoom(added.id)
        XCTAssertTrue(runLoop(until: 3) {
            (try? self.serverWindow(client, model).zoomed_block_id)?.flatMap { WorkspaceModel.serverUUID($0, prefix: "block") } == added.id
        }, "the server did not get the zoom")
        // Restored on the server (the Web Shell): the app restores it at the next snapshot.
        _ = runLoop(until: ServerLayoutSyncState.echoWindow) { false }
        _ = try client.callRaw(method: "block.zoom", params: ["block_id": added.serverBlockID ?? "", "zoom": false])
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        XCTAssertNil(model.zoomed)
        // Zoomed on the server: the app zooms the same pane.
        _ = try client.callRaw(method: "block.zoom", params: ["block_id": panesBlock(model, first), "zoom": true])
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        XCTAssertEqual(model.zoomed, first)
        model.zoom(first)
        XCTAssertNil(model.zoomed)

        // A divider moved here reaches the server; a snapshot taken meanwhile does not move it back.
        model.resizeDivider(divider, ratio: 0.3)
        let stale = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": model.serverSessionID])
        model.reconcileServerSession(stale, client: client)
        guard case let .split(_, _, kept, _, _)? = model.currentTab?.layout else { return XCTFail("no split") }
        XCTAssertEqual(kept, 0.3, accuracy: 1e-9)
        XCTAssertTrue(runLoop(until: 3) { abs((self.rootSplit((try? self.serverWindow(client, model).layout) ?? .terminal(blockID: ""))?.ratio ?? 0) - 0.3) < 1e-9 },
                      "the server did not get the ratio")

        // Moved on the server (a drag in the Web Shell): the app takes it.
        _ = runLoop(until: ServerLayoutSyncState.echoWindow + 0.1) { false }
        _ = try client.callRaw(method: "window.set_ratios", params: ["ratios": [divider.uuidString: 0.65]])
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        guard case let .split(_, _, ratio, _, _)? = model.currentTab?.layout else { return XCTFail("no split") }
        XCTAssertEqual(ratio, 0.65, accuracy: 1e-9)
        // ...and does not send it back.
        _ = runLoop(until: 0.4) { false }
        XCTAssertEqual(rootSplit(try serverWindow(client, model).layout)?.ratio ?? 0, 0.65, accuracy: 1e-9)
    }

    /// A pane floated, moved, minimized and docked here shows so on the server (the Web Shell reads
    /// it), and one floated on the server (by the Web Shell) floats here with the server's layer id.
    @MainActor
    func testFloatingPanesGoBothWays() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let stateDir = URL(fileURLWithPath: "/tmp/fg-lf-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        let suite = TestDefaults.name("fugue-server-floating-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dto = try client.createSession(label: "floating", cwd: "/tmp", command: ["/bin/sh"])
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: dto.uuid, serverClient: client)
        model.terminalSession.startupCommand = "/bin/sh"
        model.attachToServerSession(dto, client: client)
        defer { model.closeAll() }
        let first = try XCTUnwrap(model.focusedPane?.id)
        let added = try XCTUnwrap(model.split(.right))

        // Float Pane here: the server's window has a layer with the pane, under this app's group id,
        // and the anchor that docks it back beside the first pane.
        model.toggleFloating(added.id)
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        XCTAssertTrue(runLoop(until: 3) { (try? self.serverWindow(client, model).floating.first?.layer_id) == group.id.uuidString },
                      "the server did not get the float")
        let window = try serverWindow(client, model)
        XCTAssertEqual(window.layout, .terminal(blockID: panesBlock(model, first)))
        XCTAssertEqual(window.floating.first?.layout, .terminal(blockID: panesBlock(model, added.id)))
        XCTAssertEqual(window.floating.first?.anchors?.first?.siblings, [panesBlock(model, first)])
        // A snapshot keeps the group's id, and does not undo the float.
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        XCTAssertEqual(model.currentTab?.floating.first?.id, group.id)
        XCTAssertEqual(model.currentTab?.layout, .terminal(first))

        // Minimized here: so on the server.
        model.toggleMinimizeFloating()
        XCTAssertTrue(runLoop(until: 3) { (try? self.serverWindow(client, model).floating.first?.minimized) == true },
                      "the server did not get the minimize")

        // Docked on the server (the Web Shell): the app tiles it again beside the first pane.
        _ = runLoop(until: ServerLayoutSyncState.echoWindow + 0.1) { false }
        _ = try client.callRaw(method: "block.dock", params: ["block_id": panesBlock(model, added.id)])
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        XCTAssertEqual(model.currentTab?.floating.count, 0)
        XCTAssertEqual(model.currentTab?.layout.panes, [first, added.id])

        // Floated on the server: the app floats it under the server's layer id.
        _ = try client.callRaw(method: "block.float", params: ["block_id": panesBlock(model, added.id)])
        let layerID = try XCTUnwrap(try serverWindow(client, model).floating.first?.layer_id)
        model.reconcileServerSession(try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view",
                                                              params: ["session_id": model.serverSessionID]), client: client)
        XCTAssertEqual(model.currentTab?.floating.first?.id.uuidString, layerID)
        XCTAssertEqual(model.currentTab?.floating.first?.layout, .terminal(added.id))
        // ...and does not send it back changed.
        _ = runLoop(until: 0.4) { false }
        XCTAssertEqual(try serverWindow(client, model).floating.first?.layer_id, layerID)
    }

    func testTheFloatingSignatureNamesLayersPanesFramesAndMinimized() {
        let p1 = UUID(), p2 = UUID()
        var group = FloatingPaneGroup(layout: .terminal(p1), frame: NSRect(x: 0, y: 0, width: 0.5, height: 0.5), bounds: NSRect(x: 0, y: 0, width: 1, height: 1))
        let before = ServerLayoutSyncState.floatingSignature([group])
        XCTAssertTrue(before.hasPrefix(group.id.uuidString))
        group.minimized = true
        XCTAssertNotEqual(ServerLayoutSyncState.floatingSignature([group]), before)
        group.minimized = false
        group.layout = .split(UUID(), .rows, 0.3, .terminal(p1), .terminal(p2))
        let split = ServerLayoutSyncState.floatingSignature([group])
        group.layout = .split(UUID(), .rows, 0.6, .terminal(p1), .terminal(p2))
        XCTAssertEqual(ServerLayoutSyncState.floatingSignature([group]), split, "ratios go with window.set_ratios")
        XCTAssertEqual(ServerLayoutSyncState.floatingSignature([]), "")
    }

    private func panesBlock(_ model: WorkspaceModel, _ pane: UUID) -> String {
        model.panes[pane]?.serverBlockID ?? ""
    }

    func testOnlyRatiosThatDifferFromTheServersAreSent() {
        let a = UUID(), b = UUID(), c = UUID(), p1 = UUID(), p2 = UUID(), p3 = UUID(), p4 = UUID()
        let layout = PaneLayout.split(a, .columns, 0.4, .terminal(p1), .split(b, .rows, 0.5, .terminal(p2), .split(c, .columns, 0.5, .terminal(p3), .terminal(p4))))
        var state = ServerLayoutSyncState()
        state.serverRatios = [a: 0.5, b: 0.5]
        let changed = state.changedRatios(in: [WorkspaceTab(layout: layout, focused: p1)])
        // `a` moved; `b` did not; `c` is new to this app's record and goes too (the server skips ids it lacks).
        XCTAssertEqual(changed, [a: 0.4, c: 0.5])
        state.sentRatios[b] = (0.2, Date())
        guard case let .split(_, _, _, _, inner) = state.keepingSentRatios(layout), case let .split(_, _, kept, _, _) = inner else {
            return XCTFail("layout changed shape")
        }
        XCTAssertEqual(kept, 0.2, accuracy: 1e-9)
    }
}
