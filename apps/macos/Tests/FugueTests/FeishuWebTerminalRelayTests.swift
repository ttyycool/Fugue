import AppKit
import CryptoKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Fugue
import struct FugueServerSettingsKit.RelayAddress
import FugueTestDefaults

@MainActor
final class FeishuWebTerminalRelayTests: XCTestCase {
    private var originalShell: String?
    private var defaults: UserDefaults!
    private var suite: String!
    private var models: [WorkspaceModel] = []
    private var relayProcess: Process?

    override func setUp() async throws {
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("FugueWebRelay-" + UUID().uuidString)
        defaults = TestDefaults.suite(suite)!
    }

    override func tearDown() async throws {
        if let proc = relayProcess {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            relayProcess = nil
        }
        models.forEach { $0.closeAll() }
        models = []
        if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
        defaults.removeTestSuite(named: suite)
    }

    // MARK: - Unit Tests

    func testRelayEndpointParsingAndURLGeneration() throws {
        let ip = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "1.2.3.4", port: 8765))
        XCTAssertEqual(ip.scheme, "http")
        XCTAssertEqual(ip.host, "1.2.3.4")
        XCTAssertEqual(ip.port, 8765)
        XCTAssertEqual(ip.tunnelWebSocketURL?.absoluteString, "ws://1.2.3.4:8765/_fugue/tunnel")
        XCTAssertEqual(ip.publicBaseURL(tunnelID: "abc12345"), "http://1.2.3.4:8765/t/abc12345")

        let httpsDefault = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "https://relay.example.com", port: 0))
        XCTAssertEqual(httpsDefault.scheme, "https")
        XCTAssertEqual(httpsDefault.port, 443)
        XCTAssertEqual(httpsDefault.tunnelWebSocketURL?.absoluteString, "wss://relay.example.com/_fugue/tunnel")
        XCTAssertEqual(httpsDefault.publicBaseURL(tunnelID: "abc12345"), "https://relay.example.com/t/abc12345")

        let httpsCustom = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "https://relay.example.com/fugue/", port: 8443))
        XCTAssertEqual(httpsCustom.tunnelWebSocketURL?.absoluteString, "wss://relay.example.com:8443/fugue/_fugue/tunnel")
        XCTAssertEqual(httpsCustom.publicBaseURL(tunnelID: "abc12345"), "https://relay.example.com:8443/fugue/t/abc12345")

        let httpPort80 = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "relay.example.com", port: 80))
        XCTAssertEqual(httpPort80.tunnelWebSocketURL?.absoluteString, "ws://relay.example.com/_fugue/tunnel")
        XCTAssertEqual(httpPort80.publicBaseURL(tunnelID: "abc12345"), "http://relay.example.com/t/abc12345")

        let ipv6 = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "::1", port: 8765))
        XCTAssertEqual(ipv6.tunnelWebSocketURL?.absoluteString, "ws://[::1]:8765/_fugue/tunnel")
        XCTAssertEqual(ipv6.publicBaseURL(tunnelID: "abc12345"), "http://[::1]:8765/t/abc12345")

        let normalized = FeishuWebTerminalRelayEndpoint.normalizeAddressInput("10.0.0.5:9001", fallbackPort: 8765)
        XCTAssertEqual(normalized.host, "10.0.0.5")
        XCTAssertEqual(normalized.port, 9001)

        let normalizedHTTPS = FeishuWebTerminalRelayEndpoint.normalizeAddressInput("https://relay.example.com:8443/sub/", fallbackPort: 8765)
        XCTAssertEqual(normalizedHTTPS.host, "https://relay.example.com/sub")
        XCTAssertEqual(normalizedHTTPS.port, 8443)

        // An address without a scheme stays http/ws so configured relays keep working, and it
        // is reported as cleartext so Settings can warn about it.
        XCTAssertTrue(ip.isCleartext)
        XCTAssertTrue(httpPort80.isCleartext)
        XCTAssertFalse(httpsDefault.isCleartext)
        XCTAssertFalse(httpsCustom.isCleartext)
        XCTAssertTrue(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "1.2.3.4", portText: "8765", saved: nil))
        XCTAssertTrue(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "http://relay.example.com", portText: "", saved: nil))
        XCTAssertTrue(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "ws://relay.example.com:9000", portText: "", saved: nil))
        XCTAssertFalse(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "https://relay.example.com", portText: "", saved: nil))
        XCTAssertFalse(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "wss://relay.example.com", portText: " 8443 ", saved: nil))
        // While the draft does not parse, the saved endpoint decides; with neither there is nothing to warn about.
        XCTAssertTrue(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "", portText: "", saved: ip))
        XCTAssertFalse(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "bad host", portText: "x", saved: httpsDefault))
        XCTAssertFalse(FeishuWebTerminalRelayEndpoint.draftIsCleartext(host: "", portText: "", saved: nil))

        XCTAssertNil(FeishuWebTerminalRelayEndpoint.parse(host: "", port: 8765))
        XCTAssertNil(FeishuWebTerminalRelayEndpoint.parse(host: "bad host", port: 8765))
        XCTAssertNil(FeishuWebTerminalRelayEndpoint.parse(host: "1.2.3.4", port: 0))
        XCTAssertNil(FeishuWebTerminalRelayEndpoint.parse(host: "1.2.3.4", port: 70000))
        XCTAssertNil(FeishuWebTerminalRelayEndpoint.parse(host: "ftp://relay.example.com", port: 8765))
    }

    func testRelayPreferencesPersistAndDecodeOlderSettings() throws {
        XCTAssertFalse(FeishuBridgePreferences.standard.webTerminalRelayEnabled)
        XCTAssertEqual(FeishuBridgePreferences.standard.webTerminalRelayHost, "")
        XCTAssertEqual(FeishuBridgePreferences.standard.webTerminalRelayPort, 8765)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(FeishuBridgePreferences.standard)) as? [String: Any])
        legacy.removeValue(forKey: "webTerminalRelayEnabled")
        legacy.removeValue(forKey: "webTerminalRelayHost")
        legacy.removeValue(forKey: "webTerminalRelayPort")
        legacy.removeValue(forKey: "webTerminalRelayAuthToken")
        legacy.removeValue(forKey: "webTerminalRelayTunnelID")
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(decoded.webTerminalRelayEnabled)
        XCTAssertEqual(decoded.webTerminalRelayHost, "")
        XCTAssertEqual(decoded.webTerminalRelayPort, 8765)
        XCTAssertEqual(decoded.webTerminalRelayAuthToken, "")
        XCTAssertEqual(decoded.webTerminalRelayTunnelID, "")

        var configured = FeishuBridgePreferences.standard
        configured.webTerminalRelayEnabled = true
        configured.webTerminalRelayHost = "relay.example.com"
        configured.webTerminalRelayPort = 9000
        configured.webTerminalRelayAuthToken = "relay_bearer_secret_42"
        configured.webTerminalRelayTunnelID = "stable_tunnel_01"
        configured.save(defaults, postNotification: false)

        // Relay auth token must be scrubbed out of UserDefaults JSON and stored in FeishuCredentialStore
        let rawStored = try XCTUnwrap(defaults.data(forKey: FeishuBridgePreferences.defaultsKey))
        let rawString = String(decoding: rawStored, as: UTF8.self)
        XCTAssertFalse(rawString.contains("relay_bearer_secret_42"), "Relay auth token must not remain plaintext in UserDefaults")

        let loaded = FeishuBridgePreferences.load(defaults)
        XCTAssertTrue(loaded.webTerminalRelayEnabled)
        XCTAssertEqual(loaded.webTerminalRelayHost, "relay.example.com")
        XCTAssertEqual(loaded.webTerminalRelayPort, 9000)
        XCTAssertEqual(loaded.webTerminalRelayAuthToken, "relay_bearer_secret_42")
        XCTAssertEqual(loaded.webTerminalRelayTunnelID, "stable_tunnel_01")

        // The tunnel the app ran itself: its ID with the secret kept for it, for the server to take over.
        XCTAssertNil(FeishuWebTerminalRelayIdentity.persistedIdentityIfAny(defaults: defaults, preferredTunnelID: loaded.webTerminalRelayTunnelID))
        let secret = String(repeating: "5e", count: 32)
        FeishuCredentialStore.saveRelayTunnelSecret(secret, for: "stable_tunnel_01", defaults: defaults)
        let identity = FeishuWebTerminalRelayIdentity.persistedIdentityIfAny(defaults: defaults, preferredTunnelID: loaded.webTerminalRelayTunnelID)
        XCTAssertEqual(identity?.tunnelID, "stable_tunnel_01")
        XCTAssertEqual(identity?.tunnelSecret, secret)
    }

    /// A preference an earlier build stored on is read past and not saved again.
    func testAStoredSkipPermissionsPreferenceIsReadPastAndDropped() throws {
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(FeishuBridgePreferences.standard)) as? [String: Any])
        XCTAssertNil(stored["webTerminalAgentsSkipPermissions"])
        stored["webTerminalAgentsSkipPermissions"] = true
        stored["allowGuestReadOnlyWebTerminal"] = true
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONSerialization.data(withJSONObject: stored))
        var expected = FeishuBridgePreferences.standard
        expected.allowGuestReadOnlyWebTerminal = true
        XCTAssertEqual(decoded, expected)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertNil(saved["webTerminalAgentsSkipPermissions"])
        XCTAssertTrue(FeishuBridgePreferences.retiredKeys.contains("webTerminalAgentsSkipPermissions"))
    }

    /// The old default kept the web terminal on this Mac; a saved one becomes the new default, and
    /// a choice made since stays.
    func testTheOldLoopbackDefaultBecomesTheNetworkOneAndAnOptOutStays() throws {
        let legacy = Data(#"{"format":"fugue-feishu-bridge-v1","enabled":true,"webTerminalBindAllInterfaces":false}"#.utf8)
        var prefs = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacy)
        XCTAssertTrue(prefs.webTerminalBindAllInterfaces)
        prefs.webTerminalBindAllInterfaces = false
        XCTAssertFalse(try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(prefs)).webTerminalBindAllInterfaces)
    }

    func testRelaySettingsSearchLocalizationAndViewLayout() {
        defer { Localization.shared.set(.english) }

        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Forward web terminal through a relay server"), "通过转发服务器访问网页终端")
        XCTAssertEqual(L("Server address"), "服务器地址")
        XCTAssertEqual(L("Port"), "端口号")
        XCTAssertEqual(L("Relay connected"), "转发服务已连接")
        XCTAssertEqual(L("Copy deploy command"), "复制部署命令")
        XCTAssertEqual(L("Relay auth token"), "转发访问令牌")
        XCTAssertTrue(
            L("This address is not encrypted (http). Anyone on the network path can read access links, session tokens and everything typed in the web terminal. Use an https:// address to encrypt the connection.")
                .hasPrefix("该地址未加密")
        )
        XCTAssertTrue(FeishuBridgePreferences.isValidRelayAuthToken("Abc-123_~token"))
        XCTAssertTrue(FeishuBridgePreferences.isValidRelayAuthToken(""))
        XCTAssertFalse(FeishuBridgePreferences.isValidRelayAuthToken("has space"))
        XCTAssertFalse(FeishuBridgePreferences.isValidRelayAuthToken("令牌"))
        XCTAssertFalse(FeishuBridgePreferences.isValidRelayAuthToken("line\nbreak"))
        XCTAssertEqual(L("Include tool calls"), "输出工具调用")
        XCTAssertEqual(
            L("Show collapsible tool call panels (shell commands, file reads, and edits) in Feishu cards"),
            "在飞书卡片中以折叠面板展示命令执行、文件读写等工具调用记录"
        )
        XCTAssertEqual(L("Include thinking process"), "输出思考过程")
        XCTAssertEqual(
            L("Show agent reasoning and thinking summaries in Feishu cards"),
            "在飞书卡片中展示智能体的推理与思考摘要"
        )
        let deployCmd = RelayAddress.deployCommand(port: 9000)
        XCTAssertTrue(deployCmd.hasPrefix("git archive --remote="), deployCmd)
        XCTAssertTrue(deployCmd.contains("main relay/deploy.sh | tar -xO | bash -s -- --port 9000"), deployCmd)
        XCTAssertTrue(RelayAddress.deployCommand(port: 0).hasSuffix("--port 8765"))

        // The relay is configured in Settings › Remote Hosts only.
        let nav = SettingsNavigation()
        nav.query = "转发"
        XCTAssertTrue(nav.results.contains { $0.id == "remote-hosts-relay" })
        nav.query = "relay"
        XCTAssertTrue(nav.results.contains { $0.id == "remote-hosts-relay" })
        nav.query = "remote server"
        XCTAssertEqual(nav.results.first?.id, "remote-hosts")

        let coordinator = FeishuBridgeCoordinator(defaults: defaults)
        defer { coordinator.stop() }

        // Toggling the output visibility preferences updates the coordinator's state.
        coordinator.updatePreferences {
            $0.showToolCalls = false
            $0.showThinkingProcess = true
        }
        XCTAssertFalse(coordinator.preferences.showToolCalls)
        XCTAssertTrue(coordinator.preferences.showThinkingProcess)
    }

    func testRelaySettingsWarnAboutCleartextRelayAddress() throws {
        func makeCoordinator(relayHost: String, feishuConnected: Bool) throws -> (FeishuBridgeCoordinator, () -> Void) {
            let name = TestDefaults.name("FugueWebRelayWarn-\(UUID().uuidString)")
            let suiteDefaults = try XCTUnwrap(TestDefaults.suite(name))
            let coordinator = FeishuBridgeCoordinator(defaults: suiteDefaults)
            coordinator.updatePreferences {
                if feishuConnected {
                    $0.appID = "cli_warn_test"
                    $0.appSecret = "sec_warn_test"
                    $0.enabled = true
                    $0.targetID = "ou_warn_test"
                } else {
                    $0.webShellEnabled = true
                }
                $0.webTerminalRelayEnabled = true
                $0.webTerminalRelayHost = relayHost
                $0.webTerminalRelayPort = 8765
                $0.webTerminalRelayAuthToken = "warn_relay_token_01"
            }
            return (coordinator, {
                coordinator.stop()
                suiteDefaults.removeTestSuite(named: name)
            })
        }

        // A plain-HTTP relay address is known as cleartext whichever card turned the relay on.
        for feishuConnected in [true, false] {
            let (plainCoordinator, disposePlain) = try makeCoordinator(relayHost: "192.0.2.10", feishuConnected: feishuConnected)
            defer { disposePlain() }
            XCTAssertEqual(plainCoordinator.preferences.webTerminalRelayEndpoint?.isCleartext, true)
        }
    }

    func testFeishuCredentialStoreAtomic0600CorruptJSONPreservationAndStaleVaultCleanup() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueCredVault-" + UUID().uuidString)
        let secretsDir = tempDir.appendingPathComponent("secrets")
        let vaultURL = secretsDir.appendingPathComponent("feishu-credentials.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Writing creates secrets dir with 0700 and vault file atomically with 0600
        XCTAssertTrue(FeishuCredentialStore.writeVaultFile(secret: "secret-one", account: "cli_app_1", to: vaultURL))
        var fileStat = stat()
        XCTAssertEqual(lstat(vaultURL.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600, "Vault file must be created with 0o600 permissions")
        var dirStat = stat()
        XCTAssertEqual(lstat(secretsDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700, "Secrets directory must have 0o700 permissions")

        XCTAssertTrue(FeishuCredentialStore.writeVaultFile(secret: "secret-two", account: "cli_app_2", to: vaultURL))
        XCTAssertEqual(FeishuCredentialStore.readVaultFile(account: "cli_app_1", from: vaultURL), "secret-one")
        XCTAssertEqual(FeishuCredentialStore.readVaultFile(account: "cli_app_2", from: vaultURL), "secret-two")

        // 2. Successful Keychain save removes stale plaintext vault entry for that account without touching others
        var keychainSaved: [String: String] = [:]
        FeishuCredentialStore.saveSecretToStore(
            secret: "secret-one-rotated",
            account: "cli_app_1",
            useKeychain: true,
            writeKeychain: { secret, account in
                keychainSaved[account] = secret
                return true
            },
            vaultURL: vaultURL
        )
        XCTAssertEqual(keychainSaved["cli_app_1"], "secret-one-rotated")
        XCTAssertNil(FeishuCredentialStore.readVaultFile(account: "cli_app_1", from: vaultURL), "Stale plaintext entry should be removed after Keychain save succeeds")
        XCTAssertEqual(FeishuCredentialStore.readVaultFile(account: "cli_app_2", from: vaultURL), "secret-two", "Other accounts must remain intact")

        // 3. Corrupt JSON vault is preserved untouched instead of wiping accounts
        let corruptPayload = Data("{corrupt-vault-json-do-not-wipe".utf8)
        try corruptPayload.write(to: vaultURL, options: .atomic)
        XCTAssertFalse(FeishuCredentialStore.writeVaultFile(secret: "secret-three", account: "cli_app_3", to: vaultURL))
        XCTAssertEqual(try Data(contentsOf: vaultURL), corruptPayload, "Corrupt vault JSON must be preserved and never silently wiped")
    }

    // MARK: - Server mode: fugue-server serves the permanent Web Shell through its one tunnel

    /// A server without a Web Shell token takes the app's (saved links keep their token); a
    /// server with one keeps its own; an app with Web Shell on but no token asks the server to
    /// make one.
    func testWebShellMigrationHandsTheAppsTokenToAServerWithoutOne() {
        let token = String(repeating: "ab", count: 24)
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: false, appToken: " \(token) ", appEnabled: true),
            .adopt(token: token, enabled: true)
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: false, appToken: token, appEnabled: false),
            .adopt(token: token, enabled: false)
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: true, appToken: token, appEnabled: true),
            .keepServerState
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: false, appToken: nil, appEnabled: true),
            .enable
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: false, appToken: "short", appEnabled: false),
            .keepServerState
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellMigration(serverHasToken: false, appToken: token + " x", appEnabled: true),
            .enable,
            "a token the server would refuse is not handed over"
        )
    }

    func testWebShellURLAddsThePaneLocally() {
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellURL("http://r:8765/t/mac/w?token=abc", pane: "AB-CD"),
            "http://r:8765/t/mac/w?token=abc&pane=ab-cd"
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellURL("http://r:8765/t/mac/w", pane: "ab"),
            "http://r:8765/t/mac/w?pane=ab"
        )
        XCTAssertEqual(
            FeishuBridgeCoordinator.webShellURL("http://r/w?token=abc&pane=old", pane: "new"),
            "http://r/w?token=abc&pane=new"
        )
        XCTAssertEqual(FeishuBridgeCoordinator.webShellURL("http://r/w?token=abc", pane: nil), "http://r/w?token=abc")
        XCTAssertNil(FeishuBridgeCoordinator.webShellURL(nil, pane: "x"))
    }

    /// Each Mac has one relay tunnel, fugue-server's: connected to it, the app hands the server
    /// its Web Shell token, the permanent link goes through the server's tunnel to a pane the
    /// server hosts, typed input reaches that pane and its output comes back, and the app opens
    /// no relay connection of its own. Turning Web Shell off makes the server refuse the link.
    func testServerModeServesThePermanentWebShellThroughTheServersTunnel() throws {
        let relayScriptURL = Checkout.root
            .appendingPathComponent("relay/fugue_relay.py")
        let relayToken = "server_mode_relay_token"
        let relayPort = try startRelayProcess(scriptPath: relayScriptURL.path, extraArgs: ["--auth-token", relayToken])

        let server = try startFugueServer()
        defer { server.stop() }
        _ = try server.client.serverSetConfig([
            "relay_enabled": true,
            "relay_url": "http://127.0.0.1:\(relayPort)",
            "relay_auth_token": relayToken,
            "tunnel_id": "server_webshell_01",
        ])

        let dto = try server.client.createSession(label: "webshell", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, serverClient: server.client)
        model.attachToServerSession(dto, client: server.client)
        models = [model]
        let paneID = try XCTUnwrap(model.tabs.first?.focused)
        XCTAssertTrue(pollUntil(timeout: 5) { model.panes[paneID]?.isServerBacked == true })
        let blockID = dto.windows[0].blocks[0].block_id

        let previousRuntime = FugueServerRuntime.shared
        FugueServerRuntime.shared = server.client
        defer { FugueServerRuntime.shared = previousRuntime }

        // As the user had it before the server served Web Shell: on, with the app's own token and
        // relay settings (the app used to open a second tunnel with them).
        let appToken = String(repeating: "c0ffee", count: 8)
        FeishuCredentialStore.saveWebShellToken(appToken, defaults: defaults)
        var saved = FeishuBridgePreferences.standard
        saved.webShellEnabled = true
        saved.webTerminalBindAllInterfaces = false
        saved.webTerminalRelayEnabled = true
        saved.webTerminalRelayHost = "127.0.0.1"
        saved.webTerminalRelayPort = Int(relayPort)
        saved.webTerminalRelayTunnelID = "app_webshell_01"
        saved.save(defaults, postNotification: false)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, modelsProvider: { [model] })
        defer { coordinator.stop() }
        XCTAssertTrue(coordinator.isServerMode)
        coordinator.startIfEnabled()

        let serverBase = "http://127.0.0.1:\(relayPort)/t/server_webshell_01"
        XCTAssertTrue(
            pollUntil(timeout: 15, pollInterval: 0.05) {
                coordinator.serverWebShellStatus?.relay_state == "connected"
                    && coordinator.permanentWebShellURL?.hasPrefix(serverBase + "/w?token=") == true
            },
            "no permanent link through the server's tunnel: \(String(describing: coordinator.serverWebShellStatus))"
        )
        // The server adopted the app's token: the token part of saved links stays valid.
        XCTAssertEqual(
            URLComponents(string: coordinator.permanentWebShellURL ?? "")?.queryItems?.first { $0.name == "token" }?.value,
            appToken
        )
        // One tunnel per Mac: this process (the app) holds no connection to the relay.
        XCTAssertTrue(Self.establishedConnections(toPort: relayPort).isEmpty, Self.establishedConnections(toPort: relayPort).joined(separator: "\n"))
        XCTAssertEqual(
            httpRequest(port: relayPort, method: "GET", path: "/t/app_webshell_01/w", halfClose: false).status, 502,
            "the app's old tunnel is not registered"
        )

        let permanent = try XCTUnwrap(coordinator.permanentWebShellURL(for: paneID))
        let portal = try XCTUnwrap(URLComponents(string: permanent))
        XCTAssertEqual(portal.queryItems?.first { $0.name == "pane" }?.value, paneID.uuidString.lowercased())
        let portalPath = portal.path + "?" + (portal.percentEncodedQuery ?? "")

        let redirect = httpRequest(port: relayPort, method: "GET", path: portalPath, halfClose: false)
        XCTAssertEqual(redirect.status, 302, redirect.headers)
        let panePath = "/t/server_webshell_01/s/\(paneID.uuidString.lowercased())"
        XCTAssertTrue(redirect.headers.lowercased().contains("location: \(panePath.lowercased())"), redirect.headers)
        let cookie = extractRegex(in: redirect.headers, pattern: #"(?i)Set-Cookie: (fugue_wt_ws=[^;]+);"#)
        XCTAssertFalse(cookie.isEmpty, redirect.headers)

        let page = httpRequest(port: relayPort, method: "GET", path: panePath, headers: ["Cookie": cookie], halfClose: false)
        XCTAssertEqual(page.status, 200, page.headers)
        let wsQuery = extractRegex(in: page.body, pattern: #"var _wbWsQuery="([^"]+)";"#)
        XCTAssertTrue(wsQuery.hasPrefix("?token="), "no session token in the page")

        let echo = try runWebSocketEchoCheck(
            port: relayPort,
            path: panePath + "/" + wsQuery,
            command: "echo WEBSHELL_$((6*7))_OK\r",
            expectedMarker: "WEBSHELL_42_OK"
        )
        XCTAssertTrue(echo.writeFrameSeen, "the permanent session must be writable")
        XCTAssertTrue(echo.markerSeen, "no output from the server-hosted pane: \(echo.collected.suffix(400))")
        XCTAssertTrue(
            pollUntil(timeout: 5) { (try? server.viewport(blockID))?.contains("WEBSHELL_42_OK") == true },
            "the input never reached fugue-server's PTY"
        )
        XCTAssertTrue(Self.establishedConnections(toPort: relayPort).isEmpty, "still no relay connection from the app")

        // Off goes to the server: it refuses the link and the session from then on.
        coordinator.setWebShellEnabled(false)
        XCTAssertTrue(pollUntil(timeout: 5) { coordinator.serverWebShellStatus?.enabled == false })
        XCTAssertFalse(coordinator.preferences.webShellEnabled)
        XCTAssertNil(coordinator.permanentWebShellURL)
        XCTAssertEqual(httpRequest(port: relayPort, method: "GET", path: portalPath, halfClose: false).status, 403)
        XCTAssertEqual(httpRequest(port: relayPort, method: "GET", path: panePath, headers: ["Cookie": cookie], halfClose: false).status, 403)
    }

    // MARK: - Helpers

    private func startRelayProcess(scriptPath: String, extraArgs: [String] = []) throws -> UInt16 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // The relay refuses to start without a token; tests that are not about auth opt out explicitly.
        let authArgs = extraArgs.contains("--auth-token") ? [] : ["--allow-unauthenticated"]
        proc.arguments = ["python3", "-u", scriptPath, "--host", "127.0.0.1", "--port", "0"] + authArgs + extraArgs
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        self.relayProcess = proc

        var collected = ""
        let handle = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(8.0)
        while Date() < deadline {
            var pfd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 100)
            if ready > 0 {
                var buf = [UInt8](repeating: 0, count: 1024)
                let n = Darwin.read(handle.fileDescriptor, &buf, buf.count)
                if n > 0 {
                    collected += String(decoding: buf.prefix(n), as: UTF8.self)
                    if let range = collected.range(of: #"listening on http://127\.0\.0\.1:(\d+)"#, options: .regularExpression) {
                        let match = String(collected[range])
                        if let colon = match.lastIndex(of: ":"),
                           let port = UInt16(match[match.index(after: colon)...]) {
                            return port
                        }
                    }
                }
            }
        }
        XCTFail("Relay server did not report listening port; output: \(collected)")
        return 0
    }

    private struct FugueServerProcess {
        let process: Process
        let stateDir: URL
        let client: FugueServerClient

        func stop() {
            client.disconnect()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }

        func viewport(_ blockID: String) throws -> String {
            let data = try client.callRaw(method: "block.capture", params: ["block_id": blockID, "format": "viewport", "trim": false])
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return obj?["output"] as? String ?? ""
        }
    }

    /// A fugue-server of this checkout's own build, with its own state directory.
    private func startFugueServer() throws -> FugueServerProcess {
        guard let serverBin = TestServerBinary.firstBuilt()?.path else {
            throw XCTSkip("fugue-server binary not built yet")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-ws-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let client = FugueServerClient(stateDirectory: stateDir)
        let server = FugueServerProcess(process: proc, stateDir: stateDir, client: client)
        guard pollUntil(timeout: 5, pollInterval: 0.02, { client.tryConnect() }) else {
            server.stop()
            throw XCTSkip("fugue-server did not start")
        }
        return server
    }

    /// This process's established TCP connections to `port` (lsof lines).
    private static func establishedConnections(toPort port: UInt16) -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-a", "-p", String(getpid()), "-iTCP:\(port)", "-sTCP:ESTABLISHED"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return ["lsof failed"] }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        // Only connections this process opened to the relay, not ones accepted on its own port.
        return output.split(separator: "\n").map(String.init).filter { $0.contains("->127.0.0.1:\(port)") }
    }

    private struct HTTPResponse {
        let status: Int
        let headers: String
        let body: String
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
    }

    /// `halfClose`: shut the socket's write side after the request, as this file's tests of the
    /// app's own web terminal always did. fugue-server's HTTP stack (hyper) answers a request
    /// that arrives half-closed through the relay with nothing, so its tests send
    /// `Connection: close` and keep the write side open, as browsers do.
    private func httpRequest(port: UInt16, method: String, path: String, headers: [String: String] = [:], body: String? = nil, halfClose: Bool = true) -> HTTPResponse {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)"]
        if !halfClose { lines.append("Connection: close") }
        for (k, v) in headers { lines.append("\(k): \(v)") }
        if let body {
            lines.append("Content-Type: application/json")
            lines.append("Content-Length: \(body.utf8.count)")
        }
        let raw = lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")

        var responseData = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let fd = Self.connectLoopback(port: port)
            defer { if fd >= 0 { Darwin.close(fd) }; done.signal() }
            guard fd >= 0 else { return }
            _ = raw.withCString { Darwin.write(fd, $0, strlen($0)) }
            if halfClose { Darwin.shutdown(fd, SHUT_WR) }
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                responseData.append(contentsOf: buf.prefix(n))
            }
        }
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let text = String(decoding: responseData, as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        let head = parts.first ?? ""
        let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
        return HTTPResponse(status: status, headers: head, body: parts.dropFirst().joined(separator: "\r\n\r\n"))
    }

    private struct WSCheckResult {
        var writeFrameSeen = false
        var markerSeen = false
        var collected = ""
    }

    private func runWebSocketEchoCheck(
        port: UInt16,
        path: String,
        command: String,
        expectedMarker: String
    ) throws -> WSCheckResult {
        var result = WSCheckResult()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let fd = Self.connectLoopback(port: port)
            defer { if fd >= 0 { Darwin.close(fd) }; done.signal() }
            guard fd >= 0 else { return }

            let wsKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            let req = [
                "GET \(path) HTTP/1.1",
                "Host: 127.0.0.1:\(port)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Key: \(wsKey)",
                "Sec-WebSocket-Version: 13",
                "",
                ""
            ].joined(separator: "\r\n")
            _ = req.withCString { Darwin.write(fd, $0, strlen($0)) }

            var buffer = Data()
            var scratch = [UInt8](repeating: 0, count: 8192)
            let sep = Data("\r\n\r\n".utf8)
            var headerRange: Range<Data.Index>?
            while headerRange == nil {
                let n = Darwin.read(fd, &scratch, scratch.count)
                if n <= 0 { return }
                buffer.append(contentsOf: scratch.prefix(n))
                headerRange = buffer.range(of: sep)
            }
            guard let range = headerRange else { return }
            let headerText = String(decoding: buffer[..<range.upperBound], as: UTF8.self)
            guard headerText.contains("101 Switching Protocols") else { return }
            buffer = Data(buffer[range.upperBound...])

            func ensure(_ count: Int) -> Bool {
                while buffer.count < count {
                    let n = Darwin.read(fd, &scratch, scratch.count)
                    if n <= 0 { return false }
                    buffer.append(contentsOf: scratch.prefix(n))
                }
                return true
            }

            func readWSFrame() -> (UInt8, Data)? {
                guard ensure(2) else { return nil }
                let op = buffer[buffer.startIndex] & 0x0F
                var len = Int(buffer[buffer.startIndex + 1] & 0x7F)
                var offset = 2
                if len == 126 {
                    guard ensure(4) else { return nil }
                    len = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
                    offset = 4
                } else if len == 127 {
                    guard ensure(10) else { return nil }
                    var len64: UInt64 = 0
                    for i in 0..<8 {
                        len64 = (len64 << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
                    }
                    len = Int(len64)
                    offset = 10
                }
                guard ensure(offset + len) else { return nil }
                let payload = Data(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + len)])
                buffer = Data(buffer.dropFirst(offset + len))
                return (op, payload)
            }

            func sendMaskedText(_ text: String) {
                let payload = Data(text.utf8)
                var frame = Data([0x81])
                if payload.count < 126 {
                    frame.append(0x80 | UInt8(payload.count))
                } else {
                    frame.append(0x80 | 126)
                    var be = UInt16(payload.count).bigEndian
                    withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
                }
                let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
                frame.append(contentsOf: mask)
                for (i, b) in payload.enumerated() {
                    frame.append(b ^ mask[i & 3])
                }
                frame.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.write(fd, base, raw.count)
                    }
                }
            }

            // Read Frame 1 (write permission control frame)
            if let (op1, data1) = readWSFrame(), op1 == 0x1,
               String(decoding: data1, as: UTF8.self) == #"{"botmux":"terminal.write","write":true}"# {
                result.writeFrameSeen = true
            }

            // Send interactive input JSON frame
            let inputJSON = String(
                decoding: (try? JSONSerialization.data(withJSONObject: ["type": "input", "data": command])) ?? Data(),
                as: UTF8.self
            )
            sendMaskedText(inputJSON)

            let deadline = Date().addingTimeInterval(6.0)
            while Date() < deadline {
                guard let (op, payload) = readWSFrame() else { break }
                if op == 0x2 {
                    result.collected += String(decoding: payload, as: UTF8.self)
                    if result.collected.contains(expectedMarker) {
                        result.markerSeen = true
                        break
                    }
                }
            }
        }
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return result
    }

    private nonisolated static func connectLoopback(port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return -1
        }
        var timeout = timeval(tv_sec: 8, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func extractRegex(in text: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return ""
        }
        return String(text[range])
    }
}
