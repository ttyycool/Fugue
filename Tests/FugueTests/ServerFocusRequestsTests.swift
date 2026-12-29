import AppKit
import Foundation
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// fugue-server's `ui.focus` (ui_focus.v1): the `fugue` CLI's focus commands, served by the
/// server's control socket, select the tab and pane in the Terminal without raising it. Runs
/// against a real debug fugue-server (`cargo build --bin fugue-server` in server/).
final class ServerFocusRequestsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    @MainActor
    func testTheCLIsFocusCommandsMoveTheTerminalsSelection() throws {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-focus-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let control = stateDir.appendingPathComponent("control.sock").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", control,
            "--http-bind", "none", "--relay", "none",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }

        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        defer { client.disconnect() }
        XCTAssertTrue(runLoop(until: 5.0) { FileManager.default.fileExists(atPath: control) })
        let created = try client.createSession(label: "focus", cwd: "/tmp", command: ["/bin/sh"])
        let second = try client.newWindow(sessionID: created.session_id, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        let session = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": created.session_id])

        let suite = TestDefaults.name("fugue-focus-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        defer { model.closeAll() }
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        let delegate = AppDelegate()
        delegate.windows = [window]

        let firstTab = try XCTUnwrap(model.tabs.first?.id)
        model.selectTab(firstTab)
        let secondPane = try XCTUnwrap(WorkspaceModel.serverUUID(second.block_id, prefix: "block"))
        let secondTab = try XCTUnwrap(model.tabs.first { $0.paneIDs.contains(secondPane) }?.id)

        ServerFocusRequests.shared.defaults = defaults
        ServerFocusRequests.shared.start(delegate: delegate)
        NotificationCenter.default.post(name: FugueServerRuntime.didConnectNotification, object: client)

        // `fugue block focus BLOCK`, as the CLI sends it to the server's control socket.
        var request = LocalControlRequest(op: "call")
        request.method = "session.focus_block"
        request.args = ["block_id": .string(second.block_id)]
        _ = try UnixLineControlClient.exchange(request, path: control)
        XCTAssertTrue(runLoop(until: 3.0) { model.selectedTab == secondTab }, "the tab showing the block is selected")
        XCTAssertEqual(model.focusedPane?.id, secondPane)

        // `fugue window focus WINDOW` (by tab) and `fugue focus window:…` (the focus op).
        var byWindow = LocalControlRequest(op: "call")
        byWindow.method = "session.focus_window"
        byWindow.args = ["window_id": .string("window:" + firstTab.uuidString)]
        _ = try UnixLineControlClient.exchange(byWindow, path: control)
        XCTAssertTrue(runLoop(until: 3.0) { model.selectedTab == firstTab })
        _ = try UnixLineControlClient.exchange(LocalControlRequest(op: "focus", window: "window:" + secondTab.uuidString), path: control)
        XCTAssertTrue(runLoop(until: 3.0) { model.selectedTab == secondTab })

        // Turned off, the Terminal leaves its selection alone.
        defaults.set(false, forKey: ServerFocusRequests.enabledKey)
        _ = try UnixLineControlClient.exchange(byWindow, path: control)
        XCTAssertFalse(runLoop(until: 1.0) { model.selectedTab == firstTab })
        XCTAssertFalse(ServerFocusRequests.shared.focus(blockID: "block:" + UUID().uuidString, windowID: nil))
        ServerFocusRequests.shared.defaults = .standard
    }
}
