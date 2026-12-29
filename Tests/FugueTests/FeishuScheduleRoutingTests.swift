import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleRoutingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue.tests.feishu.schedule.routing.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
    }

    override func tearDown() {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    // MARK: - Helpers

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(identifier: "Asia/Shanghai")
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return comps.date!
    }

    private func makeSampleTask(
        id: String = "task-1",
        name: String = "Daily Brief",
        target: FeishuScheduleTarget = .inherit,
        deliveryMode: FeishuScheduledTask.DeliveryMode = .launchAgent,
        titleTemplate: String? = nil,
        agent: FeishuLauncherAgent = .claude,
        workingDirectory: String = "/tmp",
        prompt: String = "Summarize today's updates"
    ) -> FeishuScheduledTask {
        FeishuScheduledTask(
            id: id,
            name: name,
            state: .active,
            trigger: .cron(expression: "30 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: agent,
            workingDirectory: workingDirectory,
            prompt: prompt,
            target: target,
            deliveryMode: deliveryMode,
            titleTemplate: titleTemplate
        )
    }

    private func makeTopicBinding(
        paneID: UUID = UUID(),
        rootMessageID: String = "om_root_1",
        chatID: String? = "oc_chat_1",
        chatType: String? = "group",
        layout: FeishuSessionLayout = .topic,
        activityState: FeishuAgentActivityState = .working,
        scheduledTaskID: String? = nil,
        customTopicTitle: String? = nil
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: rootMessageID,
            streamingMessageID: "om_seg_1",
            workspaceName: "DemoWS",
            tabTitle: "Claude Code",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: activityState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: chatID,
            chatType: chatType,
            scheduledTaskID: scheduledTaskID,
            customTopicTitle: customTopicTitle
        )
        binding.recordRootThread(messageID: rootMessageID, chatID: chatID, chatType: chatType, layout: layout)
        return binding
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        models: [WorkspaceModel] = []
    ) -> (coordinator: FeishuBridgeCoordinator, mock: MockFeishuMessaging, delivered: () -> [(paneID: UUID, text: String)]) {
        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: prefs.effectiveReceiveIDType == .openID ? "p2p" : "group",
            botOpenID: "ou_bot_fugue"
        )
        var delivered: [(paneID: UUID, text: String)] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mock,
            modelsProvider: { models }
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_fugue"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
        coordinator.textDeliveryObserver = { paneID, text, _ in
            delivered.append((paneID, text))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.setPreferences(prefs)
        coordinator.scheduleEngine.calendarFileURL = nil
        return (coordinator, mock, { delivered })
    }

    @MainActor
    private func waitForProcess(in pane: TerminalPane) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            if pane.controlMetrics.pid > 0 { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Pane never started a foreground process")
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func firstMarkdownContent(in cardData: Data) throws -> String {
        let obj = try decodeJSON(cardData)
        let body = try XCTUnwrap(obj["body"] as? [String: Any])
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        let first = try XCTUnwrap(elements.first)
        return try XCTUnwrap(first["content"] as? String)
    }

    // MARK: - 1. Target Resolution

    func testResolveDestinationCoversInheritDirectFallbackMissingOwnerAndGroup() throws {
        // .inherit -> global default .direct using explicit ownerOpenID.
        var prefs = FeishuBridgePreferences.standard
        prefs.ownerOpenID = "ou_owner_explicit"
        prefs.targetID = "oc_some_other_group"
        prefs.receiveIDType = .chatID
        prefs.scheduleDefaultTarget = .direct

        let inheritTask = makeSampleTask(target: .inherit)
        let dest1 = try FeishuScheduleRouting.resolveDestination(for: inheritTask, preferences: prefs)
        XCTAssertEqual(dest1, .direct(openID: "ou_owner_explicit"))
        XCTAssertEqual(dest1.receiveID, "ou_owner_explicit")
        XCTAssertEqual(dest1.receiveIDType, .openID)
        XCTAssertEqual(dest1.chatType, "p2p")
        XCTAssertNil(dest1.groupChatID)

        // .inherit -> global default .group(oc_...).
        prefs.scheduleDefaultTarget = .group(chatID: "oc_sched_default")
        let dest2 = try FeishuScheduleRouting.resolveDestination(for: inheritTask, preferences: prefs)
        XCTAssertEqual(dest2, .group(chatID: "oc_sched_default"))
        XCTAssertEqual(dest2.receiveID, "oc_sched_default")
        XCTAssertEqual(dest2.receiveIDType, .chatID)
        XCTAssertEqual(dest2.chatType, "group")
        XCTAssertEqual(dest2.groupChatID, "oc_sched_default")

        // .direct with empty ownerOpenID falls back to targetID when targetID starts with ou_.
        var fallbackPrefs = FeishuBridgePreferences.standard
        fallbackPrefs.ownerOpenID = ""
        fallbackPrefs.targetID = "ou_fallback_owner"
        fallbackPrefs.receiveIDType = .chatID
        let directTask = makeSampleTask(target: .direct)
        let dest3 = try FeishuScheduleRouting.resolveDestination(for: directTask, preferences: fallbackPrefs)
        XCTAssertEqual(dest3, .direct(openID: "ou_fallback_owner"))

        // .direct with neither ownerOpenID nor ou_ targetID fails with missingOwner (bilingual error).
        var noOwnerPrefs = FeishuBridgePreferences.standard
        noOwnerPrefs.ownerOpenID = ""
        noOwnerPrefs.targetID = "oc_group_only"
        noOwnerPrefs.receiveIDType = .chatID

        Localization.shared.set(.english)
        XCTAssertThrowsError(try FeishuScheduleRouting.resolveDestination(for: directTask, preferences: noOwnerPrefs)) { err in
            XCTAssertEqual(err as? FeishuScheduleTargetResolutionError, .missingOwner)
            XCTAssertTrue(err.localizedDescription.lowercased().contains("owner"), err.localizedDescription)
        }

        Localization.shared.set(.simplifiedChinese)
        XCTAssertThrowsError(try FeishuScheduleRouting.resolveDestination(for: directTask, preferences: noOwnerPrefs)) { err in
            XCTAssertEqual(err as? FeishuScheduleTargetResolutionError, .missingOwner)
            XCTAssertTrue(err.localizedDescription.contains("未配置 owner"), err.localizedDescription)
        }

        // Explicit .group overrides global default .direct.
        var directDefaultPrefs = FeishuBridgePreferences.standard
        directDefaultPrefs.ownerOpenID = "ou_owner"
        directDefaultPrefs.scheduleDefaultTarget = .direct
        let groupTask = makeSampleTask(target: .group(chatID: "oc_specific_sched"))
        let dest4 = try FeishuScheduleRouting.resolveDestination(for: groupTask, preferences: directDefaultPrefs)
        XCTAssertEqual(dest4, .group(chatID: "oc_specific_sched"))
    }

    // MARK: - 2. Session-Bound Group & Schedule-Dedicated Group Predicates

    func testSessionBoundGroupAndDedicatedScheduleGroupPredicates() {
        let flatPane = UUID()
        let groupBindings: [String: FeishuGroupBinding] = [
            "oc_flat_bound": FeishuGroupBinding(chatID: "oc_flat_bound", chatName: "Flat", paneID: flatPane, boundAt: Date())
        ]

        let regularTopicPane = UUID()
        var regularTopic = makeTopicBinding(
            paneID: regularTopicPane,
            rootMessageID: "om_reg_1",
            chatID: "oc_regular_topic",
            chatType: "group",
            layout: .topic,
            activityState: .idle,
            scheduledTaskID: nil
        )
        regularTopic.recordRootThread(messageID: "om_reg_shared", chatID: "oc_shared_topic", chatType: "group", layout: .topic)

        let scheduledPane = UUID()
        let scheduledTopic = makeTopicBinding(
            paneID: scheduledPane,
            rootMessageID: "om_sched_1",
            chatID: "oc_sched_only",
            chatType: "group",
            layout: .topic,
            activityState: .working,
            scheduledTaskID: "task-123"
        )

        let exitedPane = UUID()
        let exitedTopic = makeTopicBinding(
            paneID: exitedPane,
            rootMessageID: "om_exited_1",
            chatID: "oc_exited_group",
            chatType: "group",
            layout: .topic,
            activityState: .exited,
            scheduledTaskID: nil
        )

        let exitedRootPane = UUID()
        let exitedByRootList = makeTopicBinding(
            paneID: exitedRootPane,
            rootMessageID: "om_dead_root",
            chatID: "oc_dead_root_group",
            chatType: "group",
            layout: .topic,
            activityState: .idle,
            scheduledTaskID: nil
        )

        let dmPane = UUID()
        let dmTopic = makeTopicBinding(
            paneID: dmPane,
            rootMessageID: "om_dm_1",
            chatID: "oc_dm_chat_id",
            chatType: "p2p",
            layout: .topic,
            activityState: .working,
            scheduledTaskID: nil
        )

        let boundTopics: [UUID: FeishuTopicBinding] = [
            regularTopicPane: regularTopic,
            scheduledPane: scheduledTopic,
            exitedPane: exitedTopic,
            exitedRootPane: exitedByRootList,
            dmPane: dmTopic
        ]
        let exitedRoots: Set<String> = ["om_dead_root"]

        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_flat_bound", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_regular_topic", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_shared_topic", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_sched_only", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ), "Topics created by scheduled tasks must NOT make the group a session-bound group")
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_exited_group", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_dead_root_group", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_dm_chat_id", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ), "DM p2p topics must not mark an oc_ DM chat as a session-bound group")
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_unused", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))

        // Dedicated schedule groups come from defaultTarget or any task target.
        let tasks = [
            makeSampleTask(id: "t1", target: .inherit),
            makeSampleTask(id: "t2", target: .direct),
            makeSampleTask(id: "t3", target: .group(chatID: "oc_task_group"))
        ]
        let dedicated = FeishuScheduleRouting.dedicatedScheduleGroupIDs(
            defaultTarget: .group(chatID: "oc_default_sched"),
            tasks: tasks
        )
        XCTAssertEqual(dedicated, Set(["oc_default_sched", "oc_task_group"]))
        XCTAssertTrue(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_default_sched", defaultTarget: .group(chatID: "oc_default_sched"), tasks: tasks
        ))
        XCTAssertTrue(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_task_group", defaultTarget: .direct, tasks: tasks
        ))
        XCTAssertFalse(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_other", defaultTarget: .direct, tasks: tasks
        ))
    }

    // MARK: - 3. Forward Exclusivity (Add / Update / Defaults / Execution)

    @MainActor
    func testForwardExclusivityBlocksSessionBoundGroupOnAddUpdateDefaultsAndExecution() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_fwd"
        prefs.appSecret = "sec_fwd"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        prefs.receiveIDType = .openID
        prefs.groupSessionLayout = .flat

        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }

        // Bind oc_flat_session as a flat group and oc_topic_session as an active non-scheduled topic.
        coordinator.topicStore.setGroupBinding(chatID: "oc_flat_session", chatName: "Flat Group", paneID: pane.id)
        let topicPaneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: topicPaneID, rootMessageID: "om_topic_1", chatID: "oc_topic_session", chatType: "group", scheduledTaskID: nil),
            for: topicPaneID
        )
        // A group with only a scheduled-task topic remains valid for schedule targets.
        let schedTopicPaneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: schedTopicPaneID, rootMessageID: "om_sched_1", chatID: "oc_sched_ok", chatType: "group", scheduledTaskID: "existing-task"),
            for: schedTopicPaneID
        )

        // addTask rejects flat-bound and active-topic-bound groups.
        XCTAssertThrowsError(try coordinator.addScheduledTask(
            name: "Bad Flat",
            trigger: .cron(expression: "0 9 * * *"),
            prompt: "hi",
            target: .group(chatID: "oc_flat_session")
        )) { err in
            guard case FeishuScheduleEngine.LocalScheduleError.groupTargetRejected(let msg) = err else {
                return XCTFail("Expected groupTargetRejected, got \(err)")
            }
            XCTAssertTrue(msg.contains("oc_flat_session"), msg)
        }

        XCTAssertThrowsError(try coordinator.addScheduledTask(
            name: "Bad Topic",
            trigger: .cron(expression: "0 9 * * *"),
            prompt: "hi",
            target: .group(chatID: "oc_topic_session")
        )) { err in
            guard case FeishuScheduleEngine.LocalScheduleError.groupTargetRejected(let msg) = err else {
                return XCTFail("Expected groupTargetRejected, got \(err)")
            }
            XCTAssertTrue(msg.contains("oc_topic_session"), msg)
        }

        // updateScheduleDefaults rejects a session-bound group.
        XCTAssertThrowsError(try coordinator.updateScheduleDefaults(target: .group(chatID: "oc_flat_session"))) { err in
            guard case FeishuScheduleEngine.LocalScheduleError.groupTargetRejected = err else {
                return XCTFail("Expected groupTargetRejected, got \(err)")
            }
        }

        // Adding to a group with only a scheduled topic succeeds.
        let task = try coordinator.addScheduledTask(
            name: "Good Sched",
            trigger: .cron(expression: "0 9 * * *"),
            prompt: "run report",
            target: .group(chatID: "oc_sched_ok"),
            deliveryMode: .notifyOnly
        )

        // updateTask rejects switching target to a session-bound group.
        var patch = FeishuScheduledTaskPatch()
        patch.target = .group(chatID: "oc_topic_session")
        XCTAssertThrowsError(try coordinator.updateScheduledTask(idOrName: task.id, patch: patch)) { err in
            guard case FeishuScheduleEngine.LocalScheduleError.groupTargetRejected = err else {
                return XCTFail("Expected groupTargetRejected, got \(err)")
            }
        }

        // Execution-time check: if oc_sched_ok later becomes a session-bound group, dispatch fails cleanly.
        coordinator.topicStore.setGroupBinding(chatID: "oc_sched_ok", chatName: "Hijacked", paneID: pane.id)
        let beforePosts = mock.postedCards.count
        let rawRecord = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let record = try XCTUnwrap(rawRecord)
        XCTAssertEqual(record.outcome, .failed)
        XCTAssertTrue(record.detail.contains("oc_sched_ok"), record.detail)
        XCTAssertEqual(mock.postedCards.count, beforePosts, "Failed execution must not post to the session-bound group")
    }

    // MARK: - 4. Reverse Exclusivity (Dedicated Group Rejects Flat Bind & Top-Level New Session; Allows Topic Reply)

    @MainActor
    func testReverseExclusivityBlocksFlatBindAndTopLevelSessionWhileAllowingTopicReply() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let existingPane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        existingPane.title = "Claude Code"
        try await waitForProcess(in: existingPane)
        existingPane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_rev"
        prefs.appSecret = "sec_rev"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = .flat
        prefs.groupMentionFree = true

        let (coordinator, mock, delivered) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }
        mock.discoveredChatsToReturn = [FeishuDiscoveredChat(id: "oc_sched_dedicated", name: "Daily Bot")]

        let task = try coordinator.addScheduledTask(
            name: "Daily News",
            trigger: .cron(expression: "0 9 * * *"),
            workingDirectory: "/tmp",
            prompt: "Collect AI news",
            target: .group(chatID: "oc_sched_dedicated"),
            deliveryMode: .launchAgent
        )
        XCTAssertTrue(coordinator.isScheduleDedicatedGroup("oc_sched_dedicated"))

        let botMention = [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_fugue", name: "Fugue")]

        // 1. `/bind` in dedicated group is rejected with a notice card (Chinese check too).
        Localization.shared.set(.simplifiedChinese)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_bind_dedicated",
            messageID: "om_bind_dedicated",
            chatID: "oc_sched_dedicated",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "/bind",
            mentions: botMention
        )))
        XCTAssertNil(coordinator.topicStore.groupBinding(forChat: "oc_sched_dedicated"))
        let bindNotice = try XCTUnwrap(mock.quotedReplies.last)
        XCTAssertTrue(String(decoding: bindNotice.data, as: UTF8.self).contains("定时任务专用群"))

        // 2. `group_bind_submit` card action targeting dedicated group returns error toast.
        Localization.shared.set(.english)
        let bindSubmitResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_bind_submit_ded",
            openMessageID: "om_picker_1",
            openChatID: "oc_sched_dedicated",
            operatorOpenID: "ou_owner",
            value: ["op": "group_bind_submit", "chat": "oc_sched_dedicated"],
            formValue: ["target_pane": existingPane.id.uuidString]
        )))
        XCTAssertEqual((bindSubmitResp?["toast"] as? [String: Any])?["type"] as? String, "error")
        XCTAssertNil(coordinator.topicStore.groupBinding(forChat: "oc_sched_dedicated"))

        // 3. Tab-menu bindGroupFromTabMenu rejects dedicated group and sets error statusBanner.
        await coordinator.bindGroupFromTabMenu(chatID: "oc_sched_dedicated", chatName: "Daily Bot", paneID: existingPane.id)
        XCTAssertNil(coordinator.topicStore.groupBinding(forChat: "oc_sched_dedicated"))
        XCTAssertEqual(coordinator.statusBanner?.isError, true)
        XCTAssertTrue(coordinator.statusBanner?.message.contains("dedicated to scheduled tasks") == true)

        // 3b. `share_topic_submit` targeting dedicated group is rejected.
        let shareSubmitResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_share_submit_ded",
            openMessageID: "om_share_picker_1",
            openChatID: "oc_other",
            operatorOpenID: "ou_owner",
            value: ["op": "share_topic_submit", "block": "block:\(existingPane.id.uuidString.lowercased())"],
            formValue: ["target_chat_id": "oc_sched_dedicated"]
        )))
        XCTAssertEqual((shareSubmitResp?["toast"] as? [String: Any])?["type"] as? String, "error")
        XCTAssertTrue(((shareSubmitResp?["toast"] as? [String: Any])?["content"] as? String)?.contains("dedicated to scheduled tasks") == true)
        XCTAssertNil(coordinator.topicStore.groupBinding(forChat: "oc_sched_dedicated"))

        // 4. Top-level message attempting to start a new session in dedicated group is rejected.
        let postsBeforeTopLevel = mock.postedCards.count
        let quotesBeforeTopLevel = mock.quotedReplies.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_top_level_ded",
            messageID: "om_top_level_ded",
            chatID: "oc_sched_dedicated",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "help me refactor this repo",
            mentions: botMention
        )))
        XCTAssertEqual(mock.postedCards.count, postsBeforeTopLevel, "Must NOT open a session launcher card in a dedicated schedule group")
        XCTAssertEqual(mock.quotedReplies.count, quotesBeforeTopLevel + 1)
        XCTAssertTrue(String(decoding: mock.quotedReplies.last!.data, as: UTF8.self).contains("dedicated to scheduled tasks"))

        // 5. Run the scheduled task in oc_sched_dedicated -> reply inside its topic thread MUST route to that terminal!
        let rawRunRecord = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let runRecord = try XCTUnwrap(rawRunRecord)
        XCTAssertEqual(runRecord.outcome, .dispatched)
        let schedPaneID = try XCTUnwrap(runRecord.paneID)
        let schedRootID = try XCTUnwrap(runRecord.messageID)
        let schedBinding = try XCTUnwrap(coordinator.boundTopics[schedPaneID])
        XCTAssertEqual(schedBinding.activeLayout, .topic)
        XCTAssertEqual(schedBinding.scheduledTaskID, task.id)

        // Wait briefly for spawned pane process to be alive so deliverOwnerMessage sees a live pane.
        let schedPane = try XCTUnwrap(model.panes[schedPaneID])
        try await waitForProcess(in: schedPane)
        let deliveredBeforeReply = delivered().count

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_thread_reply",
            messageID: "om_sched_reply_1",
            rootID: schedRootID,
            parentID: schedRootID,
            chatID: "oc_sched_dedicated",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "Dig deeper into item #2"
        )))
        XCTAssertEqual(delivered().count, deliveredBeforeReply + 1, "Thread reply inside scheduled task topic must route to its terminal")
        XCTAssertEqual(delivered().last?.paneID, schedPaneID)
        XCTAssertEqual(delivered().last?.text, "Dig deeper into item #2")
    }

    // MARK: - 5 & 6. Forced Topic Layout + Explicit Direct Target Bug Fix

    @MainActor
    func testScheduledLaunchForcesTopicLayoutUnderFlatGlobalSettingAndFixesExplicitDirectTarget() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))

        // Global layout is .flat AND bot's default targetID is a group oc_other_default!
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_layout"
        prefs.appSecret = "sec_layout"
        prefs.ownerOpenID = "ou_real_owner"
        prefs.targetID = "oc_other_default"
        prefs.receiveIDType = .chatID
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = .flat

        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }

        // A) Group task under global flat layout MUST still use topic layout and NOT create a flat group binding.
        let groupTask = try coordinator.addScheduledTask(
            name: "Nightly Audit",
            trigger: .cron(expression: "0 22 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: "/tmp",
            prompt: "Audit nightly logs",
            target: .group(chatID: "oc_sched_nightly"),
            deliveryMode: .launchAgent
        )
        let rawGroupRun = await coordinator.runScheduledTaskNow(idOrName: groupTask.id)
        let groupRun = try XCTUnwrap(rawGroupRun)
        XCTAssertEqual(groupRun.outcome, .dispatched)
        XCTAssertEqual(coordinator.preferences.groupSessionLayout, .flat, "Global layout preference must remain unchanged")
        XCTAssertNil(coordinator.topicStore.groupBinding(forChat: "oc_sched_nightly"), "Scheduled launch must not create a flat group binding")

        let groupPaneID = try XCTUnwrap(groupRun.paneID)
        let groupBinding = try XCTUnwrap(coordinator.boundTopics[groupPaneID])
        XCTAssertEqual(groupBinding.activeLayout, .topic)
        XCTAssertEqual(groupBinding.layout(forRoot: groupBinding.rootMessageID), .topic)
        XCTAssertEqual(groupBinding.chatID, "oc_sched_nightly")
        XCTAssertEqual(groupBinding.chatType, "group")

        let postedGroupRoot = try XCTUnwrap(mock.postedCards.first { $0.id == groupBinding.rootMessageID })
        XCTAssertEqual(postedGroupRoot.receiveID, "oc_sched_nightly")
        XCTAssertEqual(postedGroupRoot.receiveType, "chat_id")
        XCTAssertFalse(String(decoding: postedGroupRoot.data, as: UTF8.self).contains("This group is bound to this terminal tab"))
        XCTAssertTrue(mock.repliedCards.contains { $0.rootID == groupBinding.rootMessageID }, "Output segment card must reply inside root topic thread")

        // B) Explicit .direct task in launchAgent mode MUST post root card to ou_real_owner (open_id), NOT fall back to oc_other_default!
        let dmTask = try coordinator.addScheduledTask(
            name: "Private Standup",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: "/tmp",
            prompt: "Prepare private standup",
            target: .direct,
            deliveryMode: .launchAgent
        )
        let rawDMRun = await coordinator.runScheduledTaskNow(idOrName: dmTask.id)
        let dmRun = try XCTUnwrap(rawDMRun)
        XCTAssertEqual(dmRun.outcome, .dispatched)

        let dmPaneID = try XCTUnwrap(dmRun.paneID)
        let dmBinding = try XCTUnwrap(coordinator.boundTopics[dmPaneID])
        XCTAssertEqual(dmBinding.activeLayout, .topic)
        XCTAssertEqual(dmBinding.chatType, "p2p")
        XCTAssertNil(dmBinding.chatID)

        let postedDMRoot = try XCTUnwrap(mock.postedCards.first { $0.id == dmBinding.rootMessageID })
        XCTAssertEqual(postedDMRoot.receiveID, "ou_real_owner", "Explicit DM target must post to owner open_id, not prefs.targetID")
        XCTAssertEqual(postedDMRoot.receiveType, "open_id")
        XCTAssertTrue(mock.repliedCards.contains { $0.rootID == dmBinding.rootMessageID })
    }

    // MARK: - 7. Rendered Title Landing & Run Count & Preservation

    @MainActor
    func testRenderedTitleLandsOnRootCardAndNotifyCardWithDispatchedRunCount() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_title"
        prefs.appSecret = "sec_title"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        prefs.receiveIDType = .openID
        prefs.scheduleDefaultTitleTemplate = "🔔 {{name}} {{date}} #{{run}}"

        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }
        let fixedFireTime = shanghaiDate(2026, 12, 1, 9, 30)
        coordinator.scheduleEngine.now = { fixedFireTime }

        // A) launchAgent task with custom template.
        let launchTask = try coordinator.addScheduledTask(
            name: "AI Digest",
            trigger: .cron(expression: "30 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            workingDirectory: "/tmp",
            prompt: "Write digest",
            target: .direct,
            deliveryMode: .launchAgent,
            titleTemplate: "📰 {{name}} #{{run}} ({{date}} {{time}})"
        )

        // Seed ledger stats: 1 dispatched, 1 failed, 1 skipped -> next run MUST be #2 (stats.dispatched + 1).
        var seededTasks = coordinator.scheduleEngine.store.tasks
        if let idx = seededTasks.firstIndex(where: { $0.id == launchTask.id }) {
            seededTasks[idx].stats = FeishuScheduleStats(dispatched: 1, completed: 1, skipped: 1, failed: 1)
            coordinator.scheduleEngine.store.replaceTasks(seededTasks)
        }

        let rawLaunchRun = await coordinator.runScheduledTaskNow(idOrName: launchTask.id)
        let launchRun = try XCTUnwrap(rawLaunchRun)
        XCTAssertEqual(launchRun.outcome, .dispatched)
        XCTAssertEqual(launchRun.runNumber, 2)

        let expectedTitle = "📰 AI Digest #2 (2026-12-01 09:30)"
        let paneID = try XCTUnwrap(launchRun.paneID)
        let binding = try XCTUnwrap(coordinator.boundTopics[paneID])
        XCTAssertEqual(binding.customTopicTitle, expectedTitle)

        let rootCard = try XCTUnwrap(mock.postedCards.first { $0.id == binding.rootMessageID })
        let headerLine = try firstMarkdownContent(in: rootCard.data)
        XCTAssertTrue(headerLine.contains("**\(expectedTitle)**"), headerLine)
        XCTAssertFalse(headerLine.contains("Claude Code · \(expectedTitle)"), "Agent name must not be concatenated into custom title")
        XCTAssertTrue(headerLine.contains("Claude Code"), "Agent name should remain visible in subtitle metadata")

        // Tab label remains `⏰ 任务名`.
        let tab = try XCTUnwrap(model.tabs.first { $0.paneIDs.contains(paneID) })
        XCTAssertEqual(tab.label, "⏰ AI Digest")

        // Subsequent root card patch (e.g. working -> idle) preserves custom title.
        await coordinator.syncEngine.patchAllTopicRootCards(for: binding, activityState: .idle)
        let patchedRoot = try XCTUnwrap(mock.patchedCards.last { $0.messageID == binding.rootMessageID })
        let patchedHeader = try firstMarkdownContent(in: patchedRoot.data)
        XCTAssertTrue(patchedHeader.contains("**\(expectedTitle)**"), patchedHeader)

        // B) notifyOnly task uses rendered title from global default template.
        let notifyTask = try coordinator.addScheduledTask(
            name: "Drink Water",
            trigger: .cron(expression: "30 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Hydrate!",
            target: .direct,
            deliveryMode: .notifyOnly
        )
        let rawNotifyRun = await coordinator.runScheduledTaskNow(idOrName: notifyTask.id)
        let notifyRun = try XCTUnwrap(rawNotifyRun)
        XCTAssertEqual(notifyRun.outcome, .completed)
        XCTAssertEqual(notifyRun.runNumber, 1)
        let notifyCard = try XCTUnwrap(mock.postedCards.first { $0.id == notifyRun.messageID })
        let notifyHeader = try firstMarkdownContent(in: notifyCard.data)
        XCTAssertTrue(notifyHeader.contains("**🔔 Drink Water 2026-12-01 #1**"), notifyHeader)
    }

    // MARK: - 8. `/schedule add` in Group Defaults to `.inherit`

    @MainActor
    func testSlashScheduleAddInGroupDefaultsToInheritAndAllowsExplicitTarget() async throws {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_slash"
        prefs.appSecret = "sec_slash"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true

        let (coordinator, _, _) = makeCoordinatorHarness(prefs: prefs)
        defer { coordinator.stop() }
        let botMention = [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_fugue", name: "Fugue")]

        // Bind oc_session_group as a flat group.
        coordinator.topicStore.setGroupBinding(chatID: "oc_session_group", chatName: "Work", paneID: UUID())

        // Adding a schedule inside oc_session_group WITHOUT --target/--chat MUST default to .inherit (and succeed!).
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_inherit",
            messageID: "om_slash_inherit",
            chatID: "oc_session_group",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "/schedule add --cron \"0 9 * * *\" --name \"FromGroup\" --notify hello",
            mentions: botMention
        )))
        let created = try XCTUnwrap(coordinator.findScheduledTask(matching: "FromGroup"))
        XCTAssertEqual(created.target, .inherit)

        // Explicit --target sets the dedicated group.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_explicit",
            messageID: "om_slash_explicit",
            chatID: "oc_session_group",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "/schedule add --cron \"0 10 * * *\" --name \"ExplicitGroup\" --target oc_sched_explicit --notify hello",
            mentions: botMention
        )))
        let explicit = try XCTUnwrap(coordinator.findScheduledTask(matching: "ExplicitGroup"))
        XCTAssertEqual(explicit.target, .group(chatID: "oc_sched_explicit"))

        // Explicit --target pointing to a session-bound group is rejected.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_bad_target",
            messageID: "om_slash_bad_target",
            chatID: "oc_session_group",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "/schedule add --cron \"0 11 * * *\" --name \"BadTarget\" --target oc_session_group --notify hello",
            mentions: botMention
        )))
        XCTAssertNil(coordinator.findScheduledTask(matching: "BadTarget"))
    }

    // MARK: - 9. `fugue feishu title` CLI Parsing, Formatting & Execution

    func testFeishuTitleCLIParsingAndFormatting() throws {
        let env = [ControlProtocolConstants.paneEnvKey: "block:00000000-0000-0000-0000-0000000000aa"]
        let inherited = try ControlCLIParser.parse(["feishu", "title", "AI", "日报", "·", "12-01"], environment: env)
        XCTAssertEqual(inherited.request.op, "feishu")
        XCTAssertEqual(inherited.request.action, "title")
        XCTAssertEqual(inherited.request.block, "block:00000000-0000-0000-0000-0000000000aa")
        XCTAssertEqual(inherited.request.args?["title"], .string("AI 日报 · 12-01"))

        let explicitBlock = try ControlCLIParser.parse(
            ["feishu", "title", "Override Title", "-b", "block:00000000-0000-0000-0000-0000000000bb", "--json"],
            environment: env
        )
        XCTAssertEqual(explicitBlock.request.block, "block:00000000-0000-0000-0000-0000000000bb")
        XCTAssertEqual(explicitBlock.request.args?["title"], .string("Override Title"))
        XCTAssertTrue(explicitBlock.json)

        // Empty title & send-only flags must be rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title"], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "   "], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "Hello", "--chat", "oc_1"], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "Hello", "--content-file", "x.md"], environment: env))

        let formatted = ControlCLIFormatter.formatFeishu(
            ["root_message_id": "om_root_9", "title": "AI 日报"],
            subcommand: "title"
        )
        XCTAssertEqual(formatted, "Updated topic title (om_root_9): AI 日报")
    }

    @MainActor
    func testFeishuTitleUpdatesScheduledAndRegularTopicRootCardsWith120CharTruncation() async throws {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_title_cmd"
        prefs.appSecret = "sec_title_cmd"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"

        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs)
        defer { coordinator.stop() }

        // 1. Scheduled topic with a 150-char title -> truncated to 120 chars and NOT chopped at 80 chars.
        let schedPaneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: schedPaneID, rootMessageID: "om_sched_root", chatID: "oc_sched", scheduledTaskID: "task-99"),
            for: schedPaneID
        )
        let longTitle = String(repeating: "A", count: 100) + String(repeating: "B", count: 50)
        let schedResp = try await FeishuProactiveSendService.handle(
            subcommand: "title",
            args: ["title": .string(longTitle)],
            paneID: schedPaneID,
            coordinator: coordinator
        )
        let expectedTruncated = String(longTitle.prefix(119)) + "…"
        XCTAssertEqual(expectedTruncated.count, 120)
        XCTAssertEqual(schedResp["title"] as? String, expectedTruncated)
        XCTAssertEqual(schedResp["root_message_id"] as? String, "om_sched_root")
        XCTAssertEqual(coordinator.topicStore.binding(for: schedPaneID)?.customTopicTitle, expectedTruncated)

        let patchedSched = try XCTUnwrap(mock.patchedCards.last { $0.messageID == "om_sched_root" })
        let patchedSchedHeader = try firstMarkdownContent(in: patchedSched.data)
        XCTAssertTrue(patchedSchedHeader.contains("**\(expectedTruncated)**"), "120-char title must not be chopped at 80 chars: \(patchedSchedHeader)")

        // 2. Regular (non-scheduled) topic is also supported.
        let regularPaneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: regularPaneID, rootMessageID: "om_reg_root", chatID: nil, chatType: "p2p", scheduledTaskID: nil),
            for: regularPaneID
        )
        let regResp = try await FeishuProactiveSendService.handle(
            subcommand: "title",
            args: ["title": .string("Custom Regular Title")],
            paneID: regularPaneID,
            coordinator: coordinator
        )
        XCTAssertEqual(regResp["title"] as? String, "Custom Regular Title")
        let patchedReg = try XCTUnwrap(mock.patchedCards.last { $0.messageID == "om_reg_root" })
        XCTAssertTrue(try firstMarkdownContent(in: patchedReg.data).contains("**Custom Regular Title**"))

        // 3. Unbound pane fails with .notFound; nil paneID fails with .badRequest.
        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "title",
                args: ["title": .string("Nope")],
                paneID: UUID(),
                coordinator: coordinator
            )
            XCTFail("Expected unbound pane to throw")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .notFound)
        }

        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "title",
                args: ["title": .string("Nope")],
                paneID: nil,
                coordinator: coordinator
            )
            XCTFail("Expected missing paneID to throw")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .badRequest)
        }
    }

    // MARK: - 10. `fugue feishu send --content-file` CLI Parsing & Long-Body Chunking

    func testFeishuSendContentFileCLIParsingAndValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-content-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let reportURL = tempDir.appendingPathComponent("report.md")
        try "# Daily Report\n\n- Item 1\n- 中文条目\n".write(to: reportURL, atomically: true, encoding: .utf8)

        let originalCWD = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(tempDir.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCWD) }

        // Relative path resolved against CLI current directory; stdin closure must NOT be called.
        var stdinCalled = false
        let parsed = try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "--title", "Report", "--chat", "oc_123"],
            environment: [:],
            stdinData: {
                stdinCalled = true
                return Data("should not read stdin".utf8)
            }
        )
        XCTAssertFalse(stdinCalled)
        XCTAssertEqual(parsed.request.action, "send")
        XCTAssertEqual(parsed.request.args?["text"], .string("# Daily Report\n\n- Item 1\n- 中文条目\n"))
        XCTAssertEqual(parsed.request.args?["title"], .string("Report"))
        XCTAssertEqual(parsed.request.args?["chat_id"], .string("oc_123"))

        // Inline `--content-file=PATH` and `--text` option also work.
        let inlineParsed = try ControlCLIParser.parse(
            ["feishu", "send", "--content-file=report.md", "--text"],
            environment: [:]
        )
        XCTAssertEqual(inlineParsed.request.args?["mode"], .string("text"))
        XCTAssertEqual(inlineParsed.request.args?["text"], .string("# Daily Report\n\n- Item 1\n- 中文条目\n"))

        // Mutually exclusive with positional TEXT (and `-`).
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "inline text", "--content-file", "report.md"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "-"],
            environment: [:]
        ))

        // Duplicate --content-file rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "--content-file", "report.md"],
            environment: [:]
        ))

        // Missing file, directory, empty file, invalid UTF-8, and > 256 KiB file rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "does-not-exist.md"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", tempDir.path],
            environment: [:]
        ))

        let emptyURL = tempDir.appendingPathComponent("empty.md")
        try "   \n  ".write(to: emptyURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", emptyURL.path],
            environment: [:]
        ))

        let badUTF8URL = tempDir.appendingPathComponent("bad.bin")
        try Data([0xFF, 0xFE, 0x80]).write(to: badUTF8URL)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", badUTF8URL.path],
            environment: [:]
        ))

        let hugeURL = tempDir.appendingPathComponent("huge.md")
        try Data(repeating: UInt8(ascii: "x"), count: 256 * 1024 + 1).write(to: hugeURL)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", hugeURL.path],
            environment: [:]
        ))
    }

    @MainActor
    func testLongBodyChunkingPreservesCodeFencesAndStaysWithinFeishuLimits() async throws {
        // 1. Unit test code-fence balancing across split boundary.
        let fencedBody = """
        Intro line.

        ```swift
        let alpha = 1111111111111111
        let beta = 2222222222222222
        let gamma = 3333333333333333
        let delta = 4444444444444444
        ```

        Outro line.
        """
        let fencedChunks = FeishuProactiveSendService.splitBodyForDelivery(
            fencedBody,
            maxChunkUTF8Bytes: 85,
            preserveCodeFences: true
        )
        XCTAssertGreaterThan(fencedChunks.count, 1)
        for chunk in fencedChunks {
            let fenceCount = chunk.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count
            XCTAssertEqual(fenceCount % 2, 0, "Each chunk must have balanced code fences:\n\(chunk)")
        }
        XCTAssertTrue(fencedChunks.first?.contains("Intro line.") == true)
        XCTAssertTrue(fencedChunks.last?.contains("Outro line.") == true)

        // 2. Card mode sequential delivery for a 55 KB Markdown report.
        let messaging = FeishuSendAndAttachmentsTests.RecordingFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [] })
        defer { coordinator.stop() }
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_chunk"
        prefs.appSecret = "sec_chunk"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        coordinator.setPreferences(prefs)

        let paneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: paneID, rootMessageID: "om_topic_root", chatID: "oc_sched", layout: .topic),
            for: paneID
        )

        let longMarkdown = (1...240).map { idx in
            "## Section \(idx)\n" + String(repeating: "这是一段包含中文和 Markdown 的长报告内容。", count: 4)
        }.joined(separator: "\n\n")
        XCTAssertGreaterThan(longMarkdown.utf8.count, 40_000)

        let cardResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string(longMarkdown),
                "title": .string("Long Report"),
                "mentions": .array([.string("ou_owner")])
            ],
            paneID: paneID,
            coordinator: coordinator
        )
        let cardIDs = try XCTUnwrap(cardResp["message_ids"] as? [String])
        XCTAssertGreaterThanOrEqual(cardIDs.count, 3)
        XCTAssertEqual(messaging.repliedCards.count, cardIDs.count)
        for (idx, sent) in messaging.repliedCards.enumerated() {
            XCTAssertEqual(sent.messageID, "om_topic_root")
            XCTAssertTrue(sent.inThread)
            XCTAssertLessThanOrEqual(
                sent.data.count,
                FeishuStreamingCardBuilder.maxEncodedCardBytes,
                "Card chunk \(idx + 1) exceeded 29,500 B limit: \(sent.data.count)"
            )
            let raw = String(decoding: sent.data, as: UTF8.self)
            XCTAssertTrue(raw.contains("Long Report (\(idx + 1)/\(cardIDs.count))"), raw)
            if idx == 0 {
                XCTAssertTrue(raw.contains("ou_owner"), "First chunk should carry mentions")
            } else {
                XCTAssertFalse(raw.contains("ou_owner"), "Only first chunk should carry mentions")
            }
        }
        // Verify ordering: Section 1 is in chunk 1 and Section 240 is in the final chunk.
        XCTAssertTrue(String(decoding: messaging.repliedCards.first!.data, as: UTF8.self).contains("Section 1"))
        XCTAssertTrue(String(decoding: messaging.repliedCards.last!.data, as: UTF8.self).contains("Section 240"))

        // 3. Pathological heavy-escaping card (dense quotes) still stays <= 29,500 B per card.
        let denseQuotes = String(repeating: "\"", count: 22_000)
        let denseCards = try FeishuProactiveSendService.buildProactiveCardChunks(title: "Quotes", markdown: denseQuotes)
        XCTAssertGreaterThan(denseCards.count, 1)
        for card in denseCards {
            XCTAssertLessThanOrEqual(card.count, FeishuStreamingCardBuilder.maxEncodedCardBytes)
        }

        // 4. Plain-text mode (`--text`) splits sequentially into chunks <= maxTextMessageChunkBytes.
        let longText = (1...300).map { "Line \($0): " + String(repeating: "abcdef0123456789", count: 10) }.joined(separator: "\n")
        XCTAssertGreaterThan(longText.utf8.count, 45_000)
        let textResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string(longText),
                "mode": .string("text"),
                "chat_id": .string("oc_text_target")
            ],
            paneID: nil,
            coordinator: coordinator
        )
        let textIDs = try XCTUnwrap(textResp["message_ids"] as? [String])
        XCTAssertGreaterThanOrEqual(textIDs.count, 3)
        XCTAssertEqual(messaging.sentTexts.count, textIDs.count)
        for sent in messaging.sentTexts {
            XCTAssertLessThanOrEqual(sent.text.utf8.count, FeishuProactiveSendService.maxTextMessageChunkBytes)
            XCTAssertEqual(sent.receiveID, "oc_text_target")
        }
        XCTAssertTrue(messaging.sentTexts.first!.text.contains("Line 1:"))
        XCTAssertTrue(messaging.sentTexts.last!.text.contains("Line 300:"))
    }

    // MARK: - 11. Legacy JSON Backward Compatibility

    func testLegacyFeishuTopicBindingJSONDecodesWithoutScheduledFields() throws {
        let paneID = UUID()
        let legacyJSON = """
        {
          "paneID": "\(paneID.uuidString)",
          "blockID": "block:\(paneID.uuidString.lowercased())",
          "rootMessageID": "om_legacy_root",
          "streamingMessageID": "om_legacy_seg",
          "workspaceName": "LegacyWS",
          "tabTitle": "Claude",
          "agentName": "Claude Code",
          "displayPath": "/tmp",
          "activityState": "idle",
          "lastSignature": "",
          "lastUpdatedAt": 0,
          "chatID": "oc_legacy_group",
          "chatType": "group"
        }
        """
        let decoded = try JSONDecoder().decode(FeishuTopicBinding.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.paneID, paneID)
        XCTAssertEqual(decoded.rootMessageID, "om_legacy_root")
        XCTAssertNil(decoded.scheduledTaskID)
        XCTAssertNil(decoded.customTopicTitle)
        XCTAssertFalse(decoded.isScheduledTaskTopic)
    }
}
