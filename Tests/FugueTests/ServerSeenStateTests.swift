import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// "Seen" lives in fugue-server: a reply shown on any client clears the tab's dot on every client
/// (other Fugue frontends, Fugue Agents, the mobile page).
final class ServerSeenStateTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func done(seen: Bool?, at ms: Int64 = 1_700_000_001_000) -> ServerProgramStatusDTO {
        ServerProgramStatusDTO(id: "agent", state: 2, kind: 0, progress: -1, app: "claude", message: "Done", title: "Done", updated_at_ms: ms, seen: seen)
    }

    private func block(_ statuses: [String: ServerProgramStatusDTO]) -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "claude", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 100,
            foreground_group: 100, starting: false, exited: nil, output_seq: 0, statuses: statuses
        )
    }

    func testAReplySeenOnAnotherClientClearsTheDotHere() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "box")
        let snapshot = block(["agent": done(seen: false)])
        let pane = try TerminalPane(serverClient: client, block: snapshot, preferGeneratedTitles: true)
        defer { pane.close() }
        XCTAssertEqual(pane.unseenStatus?.state, 2)
        XCTAssertEqual(pane.serverSeenRecords["agent"], false)

        pane.applyServerStatuses(["agent": done(seen: true)])
        XCTAssertNil(pane.unseenStatus, "shown on another client")
        XCTAssertEqual(FugueEventBus.statusRecord(try XCTUnwrap(pane.statuses["agent"]), seen: pane.serverSeenRecords["agent"])["seen"] as? Bool, true)

        // A new turn is a new reply, unseen until shown somewhere.
        pane.applyServerStatuses(["agent": done(seen: false, at: 1_700_000_090_000).with(state: 1)])
        pane.applyServerStatuses(["agent": done(seen: false, at: 1_700_000_095_000)])
        XCTAssertEqual(pane.unseenStatus?.state, 2)
    }

    func testAnOlderServerLeavesSeenToThisFugue() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "box")
        let pane = try TerminalPane(serverClient: client, block: block(["agent": done(seen: nil)]), preferGeneratedTitles: true)
        defer { pane.close() }
        XCTAssertEqual(pane.unseenStatus?.state, 2)
        XCTAssertTrue(pane.serverSeenRecords.isEmpty)
        XCTAssertNil(FugueEventBus.statusRecord(try XCTUnwrap(pane.statuses["agent"]), seen: pane.serverSeenRecords["agent"])["seen"])
        pane.markStatusesSeen()
        XCTAssertNil(pane.unseenStatus)
    }

    /// Two frontends on one real fugue-server (two Macs, or Fugue and another client): the one the
    /// user looks at reports the reply seen; the other's dot clears. A tab on screen in a window
    /// the user is not looking at does not count for the others.
    func testViewingAReplyOnOneFrontendClearsItOnAnother() throws {
        let serverBin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: serverBin) else {
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-seen-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }

        func attach(_ client: FugueServerClient, _ session: ServerSessionSnapshotDTO) throws -> (WorkspaceModel, TerminalPane) {
            let model = WorkspaceModel(cwd: "/tmp", defaults: .app, startShell: false, sessionStore: WorkspaceSessionStore(),
                                       controlID: session.uuid, serverClient: client)
            model.attachToServerSession(session, client: client)
            return (model, try XCTUnwrap(model.focusedPane))
        }
        let clientA = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { clientA.tryConnect() })
        defer { clientA.disconnect() }
        let session = try clientA.createSession(label: "seen", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (modelA, paneA) = try attach(clientA, session)
        defer { modelA.detachAll() }
        let clientB = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(clientB.tryConnect())
        defer { clientB.disconnect() }
        let (modelB, paneB) = try attach(clientB, try XCTUnwrap(clientB.fetchState().sessions.first))
        defer { modelB.detachAll() }

        func serverSeen() -> Bool? {
            (try? clientB.fetchState())?.sessions.flatMap(\.windows).flatMap(\.blocks).first?.statuses["agent"]?.seen
        }
        func finishTurn() {
            paneA.send(Data("printf '\\033]7501;state=working:id=agent:app=test\\007'; sleep 0.1; printf '\\033]7501;state=done:id=agent:app=test\\007'\n".utf8))
            XCTAssertTrue(runLoop(until: 5.0) { paneA.unseenStatus?.state == 2 && paneB.unseenStatus?.state == 2 }, "both frontends show the dot")
        }

        finishTurn()
        // On screen in a window nobody looks at (no window here): not seen. The server resolves
        // activity (`activity.v1`), and its seen is the only one: the dot stays everywhere.
        XCTAssertTrue(paneA.usesServerActivity)
        XCTAssertFalse(modelA.userSeesWindow)
        modelA.markStatusesSeen(in: modelA.selectedTab)
        XCTAssertEqual(paneA.unseenStatus?.state, 2)
        _ = runLoop(until: 0.5) { false }
        XCTAssertEqual(serverSeen(), false)
        XCTAssertEqual(paneB.unseenStatus?.state, 2)

        // Looked at: every client hears it is seen.
        paneA.markStatusesSeen(reportingToServer: true)
        XCTAssertTrue(runLoop(until: 5.0) { paneB.unseenStatus == nil }, "the other frontend's dot clears")
        XCTAssertEqual(serverSeen(), true)

        // The next reply is unseen again everywhere.
        finishTurn()
        XCTAssertEqual(serverSeen(), false)
    }
}

private extension ServerProgramStatusDTO {
    func with(state: Int) -> ServerProgramStatusDTO {
        var copy = self
        copy.state = state
        return copy
    }
}
