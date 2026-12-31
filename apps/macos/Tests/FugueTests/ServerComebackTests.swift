import Foundation
import XCTest
@testable import Fugue
@testable import FugueServerSettingsKit

/// What the Terminal decides when its connection to this Mac's server is lost while the
/// terminals live on in their PTY holders (`ServerComeback.swift`), how it reads
/// `server.stopping`, and how a pane shows an exit code nobody saw. Pure values: no server.
final class ServerComebackTests: XCTestCase {
    func testTheNextServerIsAwaitedOnlyWhenTheTerminalsOutliveTheConnection() {
        XCTAssertEqual(ServerComebackPolicy.afterLoss(terminalsOutlive: true, restartAnnounced: true, appHandlesIt: false),
                       .await(startAfter: ServerComebackPolicy.startAfterAnnouncedRestart), "Its restarter starts the next one first")
        XCTAssertEqual(ServerComebackPolicy.afterLoss(terminalsOutlive: true, restartAnnounced: false, appHandlesIt: false),
                       .await(startAfter: ServerComebackPolicy.startAfterSilentLoss), "A crash: nobody else starts it")
        XCTAssertLessThan(ServerComebackPolicy.startAfterSilentLoss, ServerComebackPolicy.startAfterAnnouncedRestart)
        for announced in [true, false] {
            XCTAssertEqual(ServerComebackPolicy.afterLoss(terminalsOutlive: false, restartAnnounced: announced, appHandlesIt: false), .leave,
                           "A server without holders, or a real stop: as before holders")
            XCTAssertEqual(ServerComebackPolicy.afterLoss(terminalsOutlive: true, restartAnnounced: announced, appHandlesIt: true), .leave,
                           "The app restarts, stops or quits itself")
        }
    }

    func testUnaskedStartsAreLimited() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(ServerComebackPolicy.allowsStart(after: [], now: now))
        let recent = (0..<ServerComebackPolicy.startLimit).map { now.addingTimeInterval(-Double($0) * 30) }
        XCTAssertFalse(ServerComebackPolicy.allowsStart(after: recent, now: now))
        let old = recent.map { $0.addingTimeInterval(-ServerComebackPolicy.startWindow) }
        XCTAssertTrue(ServerComebackPolicy.allowsStart(after: old, now: now), "Starts long ago do not count")
    }

    func testServerStoppingSaysWhetherTheTerminalsAreKept() throws {
        let restart = try XCTUnwrap(ServerStoppingDTO.read(Data(#"""
        {"seq": 9, "event": "server.stopping", "payload": {"block_count": 2, "restart": true, "keep_terminals": true, "relaunch": false}}
        """#.utf8)))
        XCTAssertEqual(restart, ServerStoppingDTO(block_count: 2, restart: true, keep_terminals: true, relaunch: false))
        XCTAssertTrue(restart.keepsTerminals)
        // The payload alone reads the same.
        XCTAssertEqual(ServerStoppingDTO.read(Data(#"{"block_count": 2, "keep_terminals": true}"#.utf8))?.keepsTerminals, true)
        // A real stop, and a server from before holders (only `block_count`).
        XCTAssertEqual(ServerStoppingDTO.read(Data(#"{"payload": {"block_count": 2, "restart": false, "keep_terminals": false}}"#.utf8))?.keepsTerminals, false)
        XCTAssertEqual(ServerStoppingDTO.read(Data(#"{"event": "server.stopping", "payload": {"block_count": 1}}"#.utf8))?.keepsTerminals, false)
        XCTAssertNil(ServerStoppingDTO.read(Data("not json".utf8)))
    }

    /// A restart that keeps the terminals is not a stop: a save finds the panes as they are, and
    /// the next server is awaited. A real stop, or a next server that did not take them over,
    /// counts their terminals as ended, as before holders.
    func testTheClientTellsARestartThatKeepsTerminalsFromAStop() {
        let restarting = FugueServerClient(stateDirectory: URL(fileURLWithPath: "/tmp/fugue-comeback-tests-none"))
        XCTAssertFalse(restarting.terminalsOutliveConnection, "Nothing known: as before holders")
        restarting.noteServerStoppingForTesting(keepingTerminals: true)
        XCTAssertTrue(restarting.serverRestartKeepsTerminals)
        XCTAssertFalse(restarting.isServerStopping)
        XCTAssertTrue(restarting.terminalsOutliveConnection)
        restarting.noteTerminalsLost()
        XCTAssertFalse(restarting.terminalsOutliveConnection, "The next server did not take them over")

        let stopping = FugueServerClient(stateDirectory: URL(fileURLWithPath: "/tmp/fugue-comeback-tests-none"))
        stopping.noteServerStoppingForTesting()
        XCTAssertTrue(stopping.isServerStopping)
        XCTAssertFalse(stopping.serverRestartKeepsTerminals)
        XCTAssertFalse(stopping.terminalsOutliveConnection)
    }

    func testAnUnknownExitCodeShowsAsExitedOnly() {
        XCTAssertEqual(PaneHeaderView.exitLabel(nil), "")
        XCTAssertEqual(PaneHeaderView.exitLabel(0), "Exited 0")
        XCTAssertEqual(PaneHeaderView.exitLabel(127), "Exited 127")
        XCTAssertEqual(PaneHeaderView.exitLabel(ServerHolders.unknownExitCode), L("Exited"))
        XCTAssertFalse(PaneHeaderView.exitLabel(-1).contains("-1"))
    }

    /// `server.info` of a server with holders, as the Terminal decodes it.
    func testTheTerminalReadsTheServersHolders() throws {
        let info = try JSONDecoder().decode(Fugue.ServerInfoDTO.self, from: Data(#"""
        {"protocol": 1, "server_pid": 7, "version": "0.1.0", "uptime_seconds": 3, "state_dir": "/tmp/x",
         "session_count": 1, "window_count": 1, "block_count": 1, "feishu_enabled": false, "feishu_state": "off",
         "feishu_bindings": 0, "started_at_ms": 1797657660704, "features": ["pty_holders.v1"],
         "pty_holders": {"enabled": true, "holder_blocks": 1, "direct_blocks": 0, "terminals_survive_restart": true,
                         "last_start": {"source": "checkpoint"}}}
        """#.utf8))
        XCTAssertEqual(info.started_at_ms, 1797657660704)
        XCTAssertTrue(info.terminalsSurviveRestart)
        XCTAssertEqual(info.pty_holders?.last_start?.source, "checkpoint")
        let old = try JSONDecoder().decode(Fugue.ServerInfoDTO.self, from: Data(#"""
        {"protocol": 1, "server_pid": 7, "version": "0.1.0", "uptime_seconds": 3, "state_dir": "/tmp/x",
         "session_count": 0, "window_count": 0, "block_count": 0, "feishu_enabled": false, "feishu_state": "off", "feishu_bindings": 0}
        """#.utf8))
        XCTAssertNil(old.pty_holders)
        XCTAssertFalse(old.terminalsSurviveRestart)
    }
}
