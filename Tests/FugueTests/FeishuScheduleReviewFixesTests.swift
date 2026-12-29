import AppKit
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleReviewFixesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("fugue.tests.feishu.schedule.p9.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p9-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func basePrefs(
        ownerOpenID: String = "ou_owner_p9",
        groupLayout: FeishuSessionLayout = .flat
    ) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p9"
        prefs.appSecret = "sec_p9"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = groupLayout
        prefs.groupMentionFree = true
        return prefs
    }

    private func makeTopicBinding(
        paneID: UUID = UUID(),
        rootMessageID: String = "om_root_p9",
        chatID: String? = "oc_chat_p9",
        chatType: String? = "group",
        layout: FeishuSessionLayout = .topic,
        activityState: FeishuAgentActivityState = .working,
        scheduledTaskID: String? = nil
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: rootMessageID,
            streamingMessageID: "om_seg_p9",
            workspaceName: "DemoWS",
            tabTitle: "Claude Code",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: activityState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: chatID,
            chatType: chatType,
            scheduledTaskID: scheduledTaskID
        )
        binding.recordRootThread(messageID: rootMessageID, chatID: chatID, chatType: chatType, layout: layout)
        return binding
    }

    private final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
        var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
        var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
        func start(preferences: FeishuBridgePreferences) {}
        func stop() {}
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        modelsProvider: @escaping () -> [WorkspaceModel] = { [] },
        messaging: FeishuBridgeMessaging = MockFeishuMessaging()
    ) -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            transport: NoOpTransport(),
            modelsProvider: modelsProvider
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_p9"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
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
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        return coordinator
    }

    private func firstMarkdownContent(in cardData: Data) throws -> String {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cardData) as? [String: Any])
        let body = try XCTUnwrap(obj["body"] as? [String: Any])
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        let first = try XCTUnwrap(elements.first)
        return try XCTUnwrap(first["content"] as? String)
    }

    private final class FailingChunkMessaging: FeishuBridgeMessaging, @unchecked Sendable {
        var failOnCardAttempt: Int? = nil
        var failOnTextAttempt: Int? = nil
        var cardAttemptCount = 0
        var textAttemptCount = 0
        var postedCardIDs: [String] = []
        var sentTextIDs: [String] = []

        func validateCredentials(preferences: FeishuBridgePreferences) async throws {}

        func postCard(
            cardData: Data,
            preferences: FeishuBridgePreferences,
            receiveIDOverride: String?,
            receiveIDTypeOverride: String?
        ) async throws -> String {
            cardAttemptCount += 1
            if let failAt = failOnCardAttempt, cardAttemptCount == failAt {
                throw FeishuBridgeError.apiError(99991400, "simulated card chunk failure")
            }
            let id = "om_chunk_card_\(cardAttemptCount)"
            postedCardIDs.append(id)
            return id
        }

        func replyCardInThread(rootMessageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws -> String {
            try await postCard(cardData: cardData, preferences: preferences, receiveIDOverride: nil, receiveIDTypeOverride: nil)
        }

        func replyCard(messageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            try await postCard(cardData: cardData, preferences: preferences, receiveIDOverride: nil, receiveIDTypeOverride: nil)
        }

        func patchCard(messageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws {}

        func replyText(rootMessageID: String, text: String, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            try await sendTextMessage(text: text, receiveID: "", receiveIDType: "", replyToMessageID: rootMessageID, inThread: inThread, preferences: preferences)
        }

        func sendTextMessage(
            text: String,
            receiveID: String,
            receiveIDType: String,
            replyToMessageID: String?,
            inThread: Bool,
            preferences: FeishuBridgePreferences
        ) async throws -> String {
            textAttemptCount += 1
            if let failAt = failOnTextAttempt, textAttemptCount == failAt {
                throw FeishuBridgeError.apiError(99991400, "simulated text chunk failure")
            }
            let id = "om_chunk_txt_\(textAttemptCount)"
            sentTextIDs.append(id)
            return id
        }
    }

    // MARK: - F1: Legacy Group Target Conflict & Completed Task Exclusion

    @MainActor
    func testF1LegacyGroupConflictWithSessionBoundGroupAndCompletedTaskExclusion() async throws {
        // Seed legacy JSON using pre-P2 `targetChatID` for:
        // 1) an active task targeting `oc_topic_conflict` (will have an active regular topic),
        // 2) an active task targeting `oc_flat_conflict` (will have a flat group binding),
        // 3) a completed one-shot task targeting `oc_completed_only`.
        let legacyJSON = """
        [
          {
            "id": "legacy-topic-task",
            "name": "Legacy Topic Task",
            "state": "active",
            "trigger": { "cron": { "expression": "0 9 * * *", "timeZoneID": "Asia/Shanghai" } },
            "prompt": "Run report",
            "targetChatID": "oc_topic_conflict",
            "deliveryMode": "notifyOnly"
          },
          {
            "id": "legacy-flat-task",
            "name": "Legacy Flat Task",
            "state": "active",
            "trigger": { "cron": { "expression": "0 10 * * *", "timeZoneID": "Asia/Shanghai" } },
            "prompt": "Run flat report",
            "targetChatID": "oc_flat_conflict",
            "deliveryMode": "notifyOnly"
          },
          {
            "id": "legacy-completed-task",
            "name": "Completed Once Task",
            "state": "completed",
            "trigger": { "once": { "at": "2026-11-01T09:00:00Z" } },
            "prompt": "Done once",
            "targetChatID": "oc_completed_only",
            "deliveryMode": "notifyOnly"
          }
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: FeishuScheduleStore.tasksDefaultsKey)

        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let existingPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "Active Tab"
        ))

        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(botName: "Fugue", botOpenID: "ou_bot_p9")
        let coordinator = makeCoordinatorHarness(
            prefs: basePrefs(groupLayout: .flat),
            modelsProvider: { [model] },
            messaging: mock
        )
        defer { coordinator.stop() }

        // Confirm legacy migration produced `.group(...)` targets.
        XCTAssertEqual(coordinator.findScheduledTask(matching: "legacy-topic-task")?.target, .group(chatID: "oc_topic_conflict"))
        XCTAssertEqual(coordinator.findScheduledTask(matching: "legacy-flat-task")?.target, .group(chatID: "oc_flat_conflict"))
        XCTAssertEqual(coordinator.findScheduledTask(matching: "legacy-completed-task")?.state, .completed)

        // 1. Completed task's group must NOT be counted as a dedicated schedule group.
        let dedicatedSet = FeishuScheduleRouting.dedicatedScheduleGroupIDs(
            defaultTarget: .direct,
            tasks: coordinator.scheduleEngine.tasks
        )
        XCTAssertFalse(dedicatedSet.contains("oc_completed_only"), "Completed tasks must be excluded from dedicatedScheduleGroupIDs")
        XCTAssertFalse(coordinator.isScheduleDedicatedGroup("oc_completed_only"))

        // Establish regular session bindings on both conflict groups.
        coordinator.topicStore.setBinding(
            makeTopicBinding(
                paneID: UUID(),
                rootMessageID: "om_regular_topic_1",
                chatID: "oc_topic_conflict",
                chatType: "group",
                layout: .topic,
                activityState: .idle,
                scheduledTaskID: nil
            ),
            for: UUID()
        )
        coordinator.topicStore.setGroupBinding(chatID: "oc_flat_conflict", chatName: "Work Flat", paneID: existingPane.id)

        // 2. Existing session-bound groups take precedence over schedule-dedicated blocking.
        XCTAssertTrue(coordinator.isSessionBoundGroup("oc_topic_conflict"))
        XCTAssertTrue(coordinator.isSessionBoundGroup("oc_flat_conflict"))
        XCTAssertFalse(coordinator.isScheduleDedicatedGroup("oc_topic_conflict"))
        XCTAssertFalse(coordinator.isScheduleDedicatedGroup("oc_flat_conflict"))

        let botMention = [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_p9", name: "Fugue")]

        // Top-level @bot in `oc_topic_conflict` starts a session launcher instead of being rejected as dedicated.
        let quotesBeforeTopLevel = mock.quotedReplies.count
        let postsBeforeTopLevel = mock.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_f1_top_level",
            messageID: "om_f1_top_level",
            chatID: "oc_topic_conflict",
            chatType: "group",
            senderOpenID: "ou_owner_p9",
            text: "open a session please",
            mentions: botMention
        )))
        let rejectedByDedicatedNotice = mock.quotedReplies.dropFirst(quotesBeforeTopLevel).contains {
            String(decoding: $0.data, as: UTF8.self).contains("dedicated to scheduled tasks")
        }
        XCTAssertFalse(rejectedByDedicatedNotice, "Top-level @bot in a session-bound group must not be blocked by a legacy schedule target")
        XCTAssertGreaterThan(mock.postedCards.count + mock.quotedReplies.count, postsBeforeTopLevel + quotesBeforeTopLevel)

        // `/bind` in `oc_flat_conflict` is NOT rejected as dedicated.
        let quotesBeforeBind = mock.quotedReplies.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_f1_bind",
            messageID: "om_f1_bind",
            chatID: "oc_flat_conflict",
            chatType: "group",
            senderOpenID: "ou_owner_p9",
            text: "/bind",
            mentions: botMention
        )))
        let bindRejected = mock.quotedReplies.dropFirst(quotesBeforeBind).contains {
            String(decoding: $0.data, as: UTF8.self).contains("dedicated to scheduled tasks")
        }
        XCTAssertFalse(bindRejected, "/bind in a session-bound group must not be rejected by a legacy schedule target")

        // Sharing a topic to `oc_topic_conflict` is NOT rejected as dedicated.
        let shareResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_f1_share",
            openMessageID: "om_share_picker_f1",
            openChatID: "oc_other_f1",
            operatorOpenID: "ou_owner_p9",
            value: ["op": "share_topic_submit", "block": "block:\(existingPane.id.uuidString.lowercased())"],
            formValue: ["target_chat_id": "oc_topic_conflict"]
        )))
        let shareToast = (shareResp?["toast"] as? [String: Any])?["content"] as? String ?? ""
        XCTAssertFalse(shareToast.contains("dedicated to scheduled tasks"), "Sharing to a session-bound group must not be blocked by a legacy schedule target: \(shareToast)")

        // 3. Updating non-target fields (e.g. name) on the conflicting legacy task succeeds!
        var renamePatch = FeishuScheduledTaskPatch()
        renamePatch.name = "Renamed Legacy Task"
        let renamed = try coordinator.updateScheduledTask(idOrName: "legacy-topic-task", patch: renamePatch)
        XCTAssertEqual(renamed.name, "Renamed Legacy Task")
        XCTAssertEqual(renamed.target, .group(chatID: "oc_topic_conflict"))

        // Changing target to a session-bound group still fails; addTask and updateScheduleDefaults still reject.
        var badTargetPatch = FeishuScheduledTaskPatch()
        badTargetPatch.target = .group(chatID: "oc_flat_conflict")
        XCTAssertThrowsError(try coordinator.updateScheduledTask(idOrName: "legacy-topic-task", patch: badTargetPatch))
        XCTAssertThrowsError(try coordinator.addScheduledTask(
            name: "New Bad",
            trigger: .cron(expression: "0 9 * * *"),
            prompt: "hi",
            target: .group(chatID: "oc_flat_conflict")
        ))
        XCTAssertThrowsError(try coordinator.updateScheduleDefaults(target: .group(chatID: "oc_flat_conflict")))

        // 4. Executing the legacy task fails and tells the user to change the target to DM or another dedicated group (EN & ZH).
        Localization.shared.set(.english)
        let rawRunEN = await coordinator.runScheduledTaskNow(idOrName: "legacy-topic-task")
        let runEN = try XCTUnwrap(rawRunEN)
        XCTAssertEqual(runEN.outcome, .failed)
        XCTAssertTrue(runEN.detail.contains("oc_topic_conflict"), runEN.detail)
        XCTAssertTrue(
            runEN.detail.lowercased().contains("direct message") && runEN.detail.lowercased().contains("another dedicated group"),
            "Expected actionable target-change guidance in English detail: \(runEN.detail)"
        )

        Localization.shared.set(.simplifiedChinese)
        let rawRunZH = await coordinator.runScheduledTaskNow(idOrName: "legacy-topic-task")
        let runZH = try XCTUnwrap(rawRunZH)
        XCTAssertEqual(runZH.outcome, .failed)
        XCTAssertTrue(runZH.detail.contains("oc_topic_conflict"), runZH.detail)
        XCTAssertTrue(
            runZH.detail.contains("私聊") && runZH.detail.contains("另一个专用群"),
            "Expected actionable target-change guidance in Chinese detail: \(runZH.detail)"
        )
    }

    // MARK: - F2: Latest-Coverage Work Calendar Selection & Custom Reminder Copy

    @MainActor
    func testF2WorkCalendarSelectsLatestCoverageEndAndCustomReminderCopy() async throws {
        let localURL = tempDir.appendingPathComponent("feishu-work-calendars.json")
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        func writeCalendarFile(
            to url: URL,
            endDate: String,
            enName: String,
            restDates: [String] = [],
            workDates: [String] = []
        ) throws {
            let restList = restDates.map { "\"\($0)\"" }.joined(separator: ", ")
            let workList = workDates.map { "\"\($0)\"" }.joined(separator: ", ")
            let json = """
            {
              "version": 1,
              "calendars": {
                "cn": {
                  "displayNames": { "zh": "\(enName)", "en": "\(enName)" },
                  "timeZone": "Asia/Shanghai",
                  "coverage": { "start": "2026-01-01", "end": "\(endDate)" },
                  "workWeek": [1, 2, 3, 4, 5],
                  "restDates": [\(restList)],
                  "workDates": [\(workList)]
                }
              }
            }
            """
            try json.write(to: url, atomically: true, encoding: .utf8)
        }

        // Case 1: Custom covers only 2026 while built-in covers 2027 -> must pick built-in!
        try writeCalendarFile(to: localURL, endDate: "2026-12-31", enName: "Legacy Custom 2026")
        let res1 = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: nil)
        XCTAssertEqual(res1.source, .builtin)
        XCTAssertEqual(res1.definition.coverage.end, "2027-12-31")
        let check2027 = FeishuWorkCalendarRegistry.checkForTask(
            calendarID: "cn",
            dayType: .workday,
            isOnceTrigger: false,
            at: shanghaiDate(2027, 2, 8), // Built-in 2027 Spring Festival rest day
            localFileURL: localURL,
            autoFileURL: nil
        )
        XCTAssertEqual(check2027?.status, .rest)
        XCTAssertEqual(check2027?.reason, .restDate)
        let list1 = FeishuWorkCalendarRegistry.listCalendars(localFileURL: localURL, autoFileURL: nil)
        XCTAssertEqual(list1.first(where: { $0.id == "cn" })?.kind, .builtin)

        // Case 2: Custom covers 2027 (same end as built-in 2027) -> tie-breaker picks custom!
        try writeCalendarFile(to: localURL, endDate: "2027-12-31", enName: "Custom 2027", restDates: ["2027-03-10"])
        let resTieBuiltin = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: nil)
        XCTAssertEqual(resTieBuiltin.source, .local)
        XCTAssertEqual(resTieBuiltin.definition.displayNames?.en, "Custom 2027")
        let listTieBuiltin = FeishuWorkCalendarRegistry.listCalendars(localFileURL: localURL, autoFileURL: nil)
        XCTAssertEqual(listTieBuiltin.first(where: { $0.id == "cn" })?.kind, .local)

        // Case 3: Custom covers 2027 while auto-updated covers 2028 -> must pick auto-updated!
        try writeCalendarFile(to: autoURL, endDate: "2028-12-31", enName: "Auto 2028", restDates: ["2028-01-01"])
        let resAutoWins = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(resAutoWins.source, .autoUpdated)
        XCTAssertEqual(resAutoWins.definition.coverage.end, "2028-12-31")
        let listAutoWins = FeishuWorkCalendarRegistry.listCalendars(localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(listAutoWins.first(where: { $0.id == "cn" })?.kind, .autoUpdated)

        // Case 4: Custom covers 2028 (same end as auto 2028) -> tie-breaker picks custom!
        try writeCalendarFile(to: localURL, endDate: "2028-12-31", enName: "Custom 2028", restDates: ["2028-01-01", "2028-06-06"])
        let resTieAuto = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(resTieAuto.source, .local)
        XCTAssertEqual(resTieAuto.definition.displayNames?.en, "Custom 2028")

        // Case 5: Custom covers 2029 (later than auto 2028 & built-in 2027) -> picks custom!
        try writeCalendarFile(to: localURL, endDate: "2029-12-31", enName: "Custom 2029")
        let resCustomLater = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(resCustomLater.source, .local)
        XCTAssertEqual(resCustomLater.definition.coverage.end, "2029-12-31")

        // Case 6: Expiry & out-of-coverage alert copy for a custom `cn` calendar MUST point to
        // `feishu-work-calendars.json` and NOT claim automatic updates will fetch it!
        try writeCalendarFile(to: localURL, endDate: "2028-12-31", enName: "Custom CN 2028")
        let mock = MockFeishuMessaging()
        let coordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: mock)
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = localURL
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        coordinator.scheduleEngine.calendarAutoUpdateEnabledProvider = { true }

        var currentTime = shanghaiDate(2028, 12, 10, 9, 0) // 21 days before 2028-12-31
        coordinator.scheduleEngine.now = { currentTime }
        _ = try coordinator.addScheduledTask(
            name: "Custom CN Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Ping",
            target: .direct,
            deliveryMode: .notifyOnly
        )

        // Expiring soon alert (EN)
        Localization.shared.set(.english)
        await coordinator.scheduleEngine.evaluateCalendarExpiryReminders(at: currentTime)
        let expiryCardEN = String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(expiryCardEN.contains("feishu-work-calendars.json"), expiryCardEN)
        XCTAssertFalse(expiryCardEN.contains("Automatic updates will fetch"), "Custom cn calendar reminder must not say automatic updates will fetch: \(expiryCardEN)")

        // Out-of-coverage alert (ZH)
        Localization.shared.set(.simplifiedChinese)
        currentTime = shanghaiDate(2029, 1, 2, 9, 0)
        var seeded = coordinator.scheduleEngine.store.tasks
        seeded[0].nextRunAt = currentTime
        coordinator.scheduleEngine.store.replaceTasks(seeded)
        await coordinator.scheduleEngine.tick(at: currentTime)
        let outCardZH = String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(outCardZH.contains("feishu-work-calendars.json"), outCardZH)
        XCTAssertFalse(outCardZH.contains("calendars --refresh"), "Custom cn out-of-coverage alert should tell user to update custom file instead of --refresh: \(outCardZH)")
        XCTAssertFalse(outCardZH.contains("将自动更新"), outCardZH)
    }

    // MARK: - F3: Idle Tab Cleanup Last-Tab Guard & Common-Mode Schedule Timer

    @MainActor
    func testF3IdleTabCleanupRefusesToCloseLastRemainingTabAndClosesWhenAnotherWindowExists() async throws {
        let model1 = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        var liveModels: [WorkspaceModel] = [model1]
        defer { liveModels.forEach { $0.closeAll() } }

        let initialTab = try XCTUnwrap(model1.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "Temp User Tab"
        ))

        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        let coordinator = makeCoordinatorHarness(
            prefs: basePrefs(),
            modelsProvider: { liveModels }
        )
        defer { coordinator.stop() }
        // Idle tab cleanup keeps non-shell foreground commands alive; use an idle interactive
        // shell here so this test exercises the last-remaining-tab guard specifically.
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
                label: label,
                focus: true
            )
        }
        coordinator.scheduleEngine.now = { currentTime }

        let task = try coordinator.addScheduledTask(
            name: "Lone Scheduler Tab",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Run job",
            target: .direct,
            tabIdleCloseHours: 1
        )

        let rawRun = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let run = try XCTUnwrap(rawRun)
        let schedPaneID = try XCTUnwrap(run.paneID)
        let schedPane = try XCTUnwrap(model1.panes[schedPaneID])
        let shellReadyDeadline = Date().addingTimeInterval(2.0)
        while Date() < shellReadyDeadline,
              schedPane.liveForegroundProcessForAgentCheck()?.interactiveShell != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Close the initial user tab so the scheduler-created tab is now the ONLY tab across all windows.
        if let userTab = model1.tabs.first(where: { $0.paneIDs.contains(initialTab.id) }) {
            model1.closeTab(userTab.id)
        }
        XCTAssertEqual(model1.tabs.count, 1)

        // Settle the run as `.completed` and make it idle past threshold (3h > 1h).
        if var b = coordinator.topicStore.binding(for: schedPaneID) {
            b.activityState = .working
            b.hasObservedForegroundAgent = true
            coordinator.topicStore.setBinding(b, for: schedPaneID)
        }
        coordinator.scheduleEngine.markActiveRunObservedWorking(paneID: schedPaneID)
        if var b = coordinator.topicStore.binding(for: schedPaneID) {
            b.activityState = .done
            coordinator.topicStore.setBinding(b, for: schedPaneID)
        }
        currentTime = currentTime.addingTimeInterval(60)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.count, 1)

        currentTime = currentTime.addingTimeInterval(3 * 3600)
        schedPane.lastActivityAt = currentTime.addingTimeInterval(-3 * 3600)
        await coordinator.scheduleEngine.tick(at: currentTime)

        // Must NOT close because it is the last remaining tab across all open windows!
        XCTAssertFalse(schedPane.isClosed, "Idle cleanup must not close the last remaining tab across all windows")
        XCTAssertEqual(model1.tabs.count, 1)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.count, 1, "Kept tab should remain tracked for future ticks")

        // Open a second window/workspace with its own tab -> next tick MUST close the idle scheduler tab!
        let model2 = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        _ = try XCTUnwrap(model2.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "Other Window Tab"
        ))
        liveModels.append(model2)

        currentTime = currentTime.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertTrue(schedPane.isClosed, "Once another window exists, idle scheduler tab should close on the next tick")
        XCTAssertEqual(model2.tabs.count, 1)
    }

    @MainActor
    func testF3ScheduleEngineTimerFiresDuringModalPanelRunLoopMode() throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        var dispatchCount = 0
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            dispatchCount += 1
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        defer { engine.stop() }
        engine.calendarFileURL = nil
        engine.autoCalendarFileURL = nil
        engine.tickInterval = 0.02

        let fireTime = Date().addingTimeInterval(-5)
        let task = try engine.addTask(
            name: "Modal Timer Task",
            trigger: .once(at: fireTime),
            prompt: "Ping",
            deliveryMode: .notifyOnly
        )
        var seeded = engine.store.tasks
        if let idx = seeded.firstIndex(where: { $0.id == task.id }) {
            seeded[idx].nextRunAt = fireTime
            engine.store.replaceTasks(seeded)
        }

        engine.start()

        // Spin ONLY `.modalPanel` run loop mode (never `.default`) to verify `.common` mode registration.
        let deadline = Date().addingTimeInterval(0.6)
        while dispatchCount == 0 && Date() < deadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThanOrEqual(dispatchCount, 1, "Schedule timer must fire in .common/.modalPanel run loop modes")
    }

    // MARK: - F4: Deleting a Running Task Settles Active Run as Interrupted

    @MainActor
    func testF4DeletingRunningTaskSettlesDispatchedRunAsInterruptedAndRemovesActiveRun() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let fixedNow = shanghaiDate(2026, 12, 1, 9, 0)
        var currentTime = fixedNow
        var runsChangedCallbacks = 0

        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(
                outcome: .dispatched,
                messageID: "om_running_1",
                paneID: UUID(),
                detail: "Started Claude Code"
            )
        }
        engine.calendarFileURL = nil
        engine.autoCalendarFileURL = nil
        engine.now = { currentTime }
        engine.onRunsChanged = { _ in runsChangedCallbacks += 1 }

        let task = try engine.addTask(
            name: "Long Running Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run long job",
            deliveryMode: .launchAgent
        )
        let rawRun = await engine.runTaskNow(idOrName: task.id)
        let run = try XCTUnwrap(rawRun)
        XCTAssertEqual(run.outcome, .dispatched)
        XCTAssertEqual(engine.activeRuns.count, 1)
        let callbacksBeforeDelete = runsChangedCallbacks

        currentTime = fixedNow.addingTimeInterval(120)
        Localization.shared.set(.english)
        let deleted = engine.deleteTask(idOrName: task.id)
        XCTAssertEqual(deleted?.id, task.id)
        XCTAssertTrue(engine.activeRuns.isEmpty)
        XCTAssertNil(engine.findTask(matching: task.id))
        XCTAssertGreaterThan(runsChangedCallbacks, callbacksBeforeDelete)

        let settled = try XCTUnwrap(engine.runs.first(where: { $0.id == run.id }))
        XCTAssertEqual(settled.outcome, .interrupted)
        XCTAssertEqual(settled.completedAt, currentTime)
        XCTAssertTrue(settled.detail.lowercased().contains("task deleted"), settled.detail)

        // Persisted state reflects settlement across reload.
        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(reloaded.activeRuns.isEmpty)
        XCTAssertEqual(reloaded.runs.first(where: { $0.id == run.id })?.outcome, .interrupted)

        // Verify Chinese detail translation as well.
        Localization.shared.set(.simplifiedChinese)
        let taskZH = try engine.addTask(
            name: "中文任务",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "执行",
            deliveryMode: .launchAgent
        )
        let rawRunZH = await engine.runTaskNow(idOrName: taskZH.id)
        let runZH = try XCTUnwrap(rawRunZH)
        _ = engine.deleteTask(idOrName: taskZH.id)
        let settledZH = try XCTUnwrap(engine.runs.first(where: { $0.id == runZH.id }))
        XCTAssertEqual(settledZH.outcome, .interrupted)
        XCTAssertTrue(settledZH.detail.contains("任务已删除"), settledZH.detail)
    }

    // MARK: - F5: Calendar Updater Cross-Year Late-December Spillover Dates

    @MainActor
    func testF5CalendarUpdaterAcceptsPreviousYearLateDecemberSpilloverAndRejectsOthers() async throws {
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // Mirrors real holiday-cn `2023.json` which includes `2022-12-31` for New Year's Day.
        let payload2028WithSpillover = """
        {
          "year": 2028,
          "papers": ["https://www.gov.cn/2028"],
          "days": [
            { "name": "元旦", "date": "2027-12-25", "isOffDay": false },
            { "name": "元旦", "date": "2027-12-31", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-01", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-02", "isOffDay": true }
          ]
        }
        """

        let updater = FeishuWorkCalendarUpdater(
            localFileURLProvider: { nil },
            autoFileURLProvider: { autoURL },
            now: { self.shanghaiDate(2027, 11, 15, 10, 0) },
            isEnabledProvider: { true },
            fetcher: { _ in
                FeishuWorkCalendarFetchResponse(statusCode: 200, data: Data(payload2028WithSpillover.utf8))
            }
        )

        let status = await updater.checkForUpdates()
        XCTAssertEqual(status.outcome, .updated, status.detail)
        XCTAssertEqual(status.updatedYears, [2028])

        let resolved = try FeishuWorkCalendarRegistry.resolveDetailed(
            calendarID: "cn",
            localFileURL: nil,
            autoFileURL: autoURL
        )
        XCTAssertEqual(resolved.source, .autoUpdated)
        XCTAssertEqual(resolved.definition.coverage.start, "2026-01-01", "coverage.start must remain unchanged")
        XCTAssertEqual(resolved.definition.coverage.end, "2028-12-31")
        XCTAssertTrue(resolved.definition.restDates.contains("2027-12-31"))
        XCTAssertTrue(resolved.definition.workDates.contains("2027-12-25"))
        XCTAssertTrue(resolved.definition.restDates.contains("2028-01-01"))

        // Merging spillover date that already exists in base (either restDates or workDates) must not duplicate or conflict.
        var baseWithExistingSpillover = FeishuWorkCalendarRegistry.builtinChina
        baseWithExistingSpillover.workDates.append("2027-12-31")
        let mergedOverride = try FeishuWorkCalendarUpdater.merge(
            year: 2028,
            restDates: ["2027-12-31", "2028-01-01"],
            workDates: [],
            into: baseWithExistingSpillover
        )
        XCTAssertEqual(mergedOverride.coverage.start, "2026-01-01")
        XCTAssertEqual(mergedOverride.coverage.end, "2028-12-31")
        XCTAssertEqual(mergedOverride.restDates.filter { $0 == "2027-12-31" }.count, 1)
        XCTAssertFalse(mergedOverride.workDates.contains("2027-12-31"))

        // Non-spillover dates from previous year (e.g. 2027-12-24) or next year (2029-01-01) must still fail validation.
        let badPayloads = [
            #"{"year": 2028, "days": [{"date": "2027-12-24", "isOffDay": true}, {"date": "2028-01-01", "isOffDay": true}]}"#,
            #"{"year": 2028, "days": [{"date": "2029-01-01", "isOffDay": true}]}"#,
            #"{"year": 2028, "days": [{"date": "2026-12-31", "isOffDay": true}]}"#
        ]
        for bad in badPayloads {
            let decoded = try JSONDecoder().decode(FeishuHolidayCNPayload.self, from: Data(bad.utf8))
            XCTAssertThrowsError(try FeishuWorkCalendarUpdater.validateHolidayCNPayload(decoded, expectedYear: 2028))
        }
    }

    // MARK: - F6: Throttle Calendar Expiry Reminder Evaluation to Once Per Hour

    @MainActor
    func testF6CalendarExpiryEvaluationThrottledToOncePerHourWithImmediateRefresh() async throws {
        let localURL = tempDir.appendingPathComponent("feishu-work-calendars.json")
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // Start with a custom `cn` calendar covering 2028 so it is NOT expiring on 2027-12-01.
        let custom2028 = """
        {
          "version": 1,
          "calendars": {
            "cn": {
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": [],
              "workDates": []
            }
          }
        }
        """
        try custom2028.write(to: localURL, atomically: true, encoding: .utf8)

        var currentTime = shanghaiDate(2027, 12, 1, 9, 0) // 30 days before built-in 2027-12-31
        var receivedAlerts: [FeishuScheduleCalendarAlertContext] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = localURL
        engine.autoCalendarFileURL = autoURL
        engine.now = { currentTime }
        engine.calendarAutoUpdateEnabledProvider = { true }
        engine.calendarUpdater.fetcher = { _ in
            FeishuWorkCalendarFetchResponse(statusCode: 404, data: Data())
        }
        engine.calendarAlertSender = { context in
            receivedAlerts.append(context)
            return true
        }

        _ = try engine.addTask(
            name: "Expiry Throttle Task",
            trigger: .cron(expression: "0 23 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Ping",
            deliveryMode: .notifyOnly
        )

        // Tick 1 at 09:00 evaluates once against 2028 custom calendar -> 0 alerts.
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.calendarExpiryEvaluationCount, 1)
        XCTAssertEqual(receivedAlerts.count, 0)

        // Remove custom 2028 file at 09:05 so built-in 2027 (expiring in 30 days) would alert IF evaluated.
        try FileManager.default.removeItem(at: localURL)

        // Multiple ticks within 1 hour (09:10, 09:30, 09:59) must NOT re-evaluate!
        for offsetMinutes in [10, 30, 59] {
            currentTime = shanghaiDate(2027, 12, 1, 9, offsetMinutes)
            await engine.tick(at: currentTime)
            XCTAssertEqual(engine.calendarExpiryEvaluationCount, 1, "Evaluation count must not grow within 1-hour window")
            XCTAssertEqual(receivedAlerts.count, 0, "Tick at +0:\(offsetMinutes) must be throttled within the 1-hour window")
        }

        // At 10:00 (1 hour elapsed), tick re-evaluates and sends the expiry alert!
        currentTime = shanghaiDate(2027, 12, 1, 10, 0)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.calendarExpiryEvaluationCount, 2)
        XCTAssertEqual(receivedAlerts.count, 1, "Tick after 1 hour must re-evaluate calendar expiry reminders")

        // Reset reminder cooldown and test that manual `refreshWorkCalendars` evaluates immediately even within 1 hour.
        var clearedState = store.calendarState
        clearedState.lastExpiryReminderAtByCalendar.removeAll()
        store.replaceCalendarState(clearedState)

        currentTime = shanghaiDate(2027, 12, 1, 10, 5)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.calendarExpiryEvaluationCount, 2)
        XCTAssertEqual(receivedAlerts.count, 1, "Tick 5 minutes after evaluation must still be throttled")

        _ = await engine.refreshWorkCalendars(at: currentTime)
        XCTAssertEqual(engine.calendarExpiryEvaluationCount, 3)
        XCTAssertEqual(receivedAlerts.count, 2, "Manual refreshWorkCalendars must evaluate expiry reminders immediately")
    }

    // MARK: - F7: Regular Cards Truncate at 80, Custom & Scheduled Titles Keep 120

    @MainActor
    func testF7RegularCardsTruncateAt80WhileCustomAndScheduledTitlesPreserve120() async throws {
        let title100 = String(repeating: "X", count: 100)
        let title115 = String(repeating: "Y", count: 115)
        let title130 = String(repeating: "Z", count: 130)

        // 1. Regular proactive card: 100-char title truncated to 80.
        let proactiveData = try FeishuStreamingCardBuilder.buildProactiveCardData(title: title100, markdown: "body")
        let proactiveHeader = try firstMarkdownContent(in: proactiveData)
        XCTAssertTrue(proactiveHeader.contains("**\(String(repeating: "X", count: 80))**"), proactiveHeader)
        XCTAssertFalse(proactiveHeader.contains(String(repeating: "X", count: 81)), proactiveHeader)

        // 2. Regular launcher status card: 100-char title truncated to 80.
        let statusData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: title100,
            tagText: "Info",
            tagColor: "blue",
            bodyMarkdown: "body"
        )
        let statusHeader = try firstMarkdownContent(in: statusData)
        XCTAssertTrue(statusHeader.contains("**\(String(repeating: "X", count: 80))**"), statusHeader)
        XCTAssertFalse(statusHeader.contains(String(repeating: "X", count: 81)), statusHeader)

        // 3. Regular topic root card (no customTitle): long tabTitle truncated to 80.
        let regularRootData = try FeishuStreamingCardBuilder.buildTopicRootCardData(
            agentName: "Claude Code",
            tabTitle: title100,
            workspaceName: "WS",
            displayPath: "/tmp",
            activityState: .working
        )
        let regularRootHeader = try firstMarkdownContent(in: regularRootData)
        XCTAssertFalse(regularRootHeader.contains(String(repeating: "X", count: 81)), regularRootHeader)

        // 4. Custom topic root card (`customTitle` / `fugue feishu title` / scheduled launchAgent): keeps up to 120.
        let customRootData = try FeishuStreamingCardBuilder.buildTopicRootCardData(
            agentName: "Claude Code",
            tabTitle: "tab",
            workspaceName: "WS",
            displayPath: "/tmp",
            activityState: .working,
            customTitle: title115
        )
        let customRootHeader = try firstMarkdownContent(in: customRootData)
        XCTAssertTrue(customRootHeader.contains("**\(title115)**"), customRootHeader)

        let over120RootData = try FeishuStreamingCardBuilder.buildTopicRootCardData(
            agentName: "Claude Code",
            tabTitle: "tab",
            workspaceName: "WS",
            displayPath: "/tmp",
            activityState: .working,
            customTitle: title130
        )
        let over120RootHeader = try firstMarkdownContent(in: over120RootData)
        XCTAssertTrue(over120RootHeader.contains("**\(String(repeating: "Z", count: 119))…**"), over120RootHeader)

        // 5. Scheduled `notifyOnly` task with 105-char rendered title preserves full 105-char title.
        let mock = MockFeishuMessaging()
        let coordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: mock)
        defer { coordinator.stop() }
        let title105 = String(repeating: "N", count: 105)
        let task = try coordinator.addScheduledTask(
            name: title105,
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Notify body",
            target: .direct,
            deliveryMode: .notifyOnly,
            titleTemplate: "{{name}}"
        )
        let rawNotifyRun = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let notifyRun = try XCTUnwrap(rawNotifyRun)
        XCTAssertEqual(notifyRun.outcome, .completed)
        let notifyHeader = try firstMarkdownContent(in: try XCTUnwrap(mock.postedCards.last?.data))
        XCTAssertTrue(notifyHeader.contains("**\(title105)**"), notifyHeader)

        // 6. `fugue feishu title` setting a 110-char custom topic title preserves all 110 chars on patched root card.
        let titlePaneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: titlePaneID, rootMessageID: "om_title_root_1", chatID: nil, chatType: "p2p"),
            for: titlePaneID
        )
        let title110 = String(repeating: "T", count: 110)
        _ = try await FeishuProactiveSendService.handle(
            subcommand: "title",
            args: ["title": .string(title110)],
            paneID: titlePaneID,
            coordinator: coordinator
        )
        let patchedTitleCard = try XCTUnwrap(mock.patchedCards.last(where: { $0.messageID == "om_title_root_1" }))
        let patchedTitleHeader = try firstMarkdownContent(in: patchedTitleCard.data)
        XCTAssertTrue(patchedTitleHeader.contains("**\(title110)**"), patchedTitleHeader)
    }

    // MARK: - F8: Chunked Send Midway Failure Reports Partial Progress & Message IDs

    @MainActor
    func testF8ChunkedSendMidwayFailureReportsPartialCountMessageIDsAndRetryWarning() async throws {
        // Generate a body that splits into 3 chunks in both card mode (~20KB budget) and text mode (~20KB budget).
        let paragraph = String(repeating: "Line of report data with useful metrics and details.\n", count: 40)
        let threeChunkBody = Array(repeating: paragraph, count: 24).joined(separator: "\n\n")
        let cardChunks = try FeishuProactiveSendService.buildProactiveCardChunks(title: "Long Report", markdown: threeChunkBody)
        let textChunks = FeishuProactiveSendService.splitBodyForDelivery(
            threeChunkBody,
            maxChunkUTF8Bytes: FeishuProactiveSendService.maxTextMessageChunkBytes,
            preserveCodeFences: false
        )
        XCTAssertGreaterThanOrEqual(cardChunks.count, 3, "Fixture must produce >= 3 card chunks")
        XCTAssertGreaterThanOrEqual(textChunks.count, 3, "Fixture must produce >= 3 text chunks")

        // 1. Card mode: chunk 3 fails after chunks 1 & 2 succeed.
        let cardMessaging = FailingChunkMessaging()
        cardMessaging.failOnCardAttempt = 3
        let cardCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: cardMessaging)
        defer { cardCoordinator.stop() }

        var capturedCardFailure: LocalControlFailure?
        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "title": .string("Long Report"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: cardCoordinator
            )
            XCTFail("Expected chunk 3 send failure")
        } catch let failure as LocalControlFailure {
            capturedCardFailure = failure
            XCTAssertEqual(cardMessaging.postedCardIDs, ["om_chunk_card_1", "om_chunk_card_2"])
            XCTAssertTrue(failure.message.contains("2/\(cardChunks.count)"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_card_1"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_card_2"), failure.message)
            XCTAssertTrue(
                failure.message.lowercased().contains("do not retry") || failure.message.contains("不要整段重试"),
                failure.message
            )
            XCTAssertEqual(failure.details?["partial_send"], .bool(true))
            XCTAssertEqual(failure.details?["sent_chunks"], .number(2))
            XCTAssertEqual(failure.details?["total_chunks"], .number(Double(cardChunks.count)))
            XCTAssertEqual(failure.details?["failed_chunk"], .number(3))
            XCTAssertEqual(
                failure.details?["sent_message_ids"],
                .array([.string("om_chunk_card_1"), .string("om_chunk_card_2")])
            )
        }

        // 2. Wire serialization -> UnixLineControlClient decoding -> `--json` CLI formatting & exit code 1.
        let cardFailure = try XCTUnwrap(capturedCardFailure)
        let wireReply = LocalControlServer.errorReplyPayload(for: cardFailure)
        var wireWithProtocol = wireReply
        wireWithProtocol["protocol"] = ControlProtocolConstants.protocolVersion
        let wireData = try JSONSerialization.data(withJSONObject: wireWithProtocol)

        XCTAssertThrowsError(try UnixLineControlClient.parseResponse(wireData)) { err in
            guard let decoded = err as? LocalControlFailure else {
                return XCTFail("Expected LocalControlFailure, got \(err)")
            }
            XCTAssertEqual(decoded.message, cardFailure.message)
            XCTAssertEqual(decoded.details?["sent_chunks"], .number(2))
            XCTAssertEqual(decoded.details?["total_chunks"], .number(Double(cardChunks.count)))
            XCTAssertEqual(decoded.details?["failed_chunk"], .number(3))
            XCTAssertEqual(
                decoded.details?["sent_message_ids"],
                .array([.string("om_chunk_card_1"), .string("om_chunk_card_2")])
            )
        }

        let errorJSONData = try XCTUnwrap(ControlCLIRunner.formatErrorJSON(for: cardFailure))
        let errorJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: errorJSONData) as? [String: Any])
        XCTAssertEqual(errorJSON["ok"] as? Bool, false)
        XCTAssertEqual(errorJSON["partial_send"] as? Bool, true)
        XCTAssertEqual((errorJSON["sent_chunks"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((errorJSON["total_chunks"] as? NSNumber)?.intValue, cardChunks.count)
        XCTAssertEqual((errorJSON["failed_chunk"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual(errorJSON["sent_message_ids"] as? [String], ["om_chunk_card_1", "om_chunk_card_2"])
        XCTAssertEqual(errorJSON["message_ids"] as? [String], ["om_chunk_card_1", "om_chunk_card_2"])
        XCTAssertNotNil(errorJSON["retry_warning"] as? String)
        let jsonErrMsg = try XCTUnwrap(errorJSON["error"] as? String)
        XCTAssertTrue(jsonErrMsg.contains("2/\(cardChunks.count)"), jsonErrMsg)
        XCTAssertTrue(jsonErrMsg.contains("om_chunk_card_1"), jsonErrMsg)

        // End-to-end socket + ControlCLIRunner exit code verification (must exit non-zero).
        let sockDir = URL(fileURLWithPath: "/tmp/fugue-p9-f8-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("app.sock").path
        let socketServer = try UnixLineControlServer(
            path: sockPath,
            queueLabel: "fugue.test.f8",
            protocolVersion: ControlProtocolConstants.protocolVersion,
            maximumRequest: UnixLineControlClient.maximumRequest,
            maximumResponse: UnixLineControlClient.maximumResponse,
            maxConcurrentClients: 2,
            onErrorReplyOnEOF: true
        ) { _, _, complete in
            complete(.reply(LocalControlServer.errorReplyPayload(for: cardFailure)))
        }
        socketServer.start()
        defer { socketServer.stop() }

        let cliExitCode = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let code = ControlCLIRunner.run(
                    rawArguments: ["feishu", "send", "--socket", sockPath, "--chat", "oc_target_f8", "--json", "test"],
                    environment: [:]
                )
                continuation.resume(returning: code)
            }
        }
        XCTAssertEqual(cliExitCode, 1, "Partial send failure in --json mode must exit with non-zero status")

        let cliTextExitCode = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let code = ControlCLIRunner.run(
                    rawArguments: ["feishu", "send", "--socket", sockPath, "--chat", "oc_target_f8", "test"],
                    environment: [:]
                )
                continuation.resume(returning: code)
            }
        }
        XCTAssertEqual(cliTextExitCode, 1, "Partial send failure in text mode must exit with non-zero status")

        // 3. Text mode: chunk 2 fails after chunk 1 succeeds.
        let textMessaging = FailingChunkMessaging()
        textMessaging.failOnTextAttempt = 2
        let textCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: textMessaging)
        defer { textCoordinator.stop() }

        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "mode": .string("text"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: textCoordinator
            )
            XCTFail("Expected text chunk 2 send failure")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(textMessaging.sentTextIDs, ["om_chunk_txt_1"])
            XCTAssertTrue(failure.message.contains("1/\(textChunks.count)"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_txt_1"), failure.message)
            XCTAssertTrue(
                failure.message.lowercased().contains("do not retry") || failure.message.contains("不要整段重试"),
                failure.message
            )
        }

        // 3. First chunk failure (0 chunks sent) must NOT falsely claim partial delivery.
        let firstFailMessaging = FailingChunkMessaging()
        firstFailMessaging.failOnCardAttempt = 1
        let firstFailCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: firstFailMessaging)
        defer { firstFailCoordinator.stop() }
        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "title": .string("Long Report"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: firstFailCoordinator
            )
            XCTFail("Expected chunk 1 send failure")
        } catch {
            XCTAssertTrue(firstFailMessaging.postedCardIDs.isEmpty)
            XCTAssertFalse(error.localizedDescription.lowercased().contains("do not retry"), error.localizedDescription)
        }
    }

    // MARK: - F9: confirmRestore Only Called on Last Window Close When Keep-Running Is Enabled

    func testF9ConfirmRestoreOnlyCalledOnLastWindowCloseWhenKeepRunningIsEnabled() {
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer {
            if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        }

        // Case 1: keepRunningAfterLastWindowClosed == false -> unconfirmed restore counter MUST NOT be cleared!
        do {
            SessionRestore.setEnabled(true, defaults: defaults)
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            defaults.set(1, forKey: SessionRestore.unconfirmedRestoresKey)

            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            #if DEBUG
            delegate.debugExecutionMode = .background
            #endif
            defer { for window in Array(delegate.windows) { window.close() } }

            let window = delegate.createWorkspaceWindow(directory: tempDir.path)!
            XCTAssertEqual(delegate.windows.count, 1)
            window.close()

            XCTAssertEqual(
                defaults.integer(forKey: SessionRestore.unconfirmedRestoresKey),
                1,
                "Closing the last window with keepRunning OFF must NOT clear unconfirmedRestoresKey"
            )
        }

        // Case 2: keepRunningAfterLastWindowClosed == true -> unconfirmed restore counter IS cleared!
        do {
            SessionRestore.setEnabled(true, defaults: defaults)
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(true, in: defaults)
            defaults.set(1, forKey: SessionRestore.unconfirmedRestoresKey)

            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            #if DEBUG
            delegate.debugExecutionMode = .background
            #endif
            defer { for window in Array(delegate.windows) { window.close() } }

            let window = delegate.createWorkspaceWindow(directory: tempDir.path)!
            XCTAssertEqual(delegate.windows.count, 1)
            window.close()

            XCTAssertNil(
                defaults.object(forKey: SessionRestore.unconfirmedRestoresKey),
                "Closing the last window with keepRunning ON must confirm the restore"
            )
        }
    }
}
