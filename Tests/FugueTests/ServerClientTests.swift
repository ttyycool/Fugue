import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

final class ServerClientTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func resolveServerBinaryForTest() -> String? {
        let fileURL = URL(fileURLWithPath: #filePath)
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    func testSwiftFrontendAttachDetachReattachWithRustServer() throws {
        guard let serverBin = resolveServerBinaryForTest() else {
            throw XCTSkip("fugue-server binary not built yet")
        }

        let shortID = String(UUID().uuidString.prefix(8))
        let stateDir = URL(fileURLWithPath: "/tmp/fg-sw-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let socketPath = stateDir.appendingPathComponent("server.sock").path
        let controlPath = stateDir.appendingPathComponent("control.sock").path

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", socketPath,
            "--control-socket", controlPath,
            "--http-bind", "127.0.0.1:0",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }

        // Wait for server.sock to come up
        let clientA = FugueServerClient(stateDirectory: stateDir)
        let connectedA = runLoop(until: 5.0) { clientA.tryConnect() }
        XCTAssertTrue(connectedA, "Client A failed to connect to fugue-server")

        // 1. Create a persistent session + attach WorkspaceModel A
        let sessionDTO = try clientA.createSession(label: "m1-persist", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let storeA = WorkspaceSessionStore()
        let modelA = WorkspaceModel(
            cwd: "/tmp",
            defaults: .app,
            startShell: false,
            sessionStore: storeA,
            controlID: sessionDTO.uuid,
            serverClient: clientA
        )
        modelA.attachToServerSession(sessionDTO, client: clientA)

        guard let paneA = modelA.focusedPane else {
            XCTFail("Expected focused pane after attaching to server session")
            return
        }
        XCTAssertTrue(paneA.isServerBacked)

        // Wait for initial snapshot and then send a marker command
        paneA.send(Data("echo SWIFT_RUST_M1_SURVIVED\n".utf8))
        let sawLive = runLoop(until: 5.0) {
            paneA.capture().contains("SWIFT_RUST_M1_SURVIVED")
        }
        XCTAssertTrue(sawLive, "Expected live output in pane A; got: \(paneA.capture())")

        // 2. Detach frontend A completely (simulating quitting Fugue.app!)
        modelA.detachAll()
        clientA.disconnect()
        XCTAssertTrue(modelA.isClosed)
        XCTAssertTrue(paneA.isClosed)

        // 3. Fresh frontend Client B reconnects and reattaches to the SAME live server session
        let clientB = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(clientB.tryConnect(), "Client B failed to connect to fugue-server")
        let serverState = try clientB.fetchState()
        XCTAssertEqual(serverState.sessions.count, 1)
        XCTAssertEqual(serverState.sessions[0].label, "m1-persist")

        let storeB = WorkspaceSessionStore()
        let modelB = WorkspaceModel(
            cwd: "/tmp",
            defaults: .app,
            startShell: false,
            sessionStore: storeB,
            controlID: serverState.sessions[0].uuid,
            serverClient: clientB
        )
        modelB.attachToServerSession(serverState.sessions[0], client: clientB)

        guard let paneB = modelB.focusedPane else {
            XCTFail("Expected focused pane after reattaching")
            return
        }

        // GHOSTSNP snapshot must restore SWIFT_RUST_M1_SURVIVED into paneB's CTerminal!
        let restored = runLoop(until: 5.0) {
            paneB.capture().contains("SWIFT_RUST_M1_SURVIVED")
        }
        XCTAssertTrue(restored, "Expected GHOSTSNP snapshot to restore prior output; got: \(paneB.capture())")

        // 4. Test server-backed newTab & Feishu RPC (config/status/web link hosted on Rust server)
        let tab2Pane = modelB.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/bin/sh"]), label: "second-tab")
        XCTAssertNotNil(tab2Pane)
        XCTAssertTrue(tab2Pane?.isServerBacked == true)
        let afterNewTab = try clientB.fetchState()
        XCTAssertEqual(afterNewTab.sessions[0].windows.count, 2)

        let feishuCfg = try clientB.feishuGetConfig()
        XCTAssertFalse(feishuCfg.enabled)
        let feishuStatus = try clientB.feishuStatus()
        XCTAssertEqual(feishuStatus.connection_state, "disabled")
        if let bid = paneB.serverBlockID {
            let link = try clientB.feishuCreateWebLink(blockID: bid, writable: true)
            // Web terminal pages are addressed by the block UUID in lower case, without the
            // `block:` prefix (fugue-feishu `web_terminal::page_id`).
            let pageID = (bid.split(separator: ":", maxSplits: 1).last.map(String.init) ?? bid).lowercased()
            XCTAssertTrue(link.url.contains("/s/\(pageID)?ticket="), link.url)
            XCTAssertTrue(link.writable)
        } else {
            XCTFail("Expected serverBlockID on paneB")
        }

        // 5. Verify server.info RPC reports live counts & mobile URL, then graceful server.shutdown
        let info = try clientB.fetchServerInfo()
        XCTAssertEqual(info.session_count, 1)
        XCTAssertEqual(info.window_count, 2)
        XCTAssertEqual(info.block_count, 2)
        XCTAssertNotNil(info.mobile_url)
        XCTAssertTrue(info.mobile_url?.contains("/mobile") == true)

        // 6. Explicit closeAll destroys session on server
        modelB.closeAll()
        let afterDestroy = try clientB.fetchState()
        XCTAssertEqual(afterDestroy.sessions.count, 0)

        // 7. Graceful shutdown via server.shutdown RPC exits the server process cleanly
        try clientB.requestServerShutdown()
        clientB.disconnect()
        let exited = runLoop(until: 4.0) { !proc.isRunning }
        XCTAssertTrue(exited, "Expected fugue-server to exit cleanly after server.shutdown RPC")
    }

    func testLiveMultiClientSyncUpdatesWorkspaceModel() throws {
        guard let serverBin = resolveServerBinaryForTest() else {
            throw XCTSkip("fugue-server binary not built yet")
        }

        let shortID = String(UUID().uuidString.prefix(8))
        let stateDir = URL(fileURLWithPath: "/tmp/fg-sync-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let socketPath = stateDir.appendingPathComponent("server.sock").path
        let controlPath = stateDir.appendingPathComponent("control.sock").path

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", socketPath,
            "--control-socket", controlPath,
            "--http-bind", "127.0.0.1:0",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }

        let clientA = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { clientA.tryConnect() })
        let clientExternal = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(clientExternal.tryConnect())
        defer {
            clientA.disconnect()
            clientExternal.disconnect()
        }

        let sessionDTO = try clientA.createSession(label: "sync-test", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let storeA = WorkspaceSessionStore()
        let modelA = WorkspaceModel(
            cwd: "/tmp",
            defaults: .app,
            startShell: false,
            sessionStore: storeA,
            controlID: sessionDTO.uuid,
            serverClient: clientA
        )
        modelA.attachToServerSession(sessionDTO, client: clientA)
        XCTAssertEqual(modelA.tabs.count, 1)
        let originalPaneID = modelA.tabs[0].focused

        // Simulate an external client (Feishu / CLI / Mobile PWA) opening a new tab on the same session.
        let addedWindow = try clientExternal.newWindow(
            sessionID: sessionDTO.session_id,
            label: "from-mobile",
            cwd: "/tmp",
            command: ["/bin/sh"],
            cols: 80,
            rows: 24
        )

        let syncedAdd = runLoop(until: 5.0) {
            modelA.tabs.count == 2
        }
        XCTAssertTrue(syncedAdd, "Expected modelA to live-sync newly added remote tab; tabs=\(modelA.tabs.count)")
        XCTAssertEqual(modelA.tabs[0].focused, originalPaneID, "Existing pane must be preserved without recreation")
        XCTAssertEqual(modelA.tabs[1].label, "from-mobile")
        XCTAssertTrue(modelA.panes[modelA.tabs[1].focused]?.isServerBacked == true)

        // Simulate external client closing that remote tab.
        clientExternal.closeWindow(windowID: addedWindow.window_id)
        let syncedRemove = runLoop(until: 5.0) {
            modelA.tabs.count == 1
        }
        XCTAssertTrue(syncedRemove, "Expected modelA to live-sync remote tab closure; tabs=\(modelA.tabs.count)")
        XCTAssertEqual(modelA.tabs[0].focused, originalPaneID)

        modelA.closeAll()
    }
}
