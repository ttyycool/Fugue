import FugueCodingAgents
import FugueControlProtocol
import os
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Flat group chats: each group bound to one terminal tab, while direct messages keep topics.
final class FeishuBridgeFlatGroupTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-flat-tests-" + UUID().uuidString)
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

    private static let group = "oc_team"
    private static let owner = "ou_owner"
    private static let botMention = [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_fugue", name: "Fugue")]

    private struct Harness {
        let messaging: MockFeishuMessaging
        let model: WorkspaceModel
        let coordinator: FeishuBridgeCoordinator
        let delivered: () -> [(paneID: UUID, text: String)]
    }

    @MainActor
    private func makeHarness(
        flat: Bool = true,
        grants: [FeishuCollaboratorGrant] = [],
        mentionFree: Bool = true
    ) async throws -> Harness {
        let messaging = MockFeishuMessaging()
        messaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", avatarURL: nil, chatName: nil, chatMode: "p2p", botOpenID: "ou_bot_fugue")
        messaging.discoveredChatsToReturn = [FeishuDiscoveredChat(id: Self.group, name: "Team")]
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        var delivered: [(paneID: UUID, text: String)] = []
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        coordinator.terminalCaptureProvider = { _ in "⏺ Ready for instructions." }
        coordinator.textDeliveryObserver = { paneID, text, _ in delivered.append((paneID, text)) }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(cwd: cwd, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]), label: label, focus: true)
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_flat",
            appSecret: "sec_flat",
            targetID: Self.owner,
            receiveIDType: .openID,
            ownerOpenID: Self.owner,
            collaboratorGrants: grants,
            groupSessionLayout: flat ? .flat : .topic,
            groupMentionFree: mentionFree
        ))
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
        try await waitForProgram("tail", in: pane)
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        return pane
    }

    /// An idle shell with an empty PATH, so a typed agent launch command cannot run anything.
    @MainActor
    private func shellPane(in model: WorkspaceModel) async throws -> TerminalPane {
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: TerminalLaunchCommand(arguments: ["/usr/bin/env", "-i", "PATH=/var/empty", "/bin/zsh", "-f"])
        ))
        pane.title = "shell"
        try await waitForProgram("zsh", in: pane)
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        return pane
    }

    @MainActor
    private func waitForProgram(_ name: String, in pane: TerminalPane) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            if ProgramIconCatalog.normalized(pane.programName) == name && pane.controlMetrics.pid > 0 { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTFail("Pane never showed \(name) in the foreground (saw \(pane.programName))")
    }

    private var eventCounter = 0

    /// On the main actor: an `async let` initializer runs in a child task off it, where two calls raced
    /// on `eventCounter`, sometimes gave both messages one event ID, and the bridge dropped one as a
    /// duplicate. Tests that send messages concurrently also build them before the `async let`.
    @MainActor
    private func groupMessage(
        _ text: String,
        from sender: String = owner,
        mention: Bool = true,
        mentions: [FeishuMessageMention]? = nil,
        replyingTo cardID: String? = nil
    ) -> FeishuInboundEvent {
        eventCounter += 1
        return .message(FeishuInboundMessage(
            eventID: "e_group_\(eventCounter)",
            messageID: "om_user_\(eventCounter)",
            rootID: cardID,
            parentID: cardID,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: sender,
            text: text,
            mentions: mentions ?? (mention ? Self.botMention : [])
        ))
    }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    // MARK: - Tests

    @MainActor
    func testDirectMessagesKeepTopicsWhenGroupsAreFlat() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        XCTAssertEqual(FeishuBridgePreferences(groupSessionLayout: .flat).sessionLayout(forChatType: "p2p"), .topic)

        let pane = try await agentPane(in: h.model)
        let created = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(created)
        XCTAssertEqual(binding.activeLayout, .topic)
        XCTAssertEqual(h.messaging.postedCards.map(\.receiveID), [Self.owner])
        XCTAssertEqual(h.messaging.repliedCards.map(\.rootID), [binding.rootMessageID], "Desktop sessions still open a DM topic")
    }

    @MainActor
    func testBindingAGroupMovesTheTabIntoItAndSendsEveryMessageVerbatim() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmTopicRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dmTopic = try XCTUnwrap(dmTopicRaw)

        // `/bind` posts a picker listing the tab.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/bind"))
        let picker = try XCTUnwrap(h.messaging.quotedReplies.last)
        XCTAssertTrue(Self.text(picker.data).contains(pane.id.uuidString))
        XCTAssertTrue(h.delivered().isEmpty)

        let response = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_bind_submit",
            openMessageID: picker.id,
            openChatID: Self.group,
            operatorOpenID: Self.owner,
            value: ["op": "group_bind_submit", "chat": Self.group],
            formValue: ["target_pane": pane.id.uuidString]
        )))
        XCTAssertEqual((response?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, Self.group)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatName, "Team")

        // The tab's output now streams into the group as ordinary messages; the DM topic got a note.
        let moved = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
        XCTAssertEqual(moved.chatID(forRoot: moved.rootMessageID), Self.group)
        XCTAssertEqual(moved.activeLayout, .flat)
        let groupRoot = try XCTUnwrap(h.messaging.postedCards.first { $0.id == moved.rootMessageID })
        XCTAssertEqual(groupRoot.receiveID, Self.group)
        XCTAssertTrue(Self.text(groupRoot.data).contains("This group is bound to this terminal tab"))
        XCTAssertTrue(h.messaging.repliedCards.contains { $0.rootID == dmTopic.rootMessageID && Self.text($0.data).contains("Topic Migrated to Group") })

        // Agent commands such as /clear and /new reach the tab as typed; so do quotes of its cards.
        let repliesBefore = h.messaging.repliedCards.count
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear"))
        _ = await h.coordinator.handleInboundEvent(groupMessage("/new"))
        _ = await h.coordinator.handleInboundEvent(groupMessage("run the tests"))
        let cardOfTab = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
        _ = await h.coordinator.handleInboundEvent(groupMessage("and fix lint", mention: false, replyingTo: cardOfTab))
        XCTAssertEqual(h.delivered().map(\.text), ["/clear", "/new", "run the tests", "and fix lint"])
        XCTAssertTrue(h.delivered().allSatisfy { $0.paneID == pane.id })
        XCTAssertEqual(h.messaging.repliedCards.count, repliesBefore, "Nothing in a flat group is a thread reply")
        XCTAssertEqual(h.messaging.postedCards.last?.receiveID, Self.group)

        // Mention-free messages are on by default, so plain messages in a bound group reach the tab too.
        _ = await h.coordinator.handleInboundEvent(groupMessage("lunch?", mention: false))
        XCTAssertEqual(h.delivered().map(\.text).last, "lunch?")
    }

    @MainActor
    func testUnbindReleasesTheGroupAndTheTabSyncsToDirectMessagesAgain() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, Self.group)
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.activeLayout, .flat)

        _ = await h.coordinator.handleInboundEvent(groupMessage("/unbind"))
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))
        XCTAssertNil(h.coordinator.boundTopics[pane.id], "The group stops receiving the tab's output")
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.postedCards.last).data).contains("Group Unbound"))

        // Unbound, the running agent goes back to a DM topic like any desktop session.
        XCTAssertTrue(h.coordinator.syncEngine.mayCreateTopic(for: pane.id))
        let againRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let again = try XCTUnwrap(againRaw)
        XCTAssertEqual(again.activeLayout, .topic)
        XCTAssertEqual(again.chatType, "p2p")

        // An unbound flat group starts a new session from the next message.
        _ = await h.coordinator.handleInboundEvent(groupMessage("hello again"))
        XCTAssertTrue(h.delivered().isEmpty)
        XCTAssertEqual(h.messaging.postedCards.last?.receiveID, Self.group, "The launcher card opens in the group")
    }

    @MainActor
    func testSessionLaunchedFromAnUnboundGroupBecomesItsTab() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        _ = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        _ = await h.coordinator.handleInboundEvent(groupMessage("fix the build"))
        let launcher = try XCTUnwrap(h.messaging.postedCards.last)
        XCTAssertEqual(launcher.receiveID, Self.group)
        XCTAssertTrue(Self.text(launcher.data).contains("fix the build"))

        _ = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_launch",
            openMessageID: launcher.id,
            openChatID: Self.group,
            operatorOpenID: Self.owner,
            value: ["op": "launcher_submit"],
            formValue: ["prompt": "fix the build"]
        )))
        let launchedPane = try XCTUnwrap(h.delivered().last?.paneID)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: launchedPane)?.chatID, Self.group)
        let binding = try XCTUnwrap(h.coordinator.boundTopics[launchedPane])
        XCTAssertEqual(binding.activeLayout, .flat)
        XCTAssertTrue(h.messaging.repliedCards.isEmpty, "The first output card is a group message, not a thread reply")
    }

    @MainActor
    func testExitedAgentRestartsInTheBoundTabWithTheMessageAsItsTask() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        // A tab still labelled after the agent that used to run in it is just a shell now.
        _ = try? shell.setLabel("Codex")
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentCandidatePane(shell))
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentRunningInForeground(shell))
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: shell.id)?.chatID, Self.group)
        XCTAssertNil(h.coordinator.boundTopics[shell.id])
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.postedCards.last).data).contains("No agent is running in this tab"))
        XCTAssertFalse(h.coordinator.syncEngine.mayCreateTopic(for: shell.id), "A bound shell never auto-syncs to the DM")

        _ = await h.coordinator.handleInboundEvent(groupMessage("fix the login page"))
        let launch = try XCTUnwrap(h.delivered().last)
        XCTAssertEqual(launch.paneID, shell.id)
        let agent = FeishuLauncherAgent(rawValue: h.coordinator.preferences.defaultLauncherAgent) ?? .codex
        let extracted = try extractLaunchPromptFile(from: launch.text)
        XCTAssertEqual(launch.text, agent.buildLaunchCommandLine(model: nil, effort: nil, fastMode: false, promptFilePath: extracted.path))
        XCTAssertEqual(extracted.contents, "fix the login page")
        let binding = try XCTUnwrap(h.coordinator.boundTopics[shell.id])
        XCTAssertEqual(binding.chatID(forRoot: binding.rootMessageID), Self.group)
        XCTAssertEqual(binding.activeLayout, .flat)
        XCTAssertNotNil(binding.launchedFromShellAt)

        // While the agent is still starting, a second message is not typed into the shell.
        _ = await h.coordinator.handleInboundEvent(groupMessage("are you there?"))
        XCTAssertEqual(h.delivered().count, 1)
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("still starting"))
    }

    @MainActor
    func testBoundTabRunningAnotherProgramIsNeverTypedInto() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let busy = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        busy.title = "logs"
        try await waitForProgram("tail", in: busy)
        // Still labelled after the agent that ran there before `tail` took over.
        _ = try? busy.setLabel("Codex")
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentCandidatePane(busy))
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentRunningInForeground(busy))
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: busy.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("rm -rf build"))
        XCTAssertTrue(h.delivered().isEmpty)
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("not an agent"))
    }

    @MainActor
    func testGroupMembersReachTheTabOnlyWithAGrant() async throws {
        let grant = FeishuCollaboratorGrant(granteeOpenID: "ou_member", granteeName: "Member", scope: .chat, chatID: Self.group)
        let h = try await makeHarness(grants: [grant])
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("please rerun", from: "ou_member"))
        XCTAssertEqual(h.delivered().map(\.paneID), [pane.id])

        _ = await h.coordinator.handleInboundEvent(groupMessage("rm -rf /", from: "ou_stranger"))
        XCTAssertEqual(h.delivered().count, 1)
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("Read-Only Group"))

        // Mention-free messages reach the tab from granted members only; strangers get no notice either.
        let noticesBefore = h.messaging.quotedReplies.count
        _ = await h.coordinator.handleInboundEvent(groupMessage("brb", from: "ou_member", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("hello all", from: "ou_passerby", mention: false))
        XCTAssertEqual(h.delivered().map(\.text), ["please rerun", "brb"])
        XCTAssertEqual(h.messaging.quotedReplies.count, noticesBefore)
    }

    @MainActor
    func testMovingADirectMessageTopicIntoANewGroupBindsItWhenGroupsAreFlat() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dm = try XCTUnwrap(dmRaw)

        let response = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_share_new",
            openMessageID: "",
            openChatID: "oc_p2p_owner",
            operatorOpenID: Self.owner,
            value: ["op": "share_topic_submit", "block": dm.blockID],
            formValue: ["target_chat_id": FeishuBridgeTopicSharing.newGroupOptionValue]
        )))
        XCTAssertEqual((response?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(h.messaging.createdGroups.map(\.ownerOpenID), [Self.owner])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, "oc_created_1")
        let moved = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
        XCTAssertEqual(moved.chatID(forRoot: moved.rootMessageID), "oc_created_1")
        XCTAssertEqual(moved.activeLayout, .flat)
    }

    @MainActor
    func testMovingATopicIntoAGroupKeepsTopicsWhenFlatChatIsOff() async throws {
        let h = try await makeHarness(flat: false)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dm = try XCTUnwrap(dmRaw)

        _ = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_share_team",
            openMessageID: "",
            openChatID: "oc_p2p_owner",
            operatorOpenID: Self.owner,
            value: ["op": "share_topic_submit", "block": dm.blockID],
            formValue: ["target_chat_id": Self.group]
        )))
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))
        let moved = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
        XCTAssertEqual(moved.chatID(forRoot: moved.rootMessageID), Self.group)
        XCTAssertEqual(moved.activeLayout, .topic)
        XCTAssertFalse(h.coordinator.offersGroupBinding)

        // With flat chat off, group messages keep today's behaviour: a mention opens the launcher.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/bind"))
        XCTAssertTrue(h.delivered().isEmpty)
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))
    }

    @MainActor
    func testGroupBindingFollowsARestoredTabAndIsReleasedWhenTheTabCloses() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let previousRunPaneID = UUID()
        h.coordinator.topicStore.setGroupBinding(chatID: Self.group, chatName: "Team", paneID: previousRunPaneID)
        pane.restoredFromPaneID = previousRunPaneID

        await h.coordinator.syncEngine.reconcileGroupBindings(models: [h.model])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, Self.group)

        // Persisted across a restart of the bridge.
        let reloaded = FeishuTopicStore(defaults: defaults)
        XCTAssertEqual(reloaded.groupBinding(forChat: Self.group)?.paneID, pane.id)

        pane.restoredFromPaneID = nil
        h.coordinator.topicStore.setGroupBinding(chatID: Self.group, chatName: "Team", paneID: UUID())
        await h.coordinator.syncEngine.reconcileGroupBindings(models: [h.model])
        XCTAssertNil(h.coordinator.topicStore.groupBinding(forChat: Self.group))
        let notice = try XCTUnwrap(h.messaging.postedCards.last)
        XCTAssertEqual(notice.receiveID, Self.group)
        XCTAssertTrue(Self.text(notice.data).contains("Terminal Tab Closed"))
    }

    @MainActor
    func testNoticesQuoteTheMessageInFlatGroupsAndStayInThreadsElsewhere() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let groupMessage = FeishuInboundMessage(
            eventID: "e_n1", messageID: "om_n1", rootID: nil, parentID: nil,
            chatID: Self.group, chatType: "group", senderOpenID: Self.owner, text: "x"
        )
        let quoted = await h.coordinator.syncEngine.replyNoticeCard(to: groupMessage, binding: nil, fallbackRootMessageID: "", cardData: Data("{}".utf8))
        XCTAssertEqual(quoted, "om_quote_1")
        XCTAssertEqual(h.messaging.quotedReplies.map(\.quotedMessageID), ["om_n1"])

        let dmMessage = FeishuInboundMessage(
            eventID: "e_n2", messageID: "om_n2", rootID: "om_dm_root", parentID: "om_dm_root",
            chatID: "oc_p2p_owner", chatType: "p2p", senderOpenID: Self.owner, text: "x"
        )
        _ = await h.coordinator.syncEngine.replyNoticeCard(to: dmMessage, binding: nil, fallbackRootMessageID: "", cardData: Data("{}".utf8))
        XCTAssertEqual(h.messaging.repliedCards.map(\.rootID), ["om_dm_root"])
    }

    @MainActor
    func testTwoQuickMessagesToAnExitedAgentLaunchItOnce() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)

        let firstMessage = groupMessage("first task"), secondMessage = groupMessage("second task")
        async let first = h.coordinator.handleInboundEvent(firstMessage)
        async let second = h.coordinator.handleInboundEvent(secondMessage)
        _ = await (first, second)
        XCTAssertEqual(h.delivered().count, 1, "Only one launch command is typed")
        XCTAssertTrue(
            h.messaging.quotedReplies.contains { Self.text($0.data).contains("still starting") },
            "Notices: \(h.messaging.quotedReplies.map { Self.text($0.data).prefix(400) }) program: \(shell.programName)"
        )
    }

    @MainActor
    func testPromptIsNotTypedWhenTheAgentExitedWhileItWaited() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        var binding = FeishuTopicBinding(
            paneID: shell.id, blockID: "block:" + shell.id.uuidString.lowercased(), rootMessageID: "om_root_x",
            streamingMessageID: "om_root_x", workspaceName: "ws", tabTitle: "tab", agentName: "Codex",
            displayPath: "/tmp", activityState: .idle, lastSignature: "", lastUpdatedAt: Date(),
            chatID: Self.group, chatType: "group", hasObservedForegroundAgent: true
        )
        binding.recordRootThread(messageID: "om_root_x", chatID: Self.group, chatType: "group", layout: .flat)

        // Delivery was approved while the agent ran; by the time it types, the shell is back.
        await h.coordinator.topicSharing.deliverPromptToBoundTopic(prompt: "ls", binding: binding, pane: shell, in: h.model)
        XCTAssertTrue(h.delivered().isEmpty)
        let notice = try XCTUnwrap(h.messaging.postedCards.last)
        XCTAssertEqual(notice.receiveID, Self.group)
        XCTAssertTrue(Self.text(notice.data).contains("Message Not Delivered"))
    }

    /// Seen in a real group: something held the tab and never let go, and every message after it
    /// waited forever with no answer at all. A message now waits a bounded time and says so.
    @MainActor
    func testMessageToABusyTabSaysItWasNotDelivered() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        h.coordinator.topicStore.inboundPaneLockTimeout = 0.2
        h.coordinator.topicStore.lockPane(pane.id, holder: "a stuck sync")

        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        XCTAssertTrue(h.delivered().isEmpty)
        let notice = try XCTUnwrap(h.messaging.quotedReplies.last)
        XCTAssertTrue(Self.text(notice.data).contains("still busy"), Self.text(notice.data))

        h.coordinator.topicStore.unlockPane(pane.id)
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        XCTAssertEqual(h.delivered().map(\.text), ["/clear"])
    }

    @MainActor
    func testRestartingTheAgentInABusyTabSaysItWasNotDelivered() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        h.coordinator.topicStore.inboundPaneLockTimeout = 0.2
        h.coordinator.topicStore.lockPane(shell.id, holder: "a stuck sync")
        defer { h.coordinator.topicStore.unlockPane(shell.id) }

        _ = await h.coordinator.handleInboundEvent(groupMessage("run the tests"))
        XCTAssertTrue(h.delivered().isEmpty, "No launch command is typed")
        XCTAssertTrue(
            h.messaging.quotedReplies.contains { Self.text($0.data).contains("still busy") },
            "Notices: \(h.messaging.quotedReplies.map { Self.text($0.data).prefix(300) })"
        )
    }

    /// The first seconds after Fugue relaunches: the restored tab is a shell that has not typed its
    /// agent's resume command yet. A group message must not type the default agent's launch into it.
    @MainActor
    func testMessageToARestoredTabBeforeItsAgentResumesDoesNotLaunchAnother() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        shell.typeAtFirstPrompt("claude --resume s1", fallback: 60)

        _ = await h.coordinator.handleInboundEvent(groupMessage("still there?"))
        XCTAssertTrue(h.delivered().isEmpty, "No launch command is typed")
        XCTAssertTrue(
            h.messaging.quotedReplies.contains { Self.text($0.data).contains("still starting") },
            "Notices: \(h.messaging.quotedReplies.map { Self.text($0.data).prefix(300) })"
        )
    }

    /// Seen after a reboot: the restored tab typed its Claude Code resume before the network was up,
    /// the agent never came back, and the next group message started the default agent (Codex) in a new
    /// conversation. That message now reopens the restored conversation as its next turn.
    @MainActor
    func testRestoredTabWhoseResumeFailedReopensItsConversationWithTheMessage() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        XCTAssertEqual(FeishuLauncherAgent(rawValue: h.coordinator.preferences.defaultLauncherAgent), .codex)
        let shell = try await shellPane(in: h.model)
        let saved = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: "123e4567-e89b-42d3-a456-426614174000", skipPermissions: true)
        shell.restoredFromPaneID = UUID()
        shell.restoredAgentSessionKey = saved.sessionIdentityKey
        shell.restoredAgent = saved
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        let notice = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(notice.contains("reopens its previous \(FeishuLauncherAgent.claude.displayName) conversation"), notice)

        _ = await h.coordinator.handleInboundEvent(groupMessage("pick up where we left off"))
        let launch = try XCTUnwrap(h.delivered().last)
        XCTAssertEqual(launch.paneID, shell.id)
        let extractedResume = try extractLaunchPromptFile(from: launch.text)
        XCTAssertEqual(launch.text, saved.resumeCommand(initialPrompt: nil, promptFilePath: extractedResume.path))
        XCTAssertEqual(extractedResume.contents, "pick up where we left off")
        XCTAssertEqual(h.coordinator.boundTopics[shell.id]?.agentName, FeishuLauncherAgent.claude.displayName)
        XCTAssertNil(shell.restoredAgentSessionKey, "The restored conversation is reopened once")
        XCTAssertEqual(
            h.coordinator.topicSharing.relaunchPlan(for: shell),
            .init(agent: .claude, resumedConversation: nil),
            "Should that resume fail too, the next message starts Claude Code in a new conversation"
        )
    }

    /// `/new` asks for a new conversation: the restored tab's agent starts without reopening the old one.
    @MainActor
    func testSlashCommandToARestoredTabStartsItsAgentInANewConversation() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        let saved = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: "123e4567-e89b-42d3-a456-426614174000")
        shell.restoredAgentSessionKey = saved.sessionIdentityKey
        shell.restoredAgent = saved
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("/new"))
        XCTAssertEqual(h.delivered().last?.text, FeishuLauncherAgent.claude.buildLaunchCommandLine(initialPrompt: ""))
        XCTAssertNil(shell.restoredAgentSessionKey)
    }

    /// A Claude Code conversation started with its own launcher or settings is reopened only by hand
    /// (`manualResume`); its resume command just prints how. A group message used to type that `echo`
    /// as if it started Claude, drop the message and leave the group told the conversation continues.
    /// Now nothing is typed: every such message gets a card naming the session and saying it was not
    /// delivered, the restored record stays for the hand reopen, and only `/new` starts a new one.
    @MainActor
    func testGroupMessageToAConversationReopenedOnlyByHandSaysSoAndLaunchesNothing() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let shell = try await shellPane(in: h.model)
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let saved = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true, manualResume: true)
        shell.restoredFromPaneID = UUID()
        shell.restoredAgentSessionKey = saved.sessionIdentityKey
        shell.restoredAgent = saved
        func allCards() -> [String] {
            h.messaging.postedCards.map { Self.text($0.data) }
                + h.messaging.quotedReplies.map { Self.text($0.data) }
                + h.messaging.repliedCards.map { Self.text($0.data) }
        }

        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        let bound = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertFalse(bound.contains("reopens its previous"), bound)
        XCTAssertTrue(bound.contains("--resume \(id)"), bound)

        let quotedBefore = h.messaging.quotedReplies.count
        _ = await h.coordinator.handleInboundEvent(groupMessage("pick up where we left off"))
        XCTAssertTrue(h.delivered().isEmpty, "Nothing is typed: \(h.delivered().map(\.text))")
        XCTAssertNil(h.coordinator.boundTopics[shell.id], "No topic pretends an agent started")
        let replies = h.messaging.quotedReplies.dropFirst(quotedBefore).map { Self.text($0.data) }
        XCTAssertEqual(replies.count, 1, "\(replies)")
        let card = try XCTUnwrap(replies.first)
        XCTAssertTrue(card.contains("--resume \(id)"), card)
        XCTAssertTrue(card.contains("was not delivered"), card)
        XCTAssertFalse(allCards().contains { $0.contains("reopens its previous") }, "\(allCards())")
        XCTAssertEqual(shell.restoredAgent, saved, "The record stays, to reopen by hand")
        XCTAssertEqual(shell.restoredAgentSessionKey, saved.sessionIdentityKey)
        XCTAssertEqual(h.coordinator.topicSharing.relaunchPlan(for: shell), .init(agent: .claude, resumedConversation: saved))

        // A later message, even a mention-free one right after, is told the same instead of starting
        // a new Claude Code conversation under the default command.
        Localization.shared.set(.simplifiedChinese)
        _ = await h.coordinator.handleInboundEvent(groupMessage("还在吗", mention: false))
        XCTAssertTrue(h.delivered().isEmpty, "\(h.delivered().map(\.text))")
        let again = h.messaging.quotedReplies.dropFirst(quotedBefore).map { Self.text($0.data) }
        XCTAssertEqual(again.count, 2, "\(again)")
        XCTAssertTrue(again[1].contains("--resume \(id)") && again[1].contains("这条消息未送达") && again[1].contains("需手动重开"), again[1])
        XCTAssertEqual(shell.restoredAgent, saved)
        Localization.shared.set(.english)

        // `/new` asks for a new conversation, which starts with the usual launch command.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/new"))
        XCTAssertEqual(h.delivered().map(\.text), [FeishuLauncherAgent.claude.buildLaunchCommandLine(initialPrompt: "")])
        XCTAssertNil(shell.restoredAgentSessionKey)
    }

    /// A tab whose agent exited starts that agent again, not the default one.
    @MainActor
    func testExitedAgentStartsAgainAsTheAgentTheTabHad() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        XCTAssertEqual(FeishuLauncherAgent(rawValue: h.coordinator.preferences.defaultLauncherAgent), .codex)
        let shell = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
        var exited = FeishuTopicBinding(
            paneID: shell.id, blockID: "block:" + shell.id.uuidString.lowercased(), rootMessageID: "om_root_claude",
            streamingMessageID: "om_root_claude", workspaceName: "ws", tabTitle: "tab", agentName: "Claude Code",
            displayPath: "/tmp", activityState: .idle, lastSignature: "", lastUpdatedAt: Date(),
            chatID: Self.group, chatType: "group", hasObservedForegroundAgent: true, agentOwnSetup: false
        )
        exited.recordRootThread(messageID: "om_root_claude", chatID: Self.group, chatType: "group", layout: .flat)
        h.coordinator.topicStore.setBinding(exited, for: shell.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("run the tests again"))
        let launch = try XCTUnwrap(h.delivered().last)
        let extractedAgain = try extractLaunchPromptFile(from: launch.text)
        XCTAssertEqual(launch.text, FeishuLauncherAgent.claude.buildLaunchCommandLine(promptFilePath: extractedAgain.path))
        XCTAssertEqual(extractedAgain.contents, "run the tests again")
        XCTAssertEqual(h.coordinator.boundTopics[shell.id]?.agentName, FeishuLauncherAgent.claude.displayName)
    }

    /// An agent that ran with an account or folder of its own (a company's `CODEX_HOME`), or of
    /// which nobody noted that, is not started again by a message: it would run on the usual
    /// account, with that message. Nothing is typed, and every message is answered with how to go
    /// on. `/new` asks for a new conversation, which the usual command starts, told nothing.
    @MainActor
    func testExitedAgentWithItsOwnAccountIsNotStartedAgainByAMessage() async throws {
        for (agent, key, own, says) in [
            ("Codex", "codex:t-1", true, "resume t-1"), ("Claude Code", "claude:c-1", true, "--resume c-1"),
            ("Codex", nil, true, "Start it in the terminal"), ("Codex", "codex:t-1", nil, "cannot tell which account"),
            ("Claude Code", nil, nil, "cannot tell which account")
        ] as [(String, String?, Bool?, String)] {
            for keptByGroupAlone in [false, true] where own != nil || !keptByGroupAlone {
                let about = "\(agent) \(key ?? "-") own \(String(describing: own)) kept by group \(keptByGroupAlone)"
                let h = try await makeHarness()
                defer { h.model.closeAll() }
                let shell = try await shellPane(in: h.model)
                await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
                let store = h.coordinator.topicStore
                if keptByGroupAlone {
                    store.updateGroupBinding(chatID: Self.group) {
                        $0.lastAgent = agent == "Codex" ? "codex" : "claude"
                        $0.agentOwnSetup = own
                    }
                } else {
                    var exited = FeishuTopicBinding(
                        paneID: shell.id, blockID: "block:" + shell.id.uuidString.lowercased(), rootMessageID: "om_root_own",
                        streamingMessageID: "om_root_own", workspaceName: "ws", tabTitle: "tab", agentName: agent,
                        displayPath: "/tmp", activityState: .idle, lastSignature: "", lastUpdatedAt: Date(),
                        chatID: Self.group, chatType: "group", hasObservedForegroundAgent: true, agentSessionKey: key, agentOwnSetup: own
                    )
                    exited.recordRootThread(messageID: "om_root_own", chatID: Self.group, chatType: "group", layout: .flat)
                    store.setBinding(exited, for: shell.id)
                }
                let before = h.messaging.quotedReplies.count
                for message in ["the secret plan", "/compact the secret plan"] {
                    _ = await h.coordinator.handleInboundEvent(groupMessage(message))
                }
                XCTAssertTrue(h.delivered().isEmpty, "\(about): \(h.delivered().map(\.text))")
                let replies = h.messaging.quotedReplies.dropFirst(before).map { Self.text($0.data) }
                XCTAssertEqual(replies.count, 2, about)
                XCTAssertTrue(replies.allSatisfy { $0.contains("was not delivered") && (keptByGroupAlone || $0.contains(says)) }, "\(about): \(replies)")

                _ = await h.coordinator.handleInboundEvent(groupMessage("/new"))
                let launcher: FeishuLauncherAgent = agent == "Codex" ? .codex : .claude
                XCTAssertEqual(h.delivered().map(\.text), [launcher.buildLaunchCommandLine(initialPrompt: "")], about)
            }
        }
    }

    /// Nobody noted the setup of a remote host's agent: its conversations are not on this disk, which
    /// says nothing of its account, so a message starts it again as before. One that its host knew to
    /// have an account of its own stays for the user to reopen.
    @MainActor
    func testARemoteHostsAgentIsNotJudgedByThisMacsFolders() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        for (remote, own, byHand) in [(true, nil, false), (true, true, true), (false, nil, true)] as [(Bool, Bool?, Bool)] {
            let client = remote ? FugueServerClient(remoteHostID: UUID(), remoteHostName: "Linux") : FugueServerClient(stateDirectory: URL(fileURLWithPath: "/tmp/fugue-no-server"))
            let block = ServerBlockSnapshotDTO(
                block_id: "block:\(UUID().uuidString)", window_id: "window:w", session_id: "session:s", title: "zsh", label: nil,
                program_name: "zsh", cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 100, foreground_group: 100,
                starting: false, exited: nil, output_seq: 0, statuses: [:]
            )
            let pane = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
            h.coordinator.topicStore.setBinding(FeishuTopicBinding(
                paneID: pane.id, blockID: block.block_id, rootMessageID: "om_root_remote", streamingMessageID: "om_root_remote",
                workspaceName: "ws", tabTitle: "tab", agentName: "Codex", displayPath: "/tmp", activityState: .idle, lastSignature: "",
                lastUpdatedAt: Date(), chatID: Self.group, chatType: "group", hasObservedForegroundAgent: true,
                agentSessionKey: "codex:t-1", agentOwnSetup: own
            ), for: pane.id)
            let judged = h.coordinator.topicSharing.reopenedByHand(in: pane, plan: h.coordinator.topicSharing.resolvedRelaunchPlan(for: pane))
            XCTAssertEqual(judged != nil, byHand, "remote \(remote) own \(String(describing: own))")
        }
    }

    /// While an agent runs, its topic and its group note whether it has a folder of its own, from
    /// its process. (Not a program of macOS's own, whose environment is withheld: Xcode's Python.)
    @MainActor
    func testARunningAgentsOwnFolderIsNotedOnItsTopicAndGroup() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("needs /usr/bin/python3") }
        for own in [true, false] {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let variables = own ? ["CODEX_HOME=/tmp/fugue-own-folder"] : ["-u", "CODEX_HOME"]
            let pane = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(
                arguments: ["/usr/bin/env"] + variables + ["/usr/bin/python3", "-c", "import time; time.sleep(60)"]
            )))
            pane.title = "Codex"
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date())
            for _ in 0..<100 where !pane.programName.lowercased().contains("python") { try await Task.sleep(nanoseconds: 50_000_000) }
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            for _ in 0..<60 where h.coordinator.topicStore.groupBinding(forPane: pane.id)?.agentOwnSetup == nil {
                _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(h.coordinator.topicStore.groupBinding(forPane: pane.id)?.agentOwnSetup, own)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentOwnSetup, own)
        }
    }

    /// An agent wrapper such as `claude-vps` runs as a `bash` script while it waits for its network,
    /// before it starts the agent; text typed then would reach the agent as its first input. A script
    /// under a shell's name is never typed into: soon after a launch it is the agent starting, later busy.
    @MainActor
    func testShellScriptInTheBoundTabIsNeverTypedInto() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-flat-wrapper-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("agent-wrapper")
        try "#!/bin/bash\nwhile :; do sleep 1; done\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let wrapper = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: [script.path])))
        wrapper.title = "wrapper"
        try await waitForProgram("bash", in: wrapper)
        XCTAssertFalse(wrapper.isForegroundInteractiveShell(live: true))
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: wrapper.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("hello?"))
        XCTAssertTrue(h.delivered().isEmpty, "No launch command is typed")
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("not an agent"))

        // Half a minute after Fugue typed a launch: past the shell's grace window, still in the wrapper's.
        let launching = FeishuTopicBinding(
            paneID: wrapper.id, blockID: "block:" + wrapper.id.uuidString.lowercased(), rootMessageID: "om_root_launch",
            streamingMessageID: "om_root_launch", workspaceName: "ws", tabTitle: "tab", agentName: "Claude Code",
            displayPath: "/tmp", activityState: .working, lastSignature: "", lastUpdatedAt: Date(),
            chatID: Self.group, chatType: "group", launchedFromShellAt: Date().addingTimeInterval(-30)
        )
        h.coordinator.topicStore.setBinding(launching, for: wrapper.id)
        XCTAssertEqual(h.coordinator.topicSharing.relaunchBlocker(for: wrapper), .starting)
    }

    @MainActor
    func testPaneWaitsGiveUpOrStopWhenCancelledAndNameTheHolder() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let store = h.coordinator.topicStore
        let pane = UUID()
        store.lockPane(pane, holder: "a stuck sync")
        XCTAssertTrue(store.describePaneLockHolder(pane).contains("a stuck sync"))

        let gaveUp = await store.waitForPaneIdleAndLock(pane, holder: "a message", timeout: 0.1)
        XCTAssertFalse(gaveUp)
        XCTAssertTrue(store.describePaneLockHolder(pane).contains("a stuck sync"), "The holder keeps the pane")

        // The quit cancels its finalizer at the deadline; the wait must end, not spin.
        let waiter = Task { @MainActor in await store.waitForPaneIdleAndLock(pane, holder: "quit") }
        try await Task.sleep(nanoseconds: 50_000_000)
        waiter.cancel()
        let cancelledWaitTookIt = await waiter.value
        XCTAssertFalse(cancelledWaitTookIt)

        store.unlockPane(pane)
        let took = await store.waitForPaneIdleAndLock(pane, holder: "a message", timeout: 0.1)
        XCTAssertTrue(took)
        XCTAssertTrue(store.describePaneLockHolder(pane).contains("a message"))
        store.unlockPane(pane)
    }

    @MainActor
    func testBindingRepublishesAThreadedGroupTopicAsFlat() async throws {
        let h = try await makeHarness(flat: false)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dm = try XCTUnwrap(dmRaw)
        _ = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_share_threaded", openMessageID: "", openChatID: "oc_p2p_owner", operatorOpenID: Self.owner,
            value: ["op": "share_topic_submit", "block": dm.blockID], formValue: ["target_chat_id": Self.group]
        )))
        let threaded = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
        XCTAssertEqual(threaded.activeLayout, .topic)

        h.coordinator.updatePreferences { $0.groupSessionLayout = .flat }
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let flat = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
        XCTAssertNotEqual(flat.rootMessageID, threaded.rootMessageID, "A fresh flat root replaces the threaded one")
        XCTAssertEqual(flat.chatID(forRoot: flat.rootMessageID), Self.group)
        XCTAssertEqual(flat.activeLayout, .flat)
    }

    @MainActor
    func testRevivedBindingsResumeOnlyWhereTheyBelong() {
        var binding = FeishuTopicBinding(
            paneID: UUID(), blockID: "block:x", rootMessageID: "om_group_flat", streamingMessageID: "om_group_flat",
            workspaceName: "ws", tabTitle: "tab", agentName: "Codex", displayPath: "/tmp",
            activityState: .idle, lastSignature: "", lastUpdatedAt: Date()
        )
        binding.recordRootThread(messageID: "om_dm", chatID: nil, chatType: "p2p", layout: .topic)
        binding.recordRootThread(messageID: "om_group_flat", chatID: "oc_g", chatType: "group", layout: .flat)
        binding.recordRootThread(messageID: "om_other_topic", chatID: "oc_other", chatType: "group", layout: .topic)
        let group = FeishuGroupBinding(chatID: "oc_g", chatName: "G", paneID: binding.paneID, boundAt: Date())

        var stillBound = binding
        XCTAssertTrue(FeishuBridgeSyncEngine.pointRevivedBinding(&stillBound, atGroup: group, groupLayout: .flat))
        XCTAssertEqual(stillBound.rootMessageID, "om_group_flat")

        // No longer bound: it must not resume into the flat group, and returns to a topic root.
        var released = binding
        XCTAssertTrue(FeishuBridgeSyncEngine.pointRevivedBinding(&released, atGroup: nil, groupLayout: .flat))
        XCTAssertEqual(released.activeLayout, .topic)
        XCTAssertNotEqual(released.rootMessageID, "om_group_flat")

        // Bound to a group where it only ever had a threaded root: publish a fresh flat root.
        var threadedOnly = binding
        let otherGroup = FeishuGroupBinding(chatID: "oc_other", chatName: "O", paneID: binding.paneID, boundAt: Date())
        XCTAssertFalse(FeishuBridgeSyncEngine.pointRevivedBinding(&threadedOnly, atGroup: otherGroup, groupLayout: .flat))
    }

    @MainActor
    func testSessionGrantsDoNotFollowATabIntoAnotherGroup() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let paneID = UUID()
        let binding = FeishuTopicBinding(
            paneID: paneID, blockID: "block:x", rootMessageID: "om_b_root", streamingMessageID: "om_b_root",
            workspaceName: "ws", tabTitle: "tab", agentName: "Codex", displayPath: "/tmp",
            activityState: .idle, lastSignature: "", lastUpdatedAt: Date(), chatID: "oc_b", chatType: "group"
        )
        let grant = FeishuCollaboratorGrant(granteeOpenID: "*", granteeName: "Group A", scope: .topic, chatID: "oc_a", paneID: paneID)
        let prefs = FeishuBridgePreferences(enabled: true, collaboratorGrants: [grant])
        let match: (String) -> FeishuCollaboratorGrant? = { chat in
            h.coordinator.authPolicy.matchingCollaboratorGrant(
                openID: "ou_member", chatID: chat, binding: binding, preferences: prefs, updatePreferences: { _ in }
            )
        }
        XCTAssertNotNil(match("oc_a"))
        XCTAssertNil(match("oc_b"))
    }

    @MainActor
    func testMessageBeforeTheFirstTickFindsTheRestoredTab() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let previousRunPaneID = UUID()
        h.coordinator.topicStore.setGroupBinding(chatID: Self.group, chatName: "Team", paneID: previousRunPaneID)
        pane.restoredFromPaneID = previousRunPaneID

        _ = await h.coordinator.handleInboundEvent(groupMessage("still there?"))
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatID, Self.group)
        XCTAssertEqual(h.delivered().map(\.paneID), [pane.id])
    }

    func testPreferencesKeepGroupLayoutAndIgnoreTheRetiredDirectMessageKey() throws {
        let stored = Data(#"{"format":"fugue-feishu-bridge-v1","appID":"cli_x","p2pSessionLayout":"flat","groupSessionLayout":"flat"}"#.utf8)
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: stored)
        XCTAssertEqual(decoded.appID, "cli_x")
        XCTAssertTrue(decoded.isGroupFlatChatEnabled)
        XCTAssertEqual(decoded.sessionLayout(forChatType: "p2p"), .topic)

        let unknown = Data(#"{"format":"fugue-feishu-bridge-v1","groupSessionLayout":"from-the-future"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(FeishuBridgePreferences.self, from: unknown).isGroupFlatChatEnabled)
    }

    func testBindCommandParsing() {
        XCTAssertEqual(FeishuSlashCommand.parseBindQuery("/bind"), "")
        XCTAssertEqual(FeishuSlashCommand.parseBindQuery(" /BIND  api server "), "api server")
        XCTAssertNil(FeishuSlashCommand.parseBindQuery("/binder"))
        XCTAssertTrue(FeishuSlashCommand.isUnbindCommand(" /unbind "))
        XCTAssertFalse(FeishuSlashCommand.isUnbindCommand("/unbind now"))
        XCTAssertEqual(FeishuSlashCommand.extractLauncherPrompt(from: "/new fix the build"), "fix the build")
    }

    // MARK: - Mention-free messages and the primary bot

    private static let fugueBot = FeishuChatBot(openID: "ou_bot_fugue", name: "Fugue")
    private static let helperBot = FeishuChatBot(openID: "ou_bot_helper", name: "Helper")

    func testMentionRulesStepAsideForOtherBots() {
        func takes(
            mentionFree: Bool = true,
            mentions: [FeishuMessageMention] = [],
            bots: [FeishuChatBot]?,
            override: Bool? = nil
        ) -> Bool {
            FeishuGroupMentionRules.takesUnmentionedMessage(
                mentionFree: mentionFree, mentions: mentions, otherBots: bots, primaryOverride: override
            )
        }
        let helper = Self.helperBot
        XCTAssertTrue(takes(bots: []), "Alone in the group")
        XCTAssertTrue(takes(bots: nil), "A bot list Feishu won't give counts as alone")
        XCTAssertFalse(takes(mentionFree: false, bots: []))
        XCTAssertFalse(takes(bots: [helper]), "With other bots and no /primary choice it waits for an @mention")
        XCTAssertFalse(FeishuFixedBehavior.actsAsPrimaryWithoutAGroupChoice, "the former setting's default, requireMention")
        XCTAssertTrue(takes(bots: [helper], override: true), "/primary")
        XCTAssertFalse(takes(bots: [helper], override: false), "/primary off")
        let namesHelper = [FeishuMessageMention(key: "@_user_2", openID: "ou_bot_helper", name: "Helper")]
        XCTAssertFalse(takes(mentions: namesHelper, bots: [helper], override: true), "A message for another bot stays with it")
        let helperByName = [FeishuMessageMention(key: "@_user_2", openID: "", name: "helper")]
        XCTAssertFalse(takes(mentions: helperByName, bots: [helper], override: true))
        let person = [FeishuMessageMention(key: "@_user_2", openID: "ou_alice", name: "Alice")]
        XCTAssertTrue(takes(mentions: person, bots: [helper], override: true), "Mentioning a person doesn't matter")
    }

    func testPrimaryCommandParsing() {
        XCTAssertEqual(FeishuSlashCommand.parsePrimaryBotCommand("/primary"), .makePrimary)
        XCTAssertEqual(FeishuSlashCommand.parsePrimaryBotCommand(" /PRIMARY on "), .makePrimary)
        XCTAssertEqual(FeishuSlashCommand.parsePrimaryBotCommand("/primary off"), .yield)
        XCTAssertEqual(FeishuSlashCommand.parsePrimaryBotCommand("/primary auto"), .followGlobal)
        XCTAssertEqual(FeishuSlashCommand.parsePrimaryBotCommand("/primary maybe"), .usage)
        XCTAssertNil(FeishuSlashCommand.parsePrimaryBotCommand("/primaryschool"))
        XCTAssertNil(FeishuSlashCommand.parsePrimaryBotCommand("make /primary"))
    }

    @MainActor
    func testTopicRepliesInGroupsNeedAMentionOnlyWhenMentionFreeIsOff() async throws {
        let h = try await makeHarness(flat: false)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        let dmRaw = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let dm = try XCTUnwrap(dmRaw)
        _ = await h.coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "e_share_team",
            openMessageID: "",
            openChatID: "oc_p2p_owner",
            operatorOpenID: Self.owner,
            value: ["op": "share_topic_submit", "block": dm.blockID],
            formValue: ["target_chat_id": Self.group]
        )))
        let groupRoot = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.rootMessageID)
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.chatID(forRoot: groupRoot), Self.group)

        _ = await h.coordinator.handleInboundEvent(groupMessage("keep going", mention: false, replyingTo: groupRoot))
        XCTAssertEqual(h.delivered().map(\.text), ["keep going"])

        h.coordinator.updatePreferences { $0.groupMentionFree = false }
        _ = await h.coordinator.handleInboundEvent(groupMessage("are you there", mention: false, replyingTo: groupRoot))
        XCTAssertEqual(h.delivered().count, 1)
        _ = await h.coordinator.handleInboundEvent(groupMessage("now with a mention", replyingTo: groupRoot))
        XCTAssertEqual(h.delivered().map(\.text), ["keep going", "now with a mention"])
    }

    @MainActor
    func testFlatGroupsNeedAMentionWhenMentionFreeIsOff() async throws {
        let grant = FeishuCollaboratorGrant(granteeOpenID: "ou_member", granteeName: "Member", scope: .chat, chatID: Self.group)
        let h = try await makeHarness(grants: [grant], mentionFree: false)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("lunch?", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("brb", from: "ou_member", mention: false))
        XCTAssertTrue(h.delivered().isEmpty)
        let cardOfTab = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
        _ = await h.coordinator.handleInboundEvent(groupMessage("and fix lint", mention: false, replyingTo: cardOfTab))
        _ = await h.coordinator.handleInboundEvent(groupMessage("run the tests"))
        XCTAssertEqual(h.delivered().map(\.text), ["and fix lint", "run the tests"], "Quoting the tab's card or an @mention still works")
    }

    @MainActor
    func testOtherBotsMakeTheBotWaitUnlessItIsThePrimaryBot() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot, Self.helperBot]
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("status?", mention: false))
        XCTAssertTrue(h.delivered().isEmpty, "Another bot is here, so a plain message waits for an @mention")
        _ = await h.coordinator.handleInboundEvent(groupMessage("status, Fugue"))
        XCTAssertEqual(h.delivered().map(\.text), ["status, Fugue"])

        // A `/primary` without an @mention may be meant for the other bot.
        let noticesBefore = h.messaging.quotedReplies.count
        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary", mention: false))
        XCTAssertEqual(h.messaging.quotedReplies.count, noticesBefore)
        XCTAssertNil(h.coordinator.topicStore.primaryBotOverride(forChat: Self.group))

        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary"))
        XCTAssertEqual(h.coordinator.topicStore.primaryBotOverride(forChat: Self.group), true)
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("Primary Bot"))
        _ = await h.coordinator.handleInboundEvent(groupMessage("run the tests", mention: false))
        XCTAssertEqual(h.delivered().map(\.text).last, "run the tests")

        // A message for the other bot stays with it, even for the primary bot.
        let forHelper = [FeishuMessageMention(key: "@_user_2", openID: "ou_bot_helper", name: "Helper")]
        _ = await h.coordinator.handleInboundEvent(groupMessage("summarize this", mentions: forHelper))
        XCTAssertEqual(h.delivered().count, 2)

        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary off", mention: false))
        XCTAssertEqual(h.coordinator.topicStore.primaryBotOverride(forChat: Self.group), false)
        _ = await h.coordinator.handleInboundEvent(groupMessage("ping", mention: false))
        XCTAssertEqual(h.delivered().count, 2, "/primary off: the bot waits for an @mention")

        // `/primary auto` drops the group's choice. The global behaviour is fixed (it was the
        // setting "When a group has other bots", default "Wait for an @mention"): the bot waits.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary auto"))
        XCTAssertNil(h.coordinator.topicStore.primaryBotOverride(forChat: Self.group))
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("only takes messages that @mention it when other bots are here"))
        _ = await h.coordinator.handleInboundEvent(groupMessage("ping again", mention: false))
        XCTAssertEqual(h.delivered().count, 2, "No group choice: a plain message waits for an @mention")
        _ = await h.coordinator.handleInboundEvent(groupMessage("ping again, Fugue"))
        XCTAssertEqual(h.delivered().map(\.text).last, "ping again, Fugue")
        XCTAssertEqual(h.messaging.chatBotLookups, 1, "The group's bot list is cached")
        XCTAssertFalse(h.delivered().contains { $0.text.hasPrefix("/primary") }, "/primary never reaches the agent")
    }

    @MainActor
    func testSingleBotGroupStaysMentionFreeWhenBotIdentityIsUnknown() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.botOpenID = nil
        h.coordinator.botDisplayName = nil
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot]
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("run tests", mention: false))
        XCTAssertEqual(h.delivered().map(\.text), ["run tests"], "single-bot group stays mention-free even before bot identity loads")
    }

    @MainActor
    func testMentionRequiredNoticeStaysSilentWhenMentionFreeOffAndNotifiesOncePerBindingInMultiBotGroup() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot, Self.helperBot]
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        // 1. Mention-free turned off by user -> stay completely silent (0 Mention Required cards).
        h.coordinator.updatePreferences { $0.groupMentionFree = false }
        h.messaging.quotedReplies.removeAll()
        _ = await h.coordinator.handleInboundEvent(groupMessage("plain while off", mention: false))
        XCTAssertTrue(h.delivered().isEmpty)
        XCTAssertTrue(h.messaging.quotedReplies.isEmpty, "mention-free disabled must not post Mention Required")

        // 2. Multi-bot group with mention-free enabled -> notify at most once per binding.
        h.coordinator.updatePreferences { $0.groupMentionFree = true }
        h.messaging.quotedReplies.removeAll()
        _ = await h.coordinator.handleInboundEvent(groupMessage("first plain", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("second plain", mention: false))
        let countOnce = h.messaging.quotedReplies.filter { Self.text($0.data).contains("Mention Required") }.count
        XCTAssertEqual(countOnce, 1, "multi-bot group must notify at most once for the same binding")

        // 3. Rebinding resets the one-time notice for the new binding.
        await h.coordinator.unbindGroupFromTabMenu(chatID: Self.group)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        h.messaging.quotedReplies.removeAll()
        _ = await h.coordinator.handleInboundEvent(groupMessage("first after rebind", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("second after rebind", mention: false))
        let countAfterRebind = h.messaging.quotedReplies.filter { Self.text($0.data).contains("Mention Required") }.count
        XCTAssertEqual(countAfterRebind, 1, "rebind allows one fresh Mention Required notice")

        // 4. Bot roster change resets the one-time notice.
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot, Self.helperBot, FeishuChatBot(openID: "ou_ci_bot", name: "CI")]
        h.coordinator.syncEngine.groupBotRoster.reset()
        h.messaging.quotedReplies.removeAll()
        _ = await h.coordinator.handleInboundEvent(groupMessage("after roster change", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("second after roster change", mention: false))
        let countAfterRoster = h.messaging.quotedReplies.filter { Self.text($0.data).contains("Mention Required") }.count
        XCTAssertEqual(countAfterRoster, 1, "bot roster change allows one fresh Mention Required notice")
    }

    @MainActor
    func testGroupCardsSayWhenMembersMustMentionTheBot() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let engine = h.coordinator.syncEngine
        h.coordinator.hasGroupAllMessageScope = true
        let alone = await engine.groupRequiresBotMention(isGroup: true, chatID: "oc_alone")
        XCTAssertFalse(alone)
        let direct = await engine.groupRequiresBotMention(isGroup: false, chatID: Self.group)
        XCTAssertFalse(direct)

        // A card for a group with other bots looks them up first instead of trusting an empty cache.
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot, Self.helperBot]
        let crowded = await engine.groupRequiresBotMention(isGroup: true, chatID: Self.group)
        XCTAssertTrue(crowded)
        h.coordinator.topicStore.setPrimaryBotOverride(true, forChat: Self.group)
        let primary = await engine.groupRequiresBotMention(isGroup: true, chatID: Self.group)
        XCTAssertFalse(primary)
        h.coordinator.updatePreferences { $0.groupMentionFree = false }
        let mentionFreeOff = await engine.groupRequiresBotMention(isGroup: true, chatID: Self.group)
        XCTAssertTrue(mentionFreeOff)
        XCTAssertFalse(engine.groupMentionScopeMissing)

        let hint = Self.text(try FeishuStreamingCardBuilder.buildTopicRootCardData(
            agentName: "Codex", tabTitle: "Codex", workspaceName: "api", displayPath: "/tmp", activityState: .idle,
            requiresGroupBotMention: true, botMentionName: "Fugue", mentionScopeMissing: false
        ))
        XCTAssertTrue(hint.contains("In group threads, reply with @Fugue to send prompts."))
        XCTAssertFalse(hint.contains("im:message.group_msg"), "The scope is there; it is a setting that asks for the mention")
    }

    @MainActor
    func testConcurrentMessagesShareOneBotLookupWithoutCountingThisBot() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        // Feishu lists this bot too; it is the only bot here.
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot]
        h.messaging.chatBotsDelayNanoseconds = 150_000_000
        let lookupsBefore = h.messaging.chatBotLookups

        let firstMessage = groupMessage("first", mention: false), secondMessage = groupMessage("second", mention: false)
        async let first = h.coordinator.handleInboundEvent(firstMessage)
        async let second = h.coordinator.handleInboundEvent(secondMessage)
        _ = await (first, second)
        XCTAssertEqual(Set(h.delivered().map(\.text)), ["first", "second"])
        XCTAssertEqual(h.messaging.chatBotLookups - lookupsBefore, 1)
    }

    @MainActor
    func testReplyingToTheTabWhileNamingAnotherBotLeavesTheMessageToThatBot() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatBotsByChat[Self.group] = [Self.fugueBot, Self.helperBot]
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let cardOfTab = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)

        let forHelper = [FeishuMessageMention(key: "@_user_2", openID: "ou_bot_helper", name: "Helper")]
        _ = await h.coordinator.handleInboundEvent(groupMessage("translate this", mentions: forHelper, replyingTo: cardOfTab))
        XCTAssertTrue(h.delivered().isEmpty)
        _ = await h.coordinator.handleInboundEvent(groupMessage("rerun it", mention: false, replyingTo: cardOfTab))
        XCTAssertEqual(h.delivered().map(\.text), ["rerun it"], "Quoting the tab's card still addresses it")
    }

    @MainActor
    func testMentionFreeMessagesToATabWithoutAnAgentStayQuiet() async throws {
        let grant = FeishuCollaboratorGrant(granteeOpenID: "ou_member", granteeName: "Member", scope: .chat, chatID: Self.group)
        let h = try await makeHarness(grants: [grant])
        defer { h.model.closeAll() }
        let busy = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        busy.title = "logs"
        try await waitForProgram("tail", in: busy)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: busy.id)
        func notices(_ text: String) -> Int {
            h.messaging.quotedReplies.filter { Self.text($0.data).contains(text) }.count
        }

        _ = await h.coordinator.handleInboundEvent(groupMessage("one", mention: false))
        _ = await h.coordinator.handleInboundEvent(groupMessage("two", mention: false))
        XCTAssertEqual(notices("not an agent"), 1, "The owner hears once, not for every line")
        _ = await h.coordinator.handleInboundEvent(groupMessage("three"))
        XCTAssertEqual(notices("not an agent"), 2, "An @mention always gets an answer")

        _ = await h.coordinator.handleInboundEvent(groupMessage("hi", from: "ou_member", mention: false))
        XCTAssertEqual(notices("Only the owner can start one"), 0)
        _ = await h.coordinator.handleInboundEvent(groupMessage("hi bot", from: "ou_member"))
        XCTAssertEqual(notices("Only the owner can start one"), 1)
        XCTAssertTrue(h.delivered().isEmpty)
    }

    @MainActor
    func testPrimaryCommandNeverReachesTheAgent() async throws {
        let grant = FeishuCollaboratorGrant(granteeOpenID: "ou_member", granteeName: "Member", scope: .chat, chatID: Self.group)
        let h = try await makeHarness(grants: [grant])
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary", from: "ou_member"))
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("Only the owner of this bot"))
        _ = await h.coordinator.handleInboundEvent(groupMessage("/primary off", from: "ou_member", mention: false))
        XCTAssertNil(h.coordinator.topicStore.primaryBotOverride(forChat: Self.group))

        eventCounter += 1
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_dm_\(eventCounter)", messageID: "om_dm_\(eventCounter)", rootID: nil, parentID: nil,
            chatID: "oc_p2p_owner", chatType: "p2p", senderOpenID: Self.owner, text: "/primary"
        )))
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.quotedReplies.last).data).contains("Send /primary in a group chat"))
        XCTAssertTrue(h.delivered().isEmpty)
    }
    /// Flat groups are always renamed after their session and the multi-bot rule is fixed: the
    /// switches an earlier build stored for them (`autoRenameFlatGroups`, `multiBotPolicy`) are
    /// read past, whatever they hold, and are gone at the next save.
    func testPreferencesDefaultToMentionFreeAndFlatGroupsAreAlwaysRenamed() throws {
        let prefs = FeishuBridgePreferences()
        XCTAssertTrue(prefs.groupMentionFree)
        XCTAssertFalse(prefs.isFlatGroupAutoRenameActive, "Renaming only applies to flat groups")

        let old = Data(#"{"format":"fugue-feishu-bridge-v1","groupSessionLayout":"flat","autoRenameFlatGroups":false,"multiBotPolicy":"actAsPrimary"}"#.utf8)
        let decodedOld = try JSONDecoder().decode(FeishuBridgePreferences.self, from: old)
        XCTAssertTrue(decodedOld.groupMentionFree)
        XCTAssertTrue(decodedOld.isFlatGroupAutoRenameActive, "A flat group is renamed even where the old switch was off")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decodedOld)) as? [String: Any])
        XCTAssertEqual(saved["groupSessionLayout"] as? String, "flat")
        for key in FeishuBridgePreferences.retiredKeys {
            XCTAssertNil(saved[key], "\(key) is not saved again")
        }

        let odd = Data(#"{"format":"fugue-feishu-bridge-v1","multiBotPolicy":"from-the-future","autoRenameFlatGroups":"yes","groupMentionFree":false}"#.utf8)
        let decodedOdd = try JSONDecoder().decode(FeishuBridgePreferences.self, from: odd)
        XCTAssertFalse(decodedOdd.groupMentionFree, "A retired key of another shape does not cost the other settings")
        XCTAssertFalse(decodedOdd.isFlatGroupAutoRenameActive, "Renaming only applies to flat groups")

        var custom = FeishuBridgePreferences(groupSessionLayout: .flat)
        custom.groupMentionFree = false
        let roundTripped = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(roundTripped, custom)
        XCTAssertTrue(roundTripped.isFlatGroupAutoRenameActive)
    }

    // MARK: - Flat group names follow the session

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 2) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// One auto-rename pass, as the sync tick runs it, waiting for any rename it starts.
    @MainActor
    private func renamePass(_ h: Harness, at now: Date = Date()) async throws {
        h.coordinator.syncEngine.scheduleFlatGroupAutoRenames(now: now)
        try await waitUntil { h.coordinator.syncEngine.groupRenamesInFlight.isEmpty }
    }

    /// Renames the tab's session the way `fugue session rename` does and lets the bridge see it.
    @MainActor
    private func renameSession(_ name: String, pane: TerminalPane, _ h: Harness) async throws {
        _ = try h.model.setWorkspaceName(name)
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
    }

    @MainActor
    func testFlatGroupFollowsItsSessionNameUntilAMemberRenamesIt() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatNamesByChat[Self.group] = "Team"
        let pane = try await agentPane(in: h.model)
        try await renameSession("tmp", pane: pane, h)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let t0 = Date()
        let settled = FeishuBridgeSyncEngine.groupNameStableFor + 1

        // The first look only remembers both names.
        try await renamePass(h, at: t0)
        let first = try XCTUnwrap(h.coordinator.groupBinding(forPane: pane.id))
        XCTAssertEqual(first.observedSessionName, "tmp")
        XCTAssertEqual(first.expectedChatName, "Team")
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)

        // The agent names its session after the first request: once the name holds, the group takes it.
        try await renameSession("Fix login bug", pane: pane, h)
        try await renamePass(h, at: t0)
        XCTAssertTrue(h.messaging.renamedChats.isEmpty, "A new name must hold before the group takes it")
        try await renamePass(h, at: t0.addingTimeInterval(settled))
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["Fix login bug"])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatName, "Fix login bug")

        // A name that passes quickly never reaches the group.
        try await renameSession("Claude Code starting", pane: pane, h)
        try await renamePass(h, at: t0.addingTimeInterval(12))
        try await renameSession("Fix login and signup bugs", pane: pane, h)
        try await renamePass(h, at: t0.addingTimeInterval(14))
        // Settled, but still inside the cooldown that started with the last rename.
        try await renamePass(h, at: t0.addingTimeInterval(14 + settled))
        XCTAssertEqual(h.messaging.renamedChats.count, 1)
        try await renamePass(h, at: Date().addingTimeInterval(FeishuBridgeSyncEngine.groupRenameCooldown + 1))
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["Fix login bug", "Fix login and signup bugs"])

        // Someone renames the group in Feishu: their name stays from then on.
        h.messaging.chatNamesByChat[Self.group] = "Login war room"
        try await renameSession("Ship the fix", pane: pane, h)
        try await renamePass(h, at: t0.addingTimeInterval(200))
        try await renamePass(h, at: t0.addingTimeInterval(200 + settled))
        try await renameSession("Ship it again", pane: pane, h)
        try await renamePass(h, at: t0.addingTimeInterval(300))
        try await renamePass(h, at: t0.addingTimeInterval(300 + settled))
        XCTAssertEqual(h.messaging.renamedChats.count, 2)
        XCTAssertEqual(h.messaging.chatNamesByChat[Self.group], "Login war room")
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.autoRenameStopped, true)
    }
    func testOnlyPermissionErrorsStopGroupRenaming() {
        XCTAssertTrue(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.apiError(99991672, "scope missing")))
        XCTAssertTrue(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.apiError(232016, "not owner or admin")))
        XCTAssertTrue(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.httpFailure(403, "")))
        XCTAssertFalse(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.apiError(232099, "something else in the chat range")))
        XCTAssertFalse(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.apiError(1, "no permission wording alone")))
        XCTAssertFalse(FeishuBridgeSyncEngine.isPermanentGroupRenameFailure(FeishuBridgeError.notConfigured))
    }

    @MainActor
    func testGroupRenameRetriesPassingFailuresAndStopsWithoutPermission() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatNamesByChat[Self.group] = "Team"
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let t0 = Date()
        let settled = FeishuBridgeSyncEngine.groupNameStableFor + 1
        try await renamePass(h, at: t0)

        h.messaging.renameChatError = FeishuBridgeError.apiError(500, "internal error")
        try await renameSession("Fix login bug", pane: pane, h)
        try await renamePass(h, at: t0)
        try await renamePass(h, at: t0.addingTimeInterval(settled))
        XCTAssertEqual(h.messaging.renameAttempts, 1)
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id)?.autoRenameStopped, "A passing failure is retried")

        h.messaging.renameChatError = FeishuBridgeError.apiError(232016, "operator is not the group owner or admin")
        try await renamePass(h, at: Date().addingTimeInterval(FeishuBridgeSyncEngine.groupRenameRetryDelay + settled))
        XCTAssertEqual(h.messaging.renameAttempts, 2)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.autoRenameStopped, true)
        let notices = h.messaging.postedCards.filter { $0.receiveID == Self.group && Self.text($0.data).contains("Cannot Rename This Group") }
        XCTAssertEqual(notices.count, 1)

        h.messaging.renameChatError = nil
        try await renameSession("Ship the fix", pane: pane, h)
        try await renamePass(h, at: t0.addingTimeInterval(600))
        try await renamePass(h, at: t0.addingTimeInterval(600 + settled))
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)
    }

    @MainActor
    func testANameThatKeepsFailingIsGivenUpUntilTheNextOne() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatNamesByChat[Self.group] = "Team"
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let settled = FeishuBridgeSyncEngine.groupNameStableFor + 1
        let start = Date()
        try await renamePass(h, at: start)

        h.messaging.renameChatError = FeishuBridgeError.apiError(500, "internal error")
        try await renameSession("Fix login bug", pane: pane, h)
        try await renamePass(h, at: start)
        for attempt in 0..<(FeishuBridgeSyncEngine.maxGroupRenameAttempts + 2) {
            try await renamePass(h, at: Date().addingTimeInterval(settled + Double(attempt + 1) * (FeishuBridgeSyncEngine.groupRenameRetryDelay + 1)))
        }
        XCTAssertEqual(h.messaging.renameAttempts, FeishuBridgeSyncEngine.maxGroupRenameAttempts)
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id)?.autoRenameStopped)

        h.messaging.renameChatError = nil
        try await renameSession("Ship the fix", pane: pane, h)
        let later = Date().addingTimeInterval(3_600)
        try await renamePass(h, at: later)
        try await renamePass(h, at: later.addingTimeInterval(settled))
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["Ship the fix"])
    }
    @MainActor
    func testGroupsKeepTheirNamesUnlessGroupsAreFlat() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.messaging.chatNamesByChat[Self.group] = "Team"
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        h.coordinator.updatePreferences { $0.groupSessionLayout = .topic }
        try await renamePass(h)
        try await renameSession("Fix login bug", pane: pane, h)
        try await renamePass(h, at: Date().addingTimeInterval(FeishuBridgeSyncEngine.groupNameStableFor + 1))
        XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id)?.observedSessionName)
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)
    }

    @MainActor
    func testFlatGroupFinishedTurnIsPostedAgainAtTheBottom() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.updatePreferences { $0.repostFinishedTurnCards = true }
        var screen = "⏺ Ready for instructions."
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.transcriptExtractorProvider = { _ in
            (transcript: FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, thinkingPreview: nil, recentTools: [], narrationSteps: [], totalToolCount: 0, turnState: .streaming), modifiedAt: Date())
        }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        _ = await h.coordinator.handleInboundEvent(groupMessage("fix the bug", mention: false))
        XCTAssertEqual(h.delivered().map(\.text), ["fix the bug"])
        screen += "\n⏺ Fixed the bug and ran the tests."
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        let progressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)
        let postsBefore = h.messaging.postedCards.count

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)

        XCTAssertEqual(h.messaging.deletedMessageIDs, [progressCardID])
        XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 1)
        let finalCard = try XCTUnwrap(h.messaging.postedCards.last)
        XCTAssertEqual(finalCard.receiveID, Self.group, "A flat group gets the card in the main chat, not in a thread")
        XCTAssertEqual(finalCard.receiveType, "chat_id")
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains("<at id=\(Self.owner)></at>"))
        XCTAssertTrue(finalText.contains("Fixed the bug and ran the tests."))
        XCTAssertEqual(done.streamingMessageID, finalCard.id)

        // Replying to the new card still counts as addressing the tab.
        _ = await h.coordinator.handleInboundEvent(groupMessage("and add a test", mention: false, replyingTo: finalCard.id))
        XCTAssertEqual(h.delivered().map(\.text).last, "and add a test")
    }

    private func makeLocalStubImage(in directory: URL, name: String) throws -> FeishuDownloadedImage {
        let url = directory.appendingPathComponent("\(name).png")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try bytes.write(to: url)
        return FeishuDownloadedImage(url: url, contentType: "image/png", byteCount: bytes.count)
    }

    @MainActor
    func testFlatGroupStandaloneImageAndQuotedImageReachRunningAgent() async throws {
        let imgDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-flat-img-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imgDir) }

        let soloImg = try makeLocalStubImage(in: imgDir, name: "flat_solo")
        let quotedImg = try makeLocalStubImage(in: imgDir, name: "flat_quoted")
        let collabImg = try makeLocalStubImage(in: imgDir, name: "flat_collab")

        let grant = FeishuCollaboratorGrant(
            granteeOpenID: "ou_collab",
            granteeName: "Alice",
            scope: .chat,
            chatID: Self.group,
            remainingMessages: 1
        )
        let h = try await makeHarness(grants: [grant], mentionFree: true)
        defer { h.model.closeAll() }
        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let botCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.rootMessageID)

        h.messaging.imageDownloadHandler = { _, key in
            switch key {
            case "img_flat_solo": return soloImg
            case "img_flat_quoted": return quotedImg
            case "img_flat_collab": return collabImg
            default: throw FeishuImageDownloadError.httpStatus(403)
            }
        }
        h.messaging.snapshotsByMessageID["om_earlier_img"] = FeishuQuotedMessageSnapshot(
            messageID: "om_earlier_img",
            msgType: "image",
            imageReferences: [FeishuImageReference(messageID: "om_earlier_img", imageKey: "img_flat_quoted")]
        )

        // 1. Owner sends a standalone image (no text, no @mention) in a mention-free bound flat group.
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_img_solo",
            messageID: "om_flat_img_solo",
            rootID: nil,
            parentID: nil,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: Self.owner,
            text: "",
            msgType: "image",
            imageKeys: ["img_flat_solo"]
        )))
        XCTAssertEqual(h.delivered().map(\.text), ["\(L("Please inspect this image:")) \(soloImg.url.path)"])
        XCTAssertEqual(h.delivered().last?.paneID, pane.id)

        // 2. Owner replies with bare `@Fugue` (empty text after stripping mention) quoting an earlier image.
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_img_quote",
            messageID: "om_flat_img_quote",
            rootID: "om_earlier_img",
            parentID: "om_earlier_img",
            chatID: Self.group,
            chatType: "group",
            senderOpenID: Self.owner,
            text: "@Fugue",
            mentions: Self.botMention,
            msgType: "text"
        )))
        XCTAssertEqual(h.messaging.fetchedSnapshotIDs, ["om_earlier_img"])
        XCTAssertEqual(h.delivered().map(\.text).last, "\(L("Please inspect this image:")) \(quotedImg.url.path)")

        // 3. Bare `@Fugue` replying to a bot card is still ignored without fetching snapshot or delivering.
        let deliveredBeforeEmptyCardReply = h.delivered().count
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_empty_bot_reply",
            messageID: "om_flat_empty_bot_reply",
            rootID: botCardID,
            parentID: botCardID,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: Self.owner,
            text: "@Fugue",
            mentions: Self.botMention,
            msgType: "text"
        )))
        XCTAssertEqual(h.delivered().count, deliveredBeforeEmptyCardReply)
        XCTAssertEqual(h.messaging.fetchedSnapshotIDs, ["om_earlier_img"])

        // 4. Unauthorized L0 guest cannot trigger image downloads (neither unmentioned nor replying to a tab card).
        let downloadsBeforeGuest = h.messaging.downloadedImageRequests.count
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_guest_img_unmentioned",
            messageID: "om_flat_guest_img_unmentioned",
            rootID: nil,
            parentID: nil,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: "ou_stranger",
            text: "",
            msgType: "image",
            imageKeys: ["img_flat_solo"]
        )))
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_guest_img_reply",
            messageID: "om_flat_guest_img_reply",
            rootID: botCardID,
            parentID: botCardID,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: "ou_stranger",
            text: "",
            msgType: "image",
            imageKeys: ["img_flat_solo"]
        )))
        XCTAssertEqual(h.messaging.downloadedImageRequests.count, downloadsBeforeGuest)
        XCTAssertEqual(h.delivered().count, deliveredBeforeEmptyCardReply)

        // 5. Granted L1 collaborator: download failure does not consume quota; success delivers and consumes quota.
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_collab_img_fail",
            messageID: "om_flat_collab_img_fail",
            rootID: nil,
            parentID: nil,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: "ou_collab",
            text: "",
            msgType: "image",
            imageKeys: ["img_denied"]
        )))
        XCTAssertEqual(h.coordinator.preferences.collaboratorGrants.first?.remainingMessages, 1)
        XCTAssertEqual(h.delivered().count, deliveredBeforeEmptyCardReply)

        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_flat_collab_img_ok",
            messageID: "om_flat_collab_img_ok",
            rootID: nil,
            parentID: nil,
            chatID: Self.group,
            chatType: "group",
            senderOpenID: "ou_collab",
            text: "",
            msgType: "image",
            imageKeys: ["img_flat_collab"]
        )))
        XCTAssertEqual(h.delivered().map(\.text).last, "\(L("Please inspect this image:")) \(collabImg.url.path)")
        XCTAssertTrue(h.coordinator.preferences.collaboratorGrants.isEmpty)
    }

    @MainActor
    func testFlatGroupRelaunchWithImagesAndErrorHandling() async throws {
        let imgDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-flat-relaunch-img-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imgDir) }

        let soloImg = try makeLocalStubImage(in: imgDir, name: "relaunch_solo")
        let postImg = try makeLocalStubImage(in: imgDir, name: "relaunch_post")
        let quotedImg = try makeLocalStubImage(in: imgDir, name: "relaunch_quoted")

        // 1. Standalone image relaunches the default agent in an idle bound shell tab.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
            h.messaging.imageDownloadHandler = { _, _ in soloImg }

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_solo",
                messageID: "om_relaunch_solo",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "",
                msgType: "image",
                imageKeys: ["img_relaunch_solo"]
            )))
            let launchCmd = try XCTUnwrap(h.delivered().last?.text)
            let extractedSolo = try extractLaunchPromptFile(from: launchCmd)
            XCTAssertTrue(extractedSolo.contents.contains(soloImg.url.path), extractedSolo.contents)
            XCTAssertTrue(extractedSolo.contents.contains(L("Please inspect this image:")), extractedSolo.contents)
        }

        // 2. Rich-text post (text + image) relaunches the default agent with both text and image path.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
            h.messaging.imageDownloadHandler = { _, _ in postImg }

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_post",
                messageID: "om_relaunch_post",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "修一下这个报错",
                msgType: "post",
                imageKeys: ["img_relaunch_post"]
            )))
            let launchCmd = try XCTUnwrap(h.delivered().last?.text)
            let extractedPost = try extractLaunchPromptFile(from: launchCmd)
            XCTAssertTrue(extractedPost.contents.contains("修一下这个报错"), extractedPost.contents)
            XCTAssertTrue(extractedPost.contents.contains(postImg.url.path), extractedPost.contents)
        }

        // 3. Quoting an earlier image relaunches the default agent with the quoted image path.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
            h.messaging.imageDownloadHandler = { _, _ in quotedImg }
            h.messaging.snapshotsByMessageID["om_old_relaunch_img"] = FeishuQuotedMessageSnapshot(
                messageID: "om_old_relaunch_img",
                msgType: "image",
                imageReferences: [FeishuImageReference(messageID: "om_old_relaunch_img", imageKey: "img_relaunch_quoted")]
            )

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_quote",
                messageID: "om_relaunch_quote",
                rootID: "om_old_relaunch_img",
                parentID: "om_old_relaunch_img",
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "按这张图重做",
                msgType: "text"
            )))
            let launchCmd = try XCTUnwrap(h.delivered().last?.text)
            let extractedQuote = try extractLaunchPromptFile(from: launchCmd)
            XCTAssertTrue(extractedQuote.contents.contains("按这张图重做"), extractedQuote.contents)
            XCTAssertTrue(extractedQuote.contents.contains(quotedImg.url.path), extractedQuote.contents)
        }

        // 4. Download failure on relaunch posts an error card and does NOT start the agent.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
            h.messaging.imageDownloadHandler = { _, _ in throw FeishuImageDownloadError.httpStatus(403) }

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_fail",
                messageID: "om_relaunch_fail",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "",
                msgType: "image",
                imageKeys: ["img_relaunch_denied"]
            )))
            XCTAssertTrue(h.delivered().isEmpty)
            let errCard = try XCTUnwrap(h.messaging.postedCards.last)
            XCTAssertEqual(errCard.receiveID, Self.group)
            XCTAssertTrue(Self.text(errCard.data).contains("im:resource"), Self.text(errCard.data))
        }

        // 5. Empty `@Fugue` quote of a plain-text (non-image) message does NOT launch an agent.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)
            h.messaging.snapshotsByMessageID["om_plain_text"] = FeishuQuotedMessageSnapshot(
                messageID: "om_plain_text",
                msgType: "text",
                extractedText: "just text"
            )

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_empty_quote",
                messageID: "om_relaunch_empty_quote",
                rootID: "om_plain_text",
                parentID: "om_plain_text",
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "@Fugue",
                mentions: Self.botMention,
                msgType: "text"
            )))
            XCTAssertTrue(h.delivered().isEmpty)
        }

        // 6. Tab busy with another non-agent program reports busy without downloading the image.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let busy = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
            try await waitForProgram("tail", in: busy)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: busy.id)
            h.messaging.imageDownloadHandler = { _, _ in soloImg }

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "e_relaunch_busy_img",
                messageID: "om_relaunch_busy_img",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "",
                msgType: "image",
                imageKeys: ["img_relaunch_busy"]
            )))
            XCTAssertTrue(h.delivered().isEmpty)
            XCTAssertTrue(h.messaging.downloadedImageRequests.isEmpty, "Must not download image when tab cannot relaunch")
            let notice = try XCTUnwrap(h.messaging.quotedReplies.last)
            XCTAssertTrue(Self.text(notice.data).contains("Agent Not Running"), Self.text(notice.data))
        }
    }

    func testSlashClearCommandRecognitionAndSessionMetadataHelpers() {
        for valid in ["/clear", "/CLEAR", "  /clear  ", "/new", "/NEW", "/reset", "/Reset", "/new fix tests"] {
            XCTAssertTrue(FeishuTerminalOutputSegmenter.isSlashClearCommand(valid), "Expected \(valid) to match")
        }
        for invalid in ["/clear-cache", "/newline", "/reset-db", "/resume", "/resume abc", "clear", "please /clear", "/clear\nnext line"] {
            XCTAssertFalse(FeishuTerminalOutputSegmenter.isSlashClearCommand(invalid), "Expected \(invalid) not to match")
        }

        XCTAssertEqual(FeishuBridgeTopicSharing.extractSessionID(fromIdentityKey: "claude:0196a3f2-1111-2222-3333-444455556666"), "0196a3f2-1111-2222-3333-444455556666")
        XCTAssertEqual(FeishuBridgeTopicSharing.extractSessionID(fromIdentityKey: "codex:thread-42"), "thread-42")
        XCTAssertEqual(FeishuBridgeTopicSharing.extractSessionID(fromIdentityKey: "raw-session-id"), "raw-session-id")
        XCTAssertNil(FeishuBridgeTopicSharing.extractSessionID(fromIdentityKey: "claude:"))
        XCTAssertNil(FeishuBridgeTopicSharing.extractSessionID(fromIdentityKey: nil))

        // Priority: adapter title > live pane title > tab label > binding title > workspace name.
        XCTAssertEqual(
            FeishuBridgeTopicSharing.resolveClearedSessionName(
                adapterTitle: "Adapter Session Name",
                paneTitle: "✳ Pane Title",
                tabLabel: "Tab Label",
                bindingTabTitle: "Binding Title",
                workspaceName: "Workspace",
                agentName: "Claude Code",
                detectedAgent: .claude
            ),
            "Adapter Session Name"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.resolveClearedSessionName(
                adapterTitle: nil,
                paneTitle: "✳ Fix Feishu reconnect",
                tabLabel: "Manual Tab",
                bindingTabTitle: "Old Title",
                workspaceName: "Workspace",
                agentName: "Claude Code",
                detectedAgent: .claude
            ),
            "Fix Feishu reconnect"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.resolveClearedSessionName(
                adapterTitle: "New Agent",
                paneTitle: "Cursor",
                tabLabel: "Manual Tab",
                bindingTabTitle: "Old Title",
                workspaceName: "Workspace",
                agentName: "Cursor",
                detectedAgent: .cursor
            ),
            "Manual Tab"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.resolveClearedSessionName(
                adapterTitle: nil,
                paneTitle: "zsh",
                tabLabel: nil,
                bindingTabTitle: "Claude Code",
                workspaceName: "Fugue",
                agentName: "Claude Code",
                detectedAgent: .claude
            ),
            "Fugue"
        )
    }

    @MainActor
    func testClearAndEquivalentCommandsInFlatGroupShowPreviousSessionNameAndID() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        var screen = "> Earlier question\n⏺ Earlier answer."
        h.coordinator.terminalCaptureProvider = { _ in screen }
        var currentSessionKey: String? = "claude:0196a3f2-1111-2222-3333-444455556666"
        h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

        let pane = try await agentPane(in: h.model)
        pane.title = "✳ Fix Feishu reconnect"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        let repliesBefore = h.messaging.repliedCards.count

        // 1. `/clear` posts a flat top-level card carrying previous session name and session ID.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        XCTAssertEqual(h.delivered().map(\.text), ["/clear"])
        XCTAssertEqual(h.messaging.repliedCards.count, repliesBefore, "Flat group clear confirmation stays top-level")
        let clearCard = try XCTUnwrap(h.messaging.postedCards.last)
        XCTAssertEqual(clearCard.receiveID, Self.group)
        let clearText = Self.text(clearCard.data)
        XCTAssertTrue(clearText.contains("Cleared"), clearText)
        XCTAssertTrue(clearText.contains("› /clear"), clearText)
        XCTAssertTrue(clearText.contains("Previous session"), clearText)
        XCTAssertTrue(clearText.contains("Fix Feishu reconnect"), clearText)
        XCTAssertTrue(clearText.contains("Session ID"), clearText)
        XCTAssertTrue(clearText.contains("`0196a3f2-1111-2222-3333-444455556666`"), clearText)
        XCTAssertNil(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "Cleared pane must drop stale session key")

        // Post-clear terminal reset/banner during settle window must not post a noisy extra card.
        let postsAfterClear = h.messaging.postedCards.count
        screen = "Claude Code v2.1\nConversation cleared."
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: false, allowCreateTopic: false)
        XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear)

        // Follow-up prompt streams cleanly into a new card.
        _ = await h.coordinator.handleInboundEvent(groupMessage("Start fresh task", mention: false))
        XCTAssertEqual(h.delivered().map(\.text).last, "Start fresh task")
        let freshCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
        screen += "\n> Start fresh task\n⏺ Fresh task reply from new session."
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        let freshPatch = try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == freshCardID })
        XCTAssertTrue(Self.text(freshPatch.data).contains("Fresh task reply from new session."), Self.text(freshPatch.data))

        // 2. Equivalent `/new` command reports the updated session name and ID.
        currentSessionKey = "codex:thread-next-42"
        pane.title = "Refactor parser"
        _ = await h.coordinator.handleInboundEvent(groupMessage("/new", mention: false))
        let newCardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(newCardText.contains("› /new"), newCardText)
        XCTAssertTrue(newCardText.contains("Refactor parser"), newCardText)
        XCTAssertTrue(newCardText.contains("`thread-next-42`"), newCardText)

        // 3. Equivalent `/reset` command in Simplified Chinese shows localized labels.
        Localization.shared.set(.simplifiedChinese)
        currentSessionKey = "agy:conv-99"
        pane.title = "Investigate crash"
        _ = await h.coordinator.handleInboundEvent(groupMessage("/reset", mention: false))
        let resetCardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(resetCardText.contains("已清空"), resetCardText)
        XCTAssertTrue(resetCardText.contains("上一个会话"), resetCardText)
        XCTAssertTrue(resetCardText.contains("Investigate crash"), resetCardText)
        XCTAssertTrue(resetCardText.contains("会话 ID"), resetCardText)
        XCTAssertTrue(resetCardText.contains("`conv-99`"), resetCardText)
    }

    @MainActor
    func testClearCommandInTopicThreadUsesAdapterTitleAndOmitsMissingSessionIDCleanly() async throws {
        let h = try await makeHarness(flat: false)
        defer { h.model.closeAll() }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-topic-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = "sess-topic-777"
        let transcriptURL = dir.appendingPathComponent("\(sessionID).jsonl")
        try (#"{"type":"custom-title","customTitle":"Custom Renamed Topic"}"# + "\n")
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        var currentSessionKey: String? = "claude:\(sessionID)"
        h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

        let pane = try await agentPane(in: h.model)
        pane.title = "Claude Code"
        let syncedBinding = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(syncedBinding)
        h.coordinator.topicStore.recordTrackedTranscriptLocation(
            AgentSessionLocation(agent: .claude, sessionID: sessionID, url: transcriptURL),
            paneID: pane.id,
            programName: pane.programName,
            pid: pane.controlMetrics.pid,
            foregroundGroup: pane.foregroundGroup
        )

        // Reply `/clear` inside the DM topic thread.
        let repliesBefore = h.messaging.repliedCards.count
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_dm_clear_1",
            messageID: "om_dm_clear_1",
            rootID: binding.rootMessageID,
            parentID: binding.streamingMessageID,
            chatID: "oc_dm_chat",
            chatType: "p2p",
            senderOpenID: Self.owner,
            text: "/clear"
        )))
        XCTAssertEqual(h.messaging.repliedCards.count, repliesBefore + 1)
        let replyText = Self.text(try XCTUnwrap(h.messaging.repliedCards.last).data)
        XCTAssertTrue(replyText.contains("Custom Renamed Topic"), replyText)
        XCTAssertTrue(replyText.contains("`\(sessionID)`"), replyText)

        // Second immediate `/clear` with no active session ID omits the Session ID line instead of repeating the old ID.
        currentSessionKey = nil
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_dm_clear_2",
            messageID: "om_dm_clear_2",
            rootID: binding.rootMessageID,
            parentID: h.coordinator.boundTopics[pane.id]?.streamingMessageID,
            chatID: "oc_dm_chat",
            chatType: "p2p",
            senderOpenID: Self.owner,
            text: "/clear"
        )))
        let secondReplyText = Self.text(try XCTUnwrap(h.messaging.repliedCards.last).data)
        XCTAssertTrue(secondReplyText.contains("Cleared"), secondReplyText)
        XCTAssertFalse(secondReplyText.contains(sessionID), "Must not repeat cleared session ID: \(secondReplyText)")
        XCTAssertFalse(secondReplyText.contains("Session ID"), secondReplyText)
    }

    @MainActor
    func testFlatGroupSlashEscInterruptsRunningAgentAndSkipsRelaunchWhenIdle() async throws {
        // 1. Running agent in a bound flat group: both `/esc` and `/esc <new instruction>` work.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.interruptFollowUpMinDelay = 0.01
            h.coordinator.interruptFollowUpSettleTimeout = 0.05
            h.coordinator.interruptFollowUpPollInterval = 0.01

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

            var orderedEvents: [String] = []
            h.coordinator.keyDeliveryObserver = { paneID, keySpec in
                if paneID == pane.id && keySpec == "esc" {
                    orderedEvents.append("key:esc")
                }
            }
            let baseTextObserver = h.coordinator.textDeliveryObserver
            h.coordinator.textDeliveryObserver = { paneID, text, submit in
                baseTextObserver?(paneID, text, submit)
                if paneID == pane.id {
                    orderedEvents.append("text:\(text)")
                }
            }

            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_flat_esc_bare",
                messageID: "om_flat_esc_bare",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "/esc"
            )))
            XCTAssertEqual(orderedEvents, ["key:esc"])
            let bareCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
            XCTAssertTrue(bareCard.contains("Interrupt (Esc) sent to terminal"), bareCard)

            orderedEvents.removeAll()
            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_flat_esc_followup",
                messageID: "om_flat_esc_followup",
                rootID: nil,
                parentID: nil,
                chatID: Self.group,
                chatType: "group",
                senderOpenID: Self.owner,
                text: "/esc 换用方案 B"
            )))
            XCTAssertEqual(orderedEvents, ["key:esc", "text:换用方案 B"])
            let followCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
            XCTAssertTrue(followCard.contains("换用方案 B"), followCard)
        }

        // 2. Exited agent (idle shell) in a bound flat group: `/esc` and `/esc <prompt>` must NOT
        //    relaunch an agent with `/esc`; they post an Agent Not Running notice instead.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let shell = try await shellPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: shell.id)

            var escKeys = 0
            h.coordinator.keyDeliveryObserver = { _, keySpec in
                if keySpec == "esc" { escKeys += 1 }
            }

            for (idx, text) in ["/esc", "/esc 改一下"].enumerated() {
                _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                    eventID: "evt_flat_esc_idle_\(idx)",
                    messageID: "om_flat_esc_idle_\(idx)",
                    rootID: nil,
                    parentID: nil,
                    chatID: Self.group,
                    chatType: "group",
                    senderOpenID: Self.owner,
                    text: "@Fugue \(text)",
                    mentions: Self.botMention
                )))
                XCTAssertEqual(escKeys, 0)
                XCTAssertTrue(h.delivered().isEmpty, "Idle flat group tab must not relaunch an agent for \(text)")
                let notice = try XCTUnwrap(h.messaging.quotedReplies.last)
                XCTAssertTrue(Self.text(notice.data).contains("so /esc was not sent"), Self.text(notice.data))
            }
        }
    }

    // MARK: - Local CLI /clear & /new Detection

    func testSubmittedSlashClearCommandParserAndAgentSupport() {
        // Bare Enter sequences (CR, LF, Kitty CSI-u unmodified/repeat, xterm modifyOtherKeys)
        let bareEnters: [Data] = [
            Data("\r".utf8),
            Data("\n".utf8),
            Data("\u{1b}[13u".utf8),
            Data("\u{1b}[13;1u".utf8),
            Data("\u{1b}[13;1:1u".utf8),
            Data("\u{1b}[13;1:2u".utf8),
            Data("\u{1b}[27;1;13~".utf8),
        ]
        for enterBytes in bareEnters {
            let snap = TerminalViewportCursorSnapshot(
                viewportLines: ["Previous output", "❯ /clear"],
                cursorRow: 1,
                cursorColumn: 8,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            XCTAssertEqual(
                FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                    fromInputBytes: enterBytes,
                    viewportSnapshot: snap,
                    agent: .claude
                ),
                "/clear",
                "Expected Enter bytes \(Array(enterBytes)) to match /clear"
            )
        }

        // Composer variants and per-agent clear command support.
        let codexSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["› /new fix tests"],
            cursorRow: 0,
            cursorColumn: 16,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: codexSnap,
                agent: .codex
            ),
            "/new fix tests"
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: codexSnap,
                agent: .claude
            ),
            "Claude does not treat /new as a clear command"
        )

        let agyResetSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["> /reset"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: agyResetSnap,
                agent: .agy
            ),
            "/reset"
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: agyResetSnap,
                agent: .codex
            ),
            "Codex does not treat /reset as a clear command"
        )

        // Autocomplete popup with visible cursor (`❯ /cl` + highlighted `/clear`).
        let popupSnap = TerminalViewportCursorSnapshot(
            viewportLines: [
                "│ ❯ /cl                   │",
                "└─────────────────────────┘",
                "  ❯ /clear  Clear conversation history",
                "  › /compact  Compact context",
            ],
            cursorRow: 0,
            cursorColumn: 7,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: popupSnap,
                agent: .claude
            ),
            "/clear"
        )

        // Hidden-cursor boxed Ink composer (`cursorVisible: false`, parked below bottom border).
        let hiddenCursorBox = TerminalViewportCursorSnapshot(
            viewportLines: [
                "Previous conversation",
                "┌─────────────────────────┐",
                "│ ❯ /clear                │",
                "└─────────────────────────┘",
                "  ? for shortcuts",
            ],
            cursorRow: 4,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorBox, agent: .claude),
            "/clear"
        )

        let hiddenCursorPopup = TerminalViewportCursorSnapshot(
            viewportLines: [
                "┌─────────────────────────┐",
                "│ ❯ /cl                   │",
                "└─────────────────────────┘",
                "  ❯ /clear  Clear conversation history",
            ],
            cursorRow: 3,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorPopup, agent: .claude),
            "/clear"
        )

        // Hidden-cursor guard: empty active composer must NOT match historical `❯ /clear` above it.
        let hiddenCursorEmptyActive = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "Conversation cleared.",
                "┌─────────────────────────┐",
                "│ ❯                       │",
                "└─────────────────────────┘",
                "  ? for shortcuts",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorEmptyActive, agent: .claude))

        // Hidden cursor when scrolled up away from bottom must return nil.
        let hiddenCursorScrolledUp = TerminalViewportCursorSnapshot(
            viewportLines: [
                "┌─────────────────────────┐",
                "│ ❯ /clear                │",
                "└─────────────────────────┘",
            ],
            cursorRow: 2,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: false
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorScrolledUp, agent: .claude))

        // Inline command submission and bracketed paste.
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("/clear\r".utf8),
                viewportSnapshot: nil,
                agent: .claude
            ),
            "/clear"
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\u{1b}[200~/new\u{1b}[201~\r".utf8),
                viewportSnapshot: nil,
                agent: .codex
            ),
            "/new"
        )

        // Rejections: Shift+Enter, Alt+Enter, Kitty release, multi-line paste, numbered approval menu.
        let activeSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["❯ /clear"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}[13;2u".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}\r".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}[13;1:3u".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("/clear\nhello\r".utf8), viewportSnapshot: nil, agent: .claude))

        let menuSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["❯ 1. Yes"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\r".utf8), viewportSnapshot: menuSnap, agent: .claude))

        // Banner and error detection helpers.
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["❯ /new", "Unknown skill: new"]))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["Unknown command: /reset"]))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["All tests passed."]))

        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Conversation cleared."]))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Claude Code v2.1", "(no content)"]))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Editing Sources/App.swift"]))
    }

    @MainActor
    func testLocalTerminalClearEmitsFeishuCardInFlatGroupAndTopicThread() async throws {
        // Part A: Flat group bound Codex pane using `/new`.
        do {
            let h = try await makeHarness(flat: true)
            defer { h.model.closeAll() }
            h.coordinator.localClearConfirmationDelay = 0.01
            h.coordinator.localClearConfirmationRetryDelay = 0.01
            h.coordinator.localClearDedupWindow = 4.0

            var screen = "> Start initial work\n⏺ Working on initial response..."
            var viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["> Start initial work", "› "],
                cursorRow: 1,
                cursorColumn: 2,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            let currentSessionKey: String? = "codex:sess-prev-1"
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.viewportSnapshotProvider = { _ in viewport }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

            let pane = try await agentPane(in: h.model)
            pane.title = "Codex"
            pane.statuses["agent"] = ProgramStatus(
                id: "agent", state: 1, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
            )
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            pane.title = "Refactor parser"

            // Seed an active unsealed segment card, session key, and Track A sticky stream.
            _ = await h.coordinator.handleInboundEvent(groupMessage("Start initial work", mention: false))
            let activeCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertFalse(
                h.coordinator.topicStore.paneStates[pane.id]?.streamBuffer?.sealedCardIDs.contains(activeCardID) == true
            )
            h.coordinator.topicStore.paneStates[pane.id, default: FeishuPaneState()].lastTrackAStream = (
                ["old track A line"], pane.foregroundGroup
            )
            h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "codex:sess-prev-1"
            if var b = h.coordinator.boundTopics[pane.id] {
                b.agentSessionKey = "codex:sess-prev-1"
                h.coordinator.topicStore.setBinding(b, for: pane.id)
            }

            let postsBefore = h.messaging.postedCards.count
            let repliesBefore = h.messaging.repliedCards.count

            // Prepare composer showing `› /new`, press Enter locally, then clear screen while
            // keeping sessionIdentityProvider stale at `"codex:sess-prev-1"`.
            viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Working on initial response...", "› /new"],
                cursorRow: 1,
                cursorColumn: 6,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            XCTAssertTrue(pane.send(Data("\r".utf8)))
            viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Codex CLI", "› "],
                cursorRow: 1,
                cursorColumn: 2,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            screen = "Codex CLI\nStarted a new session."

            let deadline = Date().addingTimeInterval(1.5)
            while h.messaging.postedCards.count == postsBefore && Date() < deadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }

            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 1)
            XCTAssertEqual(h.messaging.repliedCards.count, repliesBefore, "Flat group local clear card stays top-level")
            XCTAssertTrue(
                h.messaging.patchedCards.contains { $0.messageID == activeCardID && Self.text($0.data).contains("Completed") },
                "Previous active segment card must be sealed before emitting cleared card"
            )

            let clearCard = try XCTUnwrap(h.messaging.postedCards.last)
            XCTAssertEqual(clearCard.receiveID, Self.group)
            let clearText = Self.text(clearCard.data)
            XCTAssertTrue(clearText.contains("Cleared"), clearText)
            XCTAssertTrue(clearText.contains("› /new"), clearText)
            XCTAssertTrue(clearText.contains("Refactor parser"), clearText)
            XCTAssertTrue(clearText.contains("`sess-prev-1`"), clearText)
            XCTAssertTrue(
                clearText.contains("Session cleared in terminal. Subsequent messages start a new conversation."),
                clearText
            )

            // Verify Simplified Chinese local clear copy in both L() and card builder.
            Localization.shared.set(.simplifiedChinese)
            let zhCard = try FeishuStreamingCardBuilder.makeSessionClearedCard(
                agentName: "Codex",
                tabTitle: "Refactor parser",
                displayPath: "/tmp",
                command: "/new",
                previousSessionName: "Refactor parser",
                previousSessionID: "sess-prev-1",
                isLocalOrigin: true
            ).encodedData()
            XCTAssertTrue(
                Self.text(zhCard).contains("终端已清空当前会话；后续消息将开启新的对话。"),
                Self.text(zhCard)
            )
            Localization.shared.set(.english)

            XCTAssertNil(
                h.coordinator.topicStore.paneStates[pane.id]?.lastTrackAStream,
                "Track A sticky stream must reset after clear"
            )
            XCTAssertNil(
                h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey,
                "Stale pre-clear session ID must not be stamped onto the cleared session"
            )
            XCTAssertNil(h.coordinator.boundTopics[pane.id]?.agentSessionKey)

            // Follow-up prompt in Feishu streams cleanly into a new card without sticky Track A leftovers.
            _ = await h.coordinator.handleInboundEvent(groupMessage("Next session message", mention: false))
            let newCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            screen += "\n› Next session message\n⏺ Fresh answer after local new."
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let newPatch = try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == newCardID })
            let newPatchText = Self.text(newPatch.data)
            XCTAssertTrue(newPatchText.contains("Fresh answer after local new."), newPatchText)
            XCTAssertFalse(newPatchText.contains("old track A line"), newPatchText)
        }

        // Part B: Topic thread bound Claude pane using `/clear`.
        do {
            let h = try await makeHarness(flat: false)
            defer { h.model.closeAll() }
            h.coordinator.localClearConfirmationDelay = 0.01
            h.coordinator.localClearConfirmationRetryDelay = 0.01

            var screen = "Claude Code\n> Question 1\n⏺ Answer 1"
            var viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Answer 1", "❯ /clear"],
                cursorRow: 1,
                cursorColumn: 8,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.viewportSnapshotProvider = { _ in viewport }
            h.coordinator.sessionIdentityProvider = { _ in "claude:topic-prev-1" }

            let pane = try await agentPane(in: h.model)
            pane.title = "✳ Topic Session"
            let createdBinding = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
            let binding = try XCTUnwrap(createdBinding)
            h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:topic-prev-1"

            let repliesBefore = h.messaging.repliedCards.count
            XCTAssertTrue(pane.send(Data("\r".utf8)))
            viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Claude Code", "❯ "],
                cursorRow: 1,
                cursorColumn: 2,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            screen = "Claude Code\nConversation cleared."

            let deadline = Date().addingTimeInterval(1.5)
            while h.messaging.repliedCards.count == repliesBefore && Date() < deadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }

            XCTAssertEqual(h.messaging.repliedCards.count, repliesBefore + 1)
            let reply = try XCTUnwrap(h.messaging.repliedCards.last)
            XCTAssertEqual(reply.rootID, binding.rootMessageID)
            let replyText = Self.text(reply.data)
            XCTAssertTrue(replyText.contains("› /clear"), replyText)
            XCTAssertTrue(replyText.contains("Topic Session"), replyText)
            XCTAssertTrue(replyText.contains("`topic-prev-1`"), replyText)
            XCTAssertTrue(
                replyText.contains("Session cleared in terminal. Subsequent messages start a new conversation."),
                replyText
            )
        }
    }

    @MainActor
    func testLocalClearFalsePositiveGuardsAndFeishuDeduplication() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearConfirmationDelay = 0.01
        h.coordinator.localClearConfirmationRetryDelay = 0.01
        h.coordinator.localClearDedupWindow = 4.0

        var screen = "Claude Code\n> Earlier question\n⏺ Earlier answer."
        var viewport = TerminalViewportCursorSnapshot(
            viewportLines: ["Earlier answer.", "❯ /clear"],
            cursorRow: 1,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        let currentSessionKey: String? = "claude:prev-fp-1"
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.viewportSnapshotProvider = { _ in viewport }
        h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:prev-fp-1"

        // 1. Autocomplete-only Enter: composer still holds `❯ /clear` after Enter -> rejected, NO card.
        let postsAfterBind = h.messaging.postedCards.count
        XCTAssertTrue(pane.send(Data("\r".utf8)))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(h.messaging.postedCards.count, postsAfterBind, "Autocomplete Enter must not post a cleared card")

        // 2. Unknown command error after submission -> rejected, NO card.
        XCTAssertTrue(pane.send(Data("\r".utf8)))
        viewport = TerminalViewportCursorSnapshot(
            viewportLines: ["Unknown skill: new", "❯ "],
            cursorRow: 1,
            cursorColumn: 2,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        screen += "\nUnknown skill: new"
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(h.messaging.postedCards.count, postsAfterBind, "Slash command error must not post a cleared card")

        // 3. Feishu inbound `/clear` immediately followed by SessionStart(source: "clear") emits ONLY 1 card.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        XCTAssertEqual(h.messaging.postedCards.count, postsAfterBind + 1)
        let hookHandled = h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "claude",
            event: "SessionStart",
            source: "clear",
            sessionID: "new-99"
        )
        XCTAssertTrue(hookHandled)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(h.messaging.postedCards.count, postsAfterBind + 1, "Hook after Feishu /clear must deduplicate")
        XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "claude:new-99")
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "claude:new-99")
    }

    @MainActor
    func testSessionStartHookClearAndNewSessionDetectionAndDeduplication() async throws {
        // Part A: Claude SessionStart(source: "clear") emits immediately, cancels pending Signal 1, and deduplicates.
        do {
            let h = try await makeHarness(flat: true)
            defer { h.model.closeAll() }
            h.coordinator.localClearConfirmationDelay = 0.05
            h.coordinator.localClearConfirmationRetryDelay = 0.05
            h.coordinator.localClearDedupWindow = 4.0

            var screen = "Claude Code\n> Working on auth\n⏺ Updated token store."
            var viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Updated token store.", "❯ /clear"],
                cursorRow: 1,
                cursorColumn: 8,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.viewportSnapshotProvider = { _ in viewport }
            h.coordinator.sessionIdentityProvider = { _ in nil }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            pane.title = "✳ Fix Auth"
            h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:prev-a"
            if var b = h.coordinator.boundTopics[pane.id] {
                b.agentSessionKey = "claude:prev-a"
                h.coordinator.topicStore.setBinding(b, for: pane.id)
            }

            let postsBefore = h.messaging.postedCards.count
            XCTAssertTrue(pane.send(Data("\r".utf8)))
            viewport = TerminalViewportCursorSnapshot(
                viewportLines: ["Claude Code", "❯ "],
                cursorRow: 1,
                cursorColumn: 2,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            screen = "Claude Code\nConversation cleared."

            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "claude",
                event: "SessionStart",
                source: "clear",
                sessionID: "new-1"
            ))

            let deadline = Date().addingTimeInterval(1.5)
            while h.messaging.postedCards.count == postsBefore && Date() < deadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            // Wait past Signal 1's window to confirm Signal 1 was cancelled and did not post a second card.
            try await Task.sleep(nanoseconds: 150_000_000)

            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 1)
            let clearText = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
            XCTAssertTrue(clearText.contains("Fix Auth"), clearText)
            XCTAssertTrue(clearText.contains("`prev-a`"), clearText)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "claude:new-1")
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "claude:new-1")
        }

        // Part B: Codex startup transitions (`startup` init -> `startup` new -> expired resumeSettleUntil -> `resume`/`compact`).
        do {
            let h = try await makeHarness(flat: true)
            defer { h.model.closeAll() }
            h.coordinator.localClearDedupWindow = 4.0
            h.coordinator.sessionIdentityProvider = { _ in nil }

            let pane = try await agentPane(in: h.model)
            pane.title = "Codex"
            pane.statuses["agent"] = ProgramStatus(
                id: "agent", state: 1, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
            )
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            pane.title = "Codex Investigation"
            let postsBefore = h.messaging.postedCards.count

            // 1. Initial startup records active session key with NO Cleared card.
            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "codex",
                event: "SessionStart",
                source: "startup",
                sessionID: "init-1"
            ))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(h.messaging.postedCards.count, postsBefore)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "codex:init-1")

            // 2. Subsequent startup with new session ID emits `/new` Cleared card referencing `init-1`.
            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "codex",
                event: "SessionStart",
                source: "startup",
                sessionID: "new-2"
            ))
            let firstDeadline = Date().addingTimeInterval(1.5)
            while h.messaging.postedCards.count == postsBefore && Date() < firstDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 1)
            let secondText = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
            XCTAssertTrue(secondText.contains("› /new"), secondText)
            XCTAssertTrue(secondText.contains("`init-1`"), secondText)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "codex:new-2")

            // 3. After turn activity, an expired `resumeSettleUntil` without an intervening sync tick must not block `/new`.
            h.coordinator.topicStore.paneStates[pane.id]?.hasObservedActivitySinceLastClear = true
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "codex",
                event: "SessionStart",
                source: "startup",
                sessionID: "new-3"
            ))
            let secondDeadline = Date().addingTimeInterval(1.5)
            while h.messaging.postedCards.count == postsBefore + 1 && Date() < secondDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 2)
            let thirdText = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
            XCTAssertTrue(thirdText.contains("`new-2`"), thirdText)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "codex:new-3")

            // 4. `resume` and `compact` update key cleanly without posting a Cleared card.
            h.coordinator.topicStore.paneStates[pane.id]?.hasObservedActivitySinceLastClear = true
            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "codex",
                event: "SessionStart",
                source: "resume",
                sessionID: "resumed-9"
            ))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 2)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "codex:resumed-9")

            h.coordinator.topicStore.paneStates[pane.id]?.hasObservedActivitySinceLastClear = true
            XCTAssertTrue(h.coordinator.handleAgentHook(
                paneID: pane.id,
                agent: "codex",
                event: "SessionStart",
                source: "compact",
                sessionID: "compact-10"
            ))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(h.messaging.postedCards.count, postsBefore + 2)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "codex:compact-10")
        }
    }

    func testHiddenCursorComposerClearCommandIgnoresHistoricalClearAboveBoxAndOutput() {
        // 1. Wrapped multi-line composer inside borders with historical `❯ /clear` above the top border.
        let wrappedComposerWithHistoricalClear = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "─────────────────────────────",
                "❯ /personal-copilot",
                "继续分析今天的讨论会",
                "─────────────────────────────",
                "  ⏵⏵ bypass permissions on",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: wrappedComposerWithHistoricalClear,
                agent: .claude
            ),
            "Wrapped multi-line composer must not jump above the top border to match historical `❯ /clear`"
        )

        // 2. Interactive permission menu inside borders with historical `❯ /clear` above the top border.
        let permissionMenuWithHistoricalClear = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "─────────────────────────────",
                "Do you want to proceed?",
                "❯ 1. Yes",
                "  2. No",
                "─────────────────────────────",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: permissionMenuWithHistoricalClear,
                agent: .claude
            ),
            "Interactive approval menu must not jump above the top border to match historical `❯ /clear`"
        )

        // 3. Borderless / redraw viewport where `❯ /clear` already has submitted output (`⎿  (no content)`) below it.
        let historicalClearWithOutputBelow = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "  ⎿  (no content)",
                "● Bash(fugue whoami --json)",
                "  Running…",
            ],
            cursorRow: 3,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: historicalClearWithOutputBelow,
                agent: .claude
            ),
            "Historical `❯ /clear` followed by command/tool output must never match as active composer"
        )
    }

    @MainActor
    func testLocalClearDoesNotFalseConfirmOnStaleNoContentBannerOrGrowingShortScreen() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearConfirmationDelay = 0.01
        h.coordinator.localClearConfirmationRetryDelay = 0.01
        h.coordinator.localClearDedupWindow = 4.0

        // Reproduce post-`/clear` short screen (`<= 12` lines) where `(no content)` from the
        // previous clear is already on screen while session `e21aebf3` is running a new prompt.
        var screen = "❯ /clear\n  ⎿  (no content)\n❯ /personal-copilot 继续\n❯ /clear"
        var viewport = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "  ⎿  (no content)",
                "❯ /personal-copilot 继续",
                "❯ /clear",
            ],
            cursorRow: 3,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.viewportSnapshotProvider = { _ in viewport }
        h.coordinator.sessionIdentityProvider = { _ in "claude:e21aebf3" }

        let pane = try await agentPane(in: h.model)
        pane.title = "Claude Code"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Personal-Website", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:e21aebf3"
        if var b = h.coordinator.boundTopics[pane.id] {
            b.agentSessionKey = "claude:e21aebf3"
            h.coordinator.topicStore.setBinding(b, for: pane.id)
        }

        let postsBefore = h.messaging.postedCards.count
        XCTAssertTrue(pane.send(Data("\r".utf8)))

        // Screen grows with ongoing turn output on the SAME session `claude:e21aebf3` while stale
        // `(no content)` from the previous clear remains visible and `terminalGeneration` advances.
        viewport = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "  ⎿  (no content)",
                "❯ /personal-copilot 继续",
                "● Bash(fugue whoami --json)",
                "❯ ",
            ],
            cursorRow: 4,
            cursorColumn: 2,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        screen = "❯ /clear\n  ⎿  (no content)\n❯ /personal-copilot 继续\n● Bash(fugue whoami --json)\n  Running…"
        _ = pane.send(Data("tick\r".utf8), userInitiated: false)

        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsBefore,
            "Stale `(no content)` banner and growing working output on the same session must not false-confirm `/clear`"
        )
        XCTAssertEqual(
            h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey,
            "claude:e21aebf3",
            "Active session key must remain intact when clear is not confirmed"
        )
        XCTAssertEqual(
            h.coordinator.boundTopics[pane.id]?.agentSessionKey,
            "claude:e21aebf3",
            "Bound session key must not be wiped to nil by a false-positive clear"
        )
    }

    @MainActor
    func testSignal2SessionStartClearDuringInFlightSignal1FinalizationDoesNotEmitDuplicateCard() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearConfirmationDelay = 0.01
        h.coordinator.localClearConfirmationRetryDelay = 0.01
        h.coordinator.localClearDedupWindow = 4.0

        var screen = "Claude Code\n> Old turn\n⏺ Old answer"
        var viewport = TerminalViewportCursorSnapshot(
            viewportLines: ["Old answer", "❯ /clear"],
            cursorRow: 1,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.viewportSnapshotProvider = { _ in viewport }
        h.coordinator.sessionIdentityProvider = { _ in nil }

        let pane = try await agentPane(in: h.model)
        pane.title = "Personal-Website"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Personal-Website", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:old-sess-1"
        if var b = h.coordinator.boundTopics[pane.id] {
            b.agentSessionKey = "claude:old-sess-1"
            h.coordinator.topicStore.setBinding(b, for: pane.id)
        }

        // Hold the pane lock briefly so Signal 1 enters `finalizeLocalSessionClear` and waits
        // before `completeSessionClearLocked` sets `lastSessionClearedAt`.
        h.coordinator.topicStore.lockPane(pane.id, holder: "simulatedSyncInFlight")

        let postsBefore = h.messaging.postedCards.count
        XCTAssertTrue(pane.send(Data("\r".utf8)))
        viewport = TerminalViewportCursorSnapshot(
            viewportLines: ["Claude Code", "❯ "],
            cursorRow: 1,
            cursorColumn: 2,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        screen = "Claude Code\nConversation cleared."

        // Wait past Signal 1's confirmation delay so Signal 1 removes `pendingLocalClears` and
        // enters `finalizeLocalSessionClear` (blocked on pane lock).
        try await Task.sleep(nanoseconds: 60_000_000)

        // Now Signal 2 (`SessionStart:clear`) arrives while Signal 1 is already in-flight!
        XCTAssertTrue(h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "claude",
            event: "SessionStart",
            source: "clear",
            sessionID: "new-sess-2"
        ))

        // Release the simulated sync lock so Signal 1 completes.
        h.coordinator.topicStore.unlockPane(pane.id)

        let deadline = Date().addingTimeInterval(1.5)
        while h.messaging.postedCards.count == postsBefore && Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        // Simulate prompt activity right after Card #1 and verify no late duplicate clear card lands.
        h.coordinator.topicStore.paneStates[pane.id]?.hasObservedActivitySinceLastClear = true
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsBefore + 1,
            "Signal 2 arriving while Signal 1 is finalizing must emit only ONE Cleared card"
        )
        let cardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last?.data))
        XCTAssertTrue(cardText.contains("`old-sess-1`"), cardText)
        XCTAssertFalse(cardText.contains("`new-sess-2`"), cardText)
        XCTAssertEqual(
            h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey,
            "claude:new-sess-2",
            "In-flight Signal 1 must adopt Signal 2's authoritative new session ID"
        )
        XCTAssertEqual(
            h.coordinator.boundTopics[pane.id]?.agentSessionKey,
            "claude:new-sess-2"
        )
    }

    @MainActor
    func testChildSubAgentCrossAgentSessionStartAndStopHooksAreIgnoredOnBoundPane() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearDedupWindow = 4.0
        h.coordinator.sessionIdentityProvider = { _ in "claude:e21aebf3" }

        let pane = try await agentPane(in: h.model)
        pane.title = "Personal-Website"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Personal-Website", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "claude:e21aebf3"
        if var b = h.coordinator.boundTopics[pane.id] {
            b.agentSessionKey = "claude:e21aebf3"
            h.coordinator.topicStore.setBinding(b, for: pane.id)
        }

        let postsBefore = h.messaging.postedCards.count

        // Child `agy -p` spawned in Claude's Bash inherits FUGUE_PANE and fires SessionStart(startup).
        let startHandled = h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "agy",
            event: "SessionStart",
            source: "startup",
            sessionID: "agy-child-001"
        )
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertFalse(
            startHandled,
            "Cross-agent SessionStart from a child agy sub-agent must be ignored on an active Claude pane"
        )
        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsBefore,
            "Child agy SessionStart must not emit a spurious `/new` Cleared card in Claude's Feishu group"
        )
        XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "claude:e21aebf3")
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "claude:e21aebf3")
        XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)

        // Child `agy -p` finishes and fires Stop (even without session_id): must NOT mark Claude turn ended.
        let stopHandled = h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "agy",
            event: "Stop"
        )
        XCTAssertFalse(stopHandled, "Cross-agent Stop from a child agy sub-agent must be ignored")
        XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
    }

    @MainActor
    func testSameAgentChildStartupHookDoesNotEmitNewCardWhenForegroundStillHoldsPreviousSession() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearDedupWindow = 4.0
        // Foreground `agy` process is still locked on `agy:parent-1` while a detached `agy -p` fires startup.
        h.coordinator.sessionIdentityProvider = { _ in "agy:parent-1" }

        let pane = try await agentPane(in: h.model)
        pane.title = "Antigravity"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
        )
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Agy-Tab", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "agy:parent-1"
        if var b = h.coordinator.boundTopics[pane.id] {
            b.agentSessionKey = "agy:parent-1"
            h.coordinator.topicStore.setBinding(b, for: pane.id)
        }

        let postsBefore = h.messaging.postedCards.count
        _ = h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "agy",
            event: "SessionStart",
            source: "startup",
            sessionID: "agy-child-detached-2"
        )
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsBefore,
            "Detached same-agent child SessionStart must not emit `/new` while foreground session still holds parent-1"
        )
        XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "agy:parent-1")
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:parent-1")
    }

    @MainActor
    func testFeishuBoundTabRestoredViaFreshAgentAbsorbsFirstStartupHookWithoutEmittingNewCard() async throws {
        let h = try await makeHarness(flat: true)
        defer { h.model.closeAll() }
        h.coordinator.localClearDedupWindow = 4.0
        h.coordinator.sessionIdentityProvider = { _ in nil }

        let pane = try await agentPane(in: h.model)
        pane.title = "Antigravity"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
        )
        pane.restoredFreshAgent = SessionRestoreSnapshot.FreshAgent(agent: "agy", skipPermissions: true, arguments: ["--dangerously-skip-permissions"])
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Agy-Fresh", paneID: pane.id)
        // Simulate an older persisted session key and expired 5s `revivedAt` window before the fresh agent finishes booting.
        h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey = "agy:old-before-restart"
        h.coordinator.topicStore.paneStates[pane.id]?.revivedAt = Date().addingTimeInterval(-10.0)
        if var b = h.coordinator.boundTopics[pane.id] {
            b.agentSessionKey = "agy:old-before-restart"
            h.coordinator.topicStore.setBinding(b, for: pane.id)
        }

        let postsBefore = h.messaging.postedCards.count
        XCTAssertTrue(h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "agy",
            event: "SessionStart",
            source: "startup",
            sessionID: "agy-fresh-after-restart"
        ))
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsBefore,
            "First SessionStart(startup) of a freshAgent-restored tab must not emit a spurious `/new` card"
        )
        XCTAssertNil(pane.restoredFreshAgent, "restoredFreshAgent marker must be consumed after initial startup hook")
        XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.activeAgentSessionKey, "agy:agy-fresh-after-restart")
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:agy-fresh-after-restart")
    }

    @MainActor
    func testClearDoesNotReplayClearedTrackAHistoryAfterSettleWindowExpires() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }

        let oldSessionKey = "agy:e06a4214-a3ca-4a1c-9e5b-8baca1f6cb68"
        let oldHistory: [String] = [
            "> 第一轮问题",
            "",
            "  第一轮回答。",
            "",
            "> 第二轮问题",
            "",
            "  第二轮回答。",
            "",
            "> 第三轮问题",
            "",
            "  第三轮回答。",
            "",
            "> 第四轮问题",
            "",
            "  第四轮回答。"
        ]
        var screen = ""
        var trackALines: [String]? = oldHistory
        var currentSessionKey: String? = oldSessionKey
        var activeTranscript: (transcript: FeishuTrackATranscript, modifiedAt: Date)? = (
            FeishuTrackATranscript(
                userPrompt: "第四轮问题",
                assistantMarkdown: "第四轮回答。",
                thinkingPreview: nil,
                recentTools: [],
                narrationSteps: [],
                totalToolCount: 0,
                turnState: .completed,
                usage: AgentUsageSnapshot(model: "gemini-4-neon-high", inputTokens: 47_000, outputTokens: 200)
            ),
            Date()
        )
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
        h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }
        h.coordinator.transcriptExtractorProvider = { _ in activeTranscript }

        let pane = try await agentPane(in: h.model)
        pane.title = "演示项目施工预算报价核对"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "caoxi-quote-audit", paneID: pane.id)
        h.coordinator.topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = 17.0
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

        // 1. User sends `/clear` in Feishu.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        let postsAfterClear = h.messaging.postedCards.count
        let clearText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(clearText.contains("Cleared"), clearText)
        XCTAssertTrue(clearText.contains("e06a4214-a3ca-4a1c-9e5b-8baca1f6cb68"), clearText)

        // 2. Agent clears its terminal screen (chrome-only welcome screen strips to empty) while
        //    Track A briefly yields empty/nil during settle, then stale Track A from the cleared
        //    session (e.g. from the 12s FD cache) is still returned after the 2.5s settle window expires.
        trackALines = []
        screen = ""
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

        // Expire resumeSettleUntil and have the stale cleared Track A transcript appear again.
        h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
        trackALines = oldHistory
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsAfterClear,
            "Cleared session history must never replay after /clear settle window expires"
        )
        XCTAssertNil(
            h.coordinator.boundTopics[pane.id]?.agentSessionKey,
            "Stale cleared session key must not re-attach after /clear"
        )
        XCTAssertNil(
            h.coordinator.topicStore.paneStates[pane.id]?.latestUsage,
            "Cleared session usage must not leak after /clear"
        )
        XCTAssertNil(
            h.coordinator.topicStore.paneStates[pane.id]?.lastCompletedTurnElapsedSeconds,
            "Cleared session elapsed timing must not leak after /clear"
        )

        // 3. Even if `lastTrackAStream` was nil before stale multi-turn Track A arrives post-clear,
        //    transitioning to Track A must not wipe baselineLines and dump old turns.
        h.coordinator.topicStore.paneStates[pane.id]?.lastTrackAStream = nil
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(
            h.messaging.postedCards.count,
            postsAfterClear,
            "Track B -> Track A transition after /clear must not replay cleared multi-turn history"
        )

        // 4. Once the user sends a new prompt and the agent switches to a new session ID,
        //    only the new turn streams cleanly.
        _ = await h.coordinator.handleInboundEvent(groupMessage("开始新任务", mention: false))
        let freshCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
        currentSessionKey = "agy:9523c7cf-ad12-417d-aecf-42bbca225f8c"
        trackALines = ["> 开始新任务", "", "  新会话已就绪。"]
        activeTranscript = (
            FeishuTrackATranscript(
                userPrompt: "开始新任务",
                assistantMarkdown: "新会话已就绪。",
                thinkingPreview: nil,
                recentTools: [],
                narrationSteps: [],
                totalToolCount: 0,
                turnState: .completed,
                usage: AgentUsageSnapshot(model: "gemini-4-neon-high", inputTokens: 1_200, outputTokens: 80)
            ),
            Date()
        )
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        let freshPatch = try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == freshCardID })
        let freshText = Self.text(freshPatch.data)
        XCTAssertTrue(freshText.contains("新会话已就绪。"), freshText)
        XCTAssertFalse(freshText.contains("第一轮回答"), freshText)
        XCTAssertFalse(freshText.contains("第四轮回答"), freshText)
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:9523c7cf-ad12-417d-aecf-42bbca225f8c")
    }

    @MainActor
    func testClearSuppressionContractAndNoSessionKeyMultiTurnGuard() async throws {
        // 1. Unit contract for `FeishuClearedSessionSuppression`: blocks untouched cleared turns,
        //    trailing reply edits / error rows / partial writes (no new user prompt), and lifts at
        //    the exact new-turn cut index for exact continuations, rolling 4-turn windows, and
        //    key-only suppressions without transcript paths.
        let oldURL = URL(fileURLWithPath: "/tmp/brain/old-conv/.system_generated/logs/transcript_full.jsonl")
        let newURL = URL(fileURLWithPath: "/tmp/brain/new-conv/.system_generated/logs/transcript_full.jsonl")
        let oldLocation = AgentSessionLocation(agent: .agy, sessionID: "old-conv", url: oldURL)
        let newLocation = AgentSessionLocation(agent: .agy, sessionID: "new-conv", url: newURL)
        let fourTurnBaseline = [
            "> Turn 1", "", "  Answer 1.", "",
            "> Turn 2", "", "  Answer 2.", "",
            "> Turn 3", "", "  Answer 3.", "",
            "> Turn 4", "", "  Answer 4."
        ]
        let suppression = FeishuClearedSessionSuppression(
            sessionKey: oldLocation.identityKey,
            transcriptPath: oldURL.path,
            baselineTrackALines: fourTurnBaseline,
            clearedAt: Date()
        )
        XCTAssertEqual(
            suppression.evaluate(sessionKey: oldLocation.identityKey, transcriptPath: oldURL.path, renderedLines: fourTurnBaseline),
            .suppress
        )
        // Trailing edit / error notice / partial write on Turn 4 without a new user prompt stays suppressed.
        let trailingErrorWrite = fourTurnBaseline + ["", "  [Interrupted by user]"]
        XCTAssertEqual(
            suppression.evaluate(sessionKey: oldLocation.identityKey, transcriptPath: oldURL.path, renderedLines: trailingErrorWrite),
            .suppress
        )
        // Exact continuation with Turn 5 lifts at Turn 5's exact start index.
        let exactContinuation = fourTurnBaseline + ["", "> Turn 5", "", "  Answer 5."]
        XCTAssertEqual(
            suppression.evaluate(sessionKey: oldLocation.identityKey, transcriptPath: oldURL.path, renderedLines: exactContinuation),
            .liftSameSession(prefixCutIndex: fourTurnBaseline.count + 1)
        )
        // Rolling 4-turn window shift `[T2, T3, T4, T5]` lifts at Turn 5's exact start index.
        let rollingWindow = [
            "> Turn 2", "", "  Answer 2.", "",
            "> Turn 3", "", "  Answer 3.", "",
            "> Turn 4", "", "  Answer 4.", "",
            "> Turn 5", "", "  Answer 5."
        ]
        XCTAssertEqual(
            suppression.evaluate(sessionKey: oldLocation.identityKey, transcriptPath: oldURL.path, renderedLines: rollingWindow),
            .liftSameSession(prefixCutIndex: 12)
        )
        // Trailing edit on Turn 4 followed by Turn 5 still aligns by prompt sequence and cuts at Turn 5.
        let editedRollingWindow = [
            "> Turn 2", "", "  Answer 2.", "",
            "> Turn 3", "", "  Answer 3.", "",
            "> Turn 4", "", "  Answer 4. [aborted]", "",
            "> Turn 5", "", "  Answer 5."
        ]
        XCTAssertEqual(
            suppression.evaluate(sessionKey: oldLocation.identityKey, transcriptPath: oldURL.path, renderedLines: editedRollingWindow),
            .liftSameSession(prefixCutIndex: 12)
        )
        // Different session lifts immediately as `.liftNewSession`.
        XCTAssertEqual(
            suppression.evaluate(sessionKey: newLocation.identityKey, transcriptPath: newURL.path, renderedLines: ["> Fresh", "", "  Hi."]),
            .liftNewSession
        )
        // Key-only suppression (`transcriptPath == nil`) also suppresses trailing edits and lifts on Turn 5.
        let keyOnlySuppression = FeishuClearedSessionSuppression(
            sessionKey: oldLocation.identityKey,
            transcriptPath: nil,
            baselineTrackALines: fourTurnBaseline,
            clearedAt: Date()
        )
        XCTAssertEqual(
            keyOnlySuppression.evaluate(sessionKey: oldLocation.identityKey, renderedLines: trailingErrorWrite),
            .suppress
        )
        XCTAssertEqual(
            keyOnlySuppression.evaluate(sessionKey: oldLocation.identityKey, renderedLines: rollingWindow),
            .liftSameSession(prefixCutIndex: 12)
        )
        XCTAssertTrue(keyOnlySuppression.suppresses(sessionKey: "agy:old-conv"))
        XCTAssertFalse(keyOnlySuppression.suppresses(sessionKey: "agy:new-conv"))

        // 2. Defense-in-depth: even without `sessionIdentityProvider` (e.g. Feishu `/clear` on a
        //    pane whose Track B welcome screen stripped to empty and then received stale multi-turn
        //    Track A), historical turns never replay.
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        let oldHistory = [
            "> Turn 1", "", "  Answer 1.", "",
            "> Turn 2", "", "  Answer 2.", "",
            "> Turn 3", "", "  Answer 3."
        ]
        let screen = ""
        var trackALines: [String]? = oldHistory
        h.coordinator.terminalCaptureProvider = { _ in screen }
        h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
        h.coordinator.sessionIdentityProvider = nil

        let pane = try await agentPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        let postsAfterClear = h.messaging.postedCards.count

        // Simulate empty cleared screen + expired settle window + stale multi-turn Track A reappearing.
        trackALines = nil
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
        trackALines = oldHistory
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

        XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear)
    }

    @MainActor
    func testConsecutiveClearPreservesSuppressionAndInlineNewClearBlocksStaleReplay() async throws {
        // T3 + T9: Consecutive `/clear` before a new session starts must keep suppression intact,
        //          must not repeat the already-cleared session ID (nor stale `restoredAgentSessionKey`),
        //          and an explicit `/resume` back to the old session must replay 0 old cards while
        //          streaming subsequent turns cleanly.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let oldKey = "agy:old-consec-111"
            let oldHistory = [
                "> Q1", "", "  A1.", "",
                "> Q2", "", "  A2.", "",
                "> Q3", "", "  A3."
            ]
            let screen = ""
            var trackALines: [String]? = oldHistory
            let currentSessionKey: String? = oldKey
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

            let pane = try await agentPane(in: h.model)
            // Simulate a process originally launched with `--conversation launch-arg-000` that later moved to `old-consec-111`.
            pane.restoredAgentSessionKey = "agy:launch-arg-000"
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            // First `/clear` reports old-consec-111 and arms suppression.
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let firstClearText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(firstClearText.contains("old-consec-111"), firstClearText)
            let savedSuppression = try XCTUnwrap(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertEqual(savedSuppression.sessionKey, oldKey)

            // Second consecutive `/clear` while stale session key is still returned by provider.
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let secondClearText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(secondClearText.contains("Cleared"), secondClearText)
            XCTAssertFalse(secondClearText.contains("old-consec-111"), "Consecutive /clear must not repeat cleared session ID: \(secondClearText)")
            XCTAssertFalse(secondClearText.contains("launch-arg-000"), "Consecutive /clear must not fall back to stale launch session ID: \(secondClearText)")
            XCTAssertEqual(
                h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression,
                savedSuppression,
                "Consecutive /clear must preserve original suppression metadata"
            )

            // After settle expires, stale history still must not replay.
            let postsAfterSecondClear = h.messaging.postedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterSecondClear)

            // T9: Explicit `/resume` clears suppression, rebaselines the resumed old history with
            //     0 replayed cards, and streams a subsequent turn in the resumed session cleanly.
            _ = await h.coordinator.handleInboundEvent(groupMessage("/resume", mention: false))
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            let postsAfterResume = h.messaging.postedCards.count

            // Resumed old history returns after settle: must absorb as baseline (0 replay cards).
            h.coordinator.topicStore.paneStates[pane.id]?.isAwaitingResumeSelection = false
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterResume, "/resume back to cleared session must not replay old turns")

            // Follow-up turn in the resumed session streams cleanly.
            _ = await h.coordinator.handleInboundEvent(groupMessage("继续旧会话", mention: false))
            let resumedCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            trackALines = oldHistory + ["", "> 继续旧会话", "", "  已恢复并继续执行。"]
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let resumedCard = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == resumedCardID }).data)
            XCTAssertTrue(resumedCard.contains("已恢复并继续执行。"), resumedCard)
            XCTAssertFalse(resumedCard.contains("A1."), resumedCard)
            XCTAssertFalse(resumedCard.contains("A3."), resumedCard)
        }

        // T4: `/new <prompt>` (non-bare clear where `resumeSettleUntil == nil`) must suppress stale
        //     cleared history on the very first tick, capture its pre-clear baseline BEFORE delivering
        //     the prompt (so a fast reply during delivery is never absorbed into baseline), and stream
        //     only the new session's turn.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let oldKey = "agy:old-inline-new-222"
            let oldHistory = [
                "> Old 1", "", "  Old reply 1.", "",
                "> Old 2", "", "  Old reply 2.", "",
                "> Old 3", "", "  Old reply 3."
            ]
            let screen = ""
            var trackALines: [String]? = oldHistory
            var currentSessionKey: String? = oldKey
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/new 修复单测", mention: false))
            let postsAfterNew = h.messaging.postedCards.count
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil)

            // Stale old session returned immediately with no settle window: must not replay.
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterNew)

            // New session starts and produces 1 turn: must stream cleanly without old turns.
            currentSessionKey = "agy:new-inline-333"
            trackALines = ["> 修复单测", "", "  单测已修复。"]
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let lastCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(lastCard.contains("单测已修复。"), lastCard)
            XCTAssertFalse(lastCard.contains("Old reply 1."), lastCard)
            XCTAssertFalse(lastCard.contains("Old reply 3."), lastCard)
        }

        // T4b: Fast `/new <prompt>` reply written synchronously as soon as `deliverText` submits
        //      (before the confirmation card finishes sending) must NOT be absorbed into pre-clear baseline.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let oldKey = "agy:old-fast-new-444"
            let oldHistory = [
                "> Old 1", "", "  Old reply 1.", "",
                "> Old 2", "", "  Old reply 2."
            ]
            var screen = ""
            var trackALines: [String]? = oldHistory
            var currentSessionKey: String? = oldKey
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            let baseObserver = h.coordinator.textDeliveryObserver
            h.coordinator.textDeliveryObserver = { paneID, text, submit in
                baseObserver?(paneID, text, submit)
                if paneID == pane.id && text.hasPrefix("/new ") {
                    // Simulate immediate same-session or new-session reply before confirm HTTP returns.
                    currentSessionKey = "agy:fast-new-555"
                    trackALines = ["> 极速提问", "", "  极速秒回结果。"]
                    screen = "> 极速提问\n\n  极速秒回结果。"
                }
            }

            _ = await h.coordinator.handleInboundEvent(groupMessage("/new 极速提问", mention: false))
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let lastCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(lastCard.contains("极速秒回结果。"), "Fast /new reply must not be absorbed into pre-clear baseline: \(lastCard)")
            XCTAssertFalse(lastCard.contains("Old reply 1."), lastCard)
        }
    }

    @MainActor
    func testProductionDiskTrackAPathSuppressesClearedJSONLUntilNewTurnOrNewSession() async throws {
        // Exercises the real `terminalCaptureProvider == nil` off-main `Task.detached` production
        // path with real Antigravity JSONL files on disk and `AgentTranscriptTailReader.shared`.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func agyStepJSON(index: Int, type: String, content: String, model: String? = nil, inputTokens: Int? = nil) throws -> String {
            var dict: [String: Any] = ["step_index": index, "type": type, "content": content]
            if let model { dict["model"] = model }
            if let inputTokens { dict["input_tokens"] = inputTokens }
            let data = try JSONSerialization.data(withJSONObject: dict)
            return String(decoding: data, as: UTF8.self)
        }

        let oldLines = try [
            agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n第一轮旧问题\n</USER_REQUEST>"),
            agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "第一轮旧回答。"),
            agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n第二轮旧问题\n</USER_REQUEST>"),
            agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "第二轮旧回答。"),
            agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n第三轮旧问题\n</USER_REQUEST>"),
            agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "第三轮旧回答。"),
            agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\n第四轮旧问题\n</USER_REQUEST>"),
            agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "第四轮旧回答。", model: "gemini-4-neon-high", inputTokens: 47_000)
        ]

        // T5 + T8 + P0 #2a + P0 #1b:
        // - Untouched old JSONL stays suppressed after settle expires;
        // - Trailing non-prompt write (error notice + partial JSONL line) to old JSONL STILL stays suppressed;
        // - Desktop turn in a NEW JSONL arriving INSIDE the 2.5s `resumeSettleUntil` window (already idle)
        //   lifts suppression immediately, clears `resumeSettleUntil`, and streams cleanly!
        do {
            let oldJSONL = dir.appendingPathComponent("old-transcript_full.jsonl")
            try (oldLines.joined(separator: "\n") + "\n").write(to: oldJSONL, atomically: true, encoding: .utf8)
            let oldLocation = AgentSessionLocation(agent: .agy, sessionID: "old-disk-sess-1", url: oldJSONL)

            let newJSONL = dir.appendingPathComponent("new-transcript_full.jsonl")
            let newLines = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面新问题\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "新会话磁盘回复。", model: "gemini-4-neon-high", inputTokens: 1_500)
            ]
            try (newLines.joined(separator: "\n") + "\n").write(to: newJSONL, atomically: true, encoding: .utf8)
            let newLocation = AgentSessionLocation(agent: .agy, sessionID: "new-disk-sess-2", url: newJSONL)
            defer {
                AgentTranscriptTailReader.shared.evict(path: oldJSONL.path)
                AgentTranscriptTailReader.shared.evict(path: newJSONL.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let activeLocation = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: oldLocation)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
                ttl: 0.0,
                locator: { _, _, _ in activeLocation.withLock { $0 } }
            )

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(
                id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
            )
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "caoxi-quote-audit", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:old-disk-sess-1")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage)

            // Send `/clear`: records transcriptPath + baselineTrackALines of oldJSONL.
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            let suppression = try XCTUnwrap(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertEqual(suppression.transcriptPath, oldJSONL.path)
            XCTAssertFalse(suppression.baselineTrackALines.isEmpty)

            // Expire settle window while probe STILL returns untouched oldJSONL.
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Untouched cleared JSONL on disk must never replay")

            // Append a trailing non-prompt write (error notice + partial line) to oldJSONL: must STAY suppressed!
            let trailingNoise = try agyStepJSON(index: 8, type: "ERROR_MESSAGE", content: "Aborted previous turn")
                + "\n{\"step_index\":9,\"type\":\"PLANNER_RESPONSE\""
            let handle = try FileHandle(forWritingTo: oldJSONL)
            try handle.seekToEnd()
            handle.write(Data((trailingNoise + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Trailing non-prompt write to cleared JSONL must NOT lift suppression")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertNil(h.coordinator.boundTopics[pane.id]?.agentSessionKey)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage)

            // T8 + P0 #1b: Re-arm an active 2.5s `resumeSettleUntil` window, then have a fast desktop
            // turn create `newJSONL` (already idle!) within the settle window: must lift suppression,
            // clear settle, and stream Turn 1 without swallowing it!
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(2.5)
            activeLocation.withLock { $0 = newLocation }
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:new-disk-sess-2")
            let desktopCardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(desktopCardText.contains("新会话磁盘回复。"), desktopCardText)
            XCTAssertFalse(desktopCardText.contains("第一轮旧回答。"), desktopCardText)
            XCTAssertFalse(desktopCardText.contains("第四轮旧回答。"), desktopCardText)
        }

        // T7 + P0 #3: Real disk path where agent ignores `/clear` and appends Turn 5 (WITHOUT usage)
        // to the SAME old JSONL after a Feishu prompt, with `showCardUsage = true`:
        // - Suppression lifts at Turn 5's exact cut index;
        // - ONLY Turn 5 patches into freshCard (0 extra cards);
        // - Turn 4's `gemini-4-neon-high` / `47_000` usage does NOT leak into Turn 5's card footer;
        // - Once Turn 5 appends its own usage (`1_800`), footer reflects Turn 5's usage.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let sameFile = dir.appendingPathComponent("same-file-feishu-turn5.jsonl")
            try (oldLines.joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }
            let sameLocation = AgentSessionLocation(agent: .agy, sessionID: "same-disk-sess-3", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
                ttl: 0.0,
                locator: { _, _, _ in sameLocation }
            )

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(
                id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
            )
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage?.inputTokens, 47_000)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            // User sends a new Feishu prompt (creates freshCardID) and the agent appends Turn 5 WITHOUT usage.
            _ = await h.coordinator.handleInboundEvent(groupMessage("第五轮追加问题", mention: false))
            let freshCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            let postsAfterFreshCard = h.messaging.postedCards.count

            let turn5Lines = try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\n第五轮追加问题\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "第五轮追加回答。")
            ]
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((turn5Lines.joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertEqual(
                h.messaging.postedCards.count,
                postsAfterFreshCard,
                "Appending Turn 5 to the same JSONL must patch the active card without replaying Turns 1–4 as extra cards"
            )
            XCTAssertNil(
                h.coordinator.topicStore.paneStates[pane.id]?.latestUsage,
                "Turn 5 without usage must not inherit Turn 4's stale model/inputTokens"
            )
            let patchedTurn5 = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == freshCardID }).data)
            XCTAssertTrue(patchedTurn5.contains("第五轮追加回答。"), patchedTurn5)
            XCTAssertFalse(patchedTurn5.contains("第二轮旧回答。"), patchedTurn5)
            XCTAssertFalse(patchedTurn5.contains("第四轮旧回答。"), patchedTurn5)
            XCTAssertFalse(patchedTurn5.contains("gemini-4-neon-high"), "Turn 4 model must not leak into Turn 5 footer: \(patchedTurn5)")

            // Now Turn 5 writes its own usage: latestUsage updates to 1_800.
            let turn5UsageLine = try agyStepJSON(
                index: 10,
                type: "PLANNER_RESPONSE",
                content: "第五轮完成。",
                model: "gemini-4-neon-high",
                inputTokens: 1_800
            )
            let handle2 = try FileHandle(forWritingTo: sameFile)
            try handle2.seekToEnd()
            handle2.write(Data((turn5UsageLine + "\n").utf8))
            try handle2.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage?.inputTokens, 1_800)
        }

        // P0 #1a: Real disk path where agent ignores `/clear` and user sends Turn 5 FROM DESKTOP
        // (no Feishu pending prompt, `segmentCardIDs.isEmpty`, Turn 5 already idle!) appended to
        // the SAME old JSONL (rolling 4-turn window `[T2, T3, T4, T5]`):
        // - Suppression lifts with `.liftSameSession(prefixCutIndex:)` (and clears settle);
        // - ONLY Turn 5 streams as a new card (NOT swallowed by `rebaselineToCurrentHistory`,
        //   and Turns 1–4 are NOT replayed!).
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let sameFile = dir.appendingPathComponent("same-file-desktop-turn5.jsonl")
            try (oldLines.joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }
            let sameLocation = AgentSessionLocation(agent: .agy, sessionID: "same-disk-desktop-4", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
                ttl: 0.0,
                locator: { _, _, _ in sameLocation }
            )

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(
                id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
            )
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count

            // Desktop user sends Turn 5 (no Feishu prompt, pane already idle) directly in the same JSONL.
            let turn5Lines = try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面第五轮问题\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "桌面第五轮完整回复。")
            ]
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((turn5Lines.joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertEqual(
                h.messaging.postedCards.count,
                postsAfterClear + 1,
                "Desktop Turn 5 on same JSONL must post exactly 1 card (neither swallowed nor replaying Turns 1–4)"
            )
            let turn5Card = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(turn5Card.contains("桌面第五轮完整回复。"), turn5Card)
            XCTAssertFalse(turn5Card.contains("第二轮旧回答。"), turn5Card)
            XCTAssertFalse(turn5Card.contains("第三轮旧回答。"), turn5Card)
            XCTAssertFalse(turn5Card.contains("第四轮旧回答。"), turn5Card)
        }
    }

    @MainActor
    func testDesktopClearSessionSwitchResetsStaleStateAndLateStopHookIsIgnored() async throws {
        // P1 #4: True desktop `/clear` (never invokes Feishu `/clear`, same foregroundGroup):
        //        when session identity switches from `agy:old-desk-1` to `agy:new-desk-2` while
        //        the new transcript file does not exist yet (`trackALines == nil`), all stale state
        //        (`lastTrackAStream`, `latestUsage`, `lastCompletedTurnElapsedSeconds`, `hookTurnEndedAt`,
        //        `lastSessionLocation`) is cleared, 0 old cards replay, and the next turn in
        //        `agy:new-desk-2` streams cleanly (even within the 2.5s settle window).
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }

            let oldHistory = [
                "> 旧桌面问题 1", "", "  旧桌面回答 1。", "",
                "> 旧桌面问题 2", "", "  旧桌面回答 2。"
            ]
            var screen = ""
            var trackALines: [String]? = oldHistory
            var currentSessionKey: String? = "agy:old-desk-1"
            var activeTranscript: (transcript: FeishuTrackATranscript, modifiedAt: Date)? = (
                FeishuTrackATranscript(
                    userPrompt: "旧桌面问题 2",
                    assistantMarkdown: "旧桌面回答 2。",
                    thinkingPreview: nil,
                    recentTools: [],
                    narrationSteps: [],
                    totalToolCount: 0,
                    turnState: .completed,
                    usage: AgentUsageSnapshot(model: "gemini-4-neon-high", inputTokens: 32_000, outputTokens: 120)
                ),
                Date()
            )
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }
            h.coordinator.transcriptExtractorProvider = { _ in activeTranscript }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            h.coordinator.topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = 17.0
            h.coordinator.topicStore.paneStates[pane.id, default: FeishuPaneState()].hookTurnEndedAt = Date()
            h.coordinator.topicStore.recordTrackedTranscriptLocation(
                AgentSessionLocation(agent: .agy, sessionID: "old-desk-1", url: URL(fileURLWithPath: "/tmp/old-desk-1.jsonl")),
                paneID: pane.id,
                programName: "agy",
                pid: pane.controlMetrics.pid,
                foregroundGroup: pane.foregroundGroup
            )
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:old-desk-1")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage)
            let postsBeforeDesktopClear = h.messaging.postedCards.count

            // User types `/clear` directly in the desktop terminal: session switches to `agy:new-desk-2`,
            // no new transcript file exists yet (`trackALines = nil`), screen clears.
            currentSessionKey = "agy:new-desk-2"
            trackALines = nil
            activeTranscript = nil
            screen = ""
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            XCTAssertEqual(h.messaging.postedCards.count, postsBeforeDesktopClear, "Desktop /clear must not post old cards")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.lastTrackAStream)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.lastCompletedTurnElapsedSeconds)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.lastSessionLocation)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:new-desk-2")

            // Next desktop turn in `agy:new-desk-2` creates its transcript (within 2.5s settle) and streams cleanly.
            trackALines = ["> 新桌面问题", "", "  新桌面回答。"]
            activeTranscript = (
                FeishuTrackATranscript(
                    userPrompt: "新桌面问题",
                    assistantMarkdown: "新桌面回答。",
                    thinkingPreview: nil,
                    recentTools: [],
                    narrationSteps: [],
                    totalToolCount: 0,
                    turnState: .completed,
                    usage: nil
                ),
                Date()
            )
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsBeforeDesktopClear + 1)
            let newDesktopCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(newDesktopCard.contains("新桌面回答。"), newDesktopCard)
            XCTAssertFalse(newDesktopCard.contains("旧桌面回答 1。"), newDesktopCard)
            XCTAssertFalse(newDesktopCard.contains("gemini-4-neon-high"), newDesktopCard)
        }

        // P1 #6: Late `Stop` hook arriving after `/clear` (while suppression is active and no post-clear
        //        turn has started OR even after a new Feishu prompt is submitted before any post-clear
        //        output/working signal has been observed) must be ignored and must NOT prematurely end
        //        the new turn or close an active Ask question.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let screen = ""
            let trackALines: [String]? = ["> Q1", "", "  A1."]
            let currentSessionKey: String? = "agy:old-hook-1"
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)

            // 1. Late Stop immediately after `/clear`.
            let handledBeforePrompt = h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop")
            XCTAssertFalse(handledBeforePrompt, "Late Stop hook from a cleared turn must be ignored")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)

            // 2. User submits a new Feishu prompt while suppression is still armed and no post-clear
            //    working/output has been observed yet: a late Stop from the aborted old turn must
            //    STILL be ignored and must not mark the new turn completed.
            _ = await h.coordinator.handleInboundEvent(groupMessage("开始新轮次", mention: false))
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.pendingTurnPrompt, "开始新轮次")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)

            let handledAfterPrompt = h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop")
            XCTAssertFalse(handledAfterPrompt, "Late old Stop hook after new prompt submission (before any post-clear output) must be ignored")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertNotNil(
                h.coordinator.boundTopics[pane.id]?.pendingCompletionNotifyOpenID,
                "Late old Stop hook must not prematurely complete the brand-new turn"
            )
        }
    }

    @MainActor
    func testClearRound2CounterexamplesDiskBoundariesEmptyNewFileMultiTurnUnbindAndSingleTurnResume() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-r2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func agyStepJSON(index: Int, type: String, content: String, model: String? = nil, inputTokens: Int? = nil) throws -> String {
            var dict: [String: Any] = ["step_index": index, "type": type, "content": content]
            if let model { dict["model"] = model }
            if let inputTokens { dict["input_tokens"] = inputTokens }
            let data = try JSONSerialization.data(withJSONObject: dict)
            return String(decoding: data, as: UTF8.self)
        }

        // R2-P0 #1: New session appears as an EMPTY 0-byte JSONL first (within 2.5s settle),
        //           then finishes Turn 1 (already idle) STILL inside the 2.5s settle window:
        //           suppression must stay armed while empty so Turn 1 lifts and streams (not swallowed!).
        do {
            let oldJSONL = dir.appendingPathComponent("r2-p0-1-old.jsonl")
            let oldSteps = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n旧问题\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "旧回答。")
            ]
            try (oldSteps.joined(separator: "\n") + "\n").write(to: oldJSONL, atomically: true, encoding: .utf8)
            let newJSONL = dir.appendingPathComponent("r2-p0-1-new.jsonl")
            try Data().write(to: newJSONL)
            defer {
                AgentTranscriptTailReader.shared.evict(path: oldJSONL.path)
                AgentTranscriptTailReader.shared.evict(path: newJSONL.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let oldLoc = AgentSessionLocation(agent: .agy, sessionID: "r2-old-1", url: oldJSONL)
            let newLoc = AgentSessionLocation(agent: .agy, sessionID: "r2-new-1", url: newJSONL)
            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: oldLoc)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
                ttl: 0.0,
                locator: { _, _, _ in activeLoc.withLock { $0 } }
            )

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count

            // Tick 1: brand-new empty JSONL appears while settle is active.
            activeLoc.withLock { $0 = newLoc }
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear)
            XCTAssertNotNil(
                h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression,
                "Empty new transcript must not prematurely drop suppression before renderable content appears"
            )

            // Tick 2: Turn 1 writes completely (already idle!) STILL inside the 2.5s settle window.
            let turn1Steps = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n新会话首轮\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "空文件后的完整首轮回答。")
            ]
            try (turn1Steps.joined(separator: "\n") + "\n").write(to: newJSONL, atomically: true, encoding: .utf8)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1)
            let cardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(cardText.contains("空文件后的完整首轮回答。"), cardText)
            XCTAssertFalse(cardText.contains("旧回答。"), cardText)
        }

        // R2-P0 #2a: Two desktop turns (`T5`, `T6`) arrive in a SINGLE sync tick on the same file
        //            (`[T3, T4, T5, T6]`): neither turn may be swallowed by the generic `count >= 2`
        //            multi-turn guard, and Turns 1–4 must NOT replay.
        do {
            let sameFile = dir.appendingPathComponent("r2-p0-2a-two-turns.jsonl")
            let fourTurns = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nT1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "Ans1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nT2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "Ans2"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\nT3\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "Ans3"),
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\nT4\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "Ans4")
            ]
            try (fourTurns.joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let loc = AgentSessionLocation(agent: .agy, sessionID: "r2-same-2a", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count

            let t5t6 = try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\nT5\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "Ans5"),
                agyStepJSON(index: 10, type: "USER_INPUT", content: "<USER_REQUEST>\nT6\n</USER_REQUEST>"),
                agyStepJSON(index: 11, type: "PLANNER_RESPONSE", content: "Ans6")
            ]
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((t5t6.joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let newCards = h.messaging.postedCards.dropFirst(postsAfterClear).map { Self.text($0.data) }
            let joined = newCards.joined(separator: "\n")
            XCTAssertFalse(newCards.isEmpty, "T5 and T6 arriving in one tick must NOT be swallowed")
            XCTAssertTrue(joined.contains("Ans5"), joined)
            XCTAssertTrue(joined.contains("Ans6"), joined)
            XCTAssertFalse(joined.contains("Ans3"), joined)
            XCTAssertFalse(joined.contains("Ans4"), joined)
        }

        // R2-P0 #2b: Desktop T5 lands on disk, then Feishu T6 arrives BEFORE the periodic sync tick:
        //            T5 is flushed cleanly (0 replay of T1–T4) and T6 gets its own card with ONLY T6.
        do {
            let sameFile = dir.appendingPathComponent("r2-p0-2b-t5-then-feishu-t6.jsonl")
            let fourTurns = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nT1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "Ans1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nT2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "Ans2"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\nT3\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "Ans3"),
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\nT4\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "Ans4")
            ]
            try (fourTurns.joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let loc = AgentSessionLocation(agent: .agy, sessionID: "r2-same-2b", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count

            // Desktop T5 lands on disk before any periodic sync tick runs.
            let t5 = try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面T5\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "桌面第五轮回答。")
            ]
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((t5.joined(separator: "\n") + "\n").utf8))
            try handle.close()

            // Feishu T6 arrives BEFORE sync tick!
            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T6", mention: false))
            let t6CardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            let cardsAfterT6Inbound = h.messaging.postedCards.dropFirst(postsAfterClear).map { Self.text($0.data) }
            XCTAssertTrue(cardsAfterT6Inbound.contains { $0.contains("桌面第五轮回答。") }, "Unsynced desktop T5 should be flushed cleanly before T6")
            XCTAssertFalse(cardsAfterT6Inbound.joined().contains("Ans4"), "Pre-clear T1–T4 must never replay")

            let t6 = try [
                agyStepJSON(index: 10, type: "USER_INPUT", content: "<USER_REQUEST>\n飞书T6\n</USER_REQUEST>"),
                agyStepJSON(index: 11, type: "PLANNER_RESPONSE", content: "飞书第六轮回答。")
            ]
            let handle2 = try FileHandle(forWritingTo: sameFile)
            try handle2.seekToEnd()
            handle2.write(Data((t6.joined(separator: "\n") + "\n").utf8))
            try handle2.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let t6Patch = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == t6CardID }).data)
            XCTAssertTrue(t6Patch.contains("飞书第六轮回答。"), t6Patch)
            XCTAssertFalse(t6Patch.contains("桌面第五轮回答。"), t6Patch)
            XCTAssertFalse(t6Patch.contains("Ans4"), t6Patch)
        }

        // R2-P0 #3: Byte-offset turn boundaries defeat all 3 identical-text & empty-baseline counterexamples:
        //   (3a) 4 identical turns ("继续"/"好") -> `/clear` -> Turn 4 edited ("已中止") -> 0 replay;
        //   (3b) Same file genuinely appends a 5th identical turn ("继续"/"好") -> 1 card;
        //   (3c) Old 1-turn JSONL on disk with empty pre-clear `lastTrackAStream` -> 0 replay.
        do {
            let identicalFile = dir.appendingPathComponent("r2-p0-3-identical.jsonl")
            let fourIdentical = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "好")
            ]
            try (fourIdentical.joined(separator: "\n") + "\n").write(to: identicalFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: identicalFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let loc = AgentSessionLocation(agent: .agy, sessionID: "r2-ident-3", url: identicalFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)

            // (3a) Append trailing edit/notice to Turn 4 (NO new USER_INPUT): must STAY suppressed (0 replay)!
            let editTurn4 = try agyStepJSON(index: 8, type: "PLANNER_RESPONSE", content: "已中止")
            let h1 = try FileHandle(forWritingTo: identicalFile)
            try h1.seekToEnd()
            h1.write(Data((editTurn4 + "\n").utf8))
            try h1.close()
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Editing Turn 4 among 4 identical turns must not lift suppression")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)

            // (3b) Now genuinely append a 5th identical turn ("继续" / "好"): byte offset >= baseline -> MUST post 1 card!
            let turn5Identical = try [
                agyStepJSON(index: 9, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 10, type: "PLANNER_RESPONSE", content: "好")
            ]
            let h2 = try FileHandle(forWritingTo: identicalFile)
            try h2.seekToEnd()
            h2.write(Data((turn5Identical.joined(separator: "\n") + "\n").utf8))
            try h2.close()
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1, "Genuine 5th identical turn must lift via byte offset and post 1 card")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
        }

        // (3c) Empty pre-clear `lastTrackAStream` with an existing 1-turn JSONL on disk -> 0 replay!
        do {
            let oneTurnFile = dir.appendingPathComponent("r2-p0-3c-empty-baseline.jsonl")
            let oneTurn = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n旧单轮\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "旧单轮回复。")
            ]
            try (oneTurn.joined(separator: "\n") + "\n").write(to: oneTurnFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: oneTurnFile.path) }

            let stamp = try XCTUnwrap(AgentTranscriptTailReader.fileInodeAndSize(atPath: oneTurnFile.path))
            let reading = try XCTUnwrap(AgentTranscriptTailReader.shared.read(
                AgentSessionLocation(agent: .agy, sessionID: "r2-empty-3c", url: oneTurnFile),
                includeSummary: false
            ))
            let suppression = FeishuClearedSessionSuppression(
                sessionKey: "agy:r2-empty-3c",
                transcriptPath: oneTurnFile.path,
                baselineTrackALines: [],
                baselineFileInode: stamp.inode,
                baselineCommittedOffset: stamp.size,
                clearedAt: Date()
            )
            XCTAssertEqual(
                suppression.evaluate(
                    sessionKey: "agy:r2-empty-3c",
                    transcriptPath: oneTurnFile.path,
                    renderedLines: reading.lines,
                    fileInode: reading.fileInode,
                    committedOffset: reading.committedOffset,
                    renderedTurnStartOffsets: reading.renderedTurnStartOffsets
                ),
                .suppress,
                "Old 1-turn file with empty baselineTrackALines must remain suppressed via baselineCommittedOffset"
            )
            // Text-only empty baseline must also suppress rather than guessing.
            let keyOnlyEmpty = FeishuClearedSessionSuppression(
                sessionKey: "agy:r2-empty-3c",
                transcriptPath: nil,
                baselineTrackALines: [],
                clearedAt: Date()
            )
            XCTAssertEqual(
                keyOnlyEmpty.evaluate(sessionKey: "agy:r2-empty-3c", renderedLines: ["> 旧单轮", "", "  旧单轮回复。"]),
                .suppress
            )
        }

        // R2-P1 #1: Production desktop `/clear` jumping DIRECTLY to a freshly written 1-turn new JSONL
        //           (NO intermediate nil frame!) on a NORMAL tick (`force: false`): bypasses idle
        //           revision skip via `lastDesktopInteractionAt`, clears old usage/timing, and streams
        //           Turn 1 cleanly (NOT swallowed by `sessionSwitched && didReplaceTopOriginWithoutScrollShift`).
        do {
            let oldJSONL = dir.appendingPathComponent("r2-p1-1-old.jsonl")
            let oldSteps = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n旧轮1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "旧答1。", model: "gemini-4-neon-high", inputTokens: 47_000)
            ]
            try (oldSteps.joined(separator: "\n") + "\n").write(to: oldJSONL, atomically: true, encoding: .utf8)
            let newJSONL = dir.appendingPathComponent("r2-p1-1-new.jsonl")
            defer {
                AgentTranscriptTailReader.shared.evict(path: oldJSONL.path)
                AgentTranscriptTailReader.shared.evict(path: newJSONL.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let oldLoc = AgentSessionLocation(agent: .agy, sessionID: "r2-desk-old", url: oldJSONL)
            let newLoc = AgentSessionLocation(agent: .agy, sessionID: "r2-desk-new", url: newJSONL)
            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: oldLoc)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
                ttl: 0.0,
                locator: { _, _, _ in activeLoc.withLock { $0 } }
            )

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:r2-desk-old")
            // Backdate `lastSessionObservedAt` slightly so the newly written file's mtime is strictly newer.
            h.coordinator.topicStore.paneStates[pane.id]?.lastSessionObservedAt = Date().addingTimeInterval(-2.0)
            let postsBeforeSwitch = h.messaging.postedCards.count

            // User types `/clear` + Turn 1 on desktop; new JSONL is written freshly, NO nil frame occurs.
            let newSteps = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面直切新问\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "桌面直切新回答。")
            ]
            try (newSteps.joined(separator: "\n") + "\n").write(to: newJSONL, atomically: true, encoding: .utf8)
            pane.markDesktopInteraction()
            activeLoc.withLock { $0 = newLoc }

            // Normal tick (`force: false`) even with unchanged terminal revision!
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: false, allowCreateTopic: false)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.agentSessionKey, "agy:r2-desk-new")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.latestUsage)
            XCTAssertEqual(h.messaging.postedCards.count, postsBeforeSwitch + 1, "Fresh desktop 1-turn new session on normal tick must stream cleanly")
            let cardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(cardText.contains("桌面直切新回答。"), cardText)
            XCTAssertFalse(cardText.contains("旧答1。"), cardText)
            XCTAssertFalse(cardText.contains("gemini-4-neon-high"), cardText)
        }

        // R2-P1 #3a: Unbinding the group while `/clear` confirmation card HTTP is suspended must NOT
        //            resurrect the binding when HTTP finishes; AND
        // R2-P1 #3b: Bare `/clear` post-HTTP echo absorption must NOT swallow legitimate desktop Track B
        //            output that arrived during the HTTP await.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            XCTAssertNotNil(h.coordinator.boundTopics[pane.id])

            let enteredHTTP = XCTestExpectation(description: "entered clear confirm HTTP")
            let resumeGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            h.messaging.onPostCard = { data in
                if Self.text(data).contains("Cleared") {
                    await withCheckedContinuation { cont in
                        resumeGate.withLock { $0 = cont }
                        enteredHTTP.fulfill()
                    }
                }
            }

            let clearTask = Task {
                _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            }
            await fulfillment(of: [enteredHTTP], timeout: 2.0)

            // Unbind while confirmation HTTP is suspended!
            await h.coordinator.unbindGroupFromTabMenu(chatID: Self.group)
            XCTAssertNil(h.coordinator.boundTopics[pane.id])

            // Let confirmation HTTP return.
            resumeGate.withLock { $0 }?.resume()
            await clearTask.value

            XCTAssertNil(h.coordinator.boundTopics[pane.id], "Unbound topic must never be resurrected when /clear confirmation HTTP finishes")
            XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))

            // Unit check for `bareClearEchoBaseline`: absorbs echo only, never swallows desktop Track B lines.
            XCTAssertEqual(
                FeishuBridgeTopicSharing.bareClearEchoBaseline(preClear: ["old"], postClear: ["old", "/clear"]),
                ["old", "/clear"]
            )
            XCTAssertEqual(
                FeishuBridgeTopicSharing.bareClearEchoBaseline(preClear: ["old"], postClear: ["old", "/clear", "> 桌面问题", "  桌面回答"]),
                ["old", "/clear"]
            )
            XCTAssertNil(
                FeishuBridgeTopicSharing.bareClearEchoBaseline(preClear: ["old"], postClear: ["> 桌面问题", "  桌面回答"])
            )
        }

        // R2-P1 #4 (T9 single-turn `/resume <old-id>`): Real inbound `/clear` -> `/resume old-single-1`
        //           where the resumed session has ONLY 1 turn and becomes readable AFTER settle expires:
        //           0 replay cards, then follow-up prompt streams exactly 1 card.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let singleTurnOld = ["> 单轮旧问题", "", "  单轮旧回答。"]
            let screen = ""
            var trackALines: [String]? = singleTurnOld
            let currentKey: String? = "agy:old-single-1"
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("/resume old-single-1", mention: false))
            let postsAfterResumeConfirm = h.messaging.postedCards.count

            // Expire settle window BEFORE the single-turn resumed session becomes readable.
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(
                h.messaging.postedCards.count,
                postsAfterResumeConfirm,
                "Single-turn `/resume <id>` becoming readable after settle must replay 0 cards"
            )

            // Follow-up prompt in the resumed single-turn session streams cleanly.
            _ = await h.coordinator.handleInboundEvent(groupMessage("继续单轮会话", mention: false))
            let freshCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            let postsAfterFollowUpPrompt = h.messaging.postedCards.count
            trackALines = singleTurnOld + ["", "> 继续单轮会话", "", "  单轮续聊回答。"]
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterFollowUpPrompt)
            let followUpCard = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == freshCardID }).data)
            XCTAssertTrue(followUpCard.contains("单轮续聊回答。"), followUpCard)
            XCTAssertFalse(followUpCard.contains("单轮旧回答。"), followUpCard)
        }
    }

    @MainActor
    func testClearRound3CounterexamplesAtomicReplaceCodeFenceDualNewTurnsTickLoopAndDualRoot() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-r3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func agyStepJSON(index: Int, type: String, content: String) throws -> String {
            let dict: [String: Any] = ["step_index": index, "type": type, "content": content]
            let data = try JSONSerialization.data(withJSONObject: dict)
            return String(decoding: data, as: UTF8.self)
        }

        // R3-P0 #1a + #1b:
        //   (1a) Atomically replacing the old 4-turn JSONL with the exact same 4 turns (new inode!)
        //        must STILL replay 0 cards;
        //   (1b) When Turn 4 leaves an unclosed Markdown code fence (` ```swift `) and Turn 5 is
        //        appended, structural builder line indices cut cleanly at Turn 5 (zero Turn 1–4 leak).
        do {
            let oldFile = dir.appendingPathComponent("r3-p0-1-fence-and-atomic.jsonl")
            let fourTurnsWithUnclosedFence = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nT1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "OldAns1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nT2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "OldAns2"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\nT3\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "OldAns3"),
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\nT4\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "OldAns4:\n```swift\nlet unclosedFence = true")
            ]
            let payload = fourTurnsWithUnclosedFence.joined(separator: "\n") + "\n"
            try payload.write(to: oldFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: oldFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let loc = AgentSessionLocation(agent: .agy, sessionID: "r3-atomic-1", url: oldFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)

            // (1a) Atomic replace with the exact same 4 turns (new inode!).
            let tmpFile = dir.appendingPathComponent("r3-atomic-tmp.jsonl")
            try payload.write(to: tmpFile, atomically: false, encoding: .utf8)
            _ = try FileManager.default.replaceItemAt(oldFile, withItemAt: tmpFile)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Atomic replacement of identical 4 turns must replay 0 cards")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)

            // (1b) Now append Turn 5 right after the unclosed Markdown code fence in Turn 4.
            let t5 = try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\nT5围栏后\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "第五轮围栏后回答。")
            ]
            let handle = try FileHandle(forWritingTo: oldFile)
            try handle.seekToEnd()
            handle.write(Data((t5.joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1)
            let cardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(cardText.contains("第五轮围栏后回答。"), cardText)
            XCTAssertFalse(cardText.contains("unclosedFence"), "Unclosed fence in Turn 4 must not leak Turn 4 into Turn 5: \(cardText)")
            XCTAssertFalse(cardText.contains("OldAns3"), cardText)
        }

        // R3-P0 #2: New session JSONL already contains TWO turns `[T1, T2]` on its first readable
        //           tick after `/clear`: BOTH new turns must stream (neither swallowed as history!).
        do {
            let oldFile = dir.appendingPathComponent("r3-p0-2-old.jsonl")
            let newFile = dir.appendingPathComponent("r3-p0-2-new-two.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n旧问\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "旧答。")
            ].joined(separator: "\n") + "\n").write(to: oldFile, atomically: true, encoding: .utf8)
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n新问一\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "新文件首轮回答。"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n新问二\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "新文件第二轮回答。")
            ].joined(separator: "\n") + "\n").write(to: newFile, atomically: true, encoding: .utf8)
            defer {
                AgentTranscriptTailReader.shared.evict(path: oldFile.path)
                AgentTranscriptTailReader.shared.evict(path: newFile.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let oldLoc = AgentSessionLocation(agent: .agy, sessionID: "r3-p02-old", url: oldFile)
            let newLoc = AgentSessionLocation(agent: .agy, sessionID: "r3-p02-new", url: newFile)
            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: oldLoc)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in activeLoc.withLock { $0 } })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count

            activeLoc.withLock { $0 = newLoc }
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            let posted = h.messaging.postedCards.dropFirst(postsAfterClear).map { Self.text($0.data) }.joined(separator: "\n")
            XCTAssertTrue(posted.contains("新文件首轮回答。"), "First turn of 2-turn new file must not be swallowed: \(posted)")
            XCTAssertTrue(posted.contains("新文件第二轮回答。"), "Second turn of 2-turn new file must not be swallowed: \(posted)")
            XCTAssertFalse(posted.contains("旧答。"), posted)
        }

        // R3-P0 #3: Pausable bare `/clear` HTTP where legitimate desktop Track B output completes
        //           (already idle!) while confirmation HTTP is suspended: post-HTTP must NOT re-arm
        //           `resumeSettleUntil`, and the next normal sync MUST deliver the desktop reply.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            var screen = "> 旧桌面问\n\n  旧桌面答。"
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in nil }
            h.coordinator.sessionIdentityProvider = { _ in "agy:r3-p03-old" }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            let enteredHTTP = XCTestExpectation(description: "entered bare clear HTTP")
            let resumeGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            h.messaging.onPostCard = { data in
                if Self.text(data).contains("Cleared") {
                    await withCheckedContinuation { cont in
                        resumeGate.withLock { $0 = cont }
                        enteredHTTP.fulfill()
                    }
                }
            }

            let clearTask = Task {
                _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            }
            await fulfillment(of: [enteredHTTP], timeout: 2.0)

            // Desktop user runs and finishes a Track B turn while confirmation HTTP is in flight!
            screen = "> 旧桌面问\n\n  旧桌面答。\n/clear\n> 桌面新问题\n\n  确认期间完成的桌面回答。"
            resumeGate.withLock { $0 }?.resume()
            await clearTask.value

            XCTAssertNil(
                h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil,
                "Post-HTTP bare /clear must not re-arm settle when non-echo desktop output already arrived"
            )
            let postsAfterClear = h.messaging.postedCards.count
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1)
            let desktopCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(desktopCard.contains("确认期间完成的桌面回答。"), desktopCard)
            XCTAssertFalse(desktopCard.contains("旧桌面答。"), desktopCard)
        }

        // R3-P1 #1a + #1b:
        //   (1a) Two consecutive Feishu prompts (T5 then T6 before tick): T5 is sealed into its
        //        OWN working card ONCE (zero duplicate sealed card);
        //   (1b) Flush failure on unsynced desktop T5 before Feishu T6: T5 is kept unbaselined and
        //        recovered on the next sync instead of being silently swallowed.
        do {
            // (1a) Consecutive Feishu T5 -> T6 before tick.
            let sameFile = dir.appendingPathComponent("r3-p1-1a-consec-feishu.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nT1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "Old1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nT2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "Old2")
            ].joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r3-p1-1a", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T5", mention: false))
            let t5CardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            let postsAfterT5Working = h.messaging.postedCards.count

            // T5 completes on disk before any sync tick runs; Feishu T6 arrives immediately!
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n飞书T5\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "飞书T5唯一回复。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T6", mention: false))
            // Must NOT post an extra sealed card for T5 (only 1 new working card for T6!).
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterT5Working + 1, "Feishu T5 must seal into its own working card without posting a duplicate card")
            let t5SealedPatch = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == t5CardID }).data)
            XCTAssertTrue(t5SealedPatch.contains("飞书T5唯一回复。"), t5SealedPatch)
            XCTAssertFalse(t5SealedPatch.contains("Old2"), t5SealedPatch)
        }

        do {
            // (1b) Unsynced desktop T5 flush fails before Feishu T6 -> recovered on next sync!
            let sameFile = dir.appendingPathComponent("r3-p1-1b-flush-fail.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nT1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "Old1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nT2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "Old2")
            ].joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r3-p1-1b", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))

            // Desktop T5 lands before tick.
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面T5\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "失败后仍须恢复的T5。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            // Force desktop T5 flush retries (3 attempts in sendSessionCardWithRetry) to fail, then allow T6 card!
            h.messaging.failSend(.post, call: 1, times: 3, with: MockFeishuMessaging.rejection)
            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T6", mention: false))
            let t6CardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)

            let handle2 = try FileHandle(forWritingTo: sameFile)
            try handle2.seekToEnd()
            handle2.write(Data((try [
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\n飞书T6\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "飞书T6正文。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle2.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let t6Patches = h.messaging.patchedCards.filter { $0.messageID == t6CardID }.map { Self.text($0.data) }.joined(separator: "\n")
            XCTAssertTrue(t6Patches.contains("飞书T6正文。"), t6Patches)
            XCTAssertFalse(t6Patches.contains("失败后仍须恢复的T5。"), "T6 working card must NEVER contain failed desktop T5 text: \(t6Patches)")
            let nonT6Cards = h.messaging.postedCards.filter { $0.id != t6CardID }.map { Self.text($0.data) }
            let t5RecoveryMatches = nonT6Cards.filter { $0.contains("失败后仍须恢复的T5。") }
            XCTAssertEqual(t5RecoveryMatches.count, 1, "Failed desktop T5 must be recovered exactly once in its own independent card")
            XCTAssertFalse(nonT6Cards.joined().contains("Old2"))
        }

        // R3-P1 #2: Outer `tickStreamingLoop()` on a previously `/resume`d pane (retaining `revivedAt`)
        //           followed by desktop `/clear` jumping straight to a freshly written 1-turn JSONL
        //           (idle, unchanged terminal revision): must stream 1 card via outer tick!
        do {
            let oldFile = dir.appendingPathComponent("r3-p1-2-resumed-old.jsonl")
            let newFile = dir.appendingPathComponent("r3-p1-2-fresh-new.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n恢复旧问\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "恢复旧答。")
            ].joined(separator: "\n") + "\n").write(to: oldFile, atomically: true, encoding: .utf8)
            defer {
                AgentTranscriptTailReader.shared.evict(path: oldFile.path)
                AgentTranscriptTailReader.shared.evict(path: newFile.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let oldLoc = AgentSessionLocation(agent: .agy, sessionID: "r3-tick-old", url: oldFile)
            let newLoc = AgentSessionLocation(agent: .agy, sessionID: "r3-tick-new", url: newFile)
            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: oldLoc)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in activeLoc.withLock { $0 } })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            // First run `/resume` so `revivedAt` is populated and resumed history is absorbed.
            _ = await h.coordinator.handleInboundEvent(groupMessage("/resume r3-tick-old", mention: false))
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.revivedAt)
            XCTAssertEqual(h.coordinator.topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline, false)

            // Backdate prior timestamps so the newly created file is strictly newer.
            let earlier = Date().addingTimeInterval(-3.0)
            h.coordinator.topicStore.paneStates[pane.id]?.revivedAt = earlier
            h.coordinator.topicStore.paneStates[pane.id]?.lastSessionObservedAt = earlier
            let postsBeforeDesktopClear = h.messaging.postedCards.count

            // Desktop `/clear` + Turn 1 written directly to newFile (NO nil frame, idle pane, same terminalGeneration).
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n外层Tick桌面新问\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "外层Tick桌面首轮回答。")
            ].joined(separator: "\n") + "\n").write(to: newFile, atomically: true, encoding: .utf8)
            pane.markDesktopInteraction()
            activeLoc.withLock { $0 = newLoc }

            // Drive from the OUTER `tickStreamingLoop()`!
            await h.coordinator.syncEngine.tickStreamingLoop()
            XCTAssertEqual(h.messaging.postedCards.count, postsBeforeDesktopClear + 1, "Outer tickStreamingLoop must detect desktop clear on a previously resumed pane and stream Turn 1")
            let outerCard = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(outerCard.contains("外层Tick桌面首轮回答。"), outerCard)
            XCTAssertFalse(outerCard.contains("恢复旧答。"), outerCard)
        }

        // R3-P1 #3: Late `Stop` hook AFTER new prompt + 1 sync tick with `intrinsicState == .working`
        //           (writing `lastTurnOutputAt` with NO real reply text yet) must STILL be ignored;
        //           once real post-clear reply text renders, the genuine new `Stop` hook is accepted.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            var screen = ""
            var trackALines: [String]? = ["> OldQ", "", "  OldA."]
            var currentKey: String? = "agy:r3-stop-old"
            h.coordinator.terminalCaptureProvider = { _ in screen }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("新问题", mention: false))

            // 1 sync tick with `intrinsicState == .working` (spinner only, NO substantive reply text).
            screen = "✽ Working… (esc to interrupt)"
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.lastTurnOutputAt)

            // Late old `Stop` arrives AFTER that working sync tick -> must STILL be ignored!
            XCTAssertFalse(
                h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop"),
                "Late old Stop after working-only sync tick (no real new reply yet) must still be ignored"
            )
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)

            // Now real post-clear reply renders -> genuine new `Stop` hook MUST be accepted!
            currentKey = "agy:r3-stop-new"
            trackALines = ["> 新问题", "", "  真正的后清空回答。"]
            screen = ""
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertTrue(
                h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop"),
                "Genuine new Stop hook after real post-clear reply output must be accepted"
            )
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
        }

        // R3-P1 #4: Shared dual-root topic (DM topic shared to group): sending `/clear` and
        //           `/resume old-dual-1` from the ORIGINAL DM root must complete state updates
        //           (not bail out because stored primary root is the group root!).
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let oldHistory = ["> 双根旧问", "", "  双根旧答。"]
            var trackALines: [String]? = oldHistory
            let currentKey: String? = "agy:old-dual-1"
            h.coordinator.terminalCaptureProvider = { _ in "" }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentKey }

            let pane = try await agentPane(in: h.model)
            // Bind DM topic first, then record a shared group root as primary `rootMessageID` while
            // keeping the original DM root in `rootChatsByMessageID` / `rootChatTypesByMessageID`.
            let dmRoot = "om_dm_root_dual"
            let groupRoot = "om_group_root_dual"
            var binding = FeishuTopicBinding(
                paneID: pane.id,
                blockID: "block:" + pane.id.uuidString.lowercased(),
                rootMessageID: groupRoot,
                streamingMessageID: groupRoot,
                workspaceName: h.model.workspaceName,
                tabTitle: "Team",
                agentName: "Antigravity",
                displayPath: "/tmp",
                activityState: .idle,
                lastSignature: "",
                lastUpdatedAt: Date(),
                chatID: Self.group,
                chatType: "group",
                notifyOpenID: Self.owner
            )
            binding.recordRootThread(messageID: dmRoot, chatID: "oc_dm_dual", chatType: "p2p", layout: .topic)
            binding.recordRootThread(messageID: groupRoot, chatID: Self.group, chatType: "group", layout: .topic)
            h.coordinator.topicStore.setBinding(binding, for: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            // Send `/clear` from the ORIGINAL DM thread (`dmRoot != stored groupRoot`).
            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_dual_clear",
                messageID: "om_dual_clear",
                rootID: dmRoot,
                parentID: dmRoot,
                chatID: "oc_dm_dual",
                chatType: "p2p",
                senderOpenID: Self.owner,
                text: "/clear"
            )))
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
            XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.rootMessageID, groupRoot)

            // Now send `/resume old-dual-1` from the ORIGINAL DM thread!
            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_dual_resume",
                messageID: "om_dual_resume",
                rootID: dmRoot,
                parentID: dmRoot,
                chatID: "oc_dm_dual",
                chatType: "p2p",
                senderOpenID: Self.owner,
                text: "/resume old-dual-1"
            )))
            XCTAssertNil(
                h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression,
                "/resume from secondary DM root of a shared topic must still clear suppression"
            )
            XCTAssertEqual(
                h.coordinator.topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline,
                true,
                "/resume from secondary DM root must still arm awaitingRevivedTrackABaseline"
            )

            // Resumed single-turn history becomes readable after settle -> 0 replay cards!
            let repliesBeforeResumedSync = h.messaging.repliedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.repliedCards.count, repliesBeforeResumedSync, "Single-turn resumed history on shared dual-root topic must replay 0 cards")

            // Follow-up from DM thread streams cleanly!
            _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_dual_follow",
                messageID: "om_dual_follow",
                rootID: dmRoot,
                parentID: dmRoot,
                chatID: "oc_dm_dual",
                chatType: "p2p",
                senderOpenID: Self.owner,
                text: "双根续聊"
            )))
            let followCardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)
            trackALines = oldHistory + ["", "> 双根续聊", "", "  双根续聊成功。"]
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let followPatch = Self.text(try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == followCardID }).data)
            XCTAssertTrue(followPatch.contains("双根续聊成功。"), followPatch)
            XCTAssertFalse(followPatch.contains("双根旧答。"), followPatch)
        }
    }

    @MainActor
    func testClearRound4CounterexamplesTruncationReanchorPartialFlushSessionStopUnbindMetadataAndFDCacheCooldown() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-r4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func agyStepJSON(index: Int, type: String, content: String) throws -> String {
            let dict: [String: Any] = ["step_index": index, "type": type, "content": content]
            let data = try JSONSerialization.data(withJSONObject: dict)
            return String(decoding: data, as: UTF8.self)
        }

        // R4-P0a: Truncating `[T1, T2, T3, T4]` (distinct prompts) to `[T1, T2, T3]` after `/clear`
        //         must replay 0 cards (never fall back to `newIndices[0]`).
        do {
            let truncFile = dir.appendingPathComponent("r4-p0a-truncate.jsonl")
            let threeTurns = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nDistinctQ1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "DistinctA1"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nDistinctQ2\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "DistinctA2"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\nDistinctQ3\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "DistinctA3")
            ]
            let fourTurns = threeTurns + (try [
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\nDistinctQ4\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "DistinctA4")
            ])
            try (fourTurns.joined(separator: "\n") + "\n").write(to: truncFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: truncFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r4-trunc-1", url: truncFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)

            // Truncate `[T1, T2, T3, T4]` down to `[T1, T2, T3]`.
            try (threeTurns.joined(separator: "\n") + "\n").write(to: truncFile, atomically: false, encoding: .utf8)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Truncating old 4-turn JSONL to 3-turn prefix must replay 0 cards")
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
        }

        // R4-P0b: Atomic replacement of 4 identical turns (`"继续"/"好"`) re-anchors `(inode, offset)`
        //         so appending a 5th identical turn (`"继续"/"好"`) to the replaced file posts EXACTLY 1 card.
        do {
            let identFile = dir.appendingPathComponent("r4-p0b-reanchor-identical.jsonl")
            let fourIdentical = try [
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "好"),
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "好")
            ]
            let payload = fourIdentical.joined(separator: "\n") + "\n"
            try payload.write(to: identFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: identFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r4-reanchor-2", url: identFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            let oldInode = h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)

            // Atomically replace with the exact same 4 identical turns (new inode!).
            let tmpFile = dir.appendingPathComponent("r4-p0b-tmp.jsonl")
            try payload.write(to: tmpFile, atomically: false, encoding: .utf8)
            _ = try FileManager.default.replaceItemAt(identFile, withItemAt: tmpFile)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Atomic replace with identical 4 turns must replay 0 cards")
            let reanchoredInode = h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode
            XCTAssertNotNil(reanchoredInode)
            XCTAssertNotEqual(reanchoredInode, oldInode, "Suppression must re-anchor to the replaced file's new inode")

            // Append a 5th identical turn ("继续"/"好") to the replaced file -> MUST post exactly 1 card!
            let handle = try FileHandle(forWritingTo: identFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 8, type: "USER_INPUT", content: "<USER_REQUEST>\n继续\n</USER_REQUEST>"),
                agyStepJSON(index: 9, type: "PLANNER_RESPONSE", content: "好")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1, "5th identical turn after atomic replace must post exactly 1 card")
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)
        }

        // R4-P1 #1: Partial 2-segment desktop T5 flush failure (segment 1 succeeds, segment 2 fails):
        //           segment 1 must appear EXACTLY ONCE (never duplicated), segment 2 must recover
        //           in its own independent card on next sync, and T6 card must NEVER contain T5.
        do {
            let sameFile = dir.appendingPathComponent("r4-p1-1-partial-flush.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nOldQ\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "OldA")
            ].joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r4-partial-1", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))

            // Append TWO desktop turns (T5a + T5b -> 2 segments) before Feishu T6 arrives.
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面段一\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "桌面第一段唯一内容。"),
                agyStepJSON(index: 4, type: "USER_INPUT", content: "<USER_REQUEST>\n桌面段二\n</USER_REQUEST>"),
                agyStepJSON(index: 5, type: "PLANNER_RESPONSE", content: "桌面第二段恢复内容。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            // Let segment 1 succeed (call 1), fail segment 2 across all 3 retries (calls 2..4), let T6 working card succeed (call 5).
            h.messaging.failSend(.post, call: 2, times: 3, with: MockFeishuMessaging.rejection)
            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T6", mention: false))
            let t6CardID = try XCTUnwrap(h.coordinator.boundTopics[pane.id]?.streamingMessageID)

            let handle2 = try FileHandle(forWritingTo: sameFile)
            try handle2.seekToEnd()
            handle2.write(Data((try [
                agyStepJSON(index: 6, type: "USER_INPUT", content: "<USER_REQUEST>\n飞书T6\n</USER_REQUEST>"),
                agyStepJSON(index: 7, type: "PLANNER_RESPONSE", content: "飞书第六轮纯正文。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle2.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            let t6Patches = h.messaging.patchedCards.filter { $0.messageID == t6CardID }.map { Self.text($0.data) }.joined(separator: "\n")
            XCTAssertTrue(t6Patches.contains("飞书第六轮纯正文。"), t6Patches)
            XCTAssertFalse(t6Patches.contains("桌面第一段唯一内容。"), "T6 card must never contain desktop segment 1")
            XCTAssertFalse(t6Patches.contains("桌面第二段恢复内容。"), "T6 card must never contain desktop segment 2")

            let nonT6Cards = h.messaging.postedCards.filter { $0.id != t6CardID }.map { Self.text($0.data) }
            XCTAssertEqual(nonT6Cards.filter { $0.contains("桌面第一段唯一内容。") }.count, 1, "Already-sent segment 1 must appear exactly once (no duplicate)")
            XCTAssertEqual(nonT6Cards.filter { $0.contains("桌面第二段恢复内容。") }.count, 1, "Failed segment 2 must recover exactly once in its own card")
        }

        // R4-P1 #2: Late session-tagged old `Stop` hook arriving MID-STREAM (after new reply text
        //           has already started rendering AND while a pending Ask question is active) must
        //           be rejected, keeping both the new turn and pending Ask question active; genuine
        //           new-session `Stop` hook is accepted.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            var trackALines: [String]? = ["> OldQ", "", "  OldA."]
            var currentKey: String? = "agy:old-stream-sess"
            h.coordinator.terminalCaptureProvider = { _ in "" }
            h.coordinator.trackAStreamLinesProvider = { _ in trackALines }
            h.coordinator.sessionIdentityProvider = { _ in currentKey }

            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("新流式问题", mention: false))

            // New session begins streaming its first chunk of reply text (clearing `clearedSessionSuppression`).
            currentKey = "agy:new-stream-sess"
            trackALines = ["> 新流式问题", "", "  正在流式输出第一段…"]
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.clearedSessionSuppression)

            // Open a real active Ask question on this pane during the new turn.
            h.coordinator.handleIncomingAskOpen(
                paneID: pane.id,
                agent: "agy",
                hookEventName: "PreToolUse",
                callID: "call-midstream-1",
                questions: [
                    AgentAskQuestion(
                        id: "q1",
                        header: "Choice",
                        prompt: "Pick a branch?",
                        multiSelect: false,
                        options: [
                            AgentAskOption(key: "1", label: "main"),
                            AgentAskOption(key: "2", label: "dev")
                        ]
                    )
                ]
            )
            let deadline = Date().addingTimeInterval(2.0)
            while h.coordinator.askCoordinator.activeAskIDByPane[pane.id] == nil && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let askID = try XCTUnwrap(h.coordinator.askCoordinator.activeAskIDByPane[pane.id])

            // Late `Stop` from the OLD cleared session arrives mid-stream: MUST be ignored!
            XCTAssertFalse(
                h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop", sessionID: "old-stream-sess"),
                "Late Stop tagged with cleared session ID must be ignored even mid-stream"
            )
            XCTAssertNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
            XCTAssertEqual(
                h.coordinator.askCoordinator.activeAskIDByPane[pane.id],
                askID,
                "Late old Stop must not close an active Ask question of the new turn"
            )

            // Genuine `Stop` tagged with the NEW session ID is accepted!
            XCTAssertTrue(
                h.coordinator.handleAgentHook(paneID: pane.id, agent: "agy", event: "Stop", sessionID: "new-stream-sess")
            )
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
        }

        // R4-P1 #3: Unbinding the group while `capturePreviousSessionMetadata` is suspended BEFORE
        //           `deliverText` and `setBinding` must NOT resurrect the binding and must NOT type
        //           `/clear` into the unbound pane.
        do {
            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let pane = try await agentPane(in: h.model)
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            XCTAssertNotNil(h.coordinator.boundTopics[pane.id])

            let enteredMetadata = XCTestExpectation(description: "entered capturePreviousSessionMetadata")
            let resumeGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            h.coordinator.topicSharing.onCapturePreviousSessionMetadataForTesting = {
                await withCheckedContinuation { cont in
                    resumeGate.withLock { $0 = cont }
                    enteredMetadata.fulfill()
                }
            }

            let clearTask = Task {
                _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            }
            await fulfillment(of: [enteredMetadata], timeout: 2.0)

            await h.coordinator.unbindGroupFromTabMenu(chatID: Self.group)
            XCTAssertNil(h.coordinator.boundTopics[pane.id])

            resumeGate.withLock { $0 }?.resume()
            await clearTask.value

            XCTAssertNil(h.coordinator.boundTopics[pane.id], "Unbind during capturePreviousSessionMetadata must never resurrect binding")
            XCTAssertNil(h.coordinator.groupBinding(forPane: pane.id))
            XCTAssertTrue(h.delivered().isEmpty, "Unbound pane must not receive /clear text after unbind")
        }

        // R4-P2: Continuous desktop typing/clicking across repeated ticks within the 3s cooldown
        //        must NOT bypass the 12s FD cache on every tick (bounded to 1 FD scan!).
        do {
            let root = dir.appendingPathComponent("r4-p2-agy", isDirectory: true)
            let presenceDir = root.appendingPathComponent("presence", isDirectory: true)
            try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
            let lockURL = presenceDir.appendingPathComponent("11111111-2222-3333-4444-555555555555.lock")
            try Data().write(to: lockURL)
            let fd = open(lockURL.path, O_RDONLY)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { if fd >= 0 { close(fd) } }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

            // Seed a real probe baseline, then simulate 5 rapid desktop interactions + normal ticks.
            let pid = pane.controlMetrics.pid
            AntigravityTitleResolver.shared.invalidateFDCache(forProcess: pid, foregroundGroup: pane.foregroundGroup)
            let scansBefore = AntigravityTitleResolver.shared.fdScanCountForTesting
            for _ in 0..<5 {
                pane.markDesktopInteraction()
                _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: false, allowCreateTopic: false)
            }
            let totalScans = AntigravityTitleResolver.shared.fdScanCountForTesting - scansBefore
            XCTAssertLessThanOrEqual(
                totalScans,
                2,
                "5 rapid desktop interactions within 3s cooldown must not trigger per-tick FD rescans (got \(totalScans))"
            )
        }
    }

    @MainActor
    func testClearRound5CounterexamplesQueueDiscardStagedRewriteHookCommandAndSameSessionStop() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-clear-r5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func agyStepJSON(index: Int, type: String, content: String) throws -> String {
            let dict: [String: Any] = ["step_index": index, "type": type, "content": content]
            let data = try JSONSerialization.data(withJSONObject: dict)
            return String(decoding: data, as: UTF8.self)
        }

        // R5-P0 #1: Failed unsynced desktop segment enqueued in `pendingUnsyncedDesktopCards` must
        //           be discarded on a subsequent `/clear` so zero old text appears after clear #2.
        do {
            let sameFile = dir.appendingPathComponent("r5-p0-1-queue-clear.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nOldQ\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "OldA")
            ].joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r5-queue-1", url: sameFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))

            // Desktop turn lands; flush fails and enqueues into `pendingUnsyncedDesktopCards`.
            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n待丢弃桌面问\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "绝不能越过二次clear的旧正文。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            h.messaging.failSend(.post, call: 1, times: 3, with: MockFeishuMessaging.rejection)
            _ = await h.coordinator.handleInboundEvent(groupMessage("飞书T6", mention: false))
            XCTAssertFalse(
                h.coordinator.topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.isEmpty ?? true,
                "Failed desktop flush should be queued before second /clear"
            )
            // Let `deliverText("飞书T6")` finish its deferred Enter echo on the real PTY before `/clear` #2.
            try await Task.sleep(nanoseconds: UInt64((FeishuBridgeTopicSharing.submitEnterDelay + 0.06) * 1_000_000_000))

            // User sends `/clear` again BEFORE the queue drains: must discard queued old cards!
            h.messaging.clearSendFailures()
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterSecondClear = h.messaging.postedCards.count
            XCTAssertTrue(
                h.coordinator.topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.isEmpty ?? true,
                "/clear must discard pending unsynced desktop cards"
            )
            // Let bare `/clear`'s deferred Enter settle while `resumeSettleUntil` is active.
            try await Task.sleep(nanoseconds: UInt64((FeishuBridgeTopicSharing.submitEnterDelay + 0.06) * 1_000_000_000))
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            XCTAssertEqual(h.messaging.postedCards.count, postsAfterSecondClear, "Zero old cards may appear after second /clear")
            let afterSecondClearText = h.messaging.postedCards.dropFirst(postsAfterSecondClear).map { Self.text($0.data) }.joined()
            XCTAssertFalse(afterSecondClearText.contains("绝不能越过二次clear的旧正文。"))
        }

        // R5-P0 #2 + R6-P0 #1: 31-turn long-session staged rewrite (`[T1..T31] -> 0 bytes -> sync ->
        //           [T1..T3] -> sync -> [T1..T31] -> sync -> T32`): 0 cards across every intermediate
        //           staged rewrite (even though `[T1..T3]` is disjoint from the 4-turn tail `[T28..T31]`),
        //           and EXACTLY 1 card when genuine T32 arrives.
        do {
            let stagedFile = dir.appendingPathComponent("r5-p0-2-staged-rewrite.jsonl")
            var all31Turns: [String] = []
            for turn in 1...31 {
                all31Turns.append(try agyStepJSON(index: (turn - 1) * 2, type: "USER_INPUT", content: "<USER_REQUEST>\nStageQ\(turn)\n</USER_REQUEST>"))
                all31Turns.append(try agyStepJSON(index: (turn - 1) * 2 + 1, type: "PLANNER_RESPONSE", content: "StageA\(turn)"))
            }
            let firstThreeTurns = Array(all31Turns.prefix(6))
            try (all31Turns.joined(separator: "\n") + "\n").write(to: stagedFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: stagedFile.path) }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            let loc = AgentSessionLocation(agent: .agy, sessionID: "r5-staged-2", url: stagedFile)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in loc })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            let postsAfterClear = h.messaging.postedCards.count
            h.coordinator.topicStore.paneStates[pane.id]?.resumeSettleUntil = Date().addingTimeInterval(-1.0)

            // Stage 1: truncate to 0 bytes -> sync -> 0 cards, must NOT reanchor to offset 0!
            try Data().write(to: stagedFile)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "0-byte intermediate rewrite must post 0 cards")

            // Stage 2: write back T1..T3 (completely disjoint from saved tail T28..T31!) -> sync -> 0 cards!
            try (firstThreeTurns.joined(separator: "\n") + "\n").write(to: stagedFile, atomically: false, encoding: .utf8)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Partial T1..T3 rewrite of 31-turn file must post 0 cards")

            // Stage 3: write back full T1..T31 -> sync -> 0 cards!
            try (all31Turns.joined(separator: "\n") + "\n").write(to: stagedFile, atomically: false, encoding: .utf8)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear, "Restoring full old T1..T31 must still post 0 cards")

            // Stage 4: append genuine T32 -> sync -> EXACTLY 1 card with ONLY T32!
            let handle = try FileHandle(forWritingTo: stagedFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 62, type: "USER_INPUT", content: "<USER_REQUEST>\nStageQ32\n</USER_REQUEST>"),
                agyStepJSON(index: 63, type: "PLANNER_RESPONSE", content: "31轮分次重写后的真正第32轮。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            XCTAssertEqual(h.messaging.postedCards.count, postsAfterClear + 1, "Genuine T32 after 31-turn staged rewrite must post exactly 1 card")
            let t32Card = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
            XCTAssertTrue(t32Card.contains("31轮分次重写后的真正第32轮。"), t32Card)
            XCTAssertFalse(t32Card.contains("StageA31"), t32Card)
            XCTAssertFalse(t32Card.contains("StageA1"), t32Card)
        }

        // R6-P0 #2: Queued unsynced desktop card from session A must be discarded BEFORE draining
        //           when desktop jumps directly to session B (non-empty transcript, single tick).
        do {
            let fileA = dir.appendingPathComponent("r6-p0-2-A.jsonl")
            let fileB = dir.appendingPathComponent("r6-p0-2-B.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nOldA\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "OldAnsA")
            ].joined(separator: "\n") + "\n").write(to: fileA, atomically: true, encoding: .utf8)
            defer {
                AgentTranscriptTailReader.shared.evict(path: fileA.path)
                AgentTranscriptTailReader.shared.evict(path: fileB.path)
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil

            let locA = AgentSessionLocation(agent: .agy, sessionID: "r6-direct-A", url: fileA)
            let locB = AgentSessionLocation(agent: .agy, sessionID: "r6-direct-B", url: fileB)
            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: locA)
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in activeLoc.withLock { $0 } })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            // Queue a failed unsynced desktop card belonging to session A.
            let staleCard = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                agentName: "Antigravity",
                tabTitle: "Team",
                displayPath: "/tmp",
                activityState: .done,
                terminalText: "会话A未补发的陈旧正文。",
                segmentIndex: 1,
                isSealed: true,
                pendingPrompt: nil,
                blockID: "block:" + pane.id.uuidString.lowercased(),
                allowInboundControl: true,
                mentionOpenID: nil
            )
            let bindingA = try XCTUnwrap(h.coordinator.boundTopics[pane.id])
            h.coordinator.topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingUnsyncedDesktopCards = [(staleCard, bindingA)]
            h.coordinator.topicStore.paneStates[pane.id]?.lastSessionObservedAt = Date().addingTimeInterval(-2.0)

            // Desktop directly switches to freshly written session B (no nil frame).
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nNewB\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "会话B的全新回复。")
            ].joined(separator: "\n") + "\n").write(to: fileB, atomically: true, encoding: .utf8)
            activeLoc.withLock { $0 = locB }
            let postsBeforeSwitch = h.messaging.postedCards.count

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let newCards = h.messaging.postedCards.dropFirst(postsBeforeSwitch).map { Self.text($0.data) }
            XCTAssertEqual(newCards.count, 1, "Session A queued card must be discarded before drain when jumping directly to session B")
            XCTAssertTrue(newCards[0].contains("会话B的全新回复。"), newCards[0])
            XCTAssertFalse(newCards.joined().contains("会话A未补发的陈旧正文。"))
            XCTAssertTrue(h.coordinator.topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.isEmpty ?? true)
        }

        // R5-P1a + R5-P1b:
        //   (a) Run the REAL shell command generated by `AgentTurnHookInstaller.command(for: .agy)`
        //       with a mock `fugue` binary capturing `--args`, verify `conversation_id` is forwarded
        //       as `session_id` and blocks late old `Stop` without closing an active Ask card;
        //   (b) Same-session continuation after `/clear` lifts session A via `.liftSameSession`
        //       and accepts a genuine Turn 5 `Stop` carrying session A!
        do {
            let capturedArgsFile = dir.appendingPathComponent("captured-hook-args.json")
            let mockCLI = dir.appendingPathComponent("mock-fugue")
            let mockScript = """
            #!/bin/sh
            while [ "$#" -gt 0 ]; do
              if [ "$1" = "--args" ]; then
                printf '%s' "$2" > '\(capturedArgsFile.path)'
                exit 0
              fi
              shift
            done
            exit 1
            """
            try mockScript.write(to: mockCLI, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCLI.path)

            let installer = AgentTurnHookInstaller(.init(root: dir, project: false, cli: mockCLI, environment: [:]))
            let hookCmd = installer.command(for: .agy)

            func runInstallerHook(stdinJSON: String) throws -> (agent: String, event: String, sessionID: String?) {
                try? FileManager.default.removeItem(at: capturedArgsFile)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = ["-c", hookCmd]
                proc.environment = ["PATH": "/usr/bin:/bin", "FUGUE_PANE": "block:test-pane"]
                let inPipe = Pipe()
                let outPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                try proc.run()
                inPipe.fileHandleForWriting.write(Data(stdinJSON.utf8))
                try inPipe.fileHandleForWriting.close()
                proc.waitUntilExit()
                XCTAssertEqual(proc.terminationStatus, 0)
                let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                XCTAssertEqual(stdout, "{\"decision\":\"stop\"}\n")
                let rawArgs = try Data(contentsOf: capturedArgsFile)
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawArgs) as? [String: Any])
                return (
                    try XCTUnwrap(obj["agent"] as? String),
                    try XCTUnwrap(obj["event"] as? String),
                    obj["session_id"] as? String
                )
            }

            let h = try await makeHarness()
            defer { h.model.closeAll() }
            let sameFile = dir.appendingPathComponent("r5-p1-same-session-stop.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nOldA1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "OldAnsA1")
            ].joined(separator: "\n") + "\n").write(to: sameFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: sameFile.path) }

            let locA = AgentSessionLocation(agent: .agy, sessionID: "sess-r5-A", url: sameFile)
            let newFile = dir.appendingPathComponent("r5-p1-new-B.jsonl")
            try ([
                agyStepJSON(index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nNewB1\n</USER_REQUEST>"),
                agyStepJSON(index: 1, type: "PLANNER_RESPONSE", content: "新会话B流式输出中…")
            ].joined(separator: "\n") + "\n").write(to: newFile, atomically: true, encoding: .utf8)
            defer { AgentTranscriptTailReader.shared.evict(path: newFile.path) }
            let locB = AgentSessionLocation(agent: .agy, sessionID: "sess-r5-B", url: newFile)

            let activeLoc = OSAllocatedUnfairLock<AgentSessionLocation?>(initialState: locA)
            h.coordinator.terminalCaptureProvider = nil
            h.coordinator.trackAStreamLinesProvider = nil
            h.coordinator.sessionIdentityProvider = nil
            h.coordinator.transcriptExtractorProvider = nil
            h.coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(ttl: 0.0, locator: { _, _, _ in activeLoc.withLock { $0 } })

            let pane = try await agentPane(in: h.model)
            pane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date())
            await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            // (a) `/clear` on sess-r5-A -> switch to sess-r5-B + active Ask -> installer hook with old conversation_id is ignored!
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("NewB1", mention: false))
            activeLoc.withLock { $0 = locB }
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)

            h.coordinator.handleIncomingAskOpen(
                paneID: pane.id,
                agent: "agy",
                hookEventName: "PreToolUse",
                callID: "call-r5-ask",
                questions: [AgentAskQuestion(id: "q1", header: "H", prompt: "P?", multiSelect: false, options: [AgentAskOption(key: "1", label: "Yes")])]
            )
            let deadline = Date().addingTimeInterval(2.0)
            while h.coordinator.askCoordinator.activeAskIDByPane[pane.id] == nil && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let askID = try XCTUnwrap(h.coordinator.askCoordinator.activeAskIDByPane[pane.id])

            let oldHook = try runInstallerHook(stdinJSON: #"{"conversation_id":"sess-r5-A","metadata":{"thread_id":"nested-noise"},"hook_event_name":"Stop"}"#)
            XCTAssertEqual(oldHook.sessionID, "sess-r5-A")
            XCTAssertFalse(h.coordinator.handleAgentHook(paneID: pane.id, agent: oldHook.agent, event: oldHook.event, sessionID: oldHook.sessionID))
            XCTAssertEqual(h.coordinator.askCoordinator.activeAskIDByPane[pane.id], askID, "Real installer hook with cleared session ID must not close active Ask")

            // (b) Now switch back to same-session continuation on sess-r5-A: `/clear` -> agent appends
            //     Turn 2 to the SAME file `sameFile` (`sess-r5-A`) -> genuine Stop with `sess-r5-A` MUST succeed!
            activeLoc.withLock { $0 = locA }
            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
            _ = await h.coordinator.handleInboundEvent(groupMessage("同会话新轮", mention: false))

            let handle = try FileHandle(forWritingTo: sameFile)
            try handle.seekToEnd()
            handle.write(Data((try [
                agyStepJSON(index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n同会话新轮\n</USER_REQUEST>"),
                agyStepJSON(index: 3, type: "PLANNER_RESPONSE", content: "同会话新轮完成回答。")
            ].joined(separator: "\n") + "\n").utf8))
            try handle.close()

            _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
            let sameSessionStop = try runInstallerHook(stdinJSON: #"{"conversation_id":"sess-r5-A","hook_event_name":"Stop"}"#)
            XCTAssertTrue(
                h.coordinator.handleAgentHook(paneID: pane.id, agent: sameSessionStop.agent, event: sameSessionStop.event, sessionID: sameSessionStop.sessionID),
                "Genuine Stop for a same-session continuation turn after .liftSameSession must be accepted"
            )
            XCTAssertNotNil(h.coordinator.topicStore.paneStates[pane.id]?.hookTurnEndedAt)
        }
    }

    // MARK: - Group Bound Tab Agent Preservation Across Restarts & Exit Archiving

    /// Breakpoint 3: An Antigravity session exits and is archived, then Fugue restarts TWICE while
    /// the tab remains an idle shell. Even when global `defaultLauncherAgent` is `claude`, a group
    /// message (e.g. `/clear` or a prompt) must still relaunch Antigravity instead of Claude Code.
    @MainActor
    func testGroupBoundTabKeepsOriginalAgentAcrossTwoRestartsWhenDefaultLauncherDiffers() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.updatePreferences { $0.defaultLauncherAgent = FeishuLauncherAgent.claude.rawValue }

        // Run 1: pane A runs Antigravity, binds to the group, then exits and is archived.
        let paneA = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "agy-setup-guide", paneID: paneA.id)
        var agyBinding = FeishuTopicBinding(
            paneID: paneA.id,
            blockID: "block:" + paneA.id.uuidString.lowercased(),
            rootMessageID: "om_root_agy_orig",
            streamingMessageID: "om_root_agy_orig",
            workspaceName: h.model.workspaceName,
            tabTitle: "agy-setup-guide",
            agentName: FeishuLauncherAgent.antigravity.displayName,
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: Self.group,
            chatType: "group",
            hasObservedForegroundAgent: true,
            agentSessionKey: "agy:a870c45f-453c-4874-9fb1-605e4225681a"
        )
        agyBinding.recordRootThread(messageID: "om_root_agy_orig", chatID: Self.group, chatType: "group", layout: .flat)
        h.coordinator.topicStore.setBinding(agyBinding, for: paneA.id)
        await h.coordinator.syncEngine.finalizeExitedTopic(
            paneID: paneA.id,
            livePane: paneA,
            patchCards: false,
            reason: "test agent exit before two restarts"
        )

        // Restart 1: pane A -> pane B (plain shell, no session restored).
        let paneB = try await shellPane(in: h.model)
        paneB.restoredFromPaneID = paneA.id
        h.coordinator.topicStore.migrateGroupBinding(fromPaneID: paneA.id, toPaneID: paneB.id)

        // Restart 2: pane B -> pane C (plain shell, two hops away from pane A's archive).
        let paneC = try await shellPane(in: h.model)
        paneC.restoredFromPaneID = paneB.id
        h.coordinator.topicStore.migrateGroupBinding(fromPaneID: paneB.id, toPaneID: paneC.id)

        XCTAssertEqual(
            h.coordinator.topicSharing.relaunchPlan(for: paneC),
            .init(agent: .antigravity, resumedConversation: nil),
            "Group-bound tab must remember Antigravity across multiple restarts"
        )

        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear"))
        let launch = try XCTUnwrap(h.delivered().last)
        XCTAssertEqual(launch.paneID, paneC.id)
        XCTAssertEqual(
            launch.text,
            FeishuLauncherAgent.antigravity.buildLaunchCommandLine(initialPrompt: ""),
            "Group `/clear` after two restarts must relaunch Antigravity, not global default Claude Code"
        )
    }

    /// Breakpoint 2: A newly started Antigravity process with NO conversation/session ID is captured
    /// by SessionRestore and restored as an idle shell after restart while `defaultLauncherAgent`
    /// is `claude`. Sending a group message must still relaunch Antigravity.
    @MainActor
    func testSessionlessAgyPreservesAgentKindAcrossSessionRestoreWhenDefaultIsClaude() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.updatePreferences { $0.defaultLauncherAgent = FeishuLauncherAgent.claude.rawValue }

        let paneA = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand.testAgent("agy")))
        try await waitForProgram("agy", in: paneA)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "agy-setup-guide", paneID: paneA.id)

        // Capture a restore snapshot while agy has no session ID / resume command.
        let snapshotPane = SessionRestoreSnapshot.Pane.capture(paneA)
        XCTAssertNil(snapshotPane.agent, "Sessionless agy has no resumable conversation ID")

        // Simulate restart into a fresh shell restored from that snapshot record.
        let restoreDefaults = UserDefaults(suiteName: "fugue.tests.sessionless-agy.\(UUID().uuidString)")!
        let restoredModel = WorkspaceModel(cwd: "/tmp", defaults: restoreDefaults, startShell: false)
        defer { restoredModel.closeAll() }
        let record = SessionRestoreSnapshot.Session(
            name: "Agent",
            cwd: "/tmp",
            tabs: [
                .init(
                    label: "agy-setup-guide",
                    layout: .pane(snapshotPane),
                    floating: [],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )
        XCTAssertEqual(restoredModel.restore(record), 1)
        let paneB = try XCTUnwrap(restoredModel.focusedPane)
        try await waitForProgram("zsh", in: paneB)
        // Simulate a cold restart: paneA is gone from live bindings and archives; only the
        // session-restore snapshot + migrated group binding survive into the new run.
        _ = h.coordinator.topicStore.removeBinding(for: paneA.id)
        h.coordinator.topicStore.pruneArchivedBindings(matchingRootID: nil, paneID: paneA.id, sessionKey: nil)
        if let prev = paneB.restoredFromPaneID {
            h.coordinator.topicStore.migrateGroupBinding(fromPaneID: prev, toPaneID: paneB.id)
        }

        XCTAssertEqual(
            h.coordinator.topicSharing.relaunchPlan(for: paneB),
            .init(agent: .antigravity, resumedConversation: nil),
            "Restored tab from sessionless agy must relaunch Antigravity even when defaultLauncherAgent is claude"
        )
    }

    /// Breakpoint 4: Syncing or finalizing a topic when the pane's foreground program is a shell
    /// (`zsh`) must never overwrite a valid existing `agentName` (e.g. "Antigravity") with "zsh".
    @MainActor
    func testSyncAndExitArchiveNeverOverwriteAgentNameWithShellName() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.updatePreferences { $0.defaultLauncherAgent = FeishuLauncherAgent.claude.rawValue }

        let shell = try await shellPane(in: h.model)
        shell.title = "workspace-debug"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "workspace-debug", paneID: shell.id)

        // Pane is inside launch grace window so `syncPaneInternal` runs while `pane.programName` is still `zsh`.
        var binding = FeishuTopicBinding(
            paneID: shell.id,
            blockID: "block:" + shell.id.uuidString.lowercased(),
            rootMessageID: "om_root_preserve_agy",
            streamingMessageID: "om_root_preserve_agy",
            workspaceName: h.model.workspaceName,
            tabTitle: "agy-setup-guide",
            agentName: FeishuLauncherAgent.antigravity.displayName,
            displayPath: "/tmp",
            activityState: .working,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: Self.group,
            chatType: "group",
            hasObservedForegroundAgent: nil,
            launchedFromShellAt: Date()
        )
        binding.recordRootThread(messageID: "om_root_preserve_agy", chatID: Self.group, chatType: "group", layout: .flat)
        h.coordinator.topicStore.setBinding(binding, for: shell.id)

        _ = try await h.coordinator.syncPaneInternal(pane: shell, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(
            h.coordinator.boundTopics[shell.id]?.agentName,
            FeishuLauncherAgent.antigravity.displayName,
            "Syncing while shell is in foreground must not overwrite agentName with 'zsh'"
        )

        await h.coordinator.syncEngine.finalizeExitedTopic(
            paneID: shell.id,
            livePane: shell,
            patchCards: true,
            reason: "test exit preserves agent name"
        )
        XCTAssertEqual(
            h.coordinator.topicStore.archivedBindingsByPaneID[shell.id]?.agentName,
            FeishuLauncherAgent.antigravity.displayName,
            "Archived binding must retain 'Antigravity' rather than 'zsh'"
        )
        XCTAssertEqual(
            h.coordinator.topicSharing.relaunchPlan(for: shell),
            .init(agent: .antigravity, resumedConversation: nil)
        )
    }

    /// Requirement 2: When a bound tab genuinely has NO prior agent history and falls back to the
    /// global `defaultLauncherAgent`, the group receives an explicit notice stating that the agent
    /// was started using the default setting instead of switching silently.
    @MainActor
    func testRelaunchFallingBackToDefaultAgentAnnouncesDefaultSettingExplicitly() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        h.coordinator.updatePreferences { $0.defaultLauncherAgent = FeishuLauncherAgent.claude.rawValue }

        let shell = try await shellPane(in: h.model)
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "fresh-shell", paneID: shell.id)
        let postedBefore = h.messaging.postedCards.count

        _ = await h.coordinator.handleInboundEvent(groupMessage("hello from fresh group"))
        let newCards = h.messaging.postedCards.dropFirst(postedBefore).map { Self.text($0.data) }
        XCTAssertTrue(
            newCards.contains { $0.contains("default setting") || $0.contains("默认设置") },
            "Fallback to global defaultLauncherAgent must explicitly tell the group it used the default setting. Cards: \(newCards)"
        )
    }

    /// Bug 2 regression (Feishu `/clear` end-to-end): a restored `agy --conversation <oldID>` tab
    /// bound to a flat group receives `/clear` from Feishu. Because the long-lived `agy` process
    /// keeps `--conversation <oldID>` in its startup `argv` while the fresh empty conversation has
    /// no presence lock file yet, `SessionRestoreSnapshot.Pane.capture(pane)` must NOT fall back to
    /// `argv` and resurrect `<oldID>` on the next restart, while still keeping `lastAgent = "agy"`.
    @MainActor
    func testFeishuClearInBoundGroupPreventsSessionRestoreFromResurrectingClearedArgvConversation() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-clear-argv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeAgy = dir.appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let oldID = "9523c7cf-ad12-417d-aecf-42bbca225f8c"
        let launch = TerminalLaunchCommand(arguments: [
            fakeAgy.path,
            "--dangerously-skip-permissions",
            "--conversation", oldID,
        ])
        let pane = try XCTUnwrap(h.model.newTab(cwd: dir.path, command: launch, label: "agy-auto-approve"))
        pane.restoredAgent = SessionRestoreSnapshot.Agent(
            agent: CodingAgent.agy.rawValue,
            sessionID: oldID,
            skipPermissions: true,
            arguments: ["--dangerously-skip-permissions"]
        )
        pane.restoredAgentSessionKey = "agy:\(oldID)"
        pane.restoredAgentKind = CodingAgent.agy.rawValue

        let deadline = Date().addingTimeInterval(5)
        while (pane.controlMetrics.pid <= 0 || SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID != oldID)
            && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertGreaterThan(pane.controlMetrics.pid, 0)
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "agy", message: "", title: "Antigravity", since: Date()
        )
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID, oldID)

        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "agy-auto-approve", paneID: pane.id)

        // User sends `/clear` in the bound group.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear"))

        let captured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(captured.agent, "SessionRestore must not resurrect cleared argv conversation \(oldID)")
        XCTAssertEqual(captured.lastAgent, CodingAgent.agy.rawValue)
        XCTAssertNil(pane.restoredAgent)
        XCTAssertNil(pane.restoredAgentSessionKey)
    }

    @MainActor
    func testSessionClearResetsTabLabelAndImmediatelySyncsFlatGroupWhenEnabled() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        _ = try h.model.setWorkspaceName("Fugue")
        h.messaging.chatNamesByChat[Self.group] = "Team"

        var screen = "> Earlier question\n⏺ Earlier answer."
        h.coordinator.terminalCaptureProvider = { _ in screen }
        var currentSessionKey: String? = "claude:sess-prev-1"
        h.coordinator.sessionIdentityProvider = { _ in currentSessionKey }

        let pane = try await agentPane(in: h.model)
        let tabID = try XCTUnwrap(h.model.tabs.first(where: { $0.paneIDs.contains(pane.id) })?.id)
        _ = try h.model.setTabLabel(tabID, label: "fix-login-bug")
        pane.title = "Claude Code"
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)

        // First auto-rename pass records baseline names without renaming.
        let t0 = Date()
        try await renamePass(h, at: t0)
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.observedSessionName, "fix-login-bug")
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.expectedChatName, "Team")
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)

        // 1. With resetTabNameOnSessionClear OFF (default): `/clear` leaves tab label & group name untouched.
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        try await waitUntil { h.coordinator.syncEngine.groupRenamesInFlight.isEmpty }
        XCTAssertEqual(h.model.tabs.first(where: { $0.id == tabID })?.label, "fix-login-bug")
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)

        // 2. With resetTabNameOnSessionClear ON (a flat group is always renamed after its tab):
        //    `/clear` updates tab label to `new · Fugue · Claude`, preserves `fix-login-bug` as previous session
        //    on the Session Cleared card, and renames the flat group immediately (skipping the 10s wait).
        h.model.resetTabNameOnSessionClear = true
        currentSessionKey = "claude:sess-prev-2"
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        try await waitUntil { h.coordinator.syncEngine.groupRenamesInFlight.isEmpty }

        XCTAssertEqual(h.model.tabs.first(where: { $0.id == tabID })?.label, "new · Fugue · Claude")
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.tabTitle, "new · Fugue · Claude")
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["new · Fugue · Claude"])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatName, "new · Fugue · Claude")
        let clearCardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(clearCardText.contains("fix-login-bug"), "Session Cleared card must still report the previous session name: \(clearCardText)")

        // 3. When the new conversation emits a dynamic title, the placeholder yields back to pane.title
        //    and the flat group follows the new session title after the normal stability window.
        pane.title = "Add webhook retry"
        XCTAssertNil(h.model.tabs.first(where: { $0.id == tabID })?.label)
        screen += "\n> Add webhook retry\n⏺ Done."
        _ = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(h.coordinator.boundTopics[pane.id]?.tabTitle, "Add webhook retry")
        let afterCooldown = Date().addingTimeInterval(FeishuBridgeSyncEngine.groupRenameCooldown + 2)
        try await renamePass(h, at: afterCooldown)
        XCTAssertEqual(h.messaging.renamedChats.count, 1, "Ordinary session title changes still wait for stability")
        try await renamePass(h, at: afterCooldown.addingTimeInterval(FeishuBridgeSyncEngine.groupNameStableFor + 1))
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["new · Fugue · Claude", "Add webhook retry"])

        // 4. Respects member manual group rename: if someone renamed the group in Feishu,
        //    a subsequent `/clear` still resets the Fugue tab label but leaves the Feishu group name alone.
        h.messaging.chatNamesByChat[Self.group] = "Release War Room"
        currentSessionKey = "claude:sess-prev-3"
        h.coordinator.syncEngine.groupRenameRetryAfter[Self.group] = .distantPast
        _ = await h.coordinator.handleInboundEvent(groupMessage("/clear", mention: false))
        try await waitUntil { h.coordinator.syncEngine.groupRenamesInFlight.isEmpty }
        XCTAssertEqual(h.model.tabs.first(where: { $0.id == tabID })?.label, "new · Fugue · Claude")
        XCTAssertEqual(h.messaging.chatNamesByChat[Self.group], "Release War Room")
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.autoRenameStopped, true)
        XCTAssertEqual(h.messaging.renamedChats.count, 2)
    }

    @MainActor
    func testLocalSessionStartClearHookOnBoundFlatGroupPreservesPreviousSessionAndRenamesGroupImmediately() async throws {
        let h = try await makeHarness()
        defer { h.model.closeAll() }
        _ = try h.model.setWorkspaceName("Fugue")
        h.model.resetTabNameOnSessionClear = true
        h.messaging.chatNamesByChat[Self.group] = "Team"

        let pane = try await agentPane(in: h.model)
        let tabID = try XCTUnwrap(h.model.tabs.first(where: { $0.paneIDs.contains(pane.id) })?.id)
        _ = try h.model.setTabLabel(tabID, label: "fix-login-bug")
        pane.title = "Codex"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
        )
        await h.coordinator.bindGroupFromTabMenu(chatID: Self.group, chatName: "Team", paneID: pane.id)
        try await renamePass(h, at: Date())
        XCTAssertTrue(h.messaging.renamedChats.isEmpty)

        // Simulate the exact `LocalControlAPI` sequence when Codex fires `SessionStart(clear)`:
        // placeholder applies synchronously BEFORE `feishuBridge.handleAgentHook` runs, and Feishu
        // flat-group renaming must preserve the `· Codex` tail instead of stripping `agentName`.
        let postsBefore = h.messaging.postedCards.count
        pane.markAgentSessionCleared()
        _ = h.model.applySessionClearTabPlaceholder(forPaneID: pane.id, detectedAgent: .codex)
        XCTAssertEqual(h.model.tabs.first(where: { $0.id == tabID })?.label, "new · Fugue · Codex")

        let handled = h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "codex",
            event: "SessionStart",
            source: "clear",
            sessionID: "sid-local-clear-99"
        )
        XCTAssertTrue(handled)

        try await waitUntil {
            h.messaging.postedCards.count > postsBefore
                && h.coordinator.syncEngine.groupRenamesInFlight.isEmpty
                && h.messaging.renamedChats.count == 1
        }
        let clearCardText = Self.text(try XCTUnwrap(h.messaging.postedCards.last).data)
        XCTAssertTrue(clearCardText.contains("fix-login-bug"), "Cleared card must preserve pre-clear tab label instead of placeholder: \(clearCardText)")
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["new · Fugue · Codex"])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatName, "new · Fugue · Codex")

        // Custom template (`🆕 {{group}} · {{agent}}`): flat-group auto-rename preserves the custom
        // placeholder verbatim (including `· Codex`) and a subsequent `/clear` never leaks the custom
        // placeholder as the previous session name on the Session Cleared card.
        h.model.sessionClearTabNameTemplate = "🆕 {{group}} · {{agent}}"
        _ = try h.model.setTabLabel(tabID, label: "second-task")
        h.coordinator.topicStore.paneStates[pane.id]?.lastSessionClearedAt = nil
        h.coordinator.syncEngine.groupRenameRetryAfter[Self.group] = .distantPast
        let postsBeforeCustom = h.messaging.postedCards.count
        _ = h.model.applySessionClearTabPlaceholder(forPaneID: pane.id, detectedAgent: .codex)
        XCTAssertEqual(h.model.tabs.first(where: { $0.id == tabID })?.label, "🆕 Fugue · Codex")
        XCTAssertTrue(h.coordinator.handleAgentHook(
            paneID: pane.id,
            agent: "codex",
            event: "SessionStart",
            source: "clear",
            sessionID: "sid-local-clear-100"
        ))
        try await waitUntil {
            h.messaging.postedCards.count > postsBeforeCustom
                && h.coordinator.syncEngine.groupRenamesInFlight.isEmpty
                && h.messaging.renamedChats.count == 2
        }
        XCTAssertEqual(h.messaging.renamedChats.map(\.name), ["new · Fugue · Codex", "🆕 Fugue · Codex"])
        XCTAssertEqual(h.coordinator.groupBinding(forPane: pane.id)?.chatName, "🆕 Fugue · Codex")
        XCTAssertNil(FeishuBridgeTopicSharing.resolveClearedSessionName(
            adapterTitle: nil,
            paneTitle: "Codex",
            tabLabel: "🆕 Fugue · Codex",
            bindingTabTitle: "🆕 Fugue · Codex",
            workspaceName: "Codex",
            agentName: "Codex",
            detectedAgent: .codex,
            clearTemplate: "🆕 {{group}} · {{agent}}"
        ))
    }
}
