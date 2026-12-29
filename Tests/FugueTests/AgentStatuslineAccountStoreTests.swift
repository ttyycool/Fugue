import Foundation
import FugueControlProtocol
import XCTest

final class AgentStatuslineAccountStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-statusline-acct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testAntigravitySnapshotPreservesAllQuotaBucketsAndRoundTrips() throws {
        let nowMs: Int64 = 1_800_000_000_000
        let payload = """
        {
          "product": "antigravity",
          "model": {"id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"},
          "context_window": {"used_percentage": 34.0, "context_window_size": 1048576},
          "quota": {
            "gemini-neon-5h": {"remaining_fraction": 0.95, "reset_in_seconds": 7200},
            "gemini-argon-5h": {"remaining_fraction": 0.70, "reset_in_seconds": 3600},
            "gemini-weekly": {"remaining_fraction": 0.88, "reset_time": "2027-01-20T00:00:00Z"},
            "3p-5h": {"remaining_fraction": 0.45, "reset_in_seconds": 1800},
            "disabled-5h": {"remaining_fraction": 0.0, "disabled": true}
          }
        }
        """
        let snap = try XCTUnwrap(AgentStatuslineSnapshot.parse(data: Data(payload.utf8), agentHint: "agy", nowMs: nowMs))
        let buckets = try XCTUnwrap(snap.quotaBuckets)
        XCTAssertEqual(buckets.count, 4)
        XCTAssertEqual(buckets["gemini-neon-5h"]?.usedPercent, 5.0)
        XCTAssertEqual(buckets["gemini-argon-5h"]?.usedPercent, 30.0)
        XCTAssertEqual(buckets["gemini-weekly"]?.windowMinutes, 10_080)
        XCTAssertEqual(buckets["3p-5h"]?.usedPercent, 55.0)
        XCTAssertNil(buckets["disabled-5h"])

        let encoded = try JSONEncoder().encode(snap)
        let decoded = try JSONDecoder().decode(AgentStatuslineSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, snap)
    }

    func testAccountStorePersistsAcrossPaneRemovalAndSkipsQuotaLessStartup() throws {
        let base = tempDir.appendingPathComponent("statusline", isDirectory: true)
        let pane = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
        let nowMs: Int64 = 1_800_000_000_000
        let env = [ControlProtocolConstants.paneEnvKey: "block:\(pane)"]

        let withQuota = """
        {
          "session_id": "s-1",
          "model": {"id": "claude-opus-5-5", "display_name": "Opus 5.5"},
          "context_window": {"used_percentage": 22, "context_window_size": 1000000},
          "rate_limits": {
            "five_hour": {"used_percentage": 9, "resets_at": 1800007200},
            "seven_day": {"used_percentage": 21, "resets_at": 1800500000}
          }
        }
        """
        let code1 = AgentStatuslineCommand.run(
            arguments: ["--agent", "claude", "--dir", base.path],
            environment: env,
            stdinData: Data(withQuota.utf8),
            nowMs: nowMs
        )
        XCTAssertEqual(code1, 0)
        let acct = try XCTUnwrap(AgentStatuslineStore.readAccountRaw(agent: "claude", baseDirectory: base))
        XCTAssertEqual(acct.fiveHour?.usedPercent, 9.0)
        XCTAssertEqual(acct.sevenDay?.usedPercent, 21.0)
        XCTAssertNil(acct.contextPercent, "account snapshot drops per-pane context")
        XCTAssertNil(acct.sessionID, "account snapshot drops per-pane sessionID")

        // Startup payload with no rate_limits must not overwrite existing account snapshot.
        let startup = """
        {"session_id": "s-2", "context_window": {"context_window_size": 1000000}}
        """
        let code2 = AgentStatuslineCommand.run(
            arguments: ["--agent", "claude", "--dir", base.path],
            environment: env,
            stdinData: Data(startup.utf8),
            nowMs: nowMs + 60_000
        )
        XCTAssertEqual(code2, 0)
        let kept = try XCTUnwrap(AgentStatuslineStore.readAccountRaw(agent: "claude", baseDirectory: base))
        XCTAssertEqual(kept.timestampMs, nowMs)
        XCTAssertEqual(kept.fiveHour?.usedPercent, 9.0)

        // Removing the pane directory keeps accounts/claude.json intact.
        AgentStatuslineStore.remove(paneKey: pane, baseDirectory: base, removeDirectory: true)
        XCTAssertNil(AgentStatuslineStore.readRaw(paneKey: pane, baseDirectory: base))
        XCTAssertEqual(AgentStatuslineStore.readAccountRaw(agent: "claude", baseDirectory: base)?.fiveHour?.usedPercent, 9.0)
    }

    func testDefaultDirectoryRespectsFugueStatuslineDirEnv() {
        let custom = AgentStatuslineStore.defaultDirectory(
            stateDir: URL(fileURLWithPath: "/scratch/state", isDirectory: true),
            environment: ["HOME": "/scratch/home", "FUGUE_STATUSLINE_DIR": " /scratch/server/statusline "]
        )
        XCTAssertEqual(custom.path, "/scratch/server/statusline")

        let fallback = AgentStatuslineStore.defaultDirectory(
            stateDir: URL(fileURLWithPath: "/scratch/state", isDirectory: true),
            environment: ["HOME": "/scratch/home", "FUGUE_STATUSLINE_DIR": "relative/path"]
        )
        XCTAssertEqual(fallback.path, "/scratch/state/statusline")
    }
}
