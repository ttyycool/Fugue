import AppKit
import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Sessions of an attached remote host, as this Mac's control socket lists them: marked with the
/// host, and their per-block data (conversation, git, files) answered by that host's server.
final class LocalControlRemoteHostTests: XCTestCase {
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

    private func resolveServerBinary() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private struct Fixture {
        let delegate: AppDelegate
        let windows: [WorkspaceWindow]
        let hostID: UUID
        let remoteModel: WorkspaceModel
        let remoteBlockID: String
        let localBlockID: String
    }

    /// A fugue-server standing in for a remote host, reached as RemoteHostManager reaches one
    /// (a client carrying the host's id and name), next to a session on this Mac.
    /// `inWindows`: false for a test that shows a pane in a view of its own.
    private func withFixture(inWindows: Bool = true, _ body: (Fixture) throws -> Void) throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-rh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let socket = stateDir.appendingPathComponent("server.sock").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", socket,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }

        let hostID = UUID()
        let remote = FugueServerClient(remoteHostID: hostID, remoteHostName: "DevBox")
        XCTAssertTrue(runLoop(until: 5) { remote.connectUnixSocket(path: socket) })
        defer { remote.disconnect() }

        let suite = TestDefaults.name("fugue-control-remote-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dto = try remote.createSession(label: "wispy-willow", cwd: "/tmp", command: ["/bin/sh"])
        let remoteModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                         controlID: dto.uuid, serverClient: remote)
        remoteModel.attachToServerSession(dto, client: remote)
        defer { remoteModel.closeAll() }
        let remotePane = try XCTUnwrap(remoteModel.panes.values.first)

        let localModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        localModel.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let localPane = try XCTUnwrap(localModel.focusedPane)

