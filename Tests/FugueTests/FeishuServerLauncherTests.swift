import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// fugue-server answers the owner's new Feishu messages with its own session launcher
/// (`feishu_launcher.v1`): the app sends it the launcher's preferences with the bridge settings
/// and the group chats it binds to a tab, whose messages stay the app's. Runs a scratch
/// `fugue-server` (`server/target/debug`) with the bridge off, so nothing reaches Feishu.
@MainActor
final class FeishuServerLauncherTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-server-launcher-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func serverBinary() -> URL? {
        let debug = TestServerBinary.url(.debug)
        return FileManager.default.isExecutableFile(atPath: debug.path) ? debug : nil
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func startServer() throws -> FugueServerClient {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-flau-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil }, "the server did not say what it supports")
        return client
    }

    /// A coordinator with the bridge configured but off, so neither side contacts Feishu.
    private func makeCoordinator() -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging())
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_launcher",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        ))
        return coordinator
    }

    func testTheServerAdvertisesItsLauncher() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.features?.contains(FeishuBridgeCoordinator.serverLauncherFeature) == true)
    }

    func testTheLaunchersPreferencesReachTheServerWithTheSettings() throws {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences {
            $0.defaultLauncherAgent = "claude"
            $0.groupSessionLayout = .flat
            $0.allowInboundControl = false
        }
        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { (try? client.feishuGetConfig().bridge) != nil }, "the settings were sent")
        let bridge = try XCTUnwrap(client.feishuGetConfig().bridge)
        XCTAssertEqual(bridge.default_launcher_agent, "claude")
        XCTAssertEqual(bridge.group_session_layout, "flat")
        XCTAssertFalse(bridge.allow_inbound_control)
        XCTAssertTrue(bridge.auto_bind_agent_panes)
    }

    func testTheGroupsBoundToATabGoWithTheTopicRoutes() throws {
        let client = try startServer()
        defer { client.disconnect() }
        // An older server ignores the extra field; this one takes it.
        let count = try client.feishuSetTopicRoutes(
            [ServerFeishuTopicRouteDTO(block_id: "block:A", message_ids: ["om_1"])],
            flatGroups: ["oc_bound_group"]
        )
        XCTAssertEqual(count, 1)
    }

    func testTheSettingsEncodeAsTheServerReadsThem() throws {
        var prefs = FeishuBridgePreferences()
        prefs.groupSessionLayout = .topic
        prefs.cardFooterExtensionRefreshSeconds = 90
        let data = try JSONEncoder().encode(FeishuBridgeCoordinator.serverBridgeSettings(prefs))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["group_session_layout"] as? String, "topic")
        XCTAssertEqual(object["default_launcher_agent"] as? String, "codex")
        XCTAssertEqual(object["card_footer_extension_refresh_seconds"] as? Int, 90)
        // The settings that are fixed now are not sent; the server fixes the same
        // (`fugue_feishu::bridge::settings::RETIRED_KEYS`).
        for key in ["multi_bot_policy", "auto_rename_flat_groups", "show_card_usage", "show_reply_timing",
                    "user_oauth_keepalive_enabled", "web_terminal_agents_skip_permissions"] {
            XCTAssertNil(object[key], "\(key) is not sent")
        }
    }

    /// A server copy an older client wrote still names the retired settings: it decodes, and
    /// what it says about them is not read.
    func testAServerCopyThatStillNamesRetiredSettingsDecodes() throws {
        let stored = Data(#"""
        {"auto_bind_agent_panes": true, "allow_inbound_control": true, "default_launcher_agent": "claude",
         "allow_guest_read_only_web_terminal": false, "group_session_layout": "flat", "group_mention_free": false,
         "repost_finished_turn_cards": true, "card_footer_extension_command": "", "card_footer_extension_refresh_seconds": 60,
         "user_oauth_callback_port": 14580,
         "multi_bot_policy": "actAsPrimary", "auto_rename_flat_groups": false, "show_card_usage": false,
         "show_reply_timing": false, "user_oauth_keepalive_enabled": false, "web_terminal_agents_skip_permissions": true}
        """#.utf8)
        let decoded = try JSONDecoder().decode(ServerFeishuBridgeSettingsDTO.self, from: stored)
        XCTAssertEqual(decoded.default_launcher_agent, "claude")
        XCTAssertFalse(decoded.group_mention_free)
        let sentBack = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertNil(sentBack["web_terminal_agents_skip_permissions"])
        XCTAssertNil(sentBack["multi_bot_policy"])
    }
}
