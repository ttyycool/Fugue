import XCTest
@testable import FugueServerSettingsKit

/// What the apps read from a server's PTY holders (`pty_holders.v1`): whether a restart keeps its
/// terminals, whether a server that answers after a lost connection took them over, and the
/// replies of `server.restart_holders`. Decoded from `server.info` as fugue-server sends it.
final class PtyHoldersTests: XCTestCase {
    /// `server.info` of a server with holders, trimmed to what matters here (as a scratch server
    /// of this checkout answered after a restart that kept one terminal).
    private let holderServer = #"""
    {"server_pid": 93332, "block_count": 1, "started_at_ms": 1797657660704,
     "features": ["activity.v1", "build_identity.v1", "server_stopping.v1", "pty_holders.v1", "pty_holders.restart.v1"],
     "pty_holders": {"enabled": true, "protocol": 2, "min_protocol": 1, "holder_blocks": 1, "direct_blocks": 0,
       "terminals_survive_restart": true,
       "blocks": [{"block_id": "block:19E3", "holder_pid": 93307, "child_pid": 93308, "protocol": 2, "version": "0.1.0",
                   "build": null, "revision": null, "adopted": false, "outdated": false},
                  {"block_id": "block:20F4", "holder_pid": 93400, "child_pid": 93401, "protocol": 1, "outdated": true}],
       "last_start": {"source": "handoff", "at_ms": 1797657660714, "adopted": 1, "from_snapshot": 1, "replayed": 0,
                      "ended": 0, "dropped": 0, "incompatible": [], "took_ms": 8}}}
    """#

    private func decode(_ json: String) throws -> ServerInfoDTO {
        try JSONDecoder().decode(ServerInfoDTO.self, from: Data(json.utf8))
    }

    func testAServerWithHoldersSaysItsTerminalsSurviveARestart() throws {
        let info = try decode(holderServer)
        XCTAssertEqual(info.started_at_ms, 1797657660704)
        let holders = try XCTUnwrap(info.pty_holders)
        XCTAssertEqual(holders.holderProtocol, 2)
        XCTAssertEqual(holders.holder_blocks, 1)
        XCTAssertEqual(holders.blocks?.first?.child_pid, 93308)
        XCTAssertEqual(holders.last_start?.source, "handoff")
        XCTAssertTrue(holders.last_start?.tookOverTerminals == true)
        XCTAssertTrue(info.terminalsSurviveRestart)
        XCTAssertTrue(info.canRestartHolders)
        XCTAssertEqual(info.outdatedHolderBlocks, ["block:20F4"])
    }

    func testTerminalsSharingAHostRemainDistinct() throws {
        let info = try decode(#"""
        {"features":["pty_holders.v1","pty_holders.restart.v1"],
         "pty_holders":{"enabled":true,"holder_blocks":2,"direct_blocks":0,"terminals_survive_restart":true,
           "blocks":[{"block_id":"block:a","holder_pid":42,"child_pid":43,"outdated":true},
                     {"block_id":"block:b","holder_pid":42,"child_pid":44,"outdated":true}]}}
        """#)
        let blocks = try XCTUnwrap(info.pty_holders?.blocks)
        XCTAssertEqual(blocks.compactMap(\.holder_pid), [42, 42])
        XCTAssertEqual(blocks.compactMap(\.child_pid), [43, 44])
        XCTAssertEqual(Set(info.outdatedHolderBlocks), ["block:a", "block:b"])
        XCTAssertTrue(info.terminalsSurviveRestart)
    }

    func testAServerWithoutHoldersOrWithADirectTerminalDoesNot() throws {
        // An older server: no feature, no `pty_holders`.
        let old = try decode(#"{"server_pid": 1, "block_count": 2, "features": ["activity.v1"]}"#)
        XCTAssertNil(old.pty_holders)
        XCTAssertNil(old.started_at_ms)
        XCTAssertFalse(old.terminalsSurviveRestart)
        XCTAssertEqual(old.outdatedHolderBlocks, [])
        // Holders off (`FUGUE_PTY_HOLDERS=0`), or a terminal the server started itself.
        for holders in [#"{"enabled": false, "holder_blocks": 0, "direct_blocks": 2, "terminals_survive_restart": false}"#,
                        #"{"enabled": true, "holder_blocks": 1, "direct_blocks": 1, "terminals_survive_restart": false}"#] {
            let info = try decode(#"{"features": ["pty_holders.v1"], "pty_holders": "# + holders + "}")
            XCTAssertFalse(info.terminalsSurviveRestart, holders)
        }
        // The field without the feature is not believed.
        XCTAssertFalse(try decode(#"{"features": [], "pty_holders": {"terminals_survive_restart": true}}"#).terminalsSurviveRestart)
        // Outdated holders on a server that cannot restart them: nothing offered.
        let noRestart = try decode(#"{"features": ["pty_holders.v1"], "pty_holders": {"blocks": [{"block_id": "b", "outdated": true}]}}"#)
        XCTAssertEqual(noRestart.outdatedHolderBlocks, [])
    }

    /// A field of an unexpected type reads as absent and costs nothing else of `server.info`.
    func testAnUnexpectedFieldNeverCostsTheRestOfServerInfo() throws {
        let info = try decode(#"""
        {"server_pid": 7, "block_count": 1, "features": ["pty_holders.v1"],
         "pty_holders": {"enabled": "yes", "protocol": "two", "terminals_survive_restart": true, "blocks": [{"outdated": 1}],
                         "last_start": {"source": 3, "took_ms": 1.5}}}
        """#)
        XCTAssertEqual(info.server_pid, 7)
        XCTAssertTrue(info.terminalsSurviveRestart)
        XCTAssertNil(info.pty_holders?.enabled)
        XCTAssertNil(info.pty_holders?.holderProtocol)
        XCTAssertEqual(info.pty_holders?.blocks, [], "a block without an id is dropped")
        XCTAssertNotNil(info.pty_holders?.last_start)
        XCTAssertFalse(info.pty_holders?.last_start?.tookOverTerminals == true)
    }

    /// After a lost connection: the server that answers runs the same terminals when it took
    /// them over (a restart's handoff, or the holders a crash left), or when it is the same
    /// server. A fresh one, or one without holders, does not.
    func testWhetherTheServerThatAnswersTookTheTerminalsOver() {
        let features = [ServerHolders.feature]
        func holders(_ source: String?) -> ServerPtyHoldersDTO {
            ServerPtyHoldersDTO(terminals_survive_restart: true, last_start: .init(source: source))
        }
        for source in ["handoff", "checkpoint", "holders"] {
            XCTAssertTrue(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: features, holders: holders(source), startedAt: 200), source)
        }
        XCTAssertFalse(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: features, holders: holders("fresh"), startedAt: 200))
        XCTAssertFalse(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: features, holders: holders(nil), startedAt: 200))
        XCTAssertFalse(ServerHolders.keepsTerminals(ofServerStartedAt: nil, features: features, holders: nil, startedAt: 200))
        // The same server: only the connection dropped.
        XCTAssertTrue(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: features, holders: holders("fresh"), startedAt: 100))
        // A server without holders never kept anything, whatever it says.
        XCTAssertFalse(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: [], holders: holders("handoff"), startedAt: 100))
        XCTAssertFalse(ServerHolders.keepsTerminals(ofServerStartedAt: 100, features: nil, holders: holders("handoff"), startedAt: 200))
    }

    /// The helper hands outdated holders over once per server start, and offers a respawn only
    /// for those still outdated after that.
    func testOutdatedHoldersAreHandedOverOncePerServerAndTheRestOffered() throws {
        let info = try decode(holderServer)
        let start = try XCTUnwrap(info.started_at_ms)
        XCTAssertTrue(ServerHolders.handsOverOutdatedHolders(info, handedOverStart: nil))
        XCTAssertTrue(ServerHolders.handsOverOutdatedHolders(info, handedOverStart: start - 1), "a new server: again")
        XCTAssertFalse(ServerHolders.handsOverOutdatedHolders(info, handedOverStart: start), "once per server")
        XCTAssertEqual(ServerHolders.outdatedAfterHandover(info, handedOverStart: nil), [], "not before the handover was tried")
        XCTAssertEqual(ServerHolders.outdatedAfterHandover(info, handedOverStart: start), ["block:20F4"])
        XCTAssertEqual(ServerHolders.outdatedAfterHandover(info, handedOverStart: start - 1), [])
        var current = info
        let upToDate = info.pty_holders?.blocks?.map { block -> ServerPtyHoldersDTO.Block in
            var copy = block
            copy.outdated = false
            return copy
        }
        current.pty_holders?.blocks = upToDate
        XCTAssertFalse(ServerHolders.handsOverOutdatedHolders(current, handedOverStart: nil), "nothing outdated")
        XCTAssertEqual(ServerHolders.outdatedAfterHandover(current, handedOverStart: start), [])
        XCTAssertFalse(ServerHolders.handsOverOutdatedHolders(nil, handedOverStart: nil))
    }

    func testTheRepliesOfRestartingHolders() throws {
        let report = try JSONDecoder().decode(HolderRestartReport.self, from: Data(#"""
        {"results": [{"block_id": "a", "done": "handover", "holder_pid": 5},
                     {"block_id": "b", "skipped": "its holder is up to date"},
                     {"block_id": "c", "skipped": "cannot hand over: its holder's protocol is too old to hand over"},
                     {"block_id": "d", "error": "handover failed: the successor did not start"}]}
        """#.utf8))
        XCTAssertEqual(report.done, ["a"])
        XCTAssertEqual(report.failed, ["d"])
        XCTAssertEqual(report.notHandedOver, ["c", "d"], "an up-to-date holder is not counted")
        XCTAssertEqual(try JSONDecoder().decode(HolderRestartReport.self, from: Data("{}".utf8)).results, [])
        XCTAssertEqual(ServerHolders.unknownExitCode, -1)
    }

    func testTheOutcomeSaysWhetherTheTerminalsWereKept() {
        XCTAssertTrue(ServerRestart.Outcome.restartedKeepingTerminals(kept: 2).keptTerminals)
        XCTAssertTrue(ServerRestart.Outcome.restartedKeepingTerminals(kept: 2).replacedServer)
        XCTAssertFalse(ServerRestart.Outcome.restarted.keptTerminals)
        XCTAssertTrue(ServerRestart.Outcome.restarted.replacedServer)
        for outcome in [ServerRestart.Outcome.notNeeded, .hasTerminals(1), .failed("x")] {
            XCTAssertFalse(outcome.replacedServer)
            XCTAssertFalse(outcome.keptTerminals)
        }
    }
}