        let windows = inWindows ? [WorkspaceWindow(model: localModel), WorkspaceWindow(model: remoteModel)] : []
        defer { windows.forEach { $0.close() } }
        let delegate = AppDelegate()
        delegate.windows = windows
        try body(Fixture(
            delegate: delegate, windows: windows, hostID: hostID, remoteModel: remoteModel,
            remoteBlockID: "block:" + remotePane.id.uuidString, localBlockID: "block:" + localPane.id.uuidString
        ))
    }

    func testListingMarksRemoteHostSessionsAndBlocksOnly() throws {
        try withFixture { f in
            let router = LocalControlRouter(f.delegate)
            let sessions = try XCTUnwrap(try router.handle(LocalControlRequest(op: "list"))["sessions"] as? [[String: Any]])
            XCTAssertEqual(sessions.count, 2)
            let remoteID = "session:" + f.remoteModel.controlID.uuidString
            let remote = try XCTUnwrap(sessions.first { $0["session_id"] as? String == remoteID })
            let local = try XCTUnwrap(sessions.first { $0["session_id"] as? String != remoteID })
            XCTAssertEqual(remote["host_id"] as? String, f.hostID.uuidString)
            XCTAssertEqual(remote["host_name"] as? String, "DevBox")
            XCTAssertNil(local["host_id"])
            XCTAssertNil(local["host_name"])

            let remoteBlocks = (remote["windows"] as? [[String: Any]] ?? []).flatMap { $0["blocks"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(remoteBlocks.map { $0["block_id"] as? String }, [f.remoteBlockID])
            XCTAssertEqual(remoteBlocks.first?["host_id"] as? String, f.hostID.uuidString)
            let localBlocks = (local["windows"] as? [[String: Any]] ?? []).flatMap { $0["blocks"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(localBlocks.count, 1)
            XCTAssertNil(localBlocks.first?["host_id"])

            // The native API says the same.
            let listed = try XCTUnwrap((try router.call("session.list", [:]) as? [String: Any])?["sessions"] as? [[String: Any]])
            XCTAssertEqual(listed.first { $0["session_id"] as? String == remoteID }?["host_name"] as? String, "DevBox")
            XCTAssertNil(listed.first { $0["session_id"] as? String != remoteID }?["host_id"])
            let view = try XCTUnwrap(try router.call("session.view", ["session_id": remoteID]) as? [String: Any])
            XCTAssertEqual(view["host_id"] as? String, f.hostID.uuidString)
            XCTAssertEqual((view["blocks"] as? [[String: Any]])?.first?["host_name"] as? String, "DevBox")
            // A renamed host is listed under its new name.
            f.remoteModel.remoteHostName = "Devbox Linux"
            let whoami = try router.handle(LocalControlRequest(op: "whoami", block: f.remoteBlockID))
            XCTAssertEqual(whoami["host_name"] as? String, "Devbox Linux")
        }
    }

    /// A picture alone on the clipboard, pasted into a terminal on a remote host: the host keeps
    /// it and the terminal gets its path there. Its agent cannot see this Mac's clipboard.
    func testAPicturePastedIntoARemoteTerminalGoesToItsHost() throws {
        try withFixture(inWindows: false) { f in
            let pane = try XCTUnwrap(f.remoteModel.panes.values.first)
            let server = try XCTUnwrap(pane.serverClient)
            XCTAssertTrue(runLoop(until: 5) { server.features?.contains("attachments.v1") == true })
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let view = TerminalView(pane: pane, pasteboard: board)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            board.setData(png, forType: .png)
            var typed = Data()
            let token = pane.addInputObserver { typed.append($0) }
            defer { pane.removeInputObserver(token) }
            let item = NSMenuItem(title: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "")
            XCTAssertTrue(view.validateUserInterfaceItem(item))

            view.paste(nil)
            XCTAssertTrue(runLoop(until: 10) { !typed.isEmpty })
            let path = String(decoding: typed, as: UTF8.self)
            XCTAssertTrue(path.hasPrefix("/") && path.hasSuffix("pasted.png"), path)
            XCTAssertEqual(FileManager.default.contents(atPath: path), png, "kept on the host")
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())

            // A shell there has its own use for Ctrl+V.
            XCTAssertFalse(MainActor.assumeIsolated { AgentForeground.isRemoteAgent(pane) })
            let ctrlV = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 1,
                                                       windowNumber: 0, context: nil, characters: "\u{16}",
                                                       charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
            typed = Data()
            view.keyDown(with: ctrlV)
            XCTAssertEqual(typed, Data([0x16]))
            // An agent's own key for the same.
            pane.statuses = ["agent": ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "")]
            typed = Data()
            view.keyDown(with: ctrlV)
            XCTAssertTrue(runLoop(until: 10) { !typed.isEmpty })
            let second = String(decoding: typed, as: UTF8.self)
            XCTAssertTrue(second.hasSuffix("pasted.png") && second != path, second)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: second).deletingLastPathComponent())
            pane.statuses = [:]
            // Text goes as text, as before.
            typed = Data()
            board.clearContents()
            board.setString("copied", forType: .string)
            view.paste(nil)
            XCTAssertEqual(String(decoding: typed, as: UTF8.self), "copied")

            // A host whose server cannot take it: told, nothing typed.
            server.setFeaturesForTesting(["activity.v1"])
            let report = TerminalInputController.reportUnsentPicture
            defer { TerminalInputController.reportUnsentPicture = report }
            var told = ""
            TerminalInputController.reportUnsentPicture = { told = $1 }
            typed = Data()
            board.clearContents()
            board.setData(png, forType: .png)
            view.paste(nil)
            XCTAssertTrue(told.contains("DevBox"), told)
            XCTAssertTrue(typed.isEmpty)
        }
    }

    func testBlockDataIsForwardedToTheRemoteHostsServer() throws {
        try withFixture { f in
            let router = LocalControlRouter(f.delegate)
            func call(_ method: String, _ block: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
                let value = try router.call("block.method", ["block_id": block, "method": method, "args": args])
                return try XCTUnwrap(value as? [String: Any], "\(method) returned \(value)")
            }
            // The server's own structured transcript (`fugue_conversations::dual_track`), not the screen.
            let transcript = try call("transcript", f.remoteBlockID)
            XCTAssertNotNil(transcript["source"] as? String)
            XCTAssertNotNil(transcript["turns"] as? [Any])
            let git = try call("git_status", f.remoteBlockID)
            XCTAssertNotNil(git["is_repo"] as? Bool)
            let listing = try call("list_files", f.remoteBlockID, ["rel_path": ""])
            XCTAssertNotNil(listing["entries"] as? [Any])
            XCTAssertEqual(listing["rel_path"] as? String, "")

            // A terminal running in Fugue itself has no server to ask.
            XCTAssertThrowsError(try call("transcript", f.localBlockID)) {
                XCTAssertEqual(($0 as? LocalControlFailure)?.code, .conflict)
            }
            XCTAssertThrowsError(try call("transcript", "block:" + UUID().uuidString))

            // Over the control socket the request waits for the server off the main thread.
            let directory = URL(fileURLWithPath: "/tmp/fugue-control-test-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("app.sock").path
            let server = try LocalControlServer(path: path, delegate: f.delegate)
            defer { server.stop() }
            XCTAssertNil(LocalControlRouter.forwardedBlockMethod(of: LocalControlRequest(op: "call", args: ["method": .string("process")], method: "block.method")))
            let request = LocalControlRequest(
                op: "call",
                args: ["block_id": .string(f.remoteBlockID), "method": .string("transcript"), "args": .object([:])],
                method: "block.method"
            )
            XCTAssertEqual(LocalControlRouter.forwardedBlockMethod(of: request), "transcript")
            let creatorRequest = LocalControlRequest(
                op: "call", args: ["block_id": .string(f.localBlockID)], method: LocalControlAPI.terminalCreator + ".git_status"
            )
            var reply: [String: Any]?
            var localFailure: Error?
            let finished = expectation(description: "forwarded over the socket")
            DispatchQueue.global().async {
                reply = try? LocalControlSocket.exchange(request, path: path)
                do { _ = try LocalControlSocket.exchange(creatorRequest, path: path) } catch { localFailure = error }
                finished.fulfill()
            }
            wait(for: [finished], timeout: 15)
            let result = try XCTUnwrap(reply?["result"] as? [String: Any])
            XCTAssertNotNil(result["turns"] as? [Any])
            XCTAssertTrue((localFailure as? LocalControlFailure)?.message.contains("no fugue-server hosts it") == true,
                          "\(String(describing: localFailure))")
        }
    }
}
