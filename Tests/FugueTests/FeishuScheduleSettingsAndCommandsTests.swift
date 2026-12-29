import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleSettingsAndCommandsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-p6-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p6-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // MARK: - 1. Shell-Style Tokenization & Multiline Prompts

    func testTokenizeShellStylePreservesMultilineQuotesEmptyTokensAndEscapes() {
        let multilineDouble = """
        update my-task --prompt "Line 1
        Line 2
        Line 3" --model "" --title=''
        """
        let tokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(multilineDouble)
        XCTAssertEqual(tokens, [
            "update",
            "my-task",
            "--prompt",
            "Line 1\nLine 2\nLine 3",
            "--model",
            "",
            "--title="
        ])

        let crlfInput = "add --cron \"0 9 * * *\" \"First\r\nSecond\rThird\""
        let crlfTokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(crlfInput)
        XCTAssertEqual(crlfTokens, ["add", "--cron", "0 9 * * *", "First\nSecond\nThird"])

        let bashSingleQuoted = """
        update brief --precondition 'if [ -f /tmp/a ]; then
          printf "1\\n"
        fi'
        """
        let bashTokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(bashSingleQuoted)
        XCTAssertEqual(bashTokens, [
            "update",
            "brief",
            "--precondition",
            "if [ -f /tmp/a ]; then\n  printf \"1\\n\"\nfi"
        ])

        let escapedDouble = #"update brief --name "Say \"Hi\" \\ ok" --precondition "printf '1\n'""#
        let escapedTokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(escapedDouble)
        XCTAssertEqual(escapedTokens, [
            "update",
            "brief",
            "--name",
            #"Say "Hi" \ ok"#,
            "--precondition",
            #"printf '1\n'"#
        ])
    }

    // MARK: - 2. `/schedule add` & `/schedule update` Parsing

    func testParseScheduleAddSupportsAllNewFlagsAndMultilinePrompt() throws {
        let raw = """
        --cron "30 8 * * 1-5" --cal cn --day workday --agent claude --model claude-opus-4-6 --effort high --cwd ~/repo --name "Morning Brief" --target oc_sched_group_1 --title "📋 {{name}} {{date}}" --precondition 'test -f /tmp/flag && echo 1' --silent --tab-idle-close-hours 6 --prompt "Step 1: check PRs
        Step 2: summarize blockers"
        """
        let tokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(raw)
        let parsed = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(tokens, defaultAgent: .codex)

        XCTAssertEqual(parsed.name, "Morning Brief")
        if case .cron(let expr, _) = parsed.trigger {
            XCTAssertEqual(expr, "30 8 * * 1-5")
        } else {
            XCTFail("Expected cron trigger")
        }
        XCTAssertEqual(parsed.calendarID, "cn")
        XCTAssertEqual(parsed.calendarDayType, .workday)
        XCTAssertEqual(parsed.agent, .claude)
        XCTAssertEqual(parsed.model, "claude-opus-4-6")
        XCTAssertEqual(parsed.effort, "high")
        XCTAssertEqual(parsed.workingDirectory, "~/repo")
        XCTAssertEqual(parsed.target, .group(chatID: "oc_sched_group_1"))
        XCTAssertEqual(parsed.titleTemplate, "📋 {{name}} {{date}}")
        XCTAssertEqual(parsed.precondition, FeishuSchedulePrecondition(script: "test -f /tmp/flag && echo 1", enabled: true))
        XCTAssertTrue(parsed.silent)
        XCTAssertEqual(parsed.tabIdleCloseHours, 6)
        XCTAssertEqual(parsed.prompt, "Step 1: check PRs\nStep 2: summarize blockers")
        XCTAssertEqual(parsed.deliveryMode, .launchAgent)
    }

    func testParseScheduleAddValidationErrorsAndLocalFileFlagRejection() {
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--prompt-file", "/tmp/p.txt"])
        )
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--precondition-file", "/tmp/p.sh", "hi"])
        )
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--silent", "--no-silent", "hi"])
        )
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--tab-idle-close-hours", "-1", "hi"])
        )
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--precondition-enabled", "true", "hi"])
        )
        XCTAssertThrowsError(
            try FeishuBridgeSlashHandlers.parseScheduleAddCommand(["--cron", "0 9 * * *", "--unknown-flag", "x", "hi"])
        )
    }

    func testParseScheduleUpdateSupportsAllCLIFlagsClearingAndMultilinePrompt() throws {
        let raw = """
        "Morning Brief" --name "Renamed Brief" --every 45 --cal none --day restday --agent codex --model "" --effort="" --cwd /tmp --mode notify --target dm --title "" --no-precondition --no-silent --tab-idle-close-hours default --prompt "Line A
        Line B"
        """
        let tokens = FeishuBridgeSlashHandlers.tokenizeShellStyle(raw)
        let parsed = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(tokens)

        XCTAssertEqual(parsed.idOrName, "Morning Brief")
        XCTAssertEqual(parsed.patch.name, "Renamed Brief")
        XCTAssertEqual(parsed.patch.trigger, .interval(minutes: 45))
        XCTAssertEqual(parsed.patch.calendarID, "none")
        XCTAssertEqual(parsed.patch.calendarDayType, .restday)
        XCTAssertEqual(parsed.patch.agent, .codex)
        XCTAssertEqual(parsed.patch.model, "")
        XCTAssertEqual(parsed.patch.effort, "")
        XCTAssertEqual(parsed.patch.workingDirectory, "/tmp")
        XCTAssertEqual(parsed.patch.deliveryMode, .notifyOnly)
        XCTAssertEqual(parsed.patch.target, .direct)
        XCTAssertEqual(parsed.patch.titleTemplate, "")
        XCTAssertEqual(parsed.patch.precondition, .clear)
        XCTAssertEqual(parsed.patch.silent, false)
        XCTAssertEqual(parsed.patch.tabIdleCloseHours, .clear)
        XCTAssertEqual(parsed.patch.prompt, "Line A\nLine B")

        // Precondition toggle & script update variants
        let toggleParsed = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "--precondition-enabled=false"])
        XCTAssertEqual(toggleParsed.patch.precondition, .setEnabled(false))

        let setPreParsed = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand([
            "task-1", "--precondition", "echo 1", "--precondition-enabled", "true", "--silent", "--tab-idle-close-hours", "0"
        ])
        XCTAssertEqual(setPreParsed.patch.precondition, .set(script: "echo 1", enabled: true))
        XCTAssertEqual(setPreParsed.patch.silent, true)
        XCTAssertEqual(setPreParsed.patch.tabIdleCloseHours, .set(0))
    }

    func testParseScheduleUpdateRejectsFileFlagsConflictsAndEmptyUpdate() {
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "--prompt-file", "/tmp/a.md"]))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "--precondition-file", "/tmp/a.sh"]))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "--no-precondition", "--precondition", "echo 1"]))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "--chat", "oc_123"]))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1"]))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(["task-1", "extra", "--silent"]))
    }

    // MARK: - 3. `/schedule show`, `/schedule list`, `/schedule runs` Formatting & Coordinator End-to-End

    func testScheduleRunsFormattingShowsAllNineChineseOutcomes() {
        Localization.shared.set(.simplifiedChinese)
        let now = shanghaiDate(2026, 12, 1, 9, 0)
        let outcomes: [(FeishuScheduleRunRecord.Outcome, String)] = [
            (.dispatched, "已启动"),
            (.completed, "已完成"),
            (.failed, "失败"),
            (.timedOut, "超时"),
            (.interrupted, "中断"),
            (.skippedCalendar, "日历跳过"),
            (.skippedPrecondition, "前置条件跳过"),
            (.skippedOverlap, "重叠跳过"),
            (.missed, "错过")
        ]

        let records = outcomes.enumerated().map { idx, item in
            FeishuScheduleRunRecord(
                taskID: "t1",
                taskName: "Demo",
                startedAt: now.addingTimeInterval(Double(idx * 60)),
                finishedAt: now.addingTimeInterval(Double(idx * 60 + 5)),
                runNumber: idx + 1,
                triggerKind: idx % 2 == 0 ? .scheduled : .manual,
                outcome: item.0,
                detail: "detail-\(idx)"
            )
        }

        let markdown = FeishuBridgeSlashHandlers.formatScheduleRunsMarkdown(runs: records)
        for (_, expectedChinese) in outcomes {
            XCTAssertTrue(markdown.contains(expectedChinese), "Expected '\(expectedChinese)' in runs markdown:\n\(markdown)")
        }
        XCTAssertTrue(markdown.contains("定时"))
        XCTAssertTrue(markdown.contains("手动"))
    }

    func testScheduleShowTruncatesLongPromptAt1500CharsAndListIncludesTargetAndLedger() {
        Localization.shared.set(.simplifiedChinese)
        let longPrompt = String(repeating: "A", count: 1620)
        let task = FeishuScheduledTask(
            id: "abcd1234-5678-90ab-cdef-1234567890ab",
            name: "Daily Digest",
            state: .active,
            trigger: .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            agent: .claude,
            model: "claude-opus-4-6",
            effort: "high",
            workingDirectory: "~/proj",
            prompt: longPrompt,
            target: .group(chatID: "oc_daily_digest_group"),
            deliveryMode: .launchAgent,
            titleTemplate: "📌 {{name}} {{date}}",
            precondition: FeishuSchedulePrecondition(script: "echo 1", enabled: true),
            silent: true,
            tabIdleCloseHours: 8,
            nextRunAt: shanghaiDate(2026, 12, 2, 9, 0),
            stats: FeishuScheduleStats(
                dispatched: 12,
                completed: 11,
                skipped: 3,
                failed: 1,
                missed: 0,
                consecutiveFailures: 2
            )
        )
        let chats = [FeishuDiscoveredChat(id: "oc_daily_digest_group", name: "晨报专用群")]
        let prefs = FeishuBridgePreferences()

        let showMarkdown = FeishuBridgeSlashHandlers.formatScheduleShowMarkdown(
            task: task,
            preferences: prefs,
            discoveredChats: chats,
            nextRunAt: task.nextRunAt,
            nextTitlePreview: "📌 Daily Digest 2026-12-02",
            calendarStatus: FeishuScheduleTaskCalendarStatus(calendarID: "cn", isExpired: false, coverageEnd: "2027-12-31"),
            calendarCheck: nil
        )
        XCTAssertTrue(showMarkdown.contains("Daily Digest"))
        XCTAssertTrue(showMarkdown.contains("晨报专用群"))
        XCTAssertTrue(showMarkdown.contains("claude-opus-4-6"))
        XCTAssertTrue(showMarkdown.contains("📌 Daily Digest 2026-12-02"))
        XCTAssertTrue(showMarkdown.contains("执行 12 · 完成 11 · 跳过 3 · 失败 1 · 错过 0"))
        XCTAssertTrue(showMarkdown.contains("连续失败 2 次"))
        XCTAssertTrue(showMarkdown.contains("1500"))
        XCTAssertTrue(showMarkdown.contains("1620"))
        XCTAssertFalse(showMarkdown.contains(longPrompt))

        let listMarkdown = FeishuBridgeSlashHandlers.formatScheduleListMarkdown(
            tasks: [task],
            preferences: prefs,
            discoveredChats: chats,
            calendarStatusProvider: { _ in nil }
        )
        XCTAssertTrue(listMarkdown.contains("晨报专用群"))
        XCTAssertTrue(listMarkdown.contains("执行 12 · 完成 11 · 跳过 3 · 失败 1 · 错过 0"))
        XCTAssertTrue(listMarkdown.contains("连续失败 2 次"))
        XCTAssertTrue(FeishuBridgeSlashHandlers.scheduleUsageMarkdown.contains("/schedule update"))
        XCTAssertTrue(FeishuBridgeSlashHandlers.scheduleUsageMarkdown.contains("/schedule show"))
    }

    @MainActor
    func testCoordinatorSlashAddUpdateShowAndRunsEndToEnd() async throws {
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.discoveredChats = [FeishuDiscoveredChat(id: "oc_sched_only", name: "Schedule Room")]
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_p6",
            appSecret: "sec_p6",
            targetID: "ou_owner_p6",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_p6"
        ))

        // 1. `/schedule add` with new flags and multiline prompt
        let addCommand = """
        /schedule add --cron "0 9 * * 1-5" --cal cn --name "Standup" --target oc_sched_only --title "☀️ {{name}} {{date}}" --precondition "echo 1" --silent --tab-idle-close-hours 4 "Line 1
        Line 2"
        """
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_p6_add",
            messageID: "om_p6_add",
            chatID: "p2p_p6",
            chatType: "p2p",
            senderOpenID: "ou_owner_p6",
            text: addCommand
        )))

        let created = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(created.name, "Standup")
        XCTAssertEqual(created.target, .group(chatID: "oc_sched_only"))
        XCTAssertEqual(created.titleTemplate, "☀️ {{name}} {{date}}")
        XCTAssertEqual(created.precondition, FeishuSchedulePrecondition(script: "echo 1", enabled: true))
        XCTAssertTrue(created.silent)
        XCTAssertEqual(created.tabIdleCloseHours, 4)
        XCTAssertEqual(created.prompt, "Line 1\nLine 2")

        // 2. `/schedule update` with multiline prompt, toggle silent off, clear title template
        let updateCommand = """
        /schedule update \(created.shortID) --name "Standup v2" --target dm --title "" --no-silent --precondition-enabled false --tab-idle-close-hours default --prompt "Updated 1
        Updated 2"
        """
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_p6_update",
            messageID: "om_p6_update",
            chatID: "p2p_p6",
            chatType: "p2p",
            senderOpenID: "ou_owner_p6",
            text: updateCommand
        )))

        let updated = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(updated.id, created.id)
        XCTAssertEqual(updated.name, "Standup v2")
        XCTAssertEqual(updated.target, .direct)
        XCTAssertNil(updated.titleTemplate)
        XCTAssertFalse(updated.silent)
        XCTAssertEqual(updated.precondition, FeishuSchedulePrecondition(script: "echo 1", enabled: false))
        XCTAssertNil(updated.tabIdleCloseHours)
        XCTAssertEqual(updated.prompt, "Updated 1\nUpdated 2")

        // 3. `/schedule show` posts a card containing task details, prompt, and next title preview
        let beforeShow = mock.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_p6_show",
            messageID: "om_p6_show",
            chatID: "p2p_p6",
            chatType: "p2p",
            senderOpenID: "ou_owner_p6",
            text: "/schedule show \(created.shortID)"
        )))
        XCTAssertEqual(mock.postedCards.count, beforeShow + 1)
        let showCardJSON = String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(showCardJSON.contains("Standup v2"))
        XCTAssertTrue(showCardJSON.contains("Updated 1"))
        XCTAssertTrue(showCardJSON.contains("Updated 2"))
        XCTAssertTrue(showCardJSON.contains("Next title preview"))
    }

    // MARK: - 4. Settings UI Pure Logic Tests

    func testFormDraftEditingRoundTripAndPatchConversion() throws {
        let original = FeishuScheduledTask(
            id: "task-edit-1",
            name: "Nightly Audit",
            state: .active,
            trigger: .cron(expression: "0 22 * * 1-5", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            agent: .claude,
            model: "claude-opus-4-6",
            effort: "high",
            workingDirectory: "~/app",
            prompt: "Run nightly audit",
            target: .group(chatID: "oc_audit_room"),
            deliveryMode: .launchAgent,
            titleTemplate: "🔍 {{name}} {{date}}",
            precondition: FeishuSchedulePrecondition(script: "echo 1", enabled: true),
            silent: true,
            tabIdleCloseHours: 12
        )

        // Unchanged draft produces an empty patch.
        var draft = FeishuScheduleFormDraft.editing(original)
        XCTAssertEqual(try draft.buildUpdatePatch(against: original), FeishuScheduledTaskPatch())

        // Toggling precondition off preserves script via `.setEnabled(false)`.
        draft.preconditionEnabled = false
        let togglePatch = try draft.buildUpdatePatch(against: original)
        XCTAssertEqual(togglePatch.precondition, .setEnabled(false))
        XCTAssertNil(togglePatch.name)

        // Clearing script while off produces `.clear`.
        draft.preconditionScript = ""
        XCTAssertEqual(try draft.buildUpdatePatch(against: original).precondition, .clear)

        // Turning precondition on with empty script fails validation.
        draft.preconditionEnabled = true
        XCTAssertThrowsError(try draft.buildUpdatePatch(against: original))

        // Switching cron+calendar to one-shot automatically clears calendarID so engine accepts the patch.
        draft = FeishuScheduleFormDraft.editing(original)
        draft.triggerKind = .once
        draft.triggerExpression = "2026-12-20 10:30"
        draft.model = ""
        draft.effort = ""
        draft.titleTemplate = ""
        draft.tabIdleCloseHoursText = ""
        draft.targetMode = .direct
        let patch = try draft.buildUpdatePatch(against: original)
        XCTAssertEqual(patch.calendarID, "")
        XCTAssertEqual(patch.model, "")
        XCTAssertEqual(patch.effort, "")
        XCTAssertEqual(patch.titleTemplate, "")
        XCTAssertEqual(patch.tabIdleCloseHours, .clear)
        XCTAssertEqual(patch.target, .direct)
        if case .once = patch.trigger {
            // Expected
        } else {
            XCTFail("Expected .once trigger in patch")
        }
    }

    @MainActor
    func testFormDraftPatchAppliesCleanlyThroughEngineAndSurfacesErrors() throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.groupTargetValidator = { chatID in
            chatID == "oc_session_bound" ? FeishuScheduleRouting.sessionBoundGroupRejectionMessage(chatID: chatID) : nil
        }

        let created = try engine.addTask(
            name: "Brief",
            trigger: .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            prompt: "Old prompt"
        )

        var draft = FeishuScheduleFormDraft.editing(created)
        draft.triggerKind = .once
        draft.triggerExpression = "2026-12-25 10:00"
        draft.prompt = "New multiline\nprompt"
        draft.silent = true
        draft.tabIdleCloseHoursText = "0"
        let patch = try draft.buildUpdatePatch(against: created)
        let updated = try engine.updateTask(idOrName: created.id, patch: patch)
        XCTAssertNil(updated.calendarID)
        XCTAssertEqual(updated.prompt, "New multiline\nprompt")
        XCTAssertTrue(updated.silent)
        XCTAssertEqual(updated.tabIdleCloseHours, 0)

        // Session-bound group error surfaces from engine without mutating stored task.
        var badDraft = FeishuScheduleFormDraft.editing(updated)
        badDraft.targetMode = .group
        badDraft.targetGroupChatID = "oc_session_bound"
        let badPatch = try badDraft.buildUpdatePatch(against: updated)
        XCTAssertThrowsError(try engine.updateTask(idOrName: updated.id, patch: badPatch))
        XCTAssertEqual(engine.findTask(matching: updated.id)?.target, .inherit)
    }

    func testEligibleScheduleGroupsFiltersSessionBoundAndInvalidChats() {
        let discovered = [
            FeishuDiscoveredChat(id: "oc_flat_session", name: "Flat Session Group"),
            FeishuDiscoveredChat(id: "oc_topic_session", name: "Active Topic Group"),
            FeishuDiscoveredChat(id: "oc_sched_only", name: "Scheduled Group"),
            FeishuDiscoveredChat(id: "oc_exited_group", name: "Exited Session Group"),
            FeishuDiscoveredChat(id: "oc_fresh_group", name: "Fresh Group"),
            FeishuDiscoveredChat(id: "oc_fresh_group", name: "Duplicate Fresh Group"),
            FeishuDiscoveredChat(id: "ou_not_a_group", name: "User OpenID")
        ]

        let groupBindings: [String: FeishuGroupBinding] = [
            "oc_flat_session": FeishuGroupBinding(chatID: "oc_flat_session", chatName: "Flat Session Group", paneID: UUID(), boundAt: Date())
        ]

        func makeBinding(
            rootMessageID: String,
            chatID: String,
            activityState: FeishuAgentActivityState,
            scheduledTaskID: String?
        ) -> FeishuTopicBinding {
            let paneID = UUID()
            var binding = FeishuTopicBinding(
                paneID: paneID,
                blockID: "block:\(paneID.uuidString.lowercased())",
                rootMessageID: rootMessageID,
                streamingMessageID: "om_seg_\(rootMessageID)",
                workspaceName: "DemoWS",
                tabTitle: "Claude Code",
                agentName: "Claude Code",
                displayPath: "/tmp",
                activityState: activityState,
                lastSignature: "",
                lastUpdatedAt: Date(),
                chatID: chatID,
                chatType: "group",
                scheduledTaskID: scheduledTaskID
            )
            binding.recordRootThread(messageID: rootMessageID, chatID: chatID, chatType: "group", layout: .topic)
            return binding
        }

        let activeSessionTopic = makeBinding(
            rootMessageID: "om_session_root",
            chatID: "oc_topic_session",
            activityState: .idle,
            scheduledTaskID: nil
        )
        let scheduledTopic = makeBinding(
            rootMessageID: "om_sched_root",
            chatID: "oc_sched_only",
            activityState: .working,
            scheduledTaskID: "task-123"
        )
        let exitedTopic = makeBinding(
            rootMessageID: "om_exited_root",
            chatID: "oc_exited_group",
            activityState: .exited,
            scheduledTaskID: nil
        )

        let eligible = FeishuScheduleDisplayHelpers.eligibleScheduleGroups(
            discoveredChats: discovered,
            groupBindings: groupBindings,
            boundTopics: [
                activeSessionTopic.paneID: activeSessionTopic,
                scheduledTopic.paneID: scheduledTopic,
                exitedTopic.paneID: exitedTopic
            ]
        )

        XCTAssertEqual(eligible.map(\.id), ["oc_sched_only", "oc_exited_group", "oc_fresh_group"])
    }

    func testTitleTemplatePreviewDisplayHelpersAndDefaultsDraftValidation() throws {
        let ref = shanghaiDate(2026, 12, 1, 8, 0)
        let trigger = FeishuScheduleTrigger.cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai")

        // Blank custom template falls back to global default and renders next run date.
        let defaultPreview = FeishuScheduleDisplayHelpers.titleTemplatePreview(
            rawTemplate: "   ",
            defaultTemplate: "⏰ {{name}} {{date}} #{{run}}",
            taskName: "Morning Brief",
            prompt: "Check inbox",
            trigger: trigger,
            calendarID: nil,
            calendarDayType: .workday,
            agentName: "Claude Code",
            nextRunNumber: 5,
            localFileURL: nil,
            autoFileURL: nil,
            referenceDate: ref,
            language: .english
        )
        XCTAssertEqual(defaultPreview, .preview("⏰ Morning Brief 2026-12-01 #5", usesDefault: true))

        // Invalid custom template produces an error result.
        let badPreview = FeishuScheduleDisplayHelpers.titleTemplatePreview(
            rawTemplate: "{{unknown_var}}",
            defaultTemplate: "⏰ {{name}}",
            taskName: "Brief",
            prompt: "Hi",
            trigger: trigger,
            calendarID: nil,
            calendarDayType: .workday,
            agentName: "Claude Code",
            referenceDate: ref
        )
        if case .error(let msg) = badPreview {
            XCTAssertTrue(msg.contains("unknown_var"))
        } else {
            XCTFail("Expected .error for unknown variable")
        }

        // Target display text: direct, known group, unknown long oc_ abbreviation, inherit default.
        let chats = [FeishuDiscoveredChat(id: "oc_known_123", name: "Ops Room")]
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.targetDisplayText(target: .direct, defaultTarget: .direct, discoveredChats: chats),
            "Direct Message"
        )
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.targetDisplayText(target: .group(chatID: "oc_known_123"), defaultTarget: .direct, discoveredChats: chats),
            "Ops Room"
        )
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.targetDisplayText(target: .group(chatID: "oc_1234567890abcdef9999"), defaultTarget: .direct, discoveredChats: chats),
            "oc_1234567…9999"
        )
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.targetDisplayText(target: .inherit, defaultTarget: .group(chatID: "oc_known_123"), discoveredChats: chats),
            "Inherit Default (Ops Room)"
        )

        // Task status presentation highlights expired calendar on active tasks.
        let activeTask = FeishuScheduledTask(
            id: "s1",
            name: "CN Task",
            state: .active,
            trigger: trigger,
            calendarID: "cn",
            prompt: "hi"
        )
        let expiredStatus = FeishuScheduleDisplayHelpers.taskStatusPresentation(
            task: activeTask,
            calendarStatus: FeishuScheduleTaskCalendarStatus(calendarID: "cn", isExpired: true, coverageEnd: "2027-12-31")
        )
        XCTAssertEqual(expiredStatus.tone, .expired)
        XCTAssertTrue(expiredStatus.calendarExpired)

        // Global defaults draft validation & dirty tracking.
        let prefs = FeishuBridgePreferences()
        var defaultsDraft = FeishuScheduleDefaultsDraft(preferences: prefs)
        XCTAssertFalse(defaultsDraft.isDirty(comparedTo: prefs))

        defaultsDraft.targetMode = .group
        defaultsDraft.targetGroupChatID = "invalid_id"
        XCTAssertTrue(defaultsDraft.isDirty(comparedTo: prefs))
        XCTAssertThrowsError(try defaultsDraft.buildUpdateInput())

        defaultsDraft.targetGroupChatID = "oc_default_group"
        defaultsDraft.titleTemplate = "🔔 {{name}} {{weekday}}"
        defaultsDraft.tabIdleCloseHoursText = "0"
        defaultsDraft.maxRunHoursText = "6"
        defaultsDraft.failureAlertThresholdText = "5"
        let validInput = try defaultsDraft.buildUpdateInput()
        XCTAssertEqual(validInput.target, .group(chatID: "oc_default_group"))
        XCTAssertEqual(validInput.titleTemplate, "🔔 {{name}} {{weekday}}")
        XCTAssertEqual(validInput.tabIdleCloseHours, 0)
        XCTAssertEqual(validInput.maxRunHours, 6)
        XCTAssertEqual(validInput.failureAlertThreshold, 5)

        defaultsDraft.maxRunHoursText = "0"
        XCTAssertThrowsError(try defaultsDraft.buildUpdateInput())
        defaultsDraft.maxRunHoursText = "4"
        defaultsDraft.failureAlertThresholdText = "0"
        XCTAssertThrowsError(try defaultsDraft.buildUpdateInput())

        XCTAssertTrue(FeishuScheduleDisplayHelpers.markdownCodeFence(for: "plain text") == "```")
        XCTAssertTrue(FeishuScheduleDisplayHelpers.markdownCodeFence(for: "has ```fence``` inside") == "````")

        // Form draft create input covers interval, once, notifyOnly, and validation errors.
        var createDraft = FeishuScheduleFormDraft.newTask(defaultAgent: .codex)
        createDraft.name = "Hourly Ping"
        createDraft.triggerKind = .interval
        createDraft.triggerExpression = "30"
        createDraft.calendarID = ""
        createDraft.model = "o3"
        createDraft.effort = "medium"
        createDraft.targetMode = .group
        createDraft.targetGroupChatID = "oc_ping_group"
        createDraft.titleTemplate = "⏱ {{name}}"
        createDraft.preconditionEnabled = true
        createDraft.preconditionScript = "echo 1"
        createDraft.silent = true
        createDraft.tabIdleCloseHoursText = "2.5"
        createDraft.prompt = "Check status"
        let createInput = try createDraft.buildCreateInput()
        XCTAssertEqual(createInput.name, "Hourly Ping")
        XCTAssertEqual(createInput.trigger, .interval(minutes: 30))
        XCTAssertNil(createInput.calendarID)
        XCTAssertEqual(createInput.agent, .codex)
        XCTAssertEqual(createInput.model, "o3")
        XCTAssertEqual(createInput.effort, "medium")
        XCTAssertEqual(createInput.target, .group(chatID: "oc_ping_group"))
        XCTAssertEqual(createInput.titleTemplate, "⏱ {{name}}")
        XCTAssertEqual(createInput.precondition, FeishuSchedulePrecondition(script: "echo 1", enabled: true))
        XCTAssertTrue(createInput.silent)
        XCTAssertEqual(createInput.tabIdleCloseHours, 2.5)

        // Invalid interval / invalid once / invalid idle close hours throw.
        createDraft.triggerExpression = "0"
        XCTAssertThrowsError(try createDraft.buildCreateInput())
        createDraft.triggerKind = .once
        createDraft.triggerExpression = "not-a-date"
        XCTAssertThrowsError(try createDraft.buildCreateInput())
        createDraft.triggerKind = .cron
        createDraft.triggerExpression = "0 9 * * *"
        createDraft.tabIdleCloseHoursText = "-2"
        XCTAssertThrowsError(try createDraft.buildCreateInput())

        // Calendar auto-update status summary in Chinese.
        Localization.shared.set(.simplifiedChinese)
        let calSummary = FeishuScheduleDisplayHelpers.calendarAutoUpdateSummary(
            FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: shanghaiDate(2026, 12, 1, 9, 30),
                outcome: .upToDate,
                currentCoverageEnd: "2027-12-31"
            )
        )
        XCTAssertTrue(calSummary.contains("2027-12-31"))
        XCTAssertTrue(calSummary.contains("已是最新"))
    }
}
