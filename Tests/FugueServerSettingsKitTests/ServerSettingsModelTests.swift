import Foundation
import XCTest
@testable import FugueServerSettingsKit

/// The kit's parsing and wording, without a server.
final class ServerSettingsModelTests: XCTestCase {
    /// What an install left, a line for each file, in the window's language.
    @MainActor
    func testWhatAnInstallLeftIsSaidInWords() throws {
        func said(_ steps: String) throws -> String {
            try JSONDecoder().decode(AgentIntegrationReportDTO.self, from: Data(#"{"harnesses":[],"steps":[\#(steps)]}"#.utf8)).conflicts
        }
        let language = ServerSettingsLocalization.language
        defer { ServerSettingsLocalization.language = language }
        let done = #"{"harnesses":["codex"],"kind":"skill","path":"/h/s","change":"updated"},{"harnesses":["agy"],"kind":"skill","path":"/h/l","change":"skipped","reason":"English"}"#
        let left = done + #","#
            + #"{"harnesses":["claude"],"kind":"hook","path":"/h/a","change":"failed","problem":"access","reason":"English"},"#
            + #"{"harnesses":["claude"],"kind":"status_line","path":"/h/a","change":"failed","problem":"access","reason":"English"},"#
            + #"{"harnesses":["codex","cursor"],"kind":"skill","path":"/h/b","change":"foreign","reason":"English"},"#
            + #"{"harnesses":["agy"],"kind":"hook","path":"/h/c","change":"unreadable","problem":"link","reason":"English"}"#
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(try said(done), "")
        XCTAssertEqual(try said(left), """
            下面几项没有改动，其他的都已完成。
            Claude Code 的钩子、状态栏：/h/a 读不了或写不进去，请检查它的权限
            Codex、Cursor 的技能：/h/b 已有一个名叫 fugue 的技能，不是 Fugue 装的
            Antigravity 的钩子：/h/c 是软链，或者在软链的文件夹里，Fugue 不会改软链指向的文件
            """)
        ServerSettingsLocalization.language = .english
        XCTAssertTrue(try said(left).contains("Claude Code (hook, status line): /h/a could not be read or written"))
        // A server from before it named the problem.
        XCTAssertTrue(try said(#"{"harnesses":["claude"],"kind":"hook","path":"/h/a","change":"unreadable","reason":"English"}"#)
            .hasSuffix("Claude Code (hook): /h/a could not be read or written. Check its permissions"))
    }

    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    func testSettingsChangedNamesItsAreaAndRevision() {
        let change = ServerSettingsChange.parse(Data(#"{"area":"feishu_schedules","revision":12}"#.utf8))
        XCTAssertEqual(change, ServerSettingsChange(area: .feishuSchedules, revision: 12))
        XCTAssertEqual(ServerSettingsChange.parse(Data(#"{"area":"agent_integrations"}"#.utf8))?.area, .agentIntegrations)
        XCTAssertNil(ServerSettingsChange.parse(Data(#"{"area":"themes","revision":1}"#.utf8)), "an area this kit does not show")
        XCTAssertNil(ServerSettingsChange.parse(Data("{}".utf8)))
        XCTAssertEqual(Set(ServerSettingsArea.allCases.map(\.rawValue)),
                       ["server", "relay", "webshell", "feishu", "feishu_schedules", "feishu_grants", "agent_integrations", "agent_commands", "remote_hosts"])
    }

    func testScheduleTriggersReadAndWriteTheServersShape() throws {
        let json = #"[{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}},{"interval":{"minutes":30}},{"once":{"at":"2026-12-10T01:00:00Z"}}]"#
        let triggers = try JSONDecoder().decode([ScheduledTaskDTO.Trigger].self, from: Data(json.utf8))
        XCTAssertEqual(triggers.map(\.type), ["cron", "interval", "once"])
        XCTAssertEqual(triggers[0].expression, "0 9 * * 1-5")
        XCTAssertEqual(triggers[0].timeZoneID, "Asia/Shanghai")
        XCTAssertEqual(triggers[1].minutes, 30)
        XCTAssertEqual(triggers[2].at, "2026-12-10T01:00:00Z")
        XCTAssertEqual(triggers[1].json as NSDictionary, ["interval": ["minutes": 30]] as NSDictionary)
        XCTAssertEqual(ScheduledTaskDTO.Trigger(type: "cron", expression: "*/5 * * * *").json as NSDictionary,
                       ["cron": ["expression": "*/5 * * * *"]] as NSDictionary)
    }

    func testRelayAddressesFollowTheServersRules() {
        XCTAssertEqual(try RelayAddress.parse("relay.example.com").get().baseURL, "http://relay.example.com:8765")
        XCTAssertEqual(try RelayAddress.parse("relay.example.com:9000").get().baseURL, "http://relay.example.com:9000")
        let secure = try? RelayAddress.parse("wss://relay.example.com/fugue/").get()
        XCTAssertEqual(secure?.baseURL, "https://relay.example.com/fugue")
        XCTAssertEqual(secure?.isCleartext, false)
        XCTAssertEqual(RelayAddress.parse(""), .failure(.empty))
        XCTAssertEqual(RelayAddress.parse("host:99999"), .failure(.invalidPort("host:99999")))
        XCTAssertEqual(RelayAddress.parse("a b"), .failure(.invalid("a b")))
        XCTAssertTrue(RelayAddress.isValidToken("abc-123_XYZ"))
        XCTAssertFalse(RelayAddress.isValidToken("has space"))
        XCTAssertFalse(RelayAddress.isValidToken("中文"))
    }

    func testPairingLinksGiveTheirAddressAndToken() {
        let split = ServerSettingsQRCode.splitToken("https://relay.example.com/t/mac-1/mobile?token=abc")
        XCTAssertEqual(split.address, "https://relay.example.com/t/mac-1")
        XCTAssertEqual(split.token, "abc")
        XCTAssertEqual(ServerSettingsQRCode.splitToken("ssh://me@host").token, nil)
        XCTAssertEqual(ServerSettingsQRCode.maskingToken(in: "http://h:1/mobile?token=abc"), "http://h:1/mobile?token=••••••")
        // A QR code made here reads back.
        let link = "http://192.168.1.2:17777/mobile?token=xyz"
        let image = try! XCTUnwrap(ServerSettingsQRCode.image(for: link))
        XCTAssertEqual(ServerSettingsQRCode.decode(image), [link])
    }

    func testWebSocketAddressesGainTheEndpointAndToken() {
        XCTAssertEqual(ServerSettingsSocketClient.webSocketURL("http://10.0.0.2:17777", token: "t")?.absoluteString, "ws://10.0.0.2:17777/v1/ws?token=t")
        XCTAssertEqual(ServerSettingsSocketClient.webSocketURL("https://relay.example.com/t/x/mobile?token=p", token: "")?.absoluteString,
                       "wss://relay.example.com/t/x/v1/ws?token=p")
    }

    func testFeishuSettingsGoBackWholeWithoutTheRelay() {
        let doc = FeishuConfigDocument(raw: ["app_id": "cli_1", "bridge": ["default_launcher_agent": "claude", "future_key": 1],
                                             "web_terminal_relay_host": "relay.example.com", "web_terminal_relay_enabled": true, "schedule": ["x": 1]])
        let sent = doc.forSending()
        XCTAssertEqual(sent["web_terminal_relay_host"] as? String, "", "an empty relay host leaves the server's relay alone")
        XCTAssertEqual(sent["web_terminal_relay_enabled"] as? Bool, false)
        XCTAssertEqual((sent["bridge"] as? [String: Any])?["future_key"] as? Int, 1, "fields this kit does not know are kept")
        XCTAssertNotNil(sent["schedule"])
        XCTAssertEqual(doc.defaultLauncherAgent, "claude")
    }

    func testStoppingTheServerNamesBusyAgentsLikeTheTerminal() {
        let busy = (0..<8).map { BusyTerminalDTO(block_id: "b\($0)", name: "Agent \($0)", reason: $0 == 0 ? "blocked" : $0 == 1 ? "unseen" : "working") }
        XCTAssertFalse(ServerStopConfirmation.needed(blockCount: 0, busy: []))
        XCTAssertTrue(ServerStopConfirmation.needed(blockCount: 2, busy: []))
        let text = ServerStopConfirmation.detail(restart: false, busy: busy)
        XCTAssertTrue(text.hasPrefix("Stopping the server will terminate active terminal sessions and pause Feishu sync."))
        XCTAssertTrue(text.contains("Agent 0 is waiting on a response"))
        XCTAssertTrue(text.contains("Agent 1 has a response you haven’t seen"))
        XCTAssertTrue(text.contains("Agent 2 is still working"))
        XCTAssertTrue(text.hasSuffix("and 2 more"))
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(ServerStopConfirmation.title(restart: true), "确定要重启 Fugue Server 吗？")
        XCTAssertTrue(ServerStopConfirmation.detail(restart: true, busy: busy).contains("以及另外 2 个"))
    }

    func testChineseWordsTheSettingsAsTheTerminalDoes() {
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(SL("Remote Hosts"), "远程主机")
        XCTAssertEqual(SL("Scheduled Tasks"), "定时任务")
        XCTAssertEqual(SL("Connect to a relay"), ServerSettingsStrings.zhHans["Connect to a relay"])
        XCTAssertEqual(SL(format: "%d terminals", 3), "3 个终端")
        XCTAssertEqual(SL("Skill: Current"), "技能：已安装")
        ServerSettingsLocalization.language = .english
        XCTAssertEqual(SL("Remote Hosts"), "Remote Hosts")
        XCTAssertEqual(ServerSettingsLanguage.resolve(fugueDefaults: nil, preferred: ["zh-Hans-CN"]), .simplifiedChinese)
        XCTAssertEqual(ServerSettingsLanguage.resolve(fugueDefaults: nil, preferred: ["en-US", "zh-Hans"]), .english)
    }

    func testTheServerStartsWithTheTerminalsArguments() {
        let standard = LocalFugueServer(stateDirectory: LocalFugueServer.defaultRuntimeDirectory)
        XCTAssertEqual(standard.launchArguments(shellIntegrationDirectory: "/S"),
                       ["--socket", standard.socketPath, "--control-socket", standard.controlSocketPath, "--shell-integration-dir", "/S"],
                       "the default runtime directory is left out, so settings stay in the persistent directory")
        let dev = LocalFugueServer(stateDirectory: "/tmp/fugue-dev")
        XCTAssertEqual(dev.launchArguments(shellIntegrationDirectory: nil),
                       ["--state-dir", "/tmp/fugue-dev", "--socket", "/tmp/fugue-dev/server.sock", "--control-socket", "/tmp/fugue-dev/control.sock"])
        XCTAssertEqual(dev.logPath, "/tmp/fugue-dev/server.log")
    }

    func testTheInstallIsFoundFromAnyOfItsApps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fgss-install-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Fugue.app")
        let helpers = app.appendingPathComponent("Contents/Helpers")
        let helper = helpers.appendingPathComponent("Fugue Server.app")
        let deck = app.appendingPathComponent("Contents/Applications/Fugue Agents.app")
        for dir in [helper, deck] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: helpers.appendingPathComponent("fugue-server").path, contents: Data(), attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(FugueInstall.fugueApp(around: app)?.standardizedFileURL, app.standardizedFileURL)
        XCTAssertEqual(FugueInstall.fugueApp(around: helper)?.standardizedFileURL, app.standardizedFileURL)
        XCTAssertEqual(FugueInstall.fugueApp(around: deck)?.standardizedFileURL, app.standardizedFileURL)
        XCTAssertEqual(FugueInstall.deckApp(in: app)?.lastPathComponent, "Fugue Agents.app")
        // An install from before the rename also carries "Fugue Deck.app": the new name wins, the
        // old one is found alone.
        let oldDeck = app.appendingPathComponent("Contents/Applications/Fugue Deck.app")
        try FileManager.default.createDirectory(at: oldDeck, withIntermediateDirectories: true)
        XCTAssertEqual(FugueInstall.deckApp(in: app)?.lastPathComponent, "Fugue Agents.app")
        try FileManager.default.removeItem(at: deck)
        XCTAssertEqual(FugueInstall.deckApp(in: app)?.lastPathComponent, "Fugue Deck.app")
        XCTAssertEqual(FugueInstall.fugueApp(around: oldDeck)?.standardizedFileURL, app.standardizedFileURL)
        XCTAssertEqual(FugueInstall.helperApp(in: app)?.lastPathComponent, "Fugue Server.app")
        XCTAssertEqual(FugueInstall.serverBinary(in: app), helpers.appendingPathComponent("fugue-server").path,
                       "an install from before keeps the server in Contents/Helpers")
        // Today's: inside the helper's bundle (its own privacy identity), found first.
        let bundled = helper.appendingPathComponent("Contents/MacOS/fugue-server")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bundled.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(FugueInstall.serverBinary(in: app), bundled.path)
        XCTAssertNil(FugueInstall.fugueApp(around: root))
        // Tests never start a helper.
        XCTAssertFalse(FugueServerHelper.ensureRunning(server: LocalFugueServer(stateDirectory: "/tmp/none"), around: app))
    }
}
