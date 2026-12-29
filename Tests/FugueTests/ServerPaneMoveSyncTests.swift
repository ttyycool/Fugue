import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Panes moved in the app, in a session whose terminals run in `fugue-server`, move on the
/// server too, with the layouts the app drew, so the Web Shell shows them where the app does; and
/// a move made on the server (the Web Shell's pane drag) shows in the app
/// (`WorkspaceServerPaneMoves.swift`).
final class ServerPaneMoveSyncTests: XCTestCase {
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

    private func view(_ client: FugueServerClient, _ model: WorkspaceModel) throws -> ServerSessionSnapshotDTO {
        try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": model.serverSessionID])
    }

    private func serverWindow(_ client: FugueServerClient, _ model: WorkspaceModel, _ tab: UUID) throws -> ServerWindowSnapshotDTO {
        try XCTUnwrap(try view(client, model).windows.first { $0.uuid == tab }, "the server has no window for tab \(tab)")
    }

    /// The server's layout of `tab` is the app's, split ids and ratios included.
    private func assertServerHasAppLayout(_ client: FugueServerClient, _ model: WorkspaceModel, _ tabID: UUID,
                                          file: StaticString = #filePath, line: UInt = #line) throws {
        let tab = try XCTUnwrap(model.tabs.first { $0.id == tabID }, file: file, line: line)
        let window = try serverWindow(client, model, tabID)
        XCTAssertEqual(window.layout, model.serverLayoutDTO(tab.layout), "tab \(tabID)", file: file, line: line)
        XCTAssertEqual(window.focused_block_id, model.panes[tab.focused]?.serverBlockID, file: file, line: line)
    }

    private func reconcile(_ client: FugueServerClient, _ model: WorkspaceModel) throws {
        model.reconcileServerSession(try view(client, model), client: client)
    }

    @MainActor
    func testPaneMovesGoBothWays() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let stateDir = URL(fileURLWithPath: "/tmp/fg-pm-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        let suite = TestDefaults.name("fugue-server-pane-moves-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dto = try client.createSession(label: "moves", cwd: "/tmp", command: ["/bin/sh"])
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: dto.uuid, serverClient: client)
        model.terminalSession.startupCommand = "/bin/sh"
        model.animationStyle = .off
        model.attachToServerSession(dto, client: client)
        let window = WorkspaceWindow(model: model)
        defer { window.close(); model.closeAll() }
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.makeKeyAndOrderFront(nil)
        _ = runLoop(until: 0.2) { false }
        let first = try XCTUnwrap(model.focusedPane?.id)
        let tab1 = try XCTUnwrap(model.selectedTab)
        let second = try XCTUnwrap(model.split(.right)).id
        _ = runLoop(until: 0.2) { false }

        // The pane drag inside a tab: the second pane dropped on the first one's upper edge. The
        // server has the app's layout at once (its split id and the balanced ratio), and the
        // snapshot the move's events fetch keeps it.
        let payload = try XCTUnwrap(model.beginPaneDrag(second))
        XCTAssertTrue(model.dropPane(payload, target: first, placement: .up))
        guard case let .split(divider, axis, _, _, _)? = model.currentTab?.layout else { return XCTFail("no split") }
        XCTAssertEqual(axis, .rows)
        try assertServerHasAppLayout(client, model, tab1)
        try reconcile(client, model)
        guard case let .split(kept, _, _, top, _)? = model.currentTab?.layout else { return XCTFail("the move was undone") }
        XCTAssertEqual(kept, divider)
        XCTAssertEqual(top.panes, [second])

        // A snapshot fetched before a move from here, applied after it, does not put the pane back.
        let stale = try view(client, model)
        try model.swapPanes(first, second)
        model.reconcileServerSession(stale, client: client)
        XCTAssertEqual(model.currentTab?.layout.panes, [first, second], "a stale snapshot undid the swap")
        try assertServerHasAppLayout(client, model, tab1)

