import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Relays between server-hosted panes go both ways between the app and fugue-server
/// (`WorkspaceServerRelays.swift`, `relay.v1`): one the app starts reaches the server's history
/// (`relay.note`), where the Web Shell finds each pane's relay partner; one the server keeps (a
/// page's) reaches the app's history (`relay.noted`, and `relay.list` when a window starts
/// following a session), so Return Findings works for it in the app.
final class ServerRelaySyncTests: XCTestCase {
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

    private func serverRelays(_ client: FugueServerClient, _ sessionID: String) -> [ServerRelayRecordDTO] {
        (try? client.listRelays(sessionID: sessionID)) ?? []
    }

    @MainActor
    func testRelaysGoBothWaysBetweenTheAppAndTheServer() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/fg-rl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        for dir in [stateDir, work] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: root) }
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
        XCTAssertTrue(client.keepsRelays(), "the server does not list \(serverRelayFeature)")

        let suite = TestDefaults.name("fugue-server-relays-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dto = try client.createSession(label: "relays", cwd: work.path, command: ["/bin/sh"])
        let model = WorkspaceModel(cwd: work.path, defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: dto.uuid, serverClient: client)
        model.terminalSession.startupCommand = "/bin/sh"
        model.animationStyle = .off
        model.attachToServerSession(dto, client: client)
        let window = WorkspaceWindow(model: model)
        defer { window.close(); model.closeAll() }
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.makeKeyAndOrderFront(nil)
        _ = runLoop(until: 0.2) { false }
        let first = try XCTUnwrap(model.focusedPane)
        let second = try XCTUnwrap(model.split(.right))
        _ = runLoop(until: 0.2) { false }
        let firstBlock = try XCTUnwrap(first.serverBlockID)
        let secondBlock = try XCTUnwrap(second.serverBlockID)
        let sessionID = model.serverSessionID

        // A server that does not list relay.v1 is not sent the relay; the app keeps it all the same.
        client.setFeaturesForTesting([])
        let unsent = try XCTUnwrap(model.performAgentRelay(from: first.id, to: .claude, disposition: .siblingPane,
                                                           targetSiblingPaneID: second.id))
        XCTAssertTrue(unsent.targetPane === second)
        let unsentID = try XCTUnwrap(model.agentRelayHistory.first?.id)
        _ = runLoop(until: 0.5) { false }
        XCTAssertFalse(serverRelays(client, sessionID).contains { UUID(uuidString: $0.id) == unsentID })
        // Features not known yet: the app asks the server before it sends.
        client.setFeaturesForTesting(nil)

        // The app relays from the first pane to the second (Sibling Pane): the server keeps the
        // same record, with the server's block ids.
        let outcome = try XCTUnwrap(model.performAgentRelay(from: first.id, to: .codex, disposition: .siblingPane,
                                                            role: .reviewAndTest, customInstruction: "check the parser",
                                                            targetSiblingPaneID: second.id))
        XCTAssertTrue(outcome.targetPane === second)
        let record = try XCTUnwrap(model.agentRelayHistory.first)
        XCTAssertTrue(runLoop(until: 5) { self.serverRelays(client, sessionID).contains { UUID(uuidString: $0.id) == record.id } },
                      "the app's relay never reached the server")
        let kept = try XCTUnwrap(serverRelays(client, sessionID).first { UUID(uuidString: $0.id) == record.id })
        XCTAssertEqual(kept.sourceBlockId, firstBlock)
        XCTAssertEqual(kept.targetBlockId, secondBlock)
        XCTAssertEqual(kept.targetHarness, "codex")
        XCTAssertEqual(kept.role, "reviewAndTest")
        XCTAssertEqual(kept.disposition, "siblingPane")
        XCTAssertEqual(kept.customInstruction, "check the parser")
        XCTAssertEqual(kept.sourceAgentLabel, record.sourceAgentLabel)
        XCTAssertEqual(kept.packetPath, record.packetPath)
        // The server's echo of the app's own relay is not added a second time.
        _ = runLoop(until: 0.5) { false }
        XCTAssertEqual(model.agentRelayHistory.filter { $0.id == record.id }.count, 1)

        // A relay the server kept from elsewhere (a Web Shell page's Return Findings) reaches the
        // app: the second pane's partner is still the first, and the first's newest relay is it.
        let pageID = UUID()
        _ = try client.callRaw(method: "relay.note", params: [
            "id": pageID.uuidString.lowercased(), "timestamp": "2026-12-14T08:00:00.123456789Z",
            "sourceBlockId": secondBlock, "targetBlockId": firstBlock, "sourceAgentLabel": "Codex",
            "targetHarness": "claude", "role": "continueTask", "disposition": "siblingPane",
            "customInstruction": "Apply the review findings",
        ])
        XCTAssertTrue(runLoop(until: 5) { model.agentRelayHistory.first?.id == pageID }, "the page's relay never reached the app")
        let fromPage = try XCTUnwrap(model.agentRelayHistory.first)
        XCTAssertEqual(fromPage.sourcePaneID, second.id)
        XCTAssertEqual(fromPage.targetPaneID, first.id)
        XCTAssertEqual(fromPage.targetHarness, .claude)
        XCTAssertNil(fromPage.packetPath)
        XCTAssertEqual(fromPage.timestamp.timeIntervalSince1970, 1_797_235_200.123, accuracy: 0.001)
        let partner = try XCTUnwrap(model.relayPartnerPane(for: first.id))
        XCTAssertTrue(partner.partner === second)
        XCTAssertEqual(partner.record.id, pageID)
        XCTAssertEqual(model.agentRelayHistory.count, 3)

        // A window that starts following a session takes the relays the server kept before.
        let other = try client.createSession(label: "earlier", cwd: work.path, command: ["/bin/sh"])
        let otherFirst = try XCTUnwrap(other.windows.first?.blocks.first?.block_id)
        let split = try client.callRaw(method: "block.split", params: ["block_id": otherFirst, "direction": "right",
                                                                         "cwd": work.path, "command": ["/bin/sh"]])
        let otherSecond = try XCTUnwrap((try JSONSerialization.jsonObject(with: split) as? [String: Any])?["block_id"] as? String)
        let earlierID = UUID()
        _ = try client.callRaw(method: "relay.note", params: [
            "id": earlierID.uuidString, "sourceBlockId": otherFirst, "targetBlockId": otherSecond,
            "sourceAgentLabel": "Claude Code", "targetHarness": "codex", "role": "implementPlan", "disposition": "splitRight",
        ])
        let otherDefaults = try XCTUnwrap(TestDefaults.suite(suite + "-other"))
        defer { otherDefaults.removePersistentDomain(forName: suite + "-other") }
        let otherView = try client.callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": other.session_id])
        let otherModel = WorkspaceModel(cwd: work.path, defaults: otherDefaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                        controlID: other.uuid, serverClient: client)
        otherModel.terminalSession.startupCommand = "/bin/sh"
        otherModel.animationStyle = .off
        otherModel.attachToServerSession(otherView, client: client)
        defer { otherModel.closeAll() }
        XCTAssertTrue(runLoop(until: 5) { otherModel.agentRelayHistory.contains { $0.id == earlierID } },
                      "the relay kept before the window followed the session never reached it")
        XCTAssertEqual(otherModel.agentRelayHistory.map(\.role), [.implementPlan])
        // Each window has its own session's relays only.
        XCTAssertFalse(model.agentRelayHistory.contains { $0.id == earlierID })
    }

    /// Times as the server writes them (nanoseconds) and as the app sends them.
    func testServerRelayTimesRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_797_235_200.5)
        XCTAssertEqual(WorkspaceModel.parseServerRelayTimestamp(WorkspaceModel.serverRelayTimestamp(date)), date)
        XCTAssertEqual(try XCTUnwrap(WorkspaceModel.parseServerRelayTimestamp("2026-12-14T08:00:00.500000000Z")).timeIntervalSince1970,
                       1_797_235_200.5, accuracy: 0.0005)
        XCTAssertEqual(WorkspaceModel.parseServerRelayTimestamp("2026-12-14T08:00:00Z")?.timeIntervalSince1970, 1_797_235_200)
        XCTAssertNil(WorkspaceModel.parseServerRelayTimestamp("yesterday"))
    }
}
