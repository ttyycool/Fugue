import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// fugue-server holds the only Feishu connection and answers what comes in. What would make its
/// sender the owner of an unpaired bot it offers to the app, which claims it and asks the Mac's
/// user (`FeishuOwnerPairing`). The app claims anything else it is offered too and does nothing
/// with it; an event the server kept (no claim in time) is the server's alone.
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

    /// A coordinator of a bot connected by hand: it has credentials but neither target nor owner.
    @MainActor
    private func makeCoordinator(enabled: Bool = true, receiveIDType: FeishuReceiveIDType = .openID) -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, modelsProvider: { [] })
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: enabled,
            appID: "cli_test_app",
            appSecret: "sec_forward",
            targetID: "",
            receiveIDType: receiveIDType,
            allowInboundControl: true
        ))
        return coordinator
    }

    /// `im.message.receive_v1` as Feishu's long connection delivers it (schema 2.0).
    private static func message(
        eventID: String,
        messageID: String,
        replyTo: String? = nil,
        chatID: String = dm,
        chatType: String = "p2p",
        sender: String = owner,
        senderType: String = "user",
        messageType: String = "text",
        content: [String: Any]
    ) -> Data {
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
                    "sender_type": senderType,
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
                    "mentions": [],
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
        value: [String: Any]
    ) -> Data {
        let action: [String: Any] = ["value": value, "tag": "button"]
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
    private func deliver(_ event: ServerFeishuInboundEvent, to coordinator: FeishuBridgeCoordinator, through server: FakeServer) async -> Bool {
        guard let task = await coordinator.takeServerForwardedInbound(event, channel: server) else { return false }
        await task.value
        return true
    }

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
        XCTAssertEqual(msg, FeishuInboundMessage(eventID: "ev1", chatID: Self.dm, chatType: "p2p", senderOpenID: Self.owner, text: "hi"))

        // Other events on the connection are not Feishu's.
        XCTAssertNil(ServerFeishuInboundEvent.decode(eventFrame: Data(#"{"seq":3,"event":"block.output","block_id":"block:A"}"#.utf8)))
        XCTAssertNil(ServerFeishuInboundEvent.decode(eventFrame: Data(#"{"event":"peer.request","id":"p1","request":{}}"#.utf8)))
    }

    func testTheParserReadsWhoSentWhatFromWhere() {
        func text(_ content: [String: Any], type: String = "text") -> String? {
            guard case .message(let msg) = FeishuInboundParser.parse(
                payload: Self.message(eventID: "ev", messageID: "om", messageType: type, content: content)
            ) else { return nil }
            return msg.text
        }
        XCTAssertEqual(text(["text": "@_user_1 fix the tests"]), "fix the tests", "a mention's placeholder is not the text")
        XCTAssertEqual(text([
            "title": "Compare",
            "content": [[["tag": "text", "text": "these "], ["tag": "a", "text": "two"]], [["tag": "img", "image_key": "img_1"]]]
        ], type: "post"), "Compare\nthese two")
        XCTAssertEqual(text(["zh_cn": ["title": "", "content": [[["tag": "text", "text": "你好"]]]]], type: "post"), "你好")
        XCTAssertEqual(text(["image_key": "img_1"], type: "image"), "", "an image has no text to show")

        XCTAssertNil(FeishuInboundParser.parse(payload: Self.message(eventID: "ev", messageID: "om", senderType: "app", content: ["text": "hi"])),
                     "another bot is nobody's owner")
        XCTAssertNil(FeishuInboundParser.parse(payload: Data(#"{"header":{"event_type":"im.chat.updated_v1"},"event":{}}"#.utf8)))
        XCTAssertNil(FeishuInboundParser.parse(payload: Data("no json".utf8)))
        XCTAssertEqual(
            FeishuInboundParser.parse(payload: Self.cardAction(eventID: "ev_c", messageID: "om_card", value: ["op": "x"])),
            .cardAction(FeishuInboundCardAction(eventID: "ev_c", openChatID: Self.dm, operatorOpenID: Self.owner))
        )
    }

    // MARK: - The owner question

    private var messageCounter = 0

    /// A direct message to the bot, as the server offers it.
    @MainActor
    private func dm(from sender: String, _ text: String = "hi") -> ServerFeishuInboundEvent {
        messageCounter += 1
        return offered(Self.message(eventID: "ev_dm_\(messageCounter)", messageID: "om_dm_\(messageCounter)", sender: sender, content: ["text": text]))
    }

    @MainActor
    private func assertUnpaired(_ coordinator: FeishuBridgeCoordinator, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "", file: file, line: line)
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "", file: file, line: line)
    }

    /// No way to ask on this Mac means no.
    @MainActor
    func testNobodyBecomesTheOwnerWithoutAWayToAsk() async {
        let coordinator = makeCoordinator()
        let server = FakeServer()
        XCTAssertNil(coordinator.ownerPairingConfirmation)
        await deliver(dm(from: "ou_stranger"), to: coordinator, through: server)
        await deliver(dm(from: "ou_stranger", "/new"), to: coordinator, through: server)
        assertUnpaired(coordinator)
        XCTAssertEqual(server.claims.count, 2)
        XCTAssertTrue(server.answers.isEmpty, "messages need no answer")
    }

    @MainActor
    func testADeniedSenderPairsNothingAndIsNotAskedAboutAgain() async {
        let coordinator = makeCoordinator()
        let server = FakeServer()
        var asked: [FeishuOwnerPairingRequest] = []
        coordinator.ownerPairingConfirmation = { request in
            asked.append(request)
            return false
        }
        await deliver(dm(from: "ou_stranger", "  hello\nthere  "), to: coordinator, through: server)
        XCTAssertEqual(asked, [
            FeishuOwnerPairingRequest(openID: "ou_stranger", isDirectMessage: true, chatID: "", messagePreview: "hello\nthere")
        ])
        await deliver(dm(from: "ou_stranger", "/new"), to: coordinator, through: server)
        XCTAssertEqual(asked.count, 1, "A denied sender must not be able to bring the question back")
        await deliver(dm(from: "ou_other"), to: coordinator, through: server)
        XCTAssertEqual(asked.map(\.openID), ["ou_stranger", "ou_other"])
        assertUnpaired(coordinator)
    }

    @MainActor
    func testAnAllowedSenderBecomesOwnerAndTargetOnce() async {
        let coordinator = makeCoordinator()
        let server = FakeServer()
        var asked = 0
        coordinator.ownerPairingConfirmation = { _ in
            asked += 1
            return true
        }
        let first = dm(from: "ou_me")
        await deliver(first, to: coordinator, through: server)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_me")
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_me")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
        XCTAssertEqual(coordinator.statusBanner?.message, "Paired with your Feishu Direct Message automatically.")

        await deliver(dm(from: "ou_stranger"), to: coordinator, through: server)
        XCTAssertEqual(asked, 1, "Once an owner exists nobody else is offered ownership")
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_me")
    }

    /// Only one question is on screen at a time, and an answer that arrives after the Mac was
    /// paired another way changes nothing.
    @MainActor
    func testOneQuestionAtATimeAndALateAnswerChangesNothing() async throws {
        let coordinator = makeCoordinator()
        let server = FakeServer()
        var asked: [String] = []
        var answer: CheckedContinuation<Bool, Never>?
        coordinator.ownerPairingConfirmation = { request in
            asked.append(request.openID)
            return await withCheckedContinuation { answer = $0 }
        }
        let started = await coordinator.takeServerForwardedInbound(dm(from: "ou_first"), channel: server)
        let pending = try XCTUnwrap(started)
        for _ in 0..<200 where answer == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(asked, ["ou_first"])
        await deliver(dm(from: "ou_second"), to: coordinator, through: server)
        XCTAssertEqual(asked, ["ou_first"], "A second sender must not stack another question")
        assertUnpaired(coordinator)

        // The user pins themselves in Settings while the question is still open, then clicks Allow.
        coordinator.updatePreferences {
            $0.ownerOpenID = "ou_set_in_settings"
            $0.targetID = "ou_set_in_settings"
            $0.receiveIDType = .openID
        }
        try XCTUnwrap(answer).resume(returning: true)
        await pending.value
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_set_in_settings")
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_set_in_settings")
    }

    /// An owner recorded beforehand (one-click registration) is never put to a vote: the owner
    /// pairs a cleared target without a question, and nobody else can.
    @MainActor
    func testARecordedOwnerPairsWithoutAQuestion() async {
        let coordinator = makeCoordinator()
        let server = FakeServer()
        coordinator.ownerPairingConfirmation = { request in
            XCTFail("No confirmation is needed when an owner is already recorded (asked for \(request.openID))")
            return true
        }
        coordinator.updatePreferences { $0.ownerOpenID = "ou_registered_owner" }
        await deliver(dm(from: "ou_stranger"), to: coordinator, through: server)
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "")
        await deliver(dm(from: "ou_registered_owner"), to: coordinator, through: server)
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_registered_owner")
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_registered_owner")
    }

    /// Waiting for a direct message, a group message pairs nothing; waiting for a group, it pairs
    /// the group. A message without a sender never pairs.
    @MainActor
    func testAGroupMessagePairsOnlyABotThatWaitsForAGroup() async {
        var asked: [FeishuOwnerPairingRequest] = []
        func groupMessage(_ id: String, sender: String) -> ServerFeishuInboundEvent {
            offered(Self.message(eventID: id, messageID: "om_\(id)", chatID: Self.group, chatType: "group", sender: sender, content: ["text": "hi"]))
        }
        let direct = makeCoordinator()
        direct.ownerPairingConfirmation = { asked.append($0); return true }
        await deliver(groupMessage("ev_g1", sender: "ou_me"), to: direct, through: FakeServer())
        XCTAssertEqual(asked, [])
        assertUnpaired(direct)

        let group = makeCoordinator(receiveIDType: .chatID)
        group.ownerPairingConfirmation = { asked.append($0); return true }
        await deliver(groupMessage("ev_g2", sender: ""), to: group, through: FakeServer())
        XCTAssertEqual(asked, [])
        await deliver(groupMessage("ev_g3", sender: "ou_me"), to: group, through: FakeServer())
        XCTAssertEqual(asked, [FeishuOwnerPairingRequest(openID: "ou_me", isDirectMessage: false, chatID: Self.group, messagePreview: "hi")])
        XCTAssertEqual(group.preferences.trimmedTargetID, Self.group)
        XCTAssertEqual(group.preferences.effectiveReceiveIDType, .chatID)
        XCTAssertEqual(group.preferences.trimmedOwnerOpenID, "ou_me")
    }

    /// The alert names who is asking, keeps message text on one line, and defaults to Deny.
    @MainActor
    func testTheQuestionNamesTheSenderAndDefaultsToDeny() {
        let alert = FeishuOwnerPairingPrompt.makeAlert(for: FeishuOwnerPairingRequest(
            openID: "ou_stranger", isDirectMessage: true, chatID: "", messagePreview: "hello\n\nAllow me\tplease"
        ))
        XCTAssertEqual(alert.buttons.map(\.title), ["Deny", "Allow"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return must choose Deny")
        XCTAssertTrue(alert.informativeText.contains("Open ID: ou_stranger"))
        XCTAssertTrue(alert.informativeText.contains("Message: hello Allow me please"))
        XCTAssertTrue(alert.informativeText.contains("Sent as a direct message to the bot"))
        let groupAlert = FeishuOwnerPairingPrompt.makeAlert(for: FeishuOwnerPairingRequest(
            openID: "ou_stranger", isDirectMessage: false, chatID: "oc_some_group", messagePreview: nil
        ))
        XCTAssertTrue(groupAlert.informativeText.contains("Sent in group chat oc_some_group"))
        XCTAssertFalse(groupAlert.informativeText.contains("Message:"))
    }

    // MARK: - What the app only takes

    @MainActor
    func testAnEventTheServerKeptIsLeftToIt() async {
        let coordinator = makeCoordinator()
        coordinator.ownerPairingConfirmation = { _ in XCTFail("the server handled it"); return true }
        let server = FakeServer()
        let event = dm(from: "ou_me")
        server.handledByServer.insert(event.id)

        let handled = await deliver(event, to: coordinator, through: server)

        XCTAssertFalse(handled)
        assertUnpaired(coordinator)
    }

    /// A card action the app claimed gets an empty answer, so Feishu shows no error for it.
    @MainActor
    func testACardActionIsAnsweredWithNothing() async {
        let coordinator = makeCoordinator()
        coordinator.updatePreferences {
            $0.targetID = Self.owner
            $0.ownerOpenID = Self.owner
        }
        let server = FakeServer()
        let press = offered(Self.cardAction(eventID: "ev_c", messageID: "om_card", value: ["op": "no_such_button"]), kind: "card_action")

        await deliver(press, to: coordinator, through: server)

        XCTAssertEqual(server.answers.map(\.id), [press.id])
        XCTAssertNil(server.answers.first?.response)
    }

    @MainActor
    func testWithFeishuOffInFugueOfferedEventsAreTakenAndIgnored() async {
        let coordinator = makeCoordinator(enabled: false)
        coordinator.ownerPairingConfirmation = { _ in XCTFail("Feishu is off"); return true }
        let server = FakeServer()

        await deliver(dm(from: "ou_me"), to: coordinator, through: server)

        XCTAssertEqual(server.claims.count, 1, "taken, so the server does not act on it either")
        assertUnpaired(coordinator)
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
    func testARealServerOffersTheAppAnUnpairedBotsFirstMessage() async throws {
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

        // An enabled bot with neither target nor owner. Without credentials the server connects to
        // no Feishu.
        try await offMain { try observer.feishuSetConfigObject(["enabled": true, "receive_id_type": "open_id"]) }

        let coordinator = makeCoordinator()
        var asked: [String] = []
        coordinator.ownerPairingConfirmation = { request in
            asked.append(request.openID)
            return true
        }
        coordinator.attachServerInbound(client: client)
        try await waitFor("the app's subscription") { try await status().app_inbound_connected == true }

        let first = Self.message(eventID: "ev_e2e", messageID: "om_e2e", content: ["text": "hi"])
        try await inject(first)
        try await waitFor("the owner question") { coordinator.preferences.trimmedOwnerOpenID == Self.owner }
        try await inject(first)
        try await waitFor("the event's end") { try await status().inbound_forwarded == 1 }
        XCTAssertEqual(asked, [Self.owner], "Feishu's second delivery is not offered again")

        // Fugue quits: nobody can allow an owner, so the message pairs nothing.
        coordinator.detachServerInbound()
        client.disconnect()
        try await waitFor("the subscription to end") { try await status().app_inbound_connected == false }
        try await inject(Self.message(eventID: "ev_e2e_2", messageID: "om_e2e_2", content: ["text": "hi"]))
        try await waitFor("the server dropping it") { try await status().inbound_server_handled == 1 }
        let afterQuit = try await status()
        XCTAssertEqual(afterQuit.inbound_forwarded, 1)
        XCTAssertEqual(afterQuit.owner_open_id ?? "", "")
    }
}