        // Move Pane to New Tab: the server's new window is the app's new tab (same id).
        model.focus(second)
        model.movePaneToNewTab(second)
        XCTAssertEqual(model.tabs.count, 2)
        let tab2 = try XCTUnwrap(model.tabs.last?.id)
        XCTAssertEqual(try view(client, model).windows.map(\.uuid), [tab1, tab2])
        try assertServerHasAppLayout(client, model, tab1)
        try assertServerHasAppLayout(client, model, tab2)
        try reconcile(client, model)
        XCTAssertEqual(model.tabs.map(\.id), [tab1, tab2])
        XCTAssertEqual(model.tabs.map(\.paneIDs), [[first], [second]])

        // Move Pane to Tab: a third pane of the first tab joins the second beside its focused pane.
        model.selectTab(tab1)
        let third = try XCTUnwrap(model.split(.right)).id
        _ = runLoop(until: 0.2) { false }
        XCTAssertTrue(model.canMovePaneToTab(tab2, pane: third))
        model.movePaneToTab(tab2, pane: third)
        XCTAssertEqual(model.selectedTab, tab2)
        try assertServerHasAppLayout(client, model, tab1)
        try assertServerHasAppLayout(client, model, tab2)
        try reconcile(client, model)
        XCTAssertEqual(model.tabs.first { $0.id == tab2 }?.layout.panes, [second, third])

        // The pane drag onto another tab in the strip: it joins that tab on both sides.
        _ = runLoop(until: 0.2) { false }
        let toFirst = try XCTUnwrap(model.beginPaneDrag(third))
        XCTAssertTrue(model.dropPaneOnTabStrip(toFirst, destinationTab: tab1))
        XCTAssertEqual(model.selectedTab, tab1)
        try assertServerHasAppLayout(client, model, tab1)
        try assertServerHasAppLayout(client, model, tab2)

        // ...and onto the strip's empty end: a new tab on both sides, under the app's id.
        _ = runLoop(until: 0.2) { false }
        let toNew = try XCTUnwrap(model.beginPaneDrag(third))
        XCTAssertTrue(model.dropPaneOnTabStrip(toNew, destinationTab: nil))
        XCTAssertEqual(model.tabs.count, 3)
        let tab3 = try XCTUnwrap(model.tabs.last?.id)
        XCTAssertEqual(try view(client, model).windows.map(\.uuid), [tab1, tab2, tab3])
        try assertServerHasAppLayout(client, model, tab1)
        try assertServerHasAppLayout(client, model, tab3)

        // A tab's only pane moved to another tab: its window closes on the server too.
        model.selectTab(tab3)
        model.movePaneToTab(tab2, pane: third)
        XCTAssertEqual(model.tabs.map(\.id), [tab1, tab2])
        XCTAssertEqual(try view(client, model).windows.map(\.uuid), [tab1, tab2])
        try assertServerHasAppLayout(client, model, tab2)

        // A pane moved on the server (the Web Shell's pane drag) shows in the app: the moved
        // pane's split has the server's id, which is a UUID the app keeps.
        _ = runLoop(until: Self.settleAfterMoves) { false }
        let tab2Panes = try XCTUnwrap(model.tabs.first { $0.id == tab2 }?.paneIDs)
        XCTAssertEqual(Set(tab2Panes), [second, third])
        let blockSecond = try XCTUnwrap(model.panes[second]?.serverBlockID)
        let blockThird = try XCTUnwrap(model.panes[third]?.serverBlockID)
        _ = try client.callRaw(method: "block.move", params: ["block_id": blockThird, "target_block_id": blockSecond, "direction": "up"])
        try reconcile(client, model)
        let moved = try XCTUnwrap(model.tabs.first { $0.id == tab2 })
        guard case let .split(serverDivider, serverAxis, _, upper, _) = moved.layout else { return XCTFail("no split from the server") }
        XCTAssertEqual(serverAxis, .rows)
        XCTAssertEqual(upper.panes, [third])
        guard case let .split(serverSplitID, _, _, _, _) = try serverWindow(client, model, tab2).layout else { return XCTFail("no server split") }
        XCTAssertEqual(serverDivider.uuidString, serverSplitID, "the app keeps the server's split id")
        // ...and a later reconcile keeps the same divider id (it is not made up each time).
        try reconcile(client, model)
        guard case let .split(again, _, _, _, _)? = model.tabs.first(where: { $0.id == tab2 })?.layout else { return XCTFail("no split") }
        XCTAssertEqual(again, serverDivider)

