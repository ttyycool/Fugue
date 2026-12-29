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
    private var server: FeishuWebTerminalServer?
    private var relayClient: FeishuWebTerminalRelayClient?
    private var relayProcess: Process?

    override func setUp() async throws {
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("FugueWebRelay-" + UUID().uuidString)
        defaults = TestDefaults.suite(suite)!
    }

    override func tearDown() async throws {
        relayClient?.stop()
        relayClient = nil
        server?.stop()
        server = nil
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

        // Stable persisted relay identity remains identical across launches
        let id1 = FeishuWebTerminalRelayClient.loadOrCreatePersistedIdentity(defaults: defaults, preferredTunnelID: loaded.webTerminalRelayTunnelID)
        let id2 = FeishuWebTerminalRelayClient.loadOrCreatePersistedIdentity(defaults: defaults, preferredTunnelID: loaded.webTerminalRelayTunnelID)
        XCTAssertEqual(id1.tunnelID, "stable_tunnel_01")
        XCTAssertEqual(id1.tunnelID, id2.tunnelID)
        XCTAssertEqual(id1.tunnelSecret, id2.tunnelSecret)
        XCTAssertGreaterThanOrEqual(id1.tunnelSecret.count, 32)
    }

    func testServerBuildsRelayURLWithoutClobberingPort80() throws {
        let localServer = FeishuWebTerminalServer { _ in nil }
        try localServer.start(bindAddress: "127.0.0.1")
        self.server = localServer
        let paneID = UUID()

        let port80Relay = try XCTUnwrap(localServer.issueLink(
            paneID: paneID,
            writable: false,
            externalBaseURL: "http://relay.example.com/t/abcd1234"
        ))
        XCTAssertTrue(port80Relay.url.hasPrefix("http://relay.example.com/t/abcd1234/s/\(paneID.uuidString.lowercased())?viewToken="), port80Relay.url)

        let customPortRelay = try XCTUnwrap(localServer.issueLink(
            paneID: paneID,
            writable: false,
            externalBaseURL: "http://1.2.3.4:8765/t/abcd1234"
        ))
        XCTAssertTrue(customPortRelay.url.hasPrefix("http://1.2.3.4:8765/t/abcd1234/s/\(paneID.uuidString.lowercased())?viewToken="), customPortRelay.url)

        let legacyHostOnly = try XCTUnwrap(localServer.issueLink(
            paneID: paneID,
            writable: false,
            externalBaseURL: "http://my-mac.local"
        ))
        XCTAssertTrue(legacyHostOnly.url.hasPrefix("http://my-mac.local:\(localServer.port)/s/"), legacyHostOnly.url)
    }

    func testCoordinatorUsesRelayBaseURLWhenEnabled() {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults)
        defer { coordinator.stop() }
        coordinator.updatePreferences {
            $0.webTerminalExternalBaseURL = "https://direct.example.com"
            $0.webTerminalRelayEnabled = false
            $0.webTerminalRelayHost = "1.2.3.4"
            $0.webTerminalRelayPort = 8765
        }
        XCTAssertEqual(coordinator.effectiveWebTerminalExternalBaseURL, "https://direct.example.com")

        coordinator.updatePreferences {
            $0.webTerminalRelayEnabled = true
        }
        XCTAssertEqual(
            coordinator.effectiveWebTerminalExternalBaseURL,
            "http://1.2.3.4:8765/t/\(coordinator.webTerminalRelayClient.tunnelID)"
        )
    }

    func testCoordinatorWiresRelayAuthTokenAndStablePersistedTunnelIdentity() throws {
        final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
            var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
            var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
            func start(preferences: FeishuBridgePreferences) {}
            func stop() {}
        }

        // 1. Auto-generated tunnel ID persists stably across coordinator restarts
        let autoSuite = TestDefaults.name("FugueWebRelayAuto-\(UUID().uuidString)")
        let autoDefaults = try XCTUnwrap(TestDefaults.suite(autoSuite))
        defer { autoDefaults.removeTestSuite(named: autoSuite) }

        let auto1 = FeishuBridgeCoordinator(defaults: autoDefaults, messaging: MockFeishuMessaging(), transport: NoOpTransport())
        let generatedTunnelID = auto1.webTerminalRelayClient.tunnelID
        auto1.stop()

        let auto2 = FeishuBridgeCoordinator(defaults: autoDefaults, messaging: MockFeishuMessaging(), transport: NoOpTransport())
        defer { auto2.stop() }
        XCTAssertTrue(FeishuBridgePreferences.isValidRelayTunnelID(generatedTunnelID))
        XCTAssertEqual(auto2.webTerminalRelayClient.tunnelID, generatedTunnelID)
        XCTAssertNil(auto2.webTerminalRelayClient.authToken)

        // 2. Saved preferences pass auth token and explicit tunnel ID into relay client on launch & across restarts
        var saved = FeishuBridgePreferences.standard
        saved.webTerminalRelayAuthToken = "coord_relay_token_v1"
        saved.webTerminalRelayTunnelID = "coord_stable_01"
        saved.save(defaults, postNotification: false)

        let coord1 = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), transport: NoOpTransport())
        defer { coord1.stop() }
        XCTAssertEqual(coord1.webTerminalRelayClient.tunnelID, "coord_stable_01")
        XCTAssertEqual(coord1.webTerminalRelayClient.authToken, "coord_relay_token_v1")

        let coord2 = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), transport: NoOpTransport())
        defer { coord2.stop() }
        XCTAssertEqual(coord2.webTerminalRelayClient.tunnelID, "coord_stable_01")
        XCTAssertEqual(coord2.webTerminalRelayClient.authToken, "coord_relay_token_v1")

        // 3. Updating relay auth token & tunnel ID at runtime updates client and connects to authenticated relay
        let relayScriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("relay/fugue_relay.py")
        let tokenV2 = "coord_relay_token_v2"
        let relayPort = try startRelayProcess(scriptPath: relayScriptURL.path, extraArgs: ["--auth-token", tokenV2])

        coord1.updatePreferences {
            $0.enabled = true
            $0.appID = "cli_coord_relay"
            $0.appSecret = "sec_coord_relay"
            $0.webTerminalRelayEnabled = true
            $0.webTerminalRelayHost = "127.0.0.1"
            $0.webTerminalRelayPort = Int(relayPort)
            $0.webTerminalRelayAuthToken = tokenV2
            $0.webTerminalRelayTunnelID = "coord_stable_02"
        }
        XCTAssertEqual(coord1.webTerminalRelayClient.tunnelID, "coord_stable_02")
        XCTAssertEqual(coord1.webTerminalRelayClient.authToken, tokenV2)

        let expectedBaseURL = "http://127.0.0.1:\(relayPort)/t/coord_stable_02"
        pollUntil(timeout: 8.0, pollInterval: 0.02) {
            coord1.webTerminalRelayState == .connected(publicBaseURL: expectedBaseURL)
        }
        XCTAssertEqual(coord1.webTerminalRelayState, .connected(publicBaseURL: expectedBaseURL))
        XCTAssertEqual(coord1.effectiveWebTerminalExternalBaseURL, expectedBaseURL)

        // 4. Disconnecting bot preserves relay auth token and tunnel ID
        coord1.disconnectBot()
        XCTAssertEqual(coord1.preferences.webTerminalRelayAuthToken, tokenV2)
        XCTAssertEqual(coord1.preferences.webTerminalRelayTunnelID, "coord_stable_02")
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
        XCTAssertTrue(FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: false).contains("需要访问令牌"))
        XCTAssertTrue(FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: true).contains("拒绝了当前访问令牌"))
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

    // MARK: - End-to-End Integration Test with Real relay/fugue_relay.py

    func testEndToEndRelayForwardsHTTPNavigationCookiesAndWebSocketTerminal() throws {
        let relayScriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FugueTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("relay/fugue_relay.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: relayScriptURL.path), "Missing \(relayScriptURL.path)")

        let relayPort = try startRelayProcess(scriptPath: relayScriptURL.path)

        let workspace = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        models = [workspace]
        let paneID = workspace.tabs[0].focused

        let localServer = FeishuWebTerminalServer { [weak self] id in
            guard let self else { return nil }
            for model in self.models where !model.isClosed {
                if let pane = model.panes[id], !pane.isClosed {
                    return (pane: pane, title: "Fugue Relay Test")
                }
            }
            return nil
        }
        localServer.navigator = FeishuWebTerminalNavigator(
            tree: { [weak self] current in
                guard let self else { return nil }
                return WebTerminalWorkspace(models: self.models).tree(current: current)
            },
            perform: { [weak self] current, origin, req in
                guard let self else { return .failure("forbidden", status: 403) }
                return WebTerminalWorkspace(models: self.models).perform(current: current, origin: origin, request: req)
            }
        )
        try localServer.start(bindAddress: "127.0.0.1")
        self.server = localServer

        let client = FeishuWebTerminalRelayClient { localServer.port }
        self.relayClient = client
        let endpoint = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "127.0.0.1", port: Int(relayPort)))
        client.start(endpoint: endpoint)

        let expectedBaseURL = "http://127.0.0.1:\(relayPort)/t/\(client.tunnelID)"
        pollUntil(timeout: 8.0, pollInterval: 0.02) {
            client.state == .connected(publicBaseURL: expectedBaseURL)
        }
        XCTAssertEqual(client.state, .connected(publicBaseURL: expectedBaseURL))

        // Issue a one-time owner workspace link pointing at the relay server
        let link = try XCTUnwrap(localServer.issueOneTimeTicketLink(
            paneID: paneID,
            writable: true,
            externalBaseURL: expectedBaseURL,
            workspace: true
        ))
        XCTAssertTrue(link.url.hasPrefix("\(expectedBaseURL)/s/\(paneID.uuidString.lowercased())?ticket="), link.url)

        let parsedLink = try XCTUnwrap(URLComponents(string: link.url))
        let ticketPath = parsedLink.path + "?" + (parsedLink.percentEncodedQuery ?? "")

        // 1. Redeem one-time ticket over the relay server
        let page = httpRequest(port: relayPort, method: "GET", path: ticketPath)
        XCTAssertEqual(page.status, 200, page.headers)
        XCTAssertTrue(page.body.contains("Fugue Relay Test"))
        let expectedCookiePath = "/t/\(client.tunnelID)/s/\(paneID.uuidString.lowercased())"
        XCTAssertTrue(page.headers.contains("Path=\(expectedCookiePath)"), page.headers)

        // Extract cookie and nav token
        let navToken = extractRegex(in: page.body, pattern: #"var NAV="([^"]+)";"#)
        XCTAssertFalse(navToken.isEmpty)
        let setCookie = extractRegex(in: page.headers, pattern: #"Set-Cookie: (fugue_wt_[^;]+);"#)
        XCTAssertFalse(setCookie.isEmpty)

        // 2. Reload stripped URL using the scoped HttpOnly cookie through the relay
        let reloaded = httpRequest(port: relayPort, method: "GET", path: expectedCookiePath, headers: ["Cookie": setCookie])
        XCTAssertEqual(reloaded.status, 200, reloaded.headers)

        // 3. Workspace navigation API (/nav) works through the relay and enforces Origin
        let navOK = httpRequest(
            port: relayPort,
            method: "GET",
            path: expectedCookiePath + "/nav",
            headers: [
                "X-Fugue-Token": navToken,
                "Origin": "http://127.0.0.1:\(relayPort)"
            ]
        )
        XCTAssertEqual(navOK.status, 200, navOK.body)
        XCTAssertEqual(navOK.json["ok"] as? Bool, true)

        let navBadOrigin = httpRequest(
            port: relayPort,
            method: "GET",
            path: expectedCookiePath + "/nav",
            headers: [
                "X-Fugue-Token": navToken,
                "Origin": "http://evil.example"
            ]
        )
        XCTAssertEqual(navBadOrigin.status, 403)

        // 4. Live WebSocket terminal session through the relay (handshake + frames + live PTY echo)
        let wsOutput = try runWebSocketEchoCheck(
            port: relayPort,
            path: "\(expectedCookiePath)/?token=\(navToken)",
            command: "echo FUGUE_RELAY_E2E_OK\r",
            expectedMarker: "FUGUE_RELAY_E2E_OK"
        )
        XCTAssertTrue(wsOutput.writeFrameSeen, "Missing terminal.write=true first frame")
        XCTAssertTrue(wsOutput.markerSeen, "Missing live PTY echo through relay; received: \(wsOutput.collected.suffix(400))")

        // 5. Disconnecting the relay client causes the relay server to respond 502 cleanly
        client.stop()
        pollUntil(timeout: 3.0, pollInterval: 0.02) {
            self.httpRequest(port: relayPort, method: "GET", path: expectedCookiePath).status == 502
        }
        XCTAssertEqual(httpRequest(port: relayPort, method: "GET", path: expectedCookiePath).status, 502)
    }

    func testEndToEndRelayAuthTokenEnforcedAndConnectsWithValidToken() throws {
        let relayScriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("relay/fugue_relay.py")
        let secretToken = "relay_auth_token_e2e_test_99"
        let relayPort = try startRelayProcess(scriptPath: relayScriptURL.path, extraArgs: ["--auth-token", secretToken])

        let localServer = FeishuWebTerminalServer { _ in nil }
        try localServer.start(bindAddress: "127.0.0.1")
        self.server = localServer

        let endpoint = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "127.0.0.1", port: Int(relayPort)))

        // Client with wrong token must be rejected by the relay server
        let client = FeishuWebTerminalRelayClient(
            tunnelID: "auth_tunnel_01",
            authToken: "wrong_token",
            localPortProvider: { localServer.port }
        )
        self.relayClient = client
        client.start(endpoint: endpoint)
        pollUntil(timeout: 4.0, pollInterval: 0.02) {
            if case .failed = client.state { return true }
            return false
        }
        if case .connected = client.state {
            XCTFail("Client with wrong relay auth token must not connect")
        }
        // The rejection reaches Settings as a reason the user can act on, not a socket error.
        XCTAssertEqual(
            client.state,
            .failed(FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: true))
        )
        XCTAssertTrue(
            FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: true).contains("rejected the auth token")
        )

        // A client with no token at all is told the relay requires one.
        let tokenless = FeishuWebTerminalRelayClient(
            tunnelID: "auth_tunnel_02",
            localPortProvider: { localServer.port }
        )
        defer { tokenless.stop() }
        tokenless.start(endpoint: endpoint)
        pollUntil(timeout: 4.0, pollInterval: 0.02) {
            if case .failed = tokenless.state { return true }
            return false
        }
        XCTAssertEqual(
            tokenless.state,
            .failed(FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: false))
        )
        XCTAssertTrue(
            FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: false).contains("requires an auth token")
        )
        tokenless.stop()

        // Updating to the matching auth token succeeds and registers stable tunnel ID
        client.updateAuthToken(secretToken)
        client.start(endpoint: endpoint)
        let expectedBaseURL = "http://127.0.0.1:\(relayPort)/t/auth_tunnel_01"
        pollUntil(timeout: 8.0, pollInterval: 0.02) {
            client.state == .connected(publicBaseURL: expectedBaseURL)
        }
        XCTAssertEqual(client.state, .connected(publicBaseURL: expectedBaseURL))
    }

    func testRelayClientDoesNotLeakLoopbackFileDescriptorsAcrossRepeatedStreams() throws {
        let relayScriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("relay/fugue_relay.py")
        let relayPort = try startRelayProcess(scriptPath: relayScriptURL.path)

        let localServer = FeishuWebTerminalServer { _ in nil }
        try localServer.start(bindAddress: "127.0.0.1")
        self.server = localServer

        let client = FeishuWebTerminalRelayClient { localServer.port }
        self.relayClient = client
        let endpoint = try XCTUnwrap(FeishuWebTerminalRelayEndpoint.parse(host: "127.0.0.1", port: Int(relayPort)))
        client.start(endpoint: endpoint)
        let expectedBaseURL = "http://127.0.0.1:\(relayPort)/t/\(client.tunnelID)"
        pollUntil(timeout: 8.0, pollInterval: 0.02) {
            client.state == .connected(publicBaseURL: expectedBaseURL)
        }
        XCTAssertEqual(client.state, .connected(publicBaseURL: expectedBaseURL))

        let assetPath = "/t/\(client.tunnelID)/_assets/xterm.min.css"
        // Warm up 2 relayed requests before sampling baseline FD count
        for _ in 0..<2 {
            XCTAssertEqual(httpRequest(port: relayPort, method: "GET", path: assetPath).status, 200)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let baselineFDs = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        XCTAssertGreaterThan(baselineFDs, 0)

        // Issue 30 relayed HTTP streams (each opens a loopback LocalStreamBridge + server Connection)
        for _ in 0..<30 {
            XCTAssertEqual(httpRequest(port: relayPort, method: "GET", path: assetPath).status, 200)
        }

        // Wait for server and relay client async DispatchSource cancel handlers to reclaim sockets
        pollUntil(timeout: 3.0, pollInterval: 0.02) { localServer.activeConnectionCount == 0 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let finalFDs = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        XCTAssertLessThan(
            finalFDs - baselineFDs,
            10,
            "Relay client/server leaked loopback FDs across 30 streams (baseline=\(baselineFDs), final=\(finalFDs))"
        )
    }

    func testRelayClientReconnectBackoffReaches30sWithJitter() {
        let neutral = (1...7).map { FeishuWebTerminalRelayClient.reconnectBackoffDelay(attempt: $0, jitterUnit: 0.5) }
        XCTAssertEqual(neutral, [1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 30.0])
        XCTAssertEqual(FeishuWebTerminalRelayClient.reconnectBackoffDelay(attempt: 6, jitterUnit: 0.0), 24.0, accuracy: 0.001)
        XCTAssertEqual(FeishuWebTerminalRelayClient.reconnectBackoffDelay(attempt: 6, jitterUnit: 1.0), 36.0, accuracy: 0.001)
        XCTAssertEqual(FeishuWebTerminalRelayClient.maxStreams, 64)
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

    func testFeishuWebTerminalHostIdentitySyncCardPolicyAndLinks() throws {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_host_test"
        prefs.appSecret = "sec_host_test"
        prefs.targetID = "ou_host_owner"
        prefs.ownerOpenID = "ou_host_owner"
        prefs.webTerminalExternalBaseURL = "https://direct.host.example"
        prefs.webTerminalRelayEnabled = false
        prefs.webTerminalRelayHost = "relay.host.example"
        prefs.webTerminalRelayPort = 8765
        prefs.webTerminalRelayAuthToken = "host_token_v1"
        prefs.webTerminalRelayTunnelID = "host_tunnel_01"

        let host1 = FeishuWebTerminalHost(
            defaults: defaults,
            initialPreferences: prefs,
            paneLookup: { _ in nil }
        )
        defer { host1.stop() }
        XCTAssertEqual(host1.relayClient.tunnelID, "host_tunnel_01")
        XCTAssertEqual(host1.relayClient.authToken, "host_token_v1")

        // Re-instantiating with same defaults preserves stable tunnel identity & auth token.
        let host2 = FeishuWebTerminalHost(
            defaults: defaults,
            initialPreferences: prefs,
            paneLookup: { _ in nil }
        )
        defer { host2.stop() }
        XCTAssertEqual(host2.relayClient.tunnelID, "host_tunnel_01")
        XCTAssertEqual(host2.relayClient.authToken, "host_token_v1")

        // Runtime syncRelayConfiguration: no-op returns false; auth token updates in-place; tunnelID swaps client.
        XCTAssertFalse(host1.syncRelayConfiguration(preferences: prefs))
        let originalClient = host1.relayClient
        prefs.webTerminalRelayAuthToken = "host_token_v2"
        XCTAssertTrue(host1.syncRelayConfiguration(preferences: prefs))
        XCTAssertTrue(host1.relayClient === originalClient, "Auth token change should update relay client in place")
        XCTAssertEqual(host1.relayClient.authToken, "host_token_v2")

        prefs.webTerminalRelayTunnelID = "host_tunnel_02"
        XCTAssertTrue(host1.syncRelayConfiguration(preferences: prefs))
        XCTAssertFalse(host1.relayClient === originalClient, "Tunnel ID change must recreate relay client with new identity")
        XCTAssertEqual(host1.relayClient.tunnelID, "host_tunnel_02")
        XCTAssertEqual(host1.relayClient.authToken, "host_token_v2")

        // Base URL switches cleanly between direct external URL and relay public base URL.
        XCTAssertEqual(host1.effectiveExternalBaseURL(preferences: prefs), "https://direct.host.example")
        prefs.webTerminalRelayEnabled = true
        XCTAssertEqual(host1.effectiveExternalBaseURL(preferences: prefs), "http://relay.host.example:8765/t/host_tunnel_02")

        // Card options enforce security invariant: never embed writable token; read-only DM gets viewToken URL;
        // inbound-control DM and all groups use interactive callback buttons.
        host1.ensureServer(preferences: prefs)
        XCTAssertTrue(host1.server.isRunning)
        let paneID = UUID()

        prefs.allowInboundControl = true
        let inboundDM = host1.cardOptions(for: paneID, isGroup: false, preferences: prefs)
        XCTAssertNil(inboundDM.url)
        XCTAssertTrue(inboundDM.enableCallback)

        prefs.allowInboundControl = false
        let readOnlyGroup = host1.cardOptions(for: paneID, isGroup: true, preferences: prefs)
        XCTAssertNil(readOnlyGroup.url)
        XCTAssertTrue(readOnlyGroup.enableCallback)

        let readOnlyDM = host1.cardOptions(for: paneID, isGroup: false, preferences: prefs)
        XCTAssertFalse(readOnlyDM.enableCallback)
        XCTAssertTrue(
            readOnlyDM.url?.hasPrefix("http://relay.host.example:8765/t/host_tunnel_02/s/\(paneID.uuidString.lowercased())?viewToken=") == true,
            "Unexpected read-only DM URL: \(readOnlyDM.url ?? "nil")"
        )

        // Writable access link always uses one-time `?ticket=`.
        let writableLink = try XCTUnwrap(host1.issueAccessLink(for: paneID, writable: true, workspace: true, preferences: prefs))
        XCTAssertTrue(writableLink.url.contains("?ticket="), writableLink.url)
    }

    // MARK: - Server mode: fugue-server serves the permanent Web Shell through its one tunnel

    /// Connected to fugue-server the app runs no web terminal of its own: the server serves
    /// Feishu's links and the permanent Web Shell. Outside server mode nothing changes.
    func testServerModeAppNeverRunsItsOwnWebTerminal() {
        var feishuOnly = FeishuBridgePreferences.standard
        feishuOnly.enabled = true
        feishuOnly.appID = "cli_x"
        feishuOnly.appSecret = "sec_x"
        XCTAssertTrue(FeishuBridgeCoordinator.appRunsWebTerminal(feishuOnly, serverMode: false))
        XCTAssertFalse(FeishuBridgeCoordinator.appRunsWebTerminal(feishuOnly, serverMode: true))
        var webShell = FeishuBridgePreferences.standard
        webShell.webShellEnabled = true
        XCTAssertTrue(FeishuBridgeCoordinator.appRunsWebTerminal(webShell, serverMode: false))
        XCTAssertFalse(FeishuBridgeCoordinator.appRunsWebTerminal(webShell, serverMode: true))
    }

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
        let relayScriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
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
        saved.webTerminalPort = Int(try Self.freeLoopbackPort())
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
        XCTAssertFalse(coordinator.webTerminalServer.isRunning, "the app runs no web terminal of its own")
        XCTAssertEqual(coordinator.webShellRelayStateLabel, "connected")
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

    private static func freeLoopbackPort() throws -> UInt16 {
        let bound = try FeishuWebTerminalServer.bindSocket(address: "127.0.0.1", port: 0)
        Darwin.close(bound.fd)
        return bound.port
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
