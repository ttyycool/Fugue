import Foundation
import XCTest
@testable import Fugue
import class FugueServerSettingsKit.ServerSettingsStore
import struct FugueServerSettingsKit.LocalFugueServer
import FugueTestDefaults

/// fugue-server is the one copy of the server-level settings (`settings_events.v1`): a change
/// another client makes (a second `FugueServerClient` here, as Fugue Agents or the menu-bar helper
/// would) shows in the Terminal's models at once through `settings.changed`, and the Terminal
/// never writes its older copy back, neither on reconnecting nor when the user changes another
/// field. The Terminal hands its settings over only to a server that has none. Runs a scratch
/// `fugue-server` (`server/target/debug`) with Feishu off, so nothing reaches Feishu.
@MainActor
final class ServerSettingsSourceTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?
    private var clients: [FugueServerClient] = []

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-server-settings-source-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        FugueServerSettingsEvents.shared.attach(previousRuntime)
        clients.forEach { $0.disconnect() }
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

    private func startServer() throws {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-sss-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("FUGUE_") { env.removeValue(forKey: key) }
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
    }

    /// A new connection to the scratch server.
    private func connect() -> FugueServerClient {
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil }, "the server did not say what it supports")
        clients.append(client)
        return client
    }

    /// The Terminal's connection: the runtime's server, followed for `settings.changed`.
    private func connectTerminal() -> FugueServerClient {
        let client = connect()
        XCTAssertTrue(client.supportsSettingsEvents)
        FugueServerRuntime.shared = client
        FugueServerSettingsEvents.shared.start()
        FugueServerSettingsEvents.shared.attach(client)
        return client
    }

    /// The bridge configured but off, so neither side contacts Feishu.
    private func makeCoordinator() -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging())
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_terminal",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        ))
        return coordinator
    }

    private func serverConfig(_ client: FugueServerClient) -> [String: Any] {
        (try? client.feishuGetConfigObject()) ?? [:]
    }

    private func bridge(_ client: FugueServerClient) -> [String: Any] {
        serverConfig(client)["bridge"] as? [String: Any] ?? [:]
    }

    /// Another client's edit: the server's settings with `change` applied.
    private func edit(_ client: FugueServerClient, _ change: (inout [String: Any]) -> Void) throws {
        var config = try client.feishuGetConfigObject()
        change(&config)
        try client.feishuSetConfigObject(config)
    }

    func testTheTerminalHandsItsSettingsOnlyToAServerThatHasNone() throws {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences { $0.repostFinishedTurnCards = true; $0.defaultLauncherAgent = "claude" }
        try startServer()
        let terminal = connectTerminal()
        XCTAssertEqual(serverConfig(terminal)["saved"] as? Bool, false)
        coordinator.reconcileFeishuConfigWithServer(client: terminal)
        XCTAssertTrue(runLoop(until: 5) { self.serverConfig(terminal)["saved"] as? Bool == true }, "the settings were handed over")
        XCTAssertEqual(serverConfig(terminal)["app_id"] as? String, "cli_test_app")
        XCTAssertEqual(bridge(terminal)["repost_finished_turn_cards"] as? Bool, true)
        XCTAssertEqual(bridge(terminal)["default_launcher_agent"] as? String, "claude")
        // The settings that are fixed now are not part of what the Terminal hands over.
        for key in ["multi_bot_policy", "auto_rename_flat_groups", "show_card_usage", "show_reply_timing",
                    "user_oauth_keepalive_enabled", "web_terminal_agents_skip_permissions"] {
            XCTAssertNil(bridge(terminal)[key], "\(key) was handed over")
        }

        // A second Terminal with other settings connecting to the same server takes the server's.
        let otherDefaults = TestDefaults.suite(suiteName + "-2")!
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName + "-2") }
        // Its saved settings, as it launches with them.
        FeishuBridgePreferences(enabled: false, appID: "cli_other", appSecret: "sec_other").save(otherDefaults, postNotification: false)
        let second = FeishuBridgeCoordinator(defaults: otherDefaults, messaging: MockFeishuMessaging())
        XCTAssertEqual(second.preferences.trimmedAppID, "cli_other")
        second.reconcileFeishuConfigWithServer(client: terminal)
        XCTAssertTrue(runLoop(until: 5) { second.preferences.trimmedAppID == "cli_test_app" }, "the server's settings won")
        XCTAssertTrue(second.preferences.repostFinishedTurnCards)
        XCTAssertEqual(second.preferences.defaultLauncherAgent, "claude")
        XCTAssertEqual(serverConfig(terminal)["app_id"] as? String, "cli_test_app", "nothing was sent back")
    }

    func testAnotherClientsChangeShowsLiveAndSurvivesAReconnect() throws {
        let coordinator = makeCoordinator()
        try startServer()
        var terminal = connectTerminal()
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { self.serverConfig(terminal)["saved"] as? Bool == true })

        // Fugue Agents changes the Feishu settings: the Terminal shows them through
        // `settings.changed`, well before its 3-second status poll.
        let deck = connect()
        let started = Date()
        try edit(deck) {
            var bridge = $0["bridge"] as? [String: Any] ?? [:]
            bridge["repost_finished_turn_cards"] = true
            bridge["default_launcher_agent"] = "codex-deck"
            $0["bridge"] = bridge
            var schedule = $0["schedule"] as? [String: Any] ?? [:]
            schedule["max_run_hours"] = 7.0
            $0["schedule"] = schedule
            $0["show_thinking"] = true
        }
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.repostFinishedTurnCards }, "the change did not reach the Terminal")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "it came with the event, not the status poll")
        XCTAssertEqual(coordinator.preferences.defaultLauncherAgent, "codex-deck")
        XCTAssertEqual(coordinator.preferences.scheduleMaxRunHours, 7)
        XCTAssertTrue(coordinator.preferences.showThinkingProcess)
        // Saved here too (the cache the next launch starts from).
        XCTAssertTrue(FeishuBridgePreferences.load(defaults).repostFinishedTurnCards)

        // While the Terminal is away, Deck changes them again; reconnecting keeps Deck's.
        terminal.disconnect()
        try edit(deck) {
            var bridge = $0["bridge"] as? [String: Any] ?? [:]
            bridge["group_mention_free"] = false
            $0["bridge"] = bridge
            $0["owner_open_id"] = "ou_deck_owner"
        }
        terminal = connectTerminal()
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { !coordinator.preferences.groupMentionFree }, "the Terminal took the server's settings")
        XCTAssertEqual(coordinator.preferences.ownerOpenID, "ou_deck_owner")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(bridge(deck)["group_mention_free"] as? Bool, false, "the Terminal did not write its older copy back")
        XCTAssertEqual(bridge(deck)["repost_finished_turn_cards"] as? Bool, true)
        XCTAssertEqual(serverConfig(deck)["owner_open_id"] as? String, "ou_deck_owner")
        coordinator.stop()
    }

    func testAChangeMadeInTheTerminalKeepsAnotherClientsChange() throws {
        let coordinator = makeCoordinator()
        try startServer()
        let terminal = connectTerminal()
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { self.serverConfig(terminal)["saved"] as? Bool == true })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        // Deck changes one field, and before the Terminal has heard of it the user changes
        // another one in the Terminal's Settings.
        let deck = connect()
        try edit(deck) {
            var bridge = $0["bridge"] as? [String: Any] ?? [:]
            bridge["repost_finished_turn_cards"] = true
            // A client from before these were fixed still writes them: kept for it, read by no one.
            bridge["show_reply_timing"] = false
            bridge["web_terminal_agents_skip_permissions"] = true
            $0["bridge"] = bridge
        }
        coordinator.updatePreferences { $0.groupMentionFree = false }

        XCTAssertTrue(runLoop(until: 5) { self.bridge(deck)["group_mention_free"] as? Bool == false }, "the Terminal's change reached the server")
        XCTAssertEqual(bridge(deck)["repost_finished_turn_cards"] as? Bool, true, "Deck's change was kept")
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.repostFinishedTurnCards }, "the Terminal shows both")
        XCTAssertFalse(coordinator.preferences.groupMentionFree)
        XCTAssertEqual(bridge(deck)["show_reply_timing"] as? Bool, false, "the Terminal's patch left the other client's retired keys alone")
        XCTAssertEqual(bridge(deck)["web_terminal_agents_skip_permissions"] as? Bool, true)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: FeishuBridgePreferences.defaultsKey))) as? [String: Any])
        for key in FeishuBridgePreferences.retiredKeys {
            XCTAssertNil(saved[key], "\(key) was taken from the server's copy")
        }
        coordinator.stop()
    }

    func testWebShellAndRelayChangesShowLive() throws {
        let coordinator = makeCoordinator()
        try startServer()
        let terminal = connectTerminal()
        // Only the event follower: no status poll runs, so what arrives came with the events.
        coordinator.followServerSettings()
        XCTAssertFalse(coordinator.preferences.webShellEnabled)

        let deck = connect()
        _ = try deck.webShellSetEnabled(true)
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.webShellEnabled }, "Web Shell on reached the Terminal")
        XCTAssertEqual(coordinator.serverWebShellStatus?.enabled, true)

        try deck.serverSetConfig(["relay_url": "https://relay.invalid:8443", "relay_enabled": false, "relay_auth_token": "relay-secret"])
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.webTerminalRelayHost == "https://relay.invalid:8443" }, "the relay reached the Terminal")
        XCTAssertEqual(coordinator.serverRelayAuthToken, "relay-secret")
        // Nothing went back: the server's relay is the one Deck set.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try terminal.serverGetConfig().config.relay_url, "https://relay.invalid:8443")

        // The Remote Hosts page (the shared settings' store, as the Settings window hosts it)
        // reloads at once too: nothing polls within the time waited.
        let page = ServerSettingsStore(localServer: LocalFugueServer(stateDirectory: stateDir.path), options: .init(pollInterval: 60))
        defer { page.stop() }
        let started = Task { await page.start() }
        XCTAssertTrue(runLoop(until: 5) { page.config != nil })
        _ = started
        try deck.serverSetConfig(["node_name": "deck-renamed"])
        XCTAssertTrue(runLoop(until: 3) { page.config?.config.node_name == "deck-renamed" }, "the page did not follow the change")
    }

    /// A Fugue that ran its own relay tunnel kept the relay's token itself. The first server it
    /// meets gets the relay with that token, or a relay that asks for one would refuse it.
    func testTheFirstHandOverGivesTheServerTheRelayWithItsToken() throws {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences {
            $0.webTerminalRelayEnabled = false
            $0.webTerminalRelayHost = "relay.invalid"
            $0.webTerminalRelayPort = 8765
            $0.webTerminalRelayAuthToken = "token-the-app-kept"
        }
        try startServer()
        let terminal = connectTerminal()
        XCTAssertEqual(try terminal.serverGetConfig().config.relay_auth_token ?? "", "", "a new server has no token")
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { (try? terminal.serverGetConfig().config.relay_url)?.isEmpty == false }, "the relay was handed over")
        XCTAssertEqual(try terminal.serverGetConfig().config.relay_auth_token, "token-the-app-kept")
        XCTAssertTrue(runLoop(until: 5) { coordinator.serverRelayAuthToken == "token-the-app-kept" })
        coordinator.stop()
    }

    /// The tunnel a Fugue ran itself had its own ID and secret, and the relay keeps the ID for
    /// that secret. The server gets both with the relay, so this Mac's public address (the Web
    /// Shell link the user shared) stays what it was.
    func testTheFirstHandOverGivesTheServerTheTunnelIdentityTheAppUsed() throws {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences {
            $0.webTerminalRelayEnabled = false
            $0.webTerminalRelayHost = "relay.invalid"
            $0.webTerminalRelayPort = 8765
        }
        // As a Fugue that ran the tunnel left it: the ID in its defaults, the secret kept for it.
        let own = (tunnelID: "tunnel_of_the_app_01", tunnelSecret: String(repeating: "5e", count: 32))
        defaults.set(own.tunnelID, forKey: "fugue.feishu.webTerminalRelay.tunnelID")
        FeishuCredentialStore.saveRelayTunnelSecret(own.tunnelSecret, for: own.tunnelID, defaults: defaults)
        XCTAssertEqual(FeishuWebTerminalRelayIdentity.persistedIdentityIfAny(defaults: defaults)?.tunnelID, own.tunnelID)
        try startServer()
        let terminal = connectTerminal()
        XCTAssertEqual(try terminal.serverGetConfig().config.tunnel_id, "", "a new server has no tunnel of its own choosing")
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { (try? terminal.serverGetConfig().config.relay_url)?.isEmpty == false }, "the relay was handed over")
        XCTAssertEqual(try terminal.serverGetConfig().config.tunnel_id, own.tunnelID)
        let stored = try JSONSerialization.jsonObject(
            with: Data(contentsOf: stateDir.appendingPathComponent("relay-tunnel.json"))) as? [String: String]
        XCTAssertEqual(stored, ["tunnel_id": own.tunnelID, "secret": own.tunnelSecret], "the server presents the app's secret to the relay")
        coordinator.stop()
    }

    func testARelayRemovedElsewhereIsNotHandedBackOnReconnect() throws {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences {
            $0.webTerminalRelayEnabled = false
            $0.webTerminalRelayHost = "relay.invalid"
            $0.webTerminalRelayPort = 8765
        }
        try startServer()
        var terminal = connectTerminal()
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { (try? terminal.serverGetConfig().config.relay_url)?.isEmpty == false }, "the relay was handed over")
        XCTAssertTrue(runLoop(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.relayHandedToServerDefaultsKey) })

        // Deck removes the relay while the Terminal is away.
        terminal.disconnect()
        let deck = connect()
        try deck.serverSetConfig(["relay_url": "", "relay_enabled": false])
        terminal = connectTerminal()
        coordinator.applyLifecycle()
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.trimmedWebTerminalRelayHost.isEmpty }, "the Terminal took the server's relay")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(try deck.serverGetConfig().config.relay_url, "", "the old relay was not sent back")
        coordinator.stop()
    }

    func testAgentIntegrationsInstalledElsewhereShowInTheTerminal() throws {
        try startServer()
        let terminal = connectTerminal()
        guard terminal.supportsAgentLaunch else { throw XCTSkip("the server does not install integrations") }
        let home = stateDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let context = AgentIntegrationContext(root: home, project: false, cli: URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Resources/bin/fugue"))
        let controller = AgentIntegrationController(context, server: { terminal })
        XCTAssertTrue(runLoop(until: 5) { !controller.busy })
        XCTAssertFalse(controller.enabled)

        let deck = connect()
        _ = try deck.changeAgentIntegrations(context, install: true, agents: [.claude])
        XCTAssertTrue(runLoop(until: 5) { controller.enabled }, "the install made elsewhere did not show")
    }

    func testTheMergeTakesOnlyTheFieldsChangedHere() {
        let base: [String: Any] = ["enabled": false, "bridge": ["a": 1, "b": 1], "app_id": "x"]
        let mine: [String: Any] = ["enabled": false, "bridge": ["a": 2, "b": 1], "app_id": "x"]
        let theirs: [String: Any] = ["enabled": true, "bridge": ["a": 1, "b": 3], "app_id": "y", "saved": true]
        let merged = FeishuBridgeCoordinator.mergeServerFeishuConfig(base: base, mine: mine, theirs: theirs)
        XCTAssertEqual(merged["enabled"] as? Bool, true)
        XCTAssertEqual(merged["app_id"] as? String, "y")
        XCTAssertEqual((merged["bridge"] as? [String: Any])?["a"] as? Int, 2)
        XCTAssertEqual((merged["bridge"] as? [String: Any])?["b"] as? Int, 3)
        XCTAssertNil(merged["saved"])

        // Handover: all to a server with none; to one with settings, only what it lacks.
        let mineAll: [String: Any] = ["app_id": "x", "bridge": ["a": 1], "schedule": ["s": 1], "language": "en"]
        XCTAssertEqual(FeishuBridgeCoordinator.serverFeishuHandover(mine: mineAll, theirs: ["saved": false])?["app_id"] as? String, "x")
        XCTAssertNil(FeishuBridgeCoordinator.serverFeishuHandover(mine: mineAll, theirs: [
            "saved": true, "app_id": "y", "bridge": ["a": 2], "schedule": ["s": 2], "language": "en",
        ]))
        let partial = FeishuBridgeCoordinator.serverFeishuHandover(mine: mineAll, theirs: ["saved": true, "app_id": "y", "language": "zh-Hans"])
        XCTAssertEqual(partial?["app_id"] as? String, "y")
        XCTAssertEqual((partial?["bridge"] as? [String: Any])?["a"] as? Int, 1)
        XCTAssertEqual(partial?["language"] as? String, "en")
        XCTAssertEqual(partial?["web_terminal_relay_host"] as? String, "", "the relay is never sent with the Feishu settings")
    }

    func testAnOwnerDerivedFromTheTargetStaysDerived() {
        var prefs = FeishuBridgePreferences()
        prefs.targetID = "ou_target"
        prefs.receiveIDType = .openID
        prefs.ownerOpenID = ""
        let adopted = FeishuBridgeCoordinator.preferences(prefs, adoptingServerFeishuConfig: [
            "receive_id": "ou_target", "receive_id_type": "open_id", "owner_open_id": "ou_target",
        ])
        XCTAssertEqual(adopted.ownerOpenID, "", "the effective owner already matched")
        let changed = FeishuBridgeCoordinator.preferences(prefs, adoptingServerFeishuConfig: ["owner_open_id": "ou_other"])
        XCTAssertEqual(changed.ownerOpenID, "ou_other")
    }

    func testTheEventDecodes() throws {
        let frame = Data(#"{"seq":4,"event":"settings.changed","payload":{"area":"webshell","revision":3}}"#.utf8)
        XCTAssertEqual(ServerSettingsChange.decode(eventFrame: frame), ServerSettingsChange(area: "webshell", revision: 3))
        XCTAssertNil(ServerSettingsChange.decode(eventFrame: Data(#"{"seq":1,"event":"remote_hosts.changed","payload":{}}"#.utf8)))
    }
}
