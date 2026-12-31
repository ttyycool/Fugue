import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// fugue-server's `ui.reveal` (contract C4, Fugue Agents' "Show in Terminal"): Fugue brings the
/// tab and pane showing the block to the front. Runs against a real debug fugue-server
/// (`cargo build --bin fugue-server` in server/).
final class ServerRevealRequestsTests: XCTestCase {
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
    func testARevealRequestSelectsTheTabShowingTheBlock() throws {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-reveal-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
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
        let created = try client.createSession(label: "reveal", cwd: "/tmp", command: ["/bin/sh"])
        let second = try client.newWindow(sessionID: created.session_id, cwd: "/tmp", command: ["/bin/sh"], focus: false)
        let session = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": created.session_id])
        XCTAssertEqual(session.windows.count, 2)

        let suite = TestDefaults.name("fugue-reveal-\(UUID().uuidString)")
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
        XCTAssertNotEqual(secondTab, firstTab)

        // Listening on this connection, as when the app connects to its server.
        ServerRevealRequests.shared.start(delegate: delegate)
        NotificationCenter.default.post(name: FugueServerRuntime.didConnectNotification, object: client)

        // Another client (Fugue Agents) asks for the second tab's block.
        _ = try client.callRaw(method: "ui.reveal", params: ["block_id": second.block_id, "client": "deck"])
        XCTAssertTrue(runLoop(until: 3.0) { model.selectedTab == secondTab }, "the tab showing the block is selected")
        XCTAssertEqual(model.focusedPane?.id, secondPane)

        // A block this Fugue does not show changes nothing.
        model.selectTab(firstTab)
        XCTAssertFalse(ServerRevealRequests.shared.reveal(blockID: "block:" + UUID().uuidString))
        XCTAssertEqual(model.selectedTab, firstTab)
    }
}
