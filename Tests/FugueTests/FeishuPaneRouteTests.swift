import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue

/// CLI routes: `fugue window new --feishu-chat` and `fugue feishu route` open a tab's Feishu topics
/// in a chosen group instead of the default target.
final class FeishuPaneRouteTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "fugue-feishu-route-tests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    // MARK: - Fixtures

    private static let dispatchGroup = "oc_dispatch"
    private static let scheduleGroup = "oc_schedules"
    private static let owner = "ou_owner"
    private static let env = ["FUGUE_PANE": "block:00000000-0000-0000-0000-0000000000aa"]

    private struct Harness {
        let messaging: MockFeishuMessaging
        let model: WorkspaceModel
        let coordinator: FeishuBridgeCoordinator
        let delivered: () -> [(paneID: UUID, text: String)]
    }

    /// Groups use the flat layout, as on the machine this feature was written for: a routed tab
    /// must still open a topic of its own.
    @MainActor
    private func makeHarness(autoBind: Bool = true) async throws -> Harness {
        let messaging = MockFeishuMessaging()
        messaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", avatarURL: nil, chatName: nil, chatMode: "p2p", botOpenID: "ou_bot_fugue")
        messaging.chatNamesByChat = [Self.dispatchGroup: "project 讨论", Self.scheduleGroup: "Schedules"]
        messaging.chatModesByChat = [Self.dispatchGroup: "topic", Self.scheduleGroup: "group"]
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        var delivered: [(paneID: UUID, text: String)] = []
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        coordinator.terminalCaptureProvider = { _ in "⏺ Ready for instructions." }
        coordinator.textDeliveryObserver = { paneID, text, _ in delivered.append((paneID, text)) }
        var prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_route",
            appSecret: "sec_route",
            targetID: Self.owner,
            receiveIDType: .openID,
            ownerOpenID: Self.owner,
            groupSessionLayout: .flat
        )
        prefs.autoBindAgentPanes = autoBind
        prefs.scheduleDefaultTarget = .group(chatID: Self.scheduleGroup)
        coordinator.setPreferences(prefs)
        coordinator.refreshBotIdentity()
        let deadline = Date().addingTimeInterval(1.5)
        while coordinator.botOpenID == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(coordinator.botOpenID, "ou_bot_fugue")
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

    private var eventCounter = 0

    @MainActor
    private func groupReply(_ text: String, root: String) -> FeishuInboundEvent {
        eventCounter += 1
        return .message(FeishuInboundMessage(
            eventID: "e_route_\(eventCounter)",
            messageID: "om_user_\(eventCounter)",
            rootID: root,
            parentID: root,
            chatID: Self.dispatchGroup,
            chatType: "group",
            senderOpenID: Self.owner,
            text: text,
            mentions: []
        ))
    }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    // MARK: - CLI

    func testNewTabCommandsCarryTheFeishuGroup() throws {
        let window = try ControlCLIParser.parse(
            ["window", "new", "cp-task", "-c", "/tmp", "--feishu-chat", "oc_dispatch", "--", "/usr/bin/true", "--feishu-chat"],
            environment: Self.env
        )
        XCTAssertEqual(window.request.op, "new")
        XCTAssertEqual(window.request.label, "cp-task")
        XCTAssertEqual(window.request.command, ["/usr/bin/true", "--feishu-chat"], "Arguments after -- belong to the command")
        XCTAssertEqual(window.request.args, ["feishu_chat_id": .string("oc_dispatch")])
        XCTAssertEqual(window.request.newTabFeishuChatID, "oc_dispatch")
        XCTAssertTrue(window.request.waitsForFeishu)

        let run = try ControlCLIParser.parse(["run", "--feishu-chat", " oc_dispatch ", "--", "claude"], environment: Self.env)
        XCTAssertEqual(run.request.op, "new")
        XCTAssertEqual(run.request.newTabFeishuChatID, "oc_dispatch")

        let plain = try ControlCLIParser.parse(["window", "new", "plain"], environment: Self.env)
        XCTAssertNil(plain.request.args)
        XCTAssertNil(plain.request.newTabFeishuChatID)
        XCTAssertFalse(plain.request.waitsForFeishu, "A plain new tab keeps the short local reply deadline")

        XCTAssertThrowsError(try ControlCLIParser.parse(["split", "--feishu-chat", "oc_dispatch"], environment: Self.env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["window", "new", "--feishu-chat"], environment: Self.env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["window", "new", "--feishu-chat", " "], environment: Self.env))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["window", "new", "--feishu-chat", "oc_a", "--feishu-chat", "oc_b"], environment: Self.env
        ))

        XCTAssertThrowsError(try LocalControlRequest(op: "new", args: ["other": .string("x")]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op: "new", args: ["feishu_chat_id": .string("")]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op: "split", args: ["feishu_chat_id": .string("oc_a")]).validate())
        XCTAssertNoThrow(try LocalControlRequest(op: "new", args: ["feishu_chat_id": .string("oc_a")]).validate())
    }

    func testFeishuRouteCommandParsing() throws {
        let route = try ControlCLIParser.parse(
            ["feishu", "route", "--chat", "oc_dispatch", "-b", "block:00000000-0000-0000-0000-0000000000bb", "--json"],
            environment: Self.env
        )
        XCTAssertEqual(route.request.op, "feishu")
        XCTAssertEqual(route.request.action, "route")
        XCTAssertEqual(route.request.block, "block:00000000-0000-0000-0000-0000000000bb")
        XCTAssertEqual(route.request.args, ["chat_id": .string("oc_dispatch")])
        XCTAssertTrue(route.json)

        let inherited = try ControlCLIParser.parse(["feishu", "route", "--chat=oc_dispatch"], environment: Self.env)
        XCTAssertEqual(inherited.request.block, Self.env["FUGUE_PANE"])
        XCTAssertEqual(inherited.request.args, ["chat_id": .string("oc_dispatch")])

        let clear = try ControlCLIParser.parse(["feishu", "route", "--clear"], environment: Self.env)
        XCTAssertEqual(clear.request.args, ["clear": .bool(true)])

        let show = try ControlCLIParser.parse(["feishu", "route"], environment: Self.env)
        XCTAssertNil(show.request.args)

        for bad in [
            ["feishu", "route", "--chat", "oc_dispatch", "--clear"],
            ["feishu", "route", "--chat", "oc_dispatch", "--title", "T"],
            ["feishu", "route", "--open-id", "ou_x"],
            ["feishu", "route", "oc_dispatch"],
            ["feishu", "route", "--chat", " "],
            ["feishu", "send", "hello", "--clear"],
            ["feishu", "status", "--clear"],
        ] {
            XCTAssertThrowsError(try ControlCLIParser.parse(bad, environment: Self.env), "\(bad)")
        }
    }

    func testRouteOutputSaysWhereTopicsOpen() {
        XCTAssertEqual(
            ControlCLIFormatter.formatFeishuRoute([
                "state": "bound", "chat_id": "oc_d", "chat_name": "project 讨论", "root_message_id": "om_new",
                "previous_root_message_id": "om_old", "previous_chat_id": "oc_p2p",
            ]),
            "Routed to project 讨论 (oc_d); live topic om_new\nPrevious topic om_old in oc_p2p stays, with a note"
        )
        XCTAssertEqual(
            ControlCLIFormatter.formatFeishuRoute(["state": "pending", "chat_id": "oc_d", "chat_name": "oc_d"]),
            "Routed to oc_d; the topic opens when an agent runs in this terminal"
        )
        XCTAssertEqual(
            ControlCLIFormatter.formatFeishuRoute(["state": "unrouted", "cleared": true, "previous_chat_id": "oc_d"]),
            "No longer routed to oc_d; new topics follow the default target"
        )
        XCTAssertEqual(ControlCLIFormatter.formatFeishu(["state": "unrouted"], subcommand: "route"), "Not routed; new topics follow the default target")
    }

    // MARK: - Store

    @MainActor
    func testRoutePersistsFollowsARestoredTabAndEndsWithIt() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let previousRunPaneID = UUID()
        h.coordinator.topicStore.setPaneRoute(chatID: Self.dispatchGroup, chatName: "project 讨论", chatMode: "topic", paneID: previousRunPaneID)

        // Persisted across a restart of the bridge.
        let reloaded = FeishuTopicStore(defaults: defaults)
        XCTAssertEqual(reloaded.paneRoute(forPane: previousRunPaneID)?.chatID, Self.dispatchGroup)
        XCTAssertEqual(reloaded.paneRoute(forPane: previousRunPaneID)?.chatMode, "topic")

        // Nothing is restored yet: the route waits instead of being dropped.
        h.coordinator.syncEngine.reconcilePaneRoutes(models: [])
        XCTAssertNotNil(h.coordinator.topicStore.paneRoute(forPane: previousRunPaneID))

        pane.restoredFromPaneID = previousRunPaneID
        h.coordinator.syncEngine.reconcilePaneRoutes(models: [h.model])
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: previousRunPaneID))
        XCTAssertEqual(h.coordinator.topicStore.paneRoute(forPane: pane.id)?.chatID, Self.dispatchGroup)
        XCTAssertEqual(FeishuTopicStore(defaults: defaults).paneRoute(forPane: pane.id)?.paneID, pane.id)

        // The tab closes: its route goes with it.
        pane.restoredFromPaneID = nil
        h.coordinator.topicStore.setPaneRoute(chatID: Self.dispatchGroup, chatName: "project 讨论", chatMode: nil, paneID: UUID())
        h.coordinator.syncEngine.reconcilePaneRoutes(models: [h.model])
        XCTAssertEqual(h.coordinator.topicStore.paneRoutes.keys.sorted(), [pane.id])
        XCTAssertTrue(h.messaging.postedCards.isEmpty, "Routes are dropped without posting anything")
    }

    @MainActor
    func testRevivedBindingResumesOnlyIntoTheRoutedGroup() {
        var binding = FeishuTopicBinding(
            paneID: UUID(), blockID: "block:x", rootMessageID: "om_dm", streamingMessageID: "om_dm",
            workspaceName: "ws", tabTitle: "tab", agentName: "Claude Code", displayPath: "/tmp",
            activityState: .idle, lastSignature: "", lastUpdatedAt: Date()
        )
        binding.recordRootThread(messageID: "om_dm", chatID: nil, chatType: "p2p", layout: .topic)
        binding.recordRootThread(messageID: "om_routed", chatID: "oc_dispatch", chatType: "group", layout: .topic)

        var routed = binding
        XCTAssertTrue(FeishuBridgeSyncEngine.pointRevivedBinding(&routed, atGroup: nil, groupLayout: .flat, routedChatID: "oc_dispatch"))
        XCTAssertEqual(routed.rootMessageID, "om_routed")
        XCTAssertEqual(routed.chatID, "oc_dispatch")

        // Routed somewhere it never had a topic: publish a fresh root there rather than in the DM.
        var elsewhere = binding
        XCTAssertFalse(FeishuBridgeSyncEngine.pointRevivedBinding(&elsewhere, atGroup: nil, groupLayout: .flat, routedChatID: "oc_other"))

        // Without a route nothing changes: the DM topic resumes.
        var unrouted = binding
        XCTAssertTrue(FeishuBridgeSyncEngine.pointRevivedBinding(&unrouted, atGroup: nil, groupLayout: .flat))
        XCTAssertEqual(unrouted.rootMessageID, "om_dm")
    }

    // MARK: - Topics

    @MainActor
    func testRoutedTabOpensItsOwnTopicInTheGroupEvenWithFlatGroupsAndAutoSyncOff() async throws {
        let h = try await makeHarness(autoBind: false)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        XCTAssertFalse(h.coordinator.syncEngine.mayCreateTopic(for: pane.id), "Auto-sync is off and the tab is not routed")

        let chat = try await h.coordinator.validatePaneRouteChat(Self.dispatchGroup)
        XCTAssertEqual(chat, FeishuChatInfo(chatID: Self.dispatchGroup, name: "project 讨论", chatMode: "topic"))
        let response = try await h.coordinator.routePane(pane.id, to: chat)

        // The agent was already running, so routing opened its topic at once.
        XCTAssertEqual(response["state"] as? String, "bound")
        XCTAssertEqual(response["chat_id"] as? String, Self.dispatchGroup)
        XCTAssertEqual(response["chat_mode"] as? String, "topic")
        let binding = try XCTUnwrap(h.coordinator.topicStore.binding(for: pane.id))
        XCTAssertEqual(response["root_message_id"] as? String, binding.rootMessageID)
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveID), [Self.dispatchGroup])
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveType), [FeishuReceiveIDType.chatID.rawValue])
        XCTAssertEqual(binding.activeLayout, .topic, "A routed tab keeps its own topic even when groups are flat")
        XCTAssertEqual(binding.chatType, "group")
        XCTAssertEqual(Set(h.messaging.repliedCards.map(\.rootID)), [binding.rootMessageID], "Output streams inside the topic")
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id), "Routing never claims the group for one tab")

        // A reply in the topic reaches the tab, as a reply in a direct-message topic does.
        _ = await h.coordinator.handleInboundEvent(groupReply("keep going", root: binding.rootMessageID))
        XCTAssertEqual(h.delivered().map(\.paneID), [pane.id])
        XCTAssertEqual(h.delivered().map(\.text), ["keep going"])
    }

    @MainActor
    func testNewRoutedTabWaitsForItsAgentThenOpensTheTopicInTheGroup() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        let chat = try await h.coordinator.validatePaneRouteChat(Self.dispatchGroup)
        let response = try await h.coordinator.routePane(pane.id, to: chat)
        XCTAssertEqual(response["state"] as? String, "pending")
        XCTAssertNil(response["root_message_id"])
        XCTAssertTrue(h.messaging.postedCards.isEmpty)
        XCTAssertFalse(h.coordinator.syncEngine.mayCreateTopic(for: pane.id), "No agent runs yet")

        pane.title = "Claude Code"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        let deadline = Date().addingTimeInterval(3)
        while !FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) && Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(h.coordinator.syncEngine.mayCreateTopic(for: pane.id))
        await h.coordinator.syncEngine.tickStreamingLoop()

        let binding = try XCTUnwrap(h.coordinator.topicStore.binding(for: pane.id))
        XCTAssertEqual(binding.chatID(forRoot: binding.rootMessageID), Self.dispatchGroup)
        XCTAssertEqual(binding.activeLayout, .topic)
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveID), [Self.dispatchGroup], "Never a direct-message topic first")
        let status = h.coordinator.paneRouteStatus(pane.id)
        XCTAssertEqual(status["state"] as? String, "bound")
        XCTAssertEqual(status["root_message_id"] as? String, binding.rootMessageID)
    }

    @MainActor
    func testRoutingALiveTabMovesItsTopicAndKeepsTheOldOne() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dm = try XCTUnwrap(dmRaw)
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveID), [Self.owner])

        let response = try await FeishuProactiveSendService.handle(
            subcommand: "route",
            args: ["chat_id": .string(Self.dispatchGroup)],
            paneID: pane.id,
            coordinator: h.coordinator
        )
        let moved = try XCTUnwrap(h.coordinator.topicStore.binding(for: pane.id))
        XCTAssertEqual(response["state"] as? String, "bound")
        XCTAssertEqual(response["root_message_id"] as? String, moved.rootMessageID)
        XCTAssertEqual(response["previous_root_message_id"] as? String, dm.rootMessageID)
        XCTAssertEqual(response["previous_chat_type"] as? String, "p2p")
        XCTAssertNotEqual(moved.rootMessageID, dm.rootMessageID)
        XCTAssertEqual(moved.chatID(forRoot: moved.rootMessageID), Self.dispatchGroup)
        XCTAssertEqual(moved.activeLayout, .topic)
        XCTAssertTrue(moved.isKnownRootMessageID(dm.rootMessageID), "The old topic stays known, so replies there still arrive")
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveID), [Self.owner, Self.dispatchGroup])
        let note = try XCTUnwrap(h.messaging.repliedCards.last { $0.rootID == dm.rootMessageID })
        XCTAssertTrue(Self.text(note.data).contains("Topic Migrated to Group"))
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))

        // Routing again to the same group changes nothing.
        let posted = h.messaging.postedCards.count
        let again = try await h.coordinator.routePane(pane.id, to: FeishuChatInfo(chatID: Self.dispatchGroup, name: "project 讨论"))
        XCTAssertEqual(again["root_message_id"] as? String, moved.rootMessageID)
        XCTAssertEqual(h.messaging.postedCards.count, posted)

        // Clearing the route leaves the live topic where it is.
        let cleared = try await FeishuProactiveSendService.handle(subcommand: "route", args: ["clear": .bool(true)], paneID: pane.id, coordinator: h.coordinator)
        XCTAssertEqual(cleared["state"] as? String, "unrouted")
        XCTAssertEqual(cleared["cleared"] as? Bool, true)
        XCTAssertEqual(h.coordinator.topicStore.binding(for: pane.id)?.rootMessageID, moved.rootMessageID)
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: pane.id))
    }

    @MainActor
    func testGroupsFugueCannotUseAreRefusedWithoutFallingBackToDirectMessages() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)

        func expectFailure(_ chat: String, code: ControlErrorCode, file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await FeishuProactiveSendService.handle(
                    subcommand: "route",
                    args: ["chat_id": .string(chat)],
                    paneID: pane.id,
                    coordinator: h.coordinator
                )
                XCTFail("Routing to \(chat) should fail", file: file, line: line)
            } catch let failure as LocalControlFailure {
                XCTAssertEqual(failure.code, code, failure.message, file: file, line: line)
            } catch {
                XCTFail("Unexpected error \(error)", file: file, line: line)
            }
        }
        await expectFailure("oc_unknown", code: .notFound)
        await expectFailure("ou_someone", code: .badRequest)
        await expectFailure(Self.scheduleGroup, code: .conflict)
        h.messaging.chatNamesByChat["oc_dm_chat"] = "DM"
        h.messaging.chatModesByChat["oc_dm_chat"] = "p2p"
        await expectFailure("oc_dm_chat", code: .badRequest)

        h.coordinator.updatePreferences { $0.enabled = false }
        await expectFailure(Self.dispatchGroup, code: .permissionDenied)

        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: pane.id))
        XCTAssertNil(h.coordinator.topicStore.binding(for: pane.id))
        XCTAssertTrue(h.messaging.postedCards.isEmpty, "Nothing is posted anywhere, the direct message included")
    }

    @MainActor
    func testRoutingATabBoundToAFlatGroupIsRefused() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        h.coordinator.topicStore.setGroupBinding(chatID: "oc_team", chatName: "Team", paneID: pane.id)
        do {
            _ = try await h.coordinator.routePane(pane.id, to: FeishuChatInfo(chatID: Self.dispatchGroup, name: "project 讨论"))
            XCTFail("A flat-bound tab must be unbound first")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .conflict)
        }
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: pane.id))
    }

    // MARK: - --no-feishu-route & Group Default Inheritance

    func testNoFeishuRouteCLIFlagParsingAndMutualExclusion() throws {
        let winNew = try ControlCLIParser.parse(
            ["window", "new", "plain-dm", "--no-feishu-route", "--", "/usr/bin/true", "--no-feishu-route"],
            environment: Self.env
        )
        XCTAssertEqual(winNew.request.op, "new")
        XCTAssertEqual(winNew.request.label, "plain-dm")
        XCTAssertEqual(winNew.request.command, ["/usr/bin/true", "--no-feishu-route"])
        XCTAssertEqual(winNew.request.args, ["no_feishu_route": .bool(true)])
        XCTAssertTrue(winNew.request.newTabDisableFeishuRoute)
        XCTAssertNil(winNew.request.newTabFeishuChatID)
        XCTAssertFalse(winNew.request.waitsForFeishu, "--no-feishu-route does not talk to Feishu")

        let topNew = try ControlCLIParser.parse(["new", "--no-feishu-route"], environment: Self.env)
        XCTAssertEqual(topNew.request.op, "new")
        XCTAssertTrue(topNew.request.newTabDisableFeishuRoute)

        let runCmd = try ControlCLIParser.parse(["run", "--no-feishu-route", "--", "claude"], environment: Self.env)
        XCTAssertEqual(runCmd.request.op, "new")
        XCTAssertTrue(runCmd.request.newTabDisableFeishuRoute)

        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["window", "new", "--feishu-chat", "oc_dispatch", "--no-feishu-route"],
            environment: Self.env
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["split", "--no-feishu-route"],
            environment: Self.env
        ))
        XCTAssertThrowsError(try LocalControlRequest(
            op: "new",
            args: ["feishu_chat_id": .string("oc_a"), "no_feishu_route": .bool(true)]
        ).validate())
        XCTAssertThrowsError(try LocalControlRequest(
            op: "new",
            args: ["no_feishu_route": .string("true")]
        ).validate())
        XCTAssertNoThrow(try LocalControlRequest(
            op: "new",
            args: ["no_feishu_route": .bool(true)]
        ).validate())
    }

    @MainActor
    func testSessionDefaultRouteInheritedByNewTabAndRespectedByOptOutAndDisabledBridge() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.model.feishuBridge = h.coordinator

        // Existing tab opened BEFORE setting session default stays unrouted.
        let preExisting = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "before-default"))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: preExisting.id))

        let group = FeishuDiscoveredChat(id: Self.dispatchGroup, name: "project 讨论", chatMode: "topic")
        _ = try h.coordinator.setSessionDefaultRoute(group, for: h.model)
        XCTAssertEqual(h.model.feishuDefaultRoute?.chatID, Self.dispatchGroup)
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: preExisting.id), "Setting default must not alter existing tabs automatically")

        // New tab inherits the session's default group automatically.
        let inherited = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "inherited"))
        let inheritedRoute = try XCTUnwrap(h.coordinator.topicStore.paneRoute(forPane: inherited.id))
        XCTAssertEqual(inheritedRoute.chatID, Self.dispatchGroup)
        XCTAssertEqual(inheritedRoute.chatName, "project 讨论")
        XCTAssertEqual(inheritedRoute.chatMode, "topic")

        // Opt-out (.none, used by --no-feishu-route / Feishu /new / schedules) skips inheritance.
        let optedOut = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "opt-out", feishuRouteBehavior: .none))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: optedOut.id))

        // Dedicated schedule group is refused by setSessionDefaultRoute and skipped if somehow present.
        XCTAssertThrowsError(
            try h.coordinator.setSessionDefaultRoute(
                FeishuDiscoveredChat(id: Self.scheduleGroup, name: "Schedules", chatMode: "group"),
                for: h.model
            )
        )
        h.model.setFeishuDefaultRoute(FeishuGroupDefaultRoute(chatID: Self.scheduleGroup, chatName: "Schedules", chatMode: "group"))
        let skippedSchedule = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "sched-skip"))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: skippedSchedule.id))

        // Feishu disabled skips inheritance quietly.
        _ = try h.coordinator.setSessionDefaultRoute(group, for: h.model)
        h.coordinator.updatePreferences { $0.enabled = false }
        let disabledTab = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "disabled"))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: disabledTab.id))
    }

    @MainActor
    func testRoutableTopicChatsExcludesDMAndScheduleGroupsAndSortsTopicAndRecentFirst() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }

        h.messaging.chatNamesByChat["oc_topic_a"] = "Alpha Topic"
        h.messaging.chatModesByChat["oc_topic_a"] = "topic"
        h.messaging.chatNamesByChat["oc_topic_z"] = "Zeta Topic"
        h.messaging.chatModesByChat["oc_topic_z"] = "topic"
        h.messaging.chatNamesByChat["oc_group_a"] = "Alpha Group"
        h.messaging.chatModesByChat["oc_group_a"] = "group"
        h.messaging.chatNamesByChat["oc_group_z"] = "Zeta Group"
        h.messaging.chatModesByChat["oc_group_z"] = "group"
        h.messaging.chatNamesByChat["oc_dm"] = "Direct"
        h.messaging.chatModesByChat["oc_dm"] = "p2p"

        // Return chats with nil chatMode so refreshRoutableChats enriches via fetchChatInfo.
        h.messaging.discoveredChatsToReturn = [
            FeishuDiscoveredChat(id: "oc_group_a", name: "Alpha Group"),
            FeishuDiscoveredChat(id: "oc_dm", name: "Direct"),
            FeishuDiscoveredChat(id: Self.scheduleGroup, name: "Schedules"),
            FeishuDiscoveredChat(id: "oc_topic_a", name: "Alpha Topic"),
            FeishuDiscoveredChat(id: "oc_group_z", name: "Zeta Group"),
            FeishuDiscoveredChat(id: "oc_topic_z", name: "Zeta Topic"),
        ]

        let now = Date()
        h.coordinator.topicStore.recordRecentRouteChat("oc_topic_z", at: now)
        h.coordinator.topicStore.recordRecentRouteChat("oc_group_z", at: now.addingTimeInterval(-10))

        let refreshed = await h.coordinator.refreshRoutableChats()
        XCTAssertNil(refreshed.errorMessage)
        XCTAssertEqual(refreshed.count, 4)

        let ids = h.coordinator.routableTopicChats.map(\.id)
        XCTAssertEqual(
            ids,
            ["oc_topic_z", "oc_topic_a", "oc_group_z", "oc_group_a"],
            "Topic groups sort before regular groups, recently used first within each tier; p2p & schedule groups excluded"
        )
    }

    @MainActor
    func testBatchApplySessionDefaultToExistingTabsSkipsFlatBoundAndSupportsClear() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.model.feishuBridge = h.coordinator

        let otherGroup = "oc_other"
        h.messaging.chatNamesByChat[otherGroup] = "Other Group"
        h.messaging.chatModesByChat[otherGroup] = "group"

        let tabPlain = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "plain"))
        let tabOther = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "other"))
        let tabFlat = try XCTUnwrap(h.model.newTab(cwd: "/tmp", label: "flat"))

        h.coordinator.topicStore.setPaneRoute(chatID: otherGroup, chatName: "Other Group", chatMode: "group", paneID: tabOther.id)
        h.coordinator.topicStore.setGroupBinding(chatID: "oc_flat_team", chatName: "Flat Team", paneID: tabFlat.id)

        let dispatch = FeishuDiscoveredChat(id: Self.dispatchGroup, name: "project 讨论", chatMode: "topic")
        _ = try h.coordinator.setSessionDefaultRoute(dispatch, for: h.model)
        XCTAssertEqual(h.coordinator.existingTabsDifferingFromDefaultCount(in: h.model), 2)

        let applied = await h.coordinator.applySessionDefaultRouteToExistingTabs(in: h.model)
        XCTAssertEqual(applied.updated, 2)
        XCTAssertEqual(applied.skippedFlat, 1)
        XCTAssertTrue(applied.failed.isEmpty)
        XCTAssertEqual(h.coordinator.topicStore.paneRoute(forPane: tabPlain.id)?.chatID, Self.dispatchGroup)
        XCTAssertEqual(h.coordinator.topicStore.paneRoute(forPane: tabOther.id)?.chatID, Self.dispatchGroup)
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: tabFlat.id), "Flat /bind tab must never be overridden")
        XCTAssertEqual(h.coordinator.existingTabsDifferingFromDefaultCount(in: h.model), 0)

        // Priority check: display state reports flatBound over any route, pending for routed tabs without active topic, DM when unrouted.
        XCTAssertEqual(h.coordinator.paneRouteDisplayState(for: tabFlat.id), .flatBound(chatID: "oc_flat_team", chatName: "Flat Team"))
        if case .pending(let r) = h.coordinator.paneRouteDisplayState(for: tabPlain.id) {
            XCTAssertEqual(r.chatID, Self.dispatchGroup)
        } else {
            XCTFail("Expected pending display state for routed shell tab")
        }

        // Clearing default and applying resets the 2 non-flat tabs back to Direct Message while keeping flat-bound intact.
        _ = try h.coordinator.setSessionDefaultRoute(nil, for: h.model)
        let cleared = await h.coordinator.applySessionDefaultRouteToExistingTabs(in: h.model)
        XCTAssertEqual(cleared.updated, 2)
        XCTAssertEqual(cleared.skippedFlat, 1)
        XCTAssertTrue(cleared.failed.isEmpty)
        XCTAssertEqual(h.coordinator.paneRouteDisplayState(for: tabPlain.id), .directMessage)
        XCTAssertEqual(h.coordinator.paneRouteDisplayState(for: tabOther.id), .directMessage)
        XCTAssertEqual(h.coordinator.paneRouteDisplayState(for: tabFlat.id), .flatBound(chatID: "oc_flat_team", chatName: "Flat Team"))
    }

    @MainActor
    func testLocalControlWebShellAndTopicSharingInheritanceRules() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let h = try await makeHarness()
        _ = h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]), label: "seed")
        let window = WorkspaceWindow(model: h.model)
        defer { window.close(); h.model.closeAll() }
        h.model.feishuBridge = h.coordinator

        let dispatch = FeishuDiscoveredChat(id: Self.dispatchGroup, name: "project 讨论", chatMode: "topic")
        _ = try h.coordinator.setSessionDefaultRoute(dispatch, for: h.model)

        let delegate = AppDelegate()
        delegate.windows = [window]
        let router = LocalControlRouter(delegate)
        let sessionID = "session:" + h.model.controlID.uuidString

        // 1. CLI `window new` without flags inherits session default and reports `feishu` in reply.
        let inheritedReply = try router.handle(LocalControlRequest(
            op: "new",
            session: sessionID,
            label: "cli-inherit",
            command: ["/usr/bin/tail", "-f", "/dev/null"]
        ))
        let inheritedBlock = try XCTUnwrap(inheritedReply["block_id"] as? String)
        let inheritedPaneID = try XCTUnwrap(UUID(uuidString: String(inheritedBlock.dropFirst("block:".count))))
        XCTAssertEqual(h.coordinator.topicStore.paneRoute(forPane: inheritedPaneID)?.chatID, Self.dispatchGroup)
        let feishuObj = try XCTUnwrap(inheritedReply["feishu"] as? [String: Any])
        XCTAssertEqual(feishuObj["chat_id"] as? String, Self.dispatchGroup)
        XCTAssertEqual(feishuObj["state"] as? String, "pending")

        // 2. CLI `window new --no-feishu-route` skips session default cleanly.
        let optOutReply = try router.handle(LocalControlRequest(
            op: "new",
            session: sessionID,
            label: "cli-no-route",
            command: ["/usr/bin/tail", "-f", "/dev/null"],
            args: [LocalControlRequest.newNoFeishuRouteArgument: .bool(true)]
        ))
        let optOutBlock = try XCTUnwrap(optOutReply["block_id"] as? String)
        let optOutPaneID = try XCTUnwrap(UUID(uuidString: String(optOutBlock.dropFirst("block:".count))))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: optOutPaneID))
        XCTAssertNil(optOutReply["feishu"])

        // 3. Web Shell `newTab` inherits session default automatically.
        let webNav = WebTerminalWorkspace(models: [h.model])
        let webBody = try JSONSerialization.data(withJSONObject: ["action": "newTab", "session": h.model.controlID.uuidString])
        let webResult = webNav.perform(current: inheritedPaneID, request: webBody)
        let webPaneID = try XCTUnwrap(webResult.openPane, "Expected Web Shell newTab to open a pane")
        XCTAssertEqual(h.coordinator.topicStore.paneRoute(forPane: webPaneID)?.chatID, Self.dispatchGroup)

        // 4. Feishu `/new` & scheduled-task spawner (`spawnPaneInNewTab`) skips session default.
        let spawned = try XCTUnwrap(h.coordinator.topicSharing.spawnPaneInNewTab(in: h.model, cwd: "/tmp", label: "feishu-new", focus: false))
        XCTAssertNil(h.coordinator.topicStore.paneRoute(forPane: spawned.id))
    }
}