        // The control API's swap of panes in two tabs: each takes the other's place on the server
        // too, and a snapshot afterwards keeps it.
        _ = runLoop(until: Self.settleAfterMoves) { false }
        let swapped = [[third], try XCTUnwrap(model.tabs.last?.paneIDs).map { $0 == third ? first : $0 }]
        try model.swapPanes(first, third)
        XCTAssertEqual(model.tabs.map(\.paneIDs), swapped)
        try assertServerHasAppLayout(client, model, tab1)
        try assertServerHasAppLayout(client, model, tab2)
        try reconcile(client, model)
        XCTAssertEqual(model.tabs.map(\.paneIDs), swapped, "the snapshot put the panes back")

        // A pane focused here goes first in the server's focus order of its tab (`window.note_focus`),
        // which stacks the tab's icons on the Web Shell as here.
        XCTAssertTrue(client.refreshFeatures()?.contains("focus_order.v1") == true)
        model.selectTab(tab2)
        let target = try XCTUnwrap(model.tabs.last?.paneIDs.first { $0 != model.tabs.last?.focused })
        model.focus(target)
        let targetBlock = try XCTUnwrap(model.panes[target]?.serverBlockID)
        func serverOrder() -> [String] {
            guard let raw = try? client.callRaw(method: "session.view", params: ["session_id": model.serverSessionID]),
                  let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let windows = object["windows"] as? [[String: Any]],
                  let window = windows.first(where: { ($0["window_id"] as? String) == "window:" + tab2.uuidString }) else { return [] }
            return window["recent_focus"] as? [String] ?? []
        }
        XCTAssertTrue(runLoop(until: 3) { serverOrder().first == targetBlock }, "\(serverOrder()) does not start with \(targetBlock)")

        // The app stacks the tab's icons by the server's order too, so a pane another client
        // focused (a Web Shell page's `noteFocus`) leads here as it does on the page, and a
        // snapshot keeps it there although the app's own focus stays where it was.
        try reconcile(client, model)
        XCTAssertEqual(model.tabs.last?.iconPaneIDs.first, target)
        let other = try XCTUnwrap(model.tabs.last?.paneIDs.first { $0 != target })
        let otherBlock = try XCTUnwrap(model.panes[other]?.serverBlockID)
        _ = try client.callRaw(method: "window.note_focus", params: ["block_id": otherBlock])
        XCTAssertTrue(runLoop(until: 3) { serverOrder().first == otherBlock })
        // The event `window.focus_noted` restacks at once, without a snapshot.
        model.receiveServerFocusNoted(window: "window:" + tab2.uuidString, block: otherBlock)
        XCTAssertEqual(model.tabs.last.map { Array($0.iconPaneIDs.prefix(2)) }, [other, target])
        try reconcile(client, model)
        XCTAssertEqual(model.tabs.last.map { Array($0.iconPaneIDs.prefix(2)) }, [other, target], "the server's order after a snapshot")
        XCTAssertEqual(model.tabs.last?.serverFocusOrder?.prefix(2).map { model.panes[$0]?.serverBlockID }, [otherBlock, targetBlock])
        // The other client focuses the pane this app has focused; then this app focuses the other
        // pane: first here at once, and on the server.
        let appFocused = try XCTUnwrap(model.tabs.last?.focused)
        let next = try XCTUnwrap(model.tabs.last?.paneIDs.first { $0 != appFocused })
        let appFocusedBlock = try XCTUnwrap(model.panes[appFocused]?.serverBlockID)
        let nextBlock = try XCTUnwrap(model.panes[next]?.serverBlockID)
        _ = try client.callRaw(method: "window.note_focus", params: ["block_id": appFocusedBlock])
        model.receiveServerFocusNoted(window: "window:" + tab2.uuidString, block: appFocusedBlock)
        XCTAssertEqual(model.tabs.last?.iconPaneIDs.first, appFocused)
        model.focus(next)
        XCTAssertEqual(model.tabs.last?.iconPaneIDs.first, next)
        XCTAssertTrue(runLoop(until: 3) { serverOrder().first == nextBlock }, "\(serverOrder())")
    }

    static let settleAfterMoves: TimeInterval = 0.3
}
