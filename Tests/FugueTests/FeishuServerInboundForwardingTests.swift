import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// In server mode fugue-server holds the only Feishu connection. It passes each inbound event to
/// the app, which claims it and handles it with the code it uses for its own connection's events:
/// the launcher, slash commands, images and files, group bindings, collaborators. An event the
/// server kept (no claim in time) is the server's alone.
final class FeishuServerInboundForwardingTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-forward-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    // MARK: - Fixtures

    private static let owner = "ou_7d8a6e6df7621556ce0d21922b676706"
    private static let bot = "ou_bot_fugue"
    private static let group = "oc_team"
    private static let dm = "oc_5ad11d72b830411d72b836c20"

    /// fugue-server's side of the claim: it hands over an event unless it already handled it.
    final class FakeServer: FeishuServerInboundChannel, @unchecked Sendable {
        var handledByServer = Set<String>()
        private(set) var claims: [String] = []
        private(set) var answers: [(id: String, response: [String: Any]?)] = []

        func claimInbound(id: String) async -> Bool {
            claims.append(id)
            return !handledByServer.contains(id)
        }

        func answerInbound(id: String, responseJSON: Data?) async {
            answers.append((id, responseJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }))
        }
    }

    /// In server mode the app opens no Feishu connection of its own.
    private final class NoOwnConnection: FeishuLongConnectionTransport, @unchecked Sendable {
        var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
        var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
        func start(preferences: FeishuBridgePreferences) {}
        func stop() {}
    }

    private struct Harness {
        let messaging: MockFeishuMessaging
        let model: WorkspaceModel
        let coordinator: FeishuBridgeCoordinator
        let delivered: () -> [(paneID: UUID, text: String)]
    }

    @MainActor
    private func makeHarness(
        enabled: Bool = true,
        flat: Bool = false,
        grants: [FeishuCollaboratorGrant] = []
    ) async throws -> Harness {
        let messaging = MockFeishuMessaging()
        messaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", avatarURL: nil, chatName: nil, chatMode: "p2p", botOpenID: Self.bot)
        messaging.discoveredChatsToReturn = [FeishuDiscoveredChat(id: Self.group, name: "Team")]
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        var delivered: [(paneID: UUID, text: String)] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            transport: NoOwnConnection(),
            modelsProvider: { [model] }
        )
        coordinator.modelCatalogDiscoverer = { _ in [] }
        coordinator.terminalCaptureProvider = { _ in "⏺ Ready for instructions." }
        coordinator.textDeliveryObserver = { paneID, text, _ in delivered.append((paneID, text)) }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(cwd: cwd, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]), label: label, focus: true)
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: enabled,
            appID: "cli_test_app",
            appSecret: "sec_forward",
            targetID: Self.owner,
            receiveIDType: .openID,
            ownerOpenID: Self.owner,
            collaboratorGrants: grants,
            groupSessionLayout: flat ? .flat : .topic
        ))
        coordinator.refreshBotIdentity()
        let deadline = Date().addingTimeInterval(1.5)
        while coordinator.botOpenID == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(coordinator.botOpenID, Self.bot)
        return Harness(messaging: messaging, model: model, coordinator: coordinator, delivered: { delivered })
    }

    /// A pane whose foreground program reports itself through an active agent status hook.
    @MainActor
    private func agentPane(in model: WorkspaceModel) async throws -> TerminalPane {
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        pane.title = "Claude Code"
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            if ProgramIconCatalog.normalized(pane.programName) == "tail" && pane.controlMetrics.pid > 0 { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        return pane
    }

    /// `im.message.receive_v1` as Feishu's long connection delivers it (schema 2.0).
    private static func message(
        eventID: String,
        messageID: String,
        replyTo: String? = nil,
        chatID: String = dm,
        chatType: String = "p2p",
        sender: String = owner,
        messageType: String = "text",
        content: [String: Any],
        mentionsBot: Bool = false
    ) -> Data {
        let mentions: [[String: Any]] = mentionsBot
            ? [["key": "@_user_1", "id": ["open_id": bot, "union_id": "on_bot", "user_id": ""], "name": "Fugue", "tenant_key": "2ed263bf32cf1651"]]
            : []
        let payload: [String: Any] = [
            "schema": "2.0",
            "header": [
                "event_id": eventID,
                "token": "",
                "create_time": "1765162355000",
                "event_type": "im.message.receive_v1",
                "tenant_key": "2ed263bf32cf1651",
                "app_id": "cli_test_app"
            ],
            "event": [
                "sender": [
                    "sender_id": ["union_id": "on_8ed6aa67826108097d9ee143816345", "user_id": "e33ggbyz", "open_id": sender],
                    "sender_type": "user",
                    "tenant_key": "2ed263bf32cf1651"
                ],
                "message": [
                    "message_id": messageID,
                    "root_id": replyTo ?? "",
                    "parent_id": replyTo ?? "",
                    "create_time": "1765162355000",
                    "update_time": "1765162355000",
                    "chat_id": chatID,
                    "thread_id": "",
                    "chat_type": chatType,
                    "message_type": messageType,
                    "content": String(decoding: try! JSONSerialization.data(withJSONObject: content), as: UTF8.self),
                    "mentions": mentions,
                    "user_agent": "Mozilla/5.0 Lark/7.30.6"
                ]
            ]
        ]
        return try! JSONSerialization.data(withJSONObject: payload)
    }

    /// `card.action.trigger` as Feishu's long connection delivers it.
    private static func cardAction(
        eventID: String,
        messageID: String,
        chatID: String = dm,
        value: [String: Any],
        formValue: [String: Any]? = nil
    ) -> Data {
        var action: [String: Any] = ["value": value, "tag": "button"]
        if let formValue {
            action["form_value"] = formValue
            action["name"] = "submit"
        }
        let payload: [String: Any] = [
            "schema": "2.0",
            "header": [
                "event_id": eventID,
                "token": "",
                "create_time": "1765162360000",
                "event_type": "card.action.trigger",
                "tenant_key": "2ed263bf32cf1651",
                "app_id": "cli_test_app"
            ],
            "event": [
                "operator": ["tenant_key": "2ed263bf32cf1651", "user_id": "e33ggbyz", "open_id": owner, "union_id": "on_8ed6aa67826108097d9ee143816345"],
                "token": "c-0b6f3e7d2a1c4b5e",
                "action": action,
                "host": "im_message",
                "context": ["open_message_id": messageID, "open_chat_id": chatID]
            ]
        ]
        return try! JSONSerialization.data(withJSONObject: payload)
    }

    private var forwardCounter = 0

    /// The event as fugue-server offers it (`feishu.inbound`).
    @MainActor
    private func offered(_ payload: Data, kind: String = "message") -> ServerFeishuInboundEvent {
        forwardCounter += 1
        return ServerFeishuInboundEvent(id: "f\(forwardCounter)", kind: kind, payload: payload)
    }

    /// Offers `event` to the app and waits for it to be handled.
    @MainActor
    @discardableResult
    private func deliver(_ event: ServerFeishuInboundEvent, to h: Harness, through server: FakeServer) async -> Bool {
        guard let task = await h.coordinator.takeServerForwardedInbound(event, channel: server) else { return false }
        await task.value
        return true
    }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    // MARK: - The server's frame

    func testTheServersFrameCarriesTheEventAsFeishuSentIt() throws {
        let payload = Self.message(eventID: "ev1", messageID: "om_1", content: ["text": "hi"])
        var frame: [String: Any] = ["event": "feishu.inbound", "id": "f7", "kind": "card_action"]
        frame["payload"] = try JSONSerialization.jsonObject(with: payload)
        let decoded = try XCTUnwrap(ServerFeishuInboundEvent.decode(eventFrame: try JSONSerialization.data(withJSONObject: frame)))
        XCTAssertEqual(decoded.id, "f7")
        XCTAssertTrue(decoded.isCardAction)
        guard case .message(let msg) = FeishuInboundParser.parse(payload: decoded.payload) else {
            return XCTFail("the app's own parser reads it")
        }
        XCTAssertEqual(msg.messageID, "om_1")
        XCTAssertEqual(msg.senderOpenID, Self.owner)

        // Other events on the connection are not Feishu's.
        XCTAssertNil(ServerFeishuInboundEvent.decode(eventFrame: Data(#"{"seq":3,"event":"block.output","block_id":"block:A"}"#.utf8)))
        XCTAssertNil(ServerFeishuInboundEvent.decode(eventFrame: Data(#"{"event":"peer.request","id":"p1","request":{}}"#.utf8)))
    }

    // MARK: - Messages

    @MainActor
    func testAClaimedTopLevelMessageOpensTheAppsLauncherOnce() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let server = FakeServer()
        let payload = Self.message(eventID: "ev_top", messageID: "om_top", content: ["text": "帮我看看这个仓库"])

        let handled = await deliver(offered(payload), to: h, through: server)

        XCTAssertTrue(handled)
        XCTAssertEqual(server.claims.count, 1)
        XCTAssertEqual(h.messaging.postedCards.count, 1, "the launcher card")
        let launcher = Self.text(try XCTUnwrap(h.messaging.postedCards.first).data)
        XCTAssertTrue(launcher.contains("launcher_submit"), launcher)
        XCTAssertTrue(launcher.contains("帮我看看这个仓库"), "the message is the session's first prompt")

        // Offered again (Feishu delivered it twice and the server passed it on twice): one launcher.
        await deliver(offered(payload), to: h, through: server)
        XCTAssertEqual(h.messaging.postedCards.count, 1)
        XCTAssertTrue(server.answers.isEmpty, "messages need no answer")
    }

    @MainActor
    func testAnEventTheServerKeptIsLeftToIt() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let server = FakeServer()
        let event = offered(Self.message(eventID: "ev_late", messageID: "om_late", content: ["text": "新开一个会话"]))
        server.handledByServer.insert(event.id)

        let handled = await deliver(event, to: h, through: server)

        XCTAssertFalse(handled)
        XCTAssertTrue(h.messaging.postedCards.isEmpty)
        XCTAssertTrue(h.messaging.repliedTexts.isEmpty)
        XCTAssertTrue(h.delivered().isEmpty)
    }

    @MainActor
    func testAReplyInABoundTopicReachesItsAgentWithItsImages() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let topicRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let topic = try XCTUnwrap(topicRaw)
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-forward-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        h.messaging.imageDownloadHandler = { _, _ in FeishuDownloadedImage(url: image, contentType: "image/png", byteCount: 4) }
        let post: [String: Any] = [
            "title": "",
            "content": [[
                ["tag": "text", "text": "对比这张截图"],
                ["tag": "img", "image_key": "img_v3_02ab_5d1e7c0e", "width": 640, "height": 480]
            ]]
        ]

        await deliver(offered(Self.message(
            eventID: "ev_img", messageID: "om_img", replyTo: topic.rootMessageID, messageType: "post", content: post
        )), to: h, through: FakeServer())

        XCTAssertEqual(h.messaging.downloadedImageRequests.map(\.imageKey), ["img_v3_02ab_5d1e7c0e"])
        XCTAssertEqual(h.delivered().map(\.paneID), [pane.id])
        XCTAssertEqual(h.delivered().map(\.text), ["对比这张截图 \(image.path)"])
    }

    @MainActor
    func testGroupBindingWorksFromForwardedMessagesAndCardForms() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let server = FakeServer()

        // `@Fugue /bind` posts the tab picker.
        await deliver(offered(Self.message(
            eventID: "ev_bind", messageID: "om_bind", chatID: Self.group, chatType: "group",
            content: ["text": "@_user_1 /bind"], mentionsBot: true
        )), to: h, through: server)
        let picker = try XCTUnwrap(h.messaging.quotedReplies.last)
        XCTAssertTrue(Self.text(picker.data).contains(pane.id.uuidString))

        // Submitting the picker's form binds the group; its answer goes back through the server.
        let submit = offered(Self.cardAction(
            eventID: "ev_bind_submit", messageID: picker.id, chatID: Self.group,
            value: ["op": "group_bind_submit", "chat": Self.group],
            formValue: ["target_pane": pane.id.uuidString]
        ), kind: "card_action")
        await deliver(submit, to: h, through: server)

        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, Self.group)
        let answer = try XCTUnwrap(server.answers.first)
        XCTAssertEqual(answer.id, submit.id)
        XCTAssertEqual((answer.response?["toast"] as? [String: Any])?["type"] as? String, "success")
    }

    @MainActor
    func testOnlyGrantedMembersReachABoundGroupsTab() async throws {
        let grant = FeishuCollaboratorGrant(granteeOpenID: "ou_member", granteeName: "Member", scope: .chat, chatID: Self.group)
        let h = try await makeHarness(flat: true, grants: [grant])
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let server = FakeServer()

        await deliver(offered(Self.message(
            eventID: "ev_m", messageID: "om_m", chatID: Self.group, chatType: "group", sender: "ou_member",
            content: ["text": "@_user_1 please rerun"], mentionsBot: true
        )), to: h, through: server)
        await deliver(offered(Self.message(
            eventID: "ev_s", messageID: "om_s", chatID: Self.group, chatType: "group", sender: "ou_stranger",
            content: ["text": "@_user_1 rm -rf /"], mentionsBot: true
        )), to: h, through: server)

        XCTAssertEqual(h.delivered().map(\.text), ["please rerun"])
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("Read-Only Group"))
    }

    // MARK: - Card actions

    @MainActor
    func testACardActionsAnswerGoesBackThroughTheServer() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let server = FakeServer()
        let press = offered(Self.cardAction(eventID: "ev_c", messageID: "om_card", value: ["op": "no_such_button"]), kind: "card_action")

        await deliver(press, to: h, through: server)

        XCTAssertEqual(server.answers.map(\.id), [press.id])
        let toast = try XCTUnwrap(server.answers.first?.response?["toast"] as? [String: Any])
        XCTAssertEqual(toast["content"] as? String, L("Please reply directly in this topic thread to send prompts."))
    }

    @MainActor
    func testWithFeishuOffInFugueForwardedEventsAreTakenAndIgnored() async throws {
        let h = try await makeHarness(enabled: false)
        defer { h.model.closeAll() }
        let server = FakeServer()
        let press = offered(Self.cardAction(eventID: "ev_c", messageID: "om_card", value: ["op": "no_such_button"]), kind: "card_action")

        await deliver(offered(Self.message(eventID: "ev_top", messageID: "om_top", content: ["text": "hi"])), to: h, through: server)
        await deliver(press, to: h, through: server)

        XCTAssertEqual(server.claims.count, 2, "taken, so the server does not act on them either")
        XCTAssertTrue(h.messaging.postedCards.isEmpty)
        XCTAssertEqual(server.answers.map(\.id), [press.id])
        XCTAssertNil(server.answers.first?.response)
    }

    // MARK: - Web terminal links

    @MainActor
    func testAPaneTheServerHostsGetsTheServersLinkAndNoLocalWebTerminal() {
        let hosted = UUID()
        let other = UUID()
        let prefs = FeishuBridgePreferences(enabled: true, appID: "cli_x", appSecret: "sec", targetID: Self.owner, receiveIDType: .openID, ownerOpenID: Self.owner)
        let host = FeishuWebTerminalHost(defaults: defaults, initialPreferences: prefs, paneLookup: { _ in nil })
        defer { host.stop() }
        var requests: [(UUID, Bool, Bool)] = []
        host.serverLinks = FeishuWebTerminalHost.ServerLinks(
            hostsPane: { $0 == hosted },
            issue: { paneID, writable, workspace in
                requests.append((paneID, writable, workspace))
                return FeishuWebTerminalLink(url: "https://relay.example/t/abc/s/block:X?ticket=t", paneID: paneID, writable: writable, expiresAt: Date().addingTimeInterval(900))
            }
        )

        let link = host.issueAccessLink(for: hosted, writable: true, workspace: true, preferences: prefs)
        XCTAssertEqual(link?.url, "https://relay.example/t/abc/s/block:X?ticket=t")
        let readOnly = host.issueReadOnlyLink(for: hosted, preferences: prefs)
        XCTAssertEqual(readOnly?.writable, false)
        XCTAssertEqual(requests.map(\.1), [true, false])
        XCTAssertEqual(requests.map(\.2), [true, false])
        XCTAssertFalse(host.server.isRunning, "this app's web terminal is not started for the server's panes")

        // Cards ask for the link when the button is pressed.
        let options = host.cardOptions(for: hosted, isGroup: false, preferences: prefs)
        XCTAssertNil(options.url)
        XCTAssertTrue(options.enableCallback)
        XCTAssertFalse(host.server.isRunning)
        XCTAssertTrue(requests.allSatisfy { $0.0 == hosted }, "\(other) is not the server's")
    }

    // MARK: - End to end, with a real fugue-server

    private func serverBinary() throws -> String {
        let path = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        return path
    }

    private func offMain<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    @MainActor
    func testWithARealServerTheAppTakesEachEventOnceAndTheServerTheRestWhenItIsGone() async throws {
        let binary = try serverBinary()
        let stateDir = URL(fileURLWithPath: "/tmp/fg-fwd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["FUGUE_FEISHU_DEBUG_INBOUND"] = "1"
        proc.environment = environment
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }

        let client = FugueServerClient(stateDirectory: stateDir)
        var connected = false
        for _ in 0..<250 where !connected {
            connected = client.tryConnect()
            if !connected { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertTrue(connected)
        defer { client.disconnect() }
        let observer = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(observer.tryConnect())
        defer { observer.disconnect() }

        func status() async throws -> ServerFeishuStatusDTO {
            try await offMain { try observer.feishuStatus() }
        }
        func inject(_ payload: Data) async throws {
            let object = try JSONSerialization.jsonObject(with: payload)
            _ = try await offMain { try observer.callRaw(method: "feishu.debug_inbound", params: ["payload": object]) }
        }
        func waitFor(_ what: String, _ condition: () async throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if try await condition() { return }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            XCTFail("timed out waiting for \(what)")
        }

        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.attachServerInbound(client: client)
        try await waitFor("the app's subscription") { try await status().app_inbound_connected == true }

        let top = Self.message(eventID: "ev_e2e", messageID: "om_e2e", content: ["text": "帮我看看这个仓库"])
        try await inject(top)
        try await waitFor("the app's launcher") { h.messaging.postedCards.count == 1 }
        try await inject(top)
        try await inject(Self.cardAction(eventID: "ev_e2e_card", messageID: "om_card", value: ["op": "no_such_button"]))
        try await waitFor("the card action") { try await status().inbound_forwarded == 2 }
        XCTAssertEqual(h.messaging.postedCards.count, 1, "Feishu's second delivery is not handled again")
        let whileConnected = try await status()
        XCTAssertEqual(whileConnected.inbound_server_handled, 0, "the server handled nothing the app took")

        // Fugue quits: the server answers by itself, and the app hears nothing more.
        h.coordinator.detachServerInbound()
        client.disconnect()
        try await waitFor("the subscription to end") { try await status().app_inbound_connected == false }
        try await inject(Self.message(eventID: "ev_e2e_2", messageID: "om_e2e_2", content: ["text": "还在吗"]))
        try await waitFor("the server's own answer") { try await status().inbound_server_handled == 1 }
        XCTAssertEqual(h.messaging.postedCards.count, 1)
        let afterQuit = try await status()
        XCTAssertEqual(afterQuit.inbound_forwarded, 2)
    }
}
