import Foundation
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // MARK: - Work Calendar Tests

    func testChina2026StatutoryHolidaysAndMakeupWorkdays() throws {
        let cal = try FeishuWorkCalendarRegistry.resolve(calendarID: "cn", localFileURL: nil)

        // New Year rest day (Thu 2026-01-01) and makeup Sunday (2026-01-04).
        let nyRest = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 1, 1))
        XCTAssertEqual(nyRest.status, .rest)
        XCTAssertEqual(nyRest.reason, .restDate)

        let nyMakeup = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 1, 4))
        XCTAssertEqual(nyMakeup.status, .working)
        XCTAssertEqual(nyMakeup.reason, .workDate)

        // Spring Festival makeup Saturday (2026-02-14) and holiday (2026-02-17).
        let sfMakeup = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 2, 14))
        XCTAssertEqual(sfMakeup.status, .working)
        XCTAssertEqual(sfMakeup.reason, .workDate)

        let sfRest = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 2, 17))
        XCTAssertEqual(sfRest.status, .rest)
        XCTAssertEqual(sfRest.reason, .restDate)

        // National Day holiday (2026-10-01) and makeup Saturday (2026-10-10).
        let ndRest = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 10, 1))
        XCTAssertEqual(ndRest.status, .rest)
        XCTAssertEqual(ndRest.reason, .restDate)

        let ndMakeup = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 10, 10))
        XCTAssertEqual(ndMakeup.status, .working)
        XCTAssertEqual(ndMakeup.reason, .workDate)

        // Ordinary weekday & weekend.
        let normalWed = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 11, 25))
        XCTAssertEqual(normalWed.status, .working)
        XCTAssertEqual(normalWed.reason, .workWeek)

        let normalSat = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2026, 11, 28))
        XCTAssertEqual(normalSat.status, .rest)
        XCTAssertEqual(normalSat.reason, .restWeek)

        // Out-of-coverage fails closed instead of inferring workdays (built-in cn covers 2026–2027).
        let outOfRange = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2028, 1, 5))
        XCTAssertEqual(outOfRange.status, .error)
        XCTAssertEqual(outOfRange.reason, .calendarOutOfCoverage)
    }

    func testLocalCustomCalendarLoadingAndFaultIsolation() throws {
        let calURL = tempDir.appendingPathComponent("feishu-work-calendars.json")
        let json = """
        {
          "version": 1,
          "calendars": {
            "custom-team": {
              "displayNames": { "zh": "团队日历", "en": "Team Calendar" },
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2026-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2026-11-27"],
              "workDates": ["2026-11-28"]
            },
            "broken-cal": {
              "timeZone": "Not/AZone",
              "coverage": { "start": "2026-12-31", "end": "2026-01-01" },
              "workWeek": [9],
              "restDates": [],
              "workDates": []
            }
          }
        }
        """
        try json.write(to: calURL, atomically: true, encoding: .utf8)

        let list = FeishuWorkCalendarRegistry.listCalendars(localFileURL: calURL)
        XCTAssertTrue(list.contains { $0.id == "cn" && $0.kind == .builtin && $0.error == nil })
        XCTAssertTrue(list.contains { $0.id == "custom-team" && $0.kind == .local && $0.error == nil })
        XCTAssertTrue(list.contains { $0.id == "broken-cal" && $0.error == "calendar_invalid" })

        let checkRest = FeishuWorkCalendarRegistry.checkForTask(
            calendarID: "custom-team",
            dayType: .workday,
            isOnceTrigger: false,
            at: shanghaiDate(2026, 11, 27),
            localFileURL: calURL
        )
        XCTAssertEqual(checkRest?.status, .rest)
        XCTAssertEqual(checkRest?.matches, false)

        let checkWork = FeishuWorkCalendarRegistry.checkForTask(
            calendarID: "custom-team",
            dayType: .workday,
            isOnceTrigger: false,
            at: shanghaiDate(2026, 11, 28),
            localFileURL: calURL
        )
        XCTAssertEqual(checkWork?.status, .working)
        XCTAssertEqual(checkWork?.matches, true)
    }

    // MARK: - Cron & Calendar-Aware Next Eligible Run Tests

    func testCronParserSupportsListsRangesStepsAndAliases() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let expr = try FeishuCronExpression("30 7,8 * * 1-5")
        let friMorning = shanghaiDate(2026, 11, 27, 7, 30)
        XCTAssertTrue(expr.matches(friMorning, in: tz))
        let next = try XCTUnwrap(expr.nextFireDate(after: friMorning, in: tz))
        XCTAssertEqual(next, shanghaiDate(2026, 11, 27, 8, 30))

        // Next after Friday 08:30 jumps to Monday 07:30.
        let afterFri = try XCTUnwrap(expr.nextFireDate(after: next, in: tz))
        XCTAssertEqual(afterFri, shanghaiDate(2026, 11, 30, 7, 30))

        let sunday7 = try FeishuCronExpression("0 10 * * 7")
        XCTAssertTrue(sunday7.matches(shanghaiDate(2026, 11, 29, 10, 0), in: tz))

        XCTAssertThrowsError(try FeishuCronExpression("invalid cron"))
        XCTAssertThrowsError(try FeishuCronExpression("60 9 * * *"))
    }

    func testNextEligibleRunSkipsChinaLaborDayAndHitsMakeupSaturday() throws {
        let trigger = FeishuScheduleTrigger.cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai")

        // After 2026-04-30 10:00, Labor Day holiday is 2026-05-01..2026-05-05 -> lands on 2026-05-06 09:00.
        let afterApr30 = trigger.nextEligibleRun(
            after: shanghaiDate(2026, 4, 30, 10, 0),
            calendarID: "cn",
            dayType: .workday,
            localFileURL: nil
        )
        XCTAssertEqual(afterApr30.nextRunAt, shanghaiDate(2026, 5, 6, 9, 0))

        // After 2026-02-13 10:00, Saturday 2026-02-14 is a makeup workday -> lands on 2026-02-14 09:00.
        let beforeMakeup = trigger.nextEligibleRun(
            after: shanghaiDate(2026, 2, 13, 10, 0),
            calendarID: "cn",
            dayType: .workday,
            localFileURL: nil
        )
        XCTAssertEqual(beforeMakeup.nextRunAt, shanghaiDate(2026, 2, 14, 9, 0))

        // Restday mode after 2026-04-30 10:00 lands on 2026-05-01 09:00.
        let restMode = trigger.nextEligibleRun(
            after: shanghaiDate(2026, 4, 30, 10, 0),
            calendarID: "cn",
            dayType: .restday,
            localFileURL: nil
        )
        XCTAssertEqual(restMode.nextRunAt, shanghaiDate(2026, 5, 1, 9, 0))

        // Once trigger rejects calendar binding.
        let onceTrigger = FeishuScheduleTrigger.once(at: shanghaiDate(2026, 5, 6, 9, 0))
        let onceCheck = onceTrigger.nextEligibleRun(
            after: shanghaiDate(2026, 5, 1, 9, 0),
            calendarID: "cn",
            dayType: .workday,
            localFileURL: nil
        )
        XCTAssertNil(onceCheck.nextRunAt)
        XCTAssertEqual(onceCheck.calendarCheck?.reason, .calendarOnceUnsupported)
    }

    // MARK: - Schedule Engine Lifecycle & Dispatch Tests

    @MainActor
    func testScheduleEngineDispatchesDueTaskDeduplicatesAndManualRunBypassesCalendar() async throws {
        var currentTime = shanghaiDate(2026, 5, 5, 23, 59)
        var dispatched: [(String, FeishuScheduleRunRecord.TriggerKind, FeishuCalendarStatus?)] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { task, kind, calCheck in
            dispatched.append((task.name, kind, calCheck?.status))
            return FeishuScheduleEngine.DispatchResult(outcome: .dispatched, messageID: "om_sched_1", detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }

        let task = try engine.addTask(
            name: "Morning Brief",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Summarize morning work",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(task.nextRunAt, shanghaiDate(2026, 5, 6, 9, 0))

        // Manual run on rest day (2026-05-05) bypasses calendar.
        let rawManualRecord = await engine.runTaskNow(idOrName: task.shortID)
        let manualRecord = try XCTUnwrap(rawManualRecord)
        XCTAssertEqual(manualRecord.outcome, .dispatched)
        XCTAssertEqual(manualRecord.calendarCheck?.status, .bypassed)
        XCTAssertEqual(manualRecord.calendarCheck?.reason, .manualBypass)
        XCTAssertEqual(dispatched.count, 1)

        // Advance to scheduled fire time 2026-05-06 09:00 and tick twice — must only dispatch once.
        currentTime = shanghaiDate(2026, 5, 6, 9, 0)
        await engine.tick()
        await engine.tick()
        XCTAssertEqual(dispatched.count, 2)
        XCTAssertEqual(dispatched[1].1, .scheduled)
        XCTAssertEqual(dispatched[1].2, .working)
        XCTAssertEqual(engine.tasks.first?.nextRunAt, shanghaiDate(2026, 5, 7, 9, 0))

        // Reload from disk verifies persistence.
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloadedStore.tasks.count, 1)
        XCTAssertEqual(reloadedStore.runs.count, 2)
    }

    @MainActor
    func testOneShotScheduleCompletesAfterFiring() async throws {
        var currentTime = shanghaiDate(2026, 11, 27, 8, 55)
        var fireCount = 0
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            fireCount += 1
            return FeishuScheduleEngine.DispatchResult(outcome: .dispatched, detail: "sent")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }

        let task = try engine.addTask(
            name: "One-shot check",
            trigger: .once(at: shanghaiDate(2026, 11, 27, 9, 0)),
            prompt: "Verify deployment",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(task.state, .active)

        currentTime = shanghaiDate(2026, 11, 27, 9, 1)
        await engine.tick()
        XCTAssertEqual(fireCount, 1)
        XCTAssertEqual(engine.tasks.first?.state, .completed)
        XCTAssertNil(engine.tasks.first?.nextRunAt)
    }

    // MARK: - Feishu Slash Command & Coordinator Integration

    @MainActor
    func testSlashScheduleLifecycleViaCoordinator() async throws {
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sched",
            appSecret: "sec_sched",
            targetID: "ou_owner_sched",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_sched"
        ))

        // Non-owner cannot add schedules.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_guest",
            messageID: "om_sched_guest",
            chatID: "oc_group_1",
            chatType: "group",
            senderOpenID: "ou_stranger",
            text: "/schedule add --cron \"0 9 * * 1-5\" --cal cn --notify hi"
        )))
        XCTAssertTrue(coordinator.scheduledTasks.isEmpty)

        // Owner adds a reminder-only CN workday task.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_add",
            messageID: "om_sched_add",
            chatID: "p2p_sched",
            chatType: "p2p",
            senderOpenID: "ou_owner_sched",
            text: "/schedule add --cron \"0 9 * * 1-5\" --cal cn --name \"晨间简报\" --notify 整理今日重点"
        )))
        XCTAssertEqual(coordinator.scheduledTasks.count, 1)
        let created = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(created.name, "晨间简报")
        XCTAssertEqual(created.calendarID, "cn")
        XCTAssertEqual(created.deliveryMode, .notifyOnly)

        // Manual run dispatches reminder card directly to Feishu.
        let beforePosts = mock.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_run",
            messageID: "om_sched_run",
            chatID: "p2p_sched",
            chatType: "p2p",
            senderOpenID: "ou_owner_sched",
            text: "/schedule run \(created.shortID)"
        )))
        XCTAssertGreaterThanOrEqual(mock.postedCards.count, beforePosts + 2)
        XCTAssertTrue(mock.postedCards.contains { String(decoding: $0.data, as: UTF8.self).contains("整理今日重点") })

        // Pause, resume, delete via slash commands.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_pause",
            messageID: "om_sched_pause",
            chatID: "p2p_sched",
            chatType: "p2p",
            senderOpenID: "ou_owner_sched",
            text: "/schedule pause \(created.shortID)"
        )))
        XCTAssertEqual(coordinator.scheduledTasks.first?.state, .paused)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_resume",
            messageID: "om_sched_resume",
            chatID: "p2p_sched",
            chatType: "p2p",
            senderOpenID: "ou_owner_sched",
            text: "/schedule resume \(created.shortID)"
        )))
        XCTAssertEqual(coordinator.scheduledTasks.first?.state, .active)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_sched_del",
            messageID: "om_sched_del",
            chatID: "p2p_sched",
            chatType: "p2p",
            senderOpenID: "ou_owner_sched",
            text: "/schedule delete \(created.shortID)"
        )))
        XCTAssertTrue(coordinator.scheduledTasks.isEmpty)
    }

    // MARK: - CLI Parsing & Formatting Tests

    func testCLIFeishuScheduleParsingAndFormatting() throws {
        let addInv = try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "30 7 * * *", "--cal", "cn", "--agent", "claude", "--name", "Brief", "--prompt", "Daily briefing", "--json"],
            environment: [:]
        )
        XCTAssertEqual(addInv.request.op, "feishu")
        XCTAssertEqual(addInv.request.action, "schedule.add")
        XCTAssertTrue(addInv.json)
        XCTAssertEqual(addInv.request.args?["cron"], .string("30 7 * * *"))
        XCTAssertEqual(addInv.request.args?["calendar"], .string("cn"))
        XCTAssertEqual(addInv.request.args?["prompt"], .string("Daily briefing"))

        let calInv = try ControlCLIParser.parse(
            ["feishu", "schedule", "calendars", "--date", "2026-10-01"],
            environment: [:]
        )
        XCTAssertEqual(calInv.request.action, "schedule.calendars")
        XCTAssertEqual(calInv.request.args?["date"], .string("2026-10-01"))

        let formatted = ControlCLIFormatter.formatFeishu(
            ["calendars": [["id": "cn", "kind": "builtin", "label": "China Statutory Work Calendar (cn)", "date": "2026-10-01", "status": "rest"]]],
            subcommand: "schedule.calendars"
        )
        XCTAssertTrue(formatted.contains("cn"))
        XCTAssertTrue(formatted.contains("2026-10-01"))
        XCTAssertTrue(formatted.contains("rest"))
    }

    @MainActor
    func testRecentRunsFiltersByIDPrefixAndTaskNameIncludingDeletedTasks() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, detail: "ok")
        }
        engine.calendarFileURL = nil

        let morning = try engine.addTask(
            name: "Morning Briefing",
            trigger: .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            prompt: "Brief",
            deliveryMode: .notifyOnly
        )
        let nightly = try engine.addTask(
            name: "Nightly Backup",
            trigger: .cron(expression: "0 23 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Backup",
            deliveryMode: .notifyOnly
        )

        _ = await engine.runTaskNow(idOrName: morning.id)
        _ = await engine.runTaskNow(idOrName: nightly.id)

        XCTAssertEqual(engine.recentRuns().count, 2)
        XCTAssertEqual(engine.recentRuns(taskID: morning.id).map(\.taskName), ["Morning Briefing"])
        XCTAssertEqual(engine.recentRuns(taskID: morning.shortID).map(\.taskName), ["Morning Briefing"])
        XCTAssertEqual(engine.recentRuns(taskID: "morning briefing").map(\.taskName), ["Morning Briefing"])
        XCTAssertEqual(engine.recentRuns(taskID: "Backup").map(\.taskName), ["Nightly Backup"])

        // Historical runs remain queryable by task name even after deleting the task.
        _ = engine.deleteTask(idOrName: morning.id)
        XCTAssertEqual(engine.recentRuns(taskID: "Morning Briefing").map(\.taskName), ["Morning Briefing"])
        XCTAssertEqual(engine.recentRuns(taskID: morning.shortID).map(\.taskName), ["Morning Briefing"])
        XCTAssertTrue(engine.recentRuns(taskID: "nonexistent-task").isEmpty)
    }

    // MARK: - Model Backwards Compatibility & New Fields Round-Trip Tests

    @MainActor
    func testLegacyScheduleJSONDecodingAndTargetChatIDMigration() throws {
        // Simulates feishu-schedules.json written before P1 (no target/titleTemplate/precondition/silent/tabIdleCloseHours).
        let legacyJSON = """
        [
          {
            "agent": "claude",
            "calendarDayType": "workday",
            "calendarID": "cn",
            "createdAt": "2026-11-01T01:00:00Z",
            "deliveryMode": "launchAgent",
            "id": "legacy-group-task",
            "name": "Group Digest",
            "prompt": "Summarize group",
            "state": "active",
            "targetChatID": "oc_dedicated_group_42",
            "trigger": { "cron": { "expression": "0 9 * * 1-5", "timeZoneID": "Asia/Shanghai" } },
            "updatedAt": "2026-11-01T01:00:00Z",
            "workingDirectory": "~"
          },
          {
            "agent": "codex",
            "calendarDayType": "workday",
            "createdAt": "2026-11-01T01:00:00Z",
            "deliveryMode": "notifyOnly",
            "id": "legacy-ou-task",
            "name": "Owner Reminder",
            "prompt": "Ping owner",
            "state": "paused",
            "targetChatID": "ou_owner_abc123",
            "trigger": { "interval": { "minutes": 60 } },
            "updatedAt": "2026-11-01T01:00:00Z",
            "workingDirectory": "/tmp"
          },
          {
            "id": "legacy-minimal-task",
            "name": "Minimal",
            "prompt": "Minimal check",
            "trigger": { "interval": { "minutes": 30 } }
          }
        ]
        """
        let fileURL = tempDir.appendingPathComponent("feishu-schedules.json")
        try legacyJSON.write(to: fileURL, atomically: true, encoding: .utf8)

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 3)

        let groupTask = try XCTUnwrap(store.tasks.first { $0.id == "legacy-group-task" })
        XCTAssertEqual(groupTask.target, .group(chatID: "oc_dedicated_group_42"))
        XCTAssertEqual(groupTask.targetChatID, "oc_dedicated_group_42")
        XCTAssertNil(groupTask.titleTemplate)
        XCTAssertNil(groupTask.precondition)
        XCTAssertFalse(groupTask.silent)
        XCTAssertNil(groupTask.tabIdleCloseHours)

        let ouTask = try XCTUnwrap(store.tasks.first { $0.id == "legacy-ou-task" })
        XCTAssertEqual(ouTask.target, .inherit)
        XCTAssertNil(ouTask.targetChatID)
        XCTAssertEqual(ouTask.state, .paused)
        XCTAssertFalse(ouTask.silent)

        let minimalTask = try XCTUnwrap(store.tasks.first { $0.id == "legacy-minimal-task" })
        XCTAssertEqual(minimalTask.target, .inherit)
        XCTAssertEqual(minimalTask.state, .active)
        XCTAssertEqual(minimalTask.agent, .claude)
        XCTAssertEqual(minimalTask.workingDirectory, "~")
        XCTAssertFalse(minimalTask.silent)
    }

    /// A task for OpenCode, once supported: kept beside the others, paused so that no other agent
    /// runs its prompt unasked, without the model and effort that were OpenCode's.
    @MainActor
    func testATaskForAnAgentNoLongerSupportedIsKeptAndPaused() throws {
        let json = """
        [
          {"agent": "opencode", "effort": "high", "id": "old", "model": "vendor/model", "name": "Old", "prompt": "Check",
           "state": "active", "trigger": { "interval": { "minutes": 30 } }},
          {"agent": "codex", "effort": "high", "id": "codex", "name": "Codex", "prompt": "Check",
           "state": "active", "trigger": { "interval": { "minutes": 30 } }}
        ]
        """
        try json.write(to: tempDir.appendingPathComponent("feishu-schedules.json"), atomically: true, encoding: .utf8)
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let old = try XCTUnwrap(store.tasks.first { $0.id == "old" })
        XCTAssertEqual(old.agent, .claude)
        XCTAssertEqual(old.state, .paused)
        XCTAssertNil(old.model)
        XCTAssertNil(old.effort)
        XCTAssertEqual(old.prompt, "Check")
        let codex = try XCTUnwrap(store.tasks.first { $0.id == "codex" })
        XCTAssertEqual(codex.agent, .codex)
        XCTAssertEqual(codex.state, .active)
        XCTAssertEqual(codex.effort, "high")
    }

    func testNewScheduleTaskFieldsAndPreferencesRoundTripAndLegacyPreferences() throws {
        let fixedTime = shanghaiDate(2026, 12, 1, 8, 0)
        let original = FeishuScheduledTask(
            id: "roundtrip-1",
            name: "AI News",
            state: .active,
            trigger: .cron(expression: "30 8 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            agent: .claude,
            model: "claude-sonnet-4-6",
            effort: "high",
            workingDirectory: "~/projects",
            prompt: "Fetch daily AI news",
            target: .group(chatID: "oc_news_room"),
            deliveryMode: .launchAgent,
            titleTemplate: "📰 {{name}} {{date:-1d|M月d日}} ({{weekday}})",
            precondition: FeishuSchedulePrecondition(script: "#!/bin/sh\ntest -f /tmp/ready\n", enabled: false),
            silent: true,
            tabIdleCloseHours: 0,
            createdAt: fixedTime,
            updatedAt: fixedTime
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(FeishuScheduledTask.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.target, .group(chatID: "oc_news_room"))
        XCTAssertEqual(decoded.titleTemplate, "📰 {{name}} {{date:-1d|M月d日}} ({{weekday}})")
        XCTAssertEqual(decoded.precondition, FeishuSchedulePrecondition(script: "#!/bin/sh\ntest -f /tmp/ready\n", enabled: false))
        XCTAssertTrue(decoded.silent)
        XCTAssertEqual(decoded.tabIdleCloseHours, 0)

        // Verify jsonObject includes all new fields.
        let json = decoded.jsonObject()
        XCTAssertEqual(json["target"] as? String, "oc_news_room")
        XCTAssertEqual(json["title_template"] as? String, "📰 {{name}} {{date:-1d|M月d日}} ({{weekday}})")
        XCTAssertEqual(json["silent"] as? Bool, true)
        XCTAssertEqual(json["tab_idle_close_hours"] as? Double, 0)
        let preObj = try XCTUnwrap(json["precondition"] as? [String: Any])
        XCTAssertEqual(preObj["script"] as? String, "#!/bin/sh\ntest -f /tmp/ready\n")
        XCTAssertEqual(preObj["enabled"] as? Bool, false)

        // FeishuBridgePreferences: defaults, round-trip, legacy decode, and inherit sanitization.
        XCTAssertEqual(FeishuBridgePreferences.standard.scheduleDefaultTarget, .direct)
        XCTAssertEqual(FeishuBridgePreferences.standard.scheduleDefaultTitleTemplate, "⏰ {{name}} {{date}}")
        XCTAssertEqual(FeishuBridgePreferences.standard.scheduleTabIdleCloseHours, 12)
        XCTAssertEqual(FeishuBridgePreferences.standard.scheduleFailureAlertThreshold, 3)

        var prefs = FeishuBridgePreferences.standard
        prefs.scheduleDefaultTarget = .group(chatID: "oc_default_group")
        prefs.scheduleDefaultTitleTemplate = "[{{week}}] {{name}}"
        prefs.scheduleTabIdleCloseHours = 6.5
        prefs.scheduleFailureAlertThreshold = 5
        let prefsData = try JSONEncoder().encode(prefs)
        let decodedPrefs = try JSONDecoder().decode(FeishuBridgePreferences.self, from: prefsData)
        XCTAssertEqual(decodedPrefs.scheduleDefaultTarget, .group(chatID: "oc_default_group"))
        XCTAssertEqual(decodedPrefs.scheduleDefaultTitleTemplate, "[{{week}}] {{name}}")
        XCTAssertEqual(decodedPrefs.scheduleTabIdleCloseHours, 6.5)
        XCTAssertEqual(decodedPrefs.scheduleFailureAlertThreshold, 5)

        // Legacy preferences JSON without any schedule default keys decodes cleanly with defaults.
        var legacyDict = try XCTUnwrap(JSONSerialization.jsonObject(with: prefsData) as? [String: Any])
        legacyDict.removeValue(forKey: "scheduleDefaultTarget")
        legacyDict.removeValue(forKey: "scheduleDefaultTitleTemplate")
        legacyDict.removeValue(forKey: "scheduleTabIdleCloseHours")
        legacyDict.removeValue(forKey: "scheduleFailureAlertThreshold")
        let legacyDecoded = try JSONDecoder().decode(
            FeishuBridgePreferences.self,
            from: JSONSerialization.data(withJSONObject: legacyDict)
        )
        XCTAssertEqual(legacyDecoded.scheduleDefaultTarget, .direct)
        XCTAssertEqual(legacyDecoded.scheduleDefaultTitleTemplate, "⏰ {{name}} {{date}}")
        XCTAssertEqual(legacyDecoded.scheduleTabIdleCloseHours, 12)
        XCTAssertEqual(legacyDecoded.scheduleFailureAlertThreshold, 3)

        // Corrupt "inherit" in scheduleDefaultTarget on disk falls back safely to .direct.
        legacyDict["scheduleDefaultTarget"] = "inherit"
        let sanitized = try JSONDecoder().decode(
            FeishuBridgePreferences.self,
            from: JSONSerialization.data(withJSONObject: legacyDict)
        )
        XCTAssertEqual(sanitized.scheduleDefaultTarget, .direct)
    }

    // MARK: - In-Place Update (`updateTask`) & Shared Validation Tests

    @MainActor
    func testUpdateTaskPreservesIdentityAndRunsRecomputesNextRunAndClearsFields() async throws {
        var currentTime = shanghaiDate(2026, 5, 5, 10, 0)
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, detail: "ran ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }

        let created = try engine.addTask(
            name: "Daily Digest",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            agent: .claude,
            model: "claude-sonnet-4-6",
            effort: "high",
            workingDirectory: "~/work",
            prompt: "Initial prompt",
            target: .direct,
            deliveryMode: .launchAgent,
            titleTemplate: "⏰ {{name}} {{date}}",
            precondition: FeishuSchedulePrecondition(script: "test -f /tmp/a", enabled: true),
            silent: false,
            tabIdleCloseHours: 4
        )
        XCTAssertEqual(created.nextRunAt, shanghaiDate(2026, 5, 6, 9, 0))

        // Record a run so we verify runs & lastRun* survive updateTask (bypassing precondition for this dummy cwd/script).
        currentTime = shanghaiDate(2026, 5, 5, 11, 0)
        let rawRunRecord = await engine.runTaskNow(idOrName: created.id, skipPrecondition: true)
        let runRecord = try XCTUnwrap(rawRunRecord)
        XCTAssertEqual(runRecord.outcome, .dispatched)
        let beforeUpdate = try XCTUnwrap(engine.findTask(matching: created.id))

        // Non-schedule update preserves ID, createdAt, runs, lastRun*, state, and nextRunAt.
        currentTime = shanghaiDate(2026, 5, 5, 12, 0)
        let updated1 = try engine.updateTask(
            idOrName: created.id,
            patch: FeishuScheduledTaskPatch(
                name: "Renamed Digest",
                model: "",
                effort: "",
                prompt: "Updated prompt",
                target: .group(chatID: "oc_digest_room"),
                titleTemplate: "",
                precondition: .setEnabled(false),
                silent: true,
                tabIdleCloseHours: .clear
            )
        )
        XCTAssertEqual(updated1.id, created.id)
        XCTAssertEqual(updated1.createdAt, created.createdAt)
        XCTAssertEqual(updated1.updatedAt, currentTime)
        XCTAssertEqual(updated1.state, .active)
        XCTAssertEqual(updated1.lastRunAt, beforeUpdate.lastRunAt)
        XCTAssertEqual(updated1.lastRunOutcome, .dispatched)
        XCTAssertEqual(updated1.lastRunSummary, "ran ok")
        XCTAssertEqual(engine.recentRuns(taskID: created.id).count, 1)
        XCTAssertEqual(updated1.nextRunAt, beforeUpdate.nextRunAt)
        XCTAssertEqual(updated1.name, "Renamed Digest")
        XCTAssertNil(updated1.model)
        XCTAssertNil(updated1.effort)
        XCTAssertEqual(updated1.prompt, "Updated prompt")
        XCTAssertEqual(updated1.target, .group(chatID: "oc_digest_room"))
        XCTAssertNil(updated1.titleTemplate)
        XCTAssertEqual(updated1.precondition, FeishuSchedulePrecondition(script: "test -f /tmp/a", enabled: false))
        XCTAssertTrue(updated1.silent)
        XCTAssertNil(updated1.tabIdleCloseHours)

        // Updating trigger + clearing calendar with "none" recomputes nextRunAt from now without calendar skipping.
        currentTime = shanghaiDate(2026, 5, 5, 13, 0)
        let updated2 = try engine.updateTask(
            idOrName: created.id,
            patch: FeishuScheduledTaskPatch(
                trigger: .cron(expression: "30 14 * * *", timeZoneID: "Asia/Shanghai"),
                calendarID: "none",
                precondition: .clear
            )
        )
        XCTAssertNil(updated2.calendarID)
        XCTAssertNil(updated2.precondition)
        XCTAssertEqual(updated2.nextRunAt, shanghaiDate(2026, 5, 5, 14, 30))

        // Paused task stays paused with nextRunAt == nil even after trigger change.
        _ = engine.setPaused(true, idOrName: created.id)
        currentTime = shanghaiDate(2026, 5, 5, 13, 30)
        let updatedPaused = try engine.updateTask(
            idOrName: created.id,
            patch: FeishuScheduledTaskPatch(
                trigger: .cron(expression: "0 18 * * *", timeZoneID: "Asia/Shanghai")
            )
        )
        XCTAssertEqual(updatedPaused.state, .paused)
        XCTAssertNil(updatedPaused.nextRunAt)
        XCTAssertEqual(updatedPaused.trigger, .cron(expression: "0 18 * * *", timeZoneID: "Asia/Shanghai"))
    }

    @MainActor
    func testUpdateTaskValidationErrorsInFlightGuardAndGroupValidator() async throws {
        var dispatchEntered: CheckedContinuation<Void, Never>?
        var allowDispatchFinish: CheckedContinuation<Void, Never>?
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            dispatchEntered?.resume()
            dispatchEntered = nil
            await withCheckedContinuation { cont in
                allowDispatchFinish = cont
            }
            return FeishuScheduleEngine.DispatchResult(outcome: .dispatched, detail: "done")
        }
        engine.calendarFileURL = nil

        // Injectable group target validator rejects bound groups on BOTH addTask and updateTask.
        engine.groupTargetValidator = { chatID in
            chatID == "oc_session_bound" ? "Cannot target a session-bound group" : nil
        }

        XCTAssertThrowsError(
            try engine.addTask(
                name: "Bound Group",
                trigger: .interval(minutes: 60),
                prompt: "Run",
                target: .group(chatID: "oc_session_bound")
            )
        ) { error in
            XCTAssertEqual(
                error as? FeishuScheduleEngine.LocalScheduleError,
                .groupTargetRejected("Cannot target a session-bound group")
            )
        }

        // Invalid group prefix on addTask.
        XCTAssertThrowsError(
            try engine.addTask(
                name: "Bad Group",
                trigger: .interval(minutes: 60),
                prompt: "Run",
                target: .group(chatID: "ou_not_a_group")
            )
        )

        // Invalid template on addTask.
        XCTAssertThrowsError(
            try engine.addTask(
                name: "Bad Template",
                trigger: .interval(minutes: 60),
                prompt: "Run",
                titleTemplate: "{{bogus}}"
            )
        )

        // Create a valid task to test updateTask guards.
        let task = try engine.addTask(
            name: "Guarded Task",
            trigger: .interval(minutes: 60),
            prompt: "Check status"
        )

        // Empty patch throws.
        XCTAssertThrowsError(try engine.updateTask(idOrName: task.id, patch: FeishuScheduledTaskPatch())) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .emptyUpdate)
        }

        // Group validator rejects on updateTask too.
        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(target: .group(chatID: "oc_session_bound"))
            )
        ) { error in
            XCTAssertEqual(
                error as? FeishuScheduleEngine.LocalScheduleError,
                .groupTargetRejected("Cannot target a session-bound group")
            )
        }

        // Invalid title template, negative tabIdleCloseHours, oversized precondition, and toggling missing precondition.
        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(titleTemplate: "{{date:+999d}}")
            )
        )
        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(tabIdleCloseHours: .set(-1))
            )
        )
        let hugeScript = String(repeating: "a", count: FeishuSchedulePrecondition.maxScriptBytes + 1)
        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(precondition: .set(script: hugeScript, enabled: true))
            )
        )
        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(precondition: .setEnabled(false))
            )
        ) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .missingPreconditionForToggle)
        }

        // In-flight task rejects modification while running, then succeeds once finished.
        let enteredReady = Task { @MainActor in
            await withCheckedContinuation { cont in
                dispatchEntered = cont
            }
        }
        let running = Task { @MainActor in
            await engine.runTaskNow(idOrName: task.id)
        }
        await enteredReady.value

        XCTAssertThrowsError(
            try engine.updateTask(
                idOrName: task.id,
                patch: FeishuScheduledTaskPatch(silent: true)
            )
        ) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .taskInFlight("Guarded Task"))
        }

        allowDispatchFinish?.resume()
        allowDispatchFinish = nil
        _ = await running.value

        let afterRun = try engine.updateTask(
            idOrName: task.id,
            patch: FeishuScheduledTaskPatch(silent: true)
        )
        XCTAssertTrue(afterRun.silent)
    }

    // MARK: - CLI Parsing, File Reading, Formatting & LocalControl Tests

    func testCLIFeishuScheduleAddUpdateShowDefaultsAndFileFlags() throws {
        // Write temp prompt and precondition files and verify relative path resolution uses CLI cwd.
        let promptFile = tempDir.appendingPathComponent("prompt.md")
        let preFile = tempDir.appendingPathComponent("check.sh")
        try "Line 1\nLine 2 中文提示词".write(to: promptFile, atomically: true, encoding: .utf8)
        try "#!/bin/sh\ntest -f /tmp/ok\n".write(to: preFile, atomically: true, encoding: .utf8)

        let savedCWD = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(tempDir.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(savedCWD) }

        let addInv = try ControlCLIParser.parse(
            [
                "feishu", "schedule", "add",
                "--cron", "0 9 * * 1-5",
                "--cal", "cn",
                "--name", "News",
                "--prompt-file", "prompt.md",
                "--mode", "notify",
                "--target", "oc_news_1",
                "--title", "⏰ {{name}} {{date}}",
                "--precondition-file", "./check.sh",
                "--precondition-enabled", "false",
                "--silent",
                "--tab-idle-close-hours", "6",
                "--json"
            ],
            environment: [:]
        )
        XCTAssertEqual(addInv.request.action, "schedule.add")
        XCTAssertTrue(addInv.json)
        XCTAssertEqual(addInv.request.args?["prompt"], .string("Line 1\nLine 2 中文提示词"))
        XCTAssertEqual(addInv.request.args?["mode"], .string("notify"))
        XCTAssertEqual(addInv.request.args?["target"], .string("oc_news_1"))
        XCTAssertEqual(addInv.request.args?["title_template"], .string("⏰ {{name}} {{date}}"))
        XCTAssertEqual(addInv.request.args?["precondition_script"], .string("#!/bin/sh\ntest -f /tmp/ok\n"))
        XCTAssertEqual(addInv.request.args?["precondition_enabled"], .bool(false))
        XCTAssertEqual(addInv.request.args?["silent"], .bool(true))
        XCTAssertEqual(addInv.request.args?["tab_idle_close_hours"], .number(6))

        // Update command with clear flags, --no-silent, --no-precondition, and --tab-idle-close-hours default.
        let updateInv = try ControlCLIParser.parse(
            [
                "feishu", "schedule", "update", "News",
                "--cal", "none",
                "--model", "",
                "--effort", "",
                "--title", "",
                "--target", "dm",
                "--mode", "launch",
                "--no-precondition",
                "--no-silent",
                "--tab-idle-close-hours", "default"
            ],
            environment: [:]
        )
        XCTAssertEqual(updateInv.request.action, "schedule.update")
        XCTAssertEqual(updateInv.request.args?["id"], .string("News"))
        XCTAssertEqual(updateInv.request.args?["calendar"], .string("none"))
        XCTAssertEqual(updateInv.request.args?["model"], .string(""))
        XCTAssertEqual(updateInv.request.args?["effort"], .string(""))
        XCTAssertEqual(updateInv.request.args?["title_template"], .string(""))
        XCTAssertEqual(updateInv.request.args?["target"], .string("direct"))
        XCTAssertEqual(updateInv.request.args?["mode"], .string("launch"))
        XCTAssertEqual(updateInv.request.args?["clear_precondition"], .bool(true))
        XCTAssertEqual(updateInv.request.args?["silent"], .bool(false))
        XCTAssertEqual(updateInv.request.args?["clear_tab_idle_close_hours"], .bool(true))

        // The task's own command for its agent, and back to the agent's own.
        let ownInv = try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News", "--agent-command", "claude-work --profile team"], environment: [:]
        )
        XCTAssertEqual(ownInv.request.args?["agent_command"], .string("claude-work --profile team"))
        let usualInv = try ControlCLIParser.parse(["feishu", "schedule", "update", "News", "--agent-command", ""], environment: [:])
        XCTAssertEqual(usualInv.request.args?["agent_command"], .string(""))

        // Show command.
        let showInv = try ControlCLIParser.parse(["feishu", "schedule", "show", "News", "--json"], environment: [:])
        XCTAssertEqual(showInv.request.action, "schedule.show")
        XCTAssertEqual(showInv.request.args?["id"], .string("News"))
        XCTAssertTrue(showInv.json)

        // Defaults read & write commands.
        let defaultsRead = try ControlCLIParser.parse(["feishu", "schedule", "defaults"], environment: [:])
        XCTAssertEqual(defaultsRead.request.action, "schedule.defaults")
        XCTAssertNil(defaultsRead.request.args)

        let defaultsWrite = try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--target", "oc_default_9", "--title", "{{name}} {{week}}", "--tab-idle-close-hours", "0"],
            environment: [:]
        )
        XCTAssertEqual(defaultsWrite.request.action, "schedule.defaults")
        XCTAssertEqual(defaultsWrite.request.args?["target"], .string("oc_default_9"))
        XCTAssertEqual(defaultsWrite.request.args?["title_template"], .string("{{name}} {{week}}"))
        XCTAssertEqual(defaultsWrite.request.args?["tab_idle_close_hours"], .number(0))

        // Mutually exclusive & invalid CLI combinations must throw.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt", "hi", "--prompt-file", "prompt.md"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt-file", "prompt.md", "extra"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News", "--precondition", "true", "--precondition-file", "check.sh"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News", "--no-precondition", "--precondition", "true"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News", "--no-precondition", "--precondition-enabled", "false"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News", "--silent", "--no-silent"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--every", "10", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--mode", "notify", "--notify", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "News"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--target", "inherit"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--tab-idle-close-hours", "-2"],
            environment: [:]
        ))

        // Oversized & invalid UTF-8 files must be rejected by CLI parser.
        let badUTF8 = tempDir.appendingPathComponent("bad.bin")
        try Data([0xFF, 0xFE, 0x80]).write(to: badUTF8)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt-file", badUTF8.path],
            environment: [:]
        ))

        let hugePrompt = tempDir.appendingPathComponent("huge-prompt.txt")
        try Data(repeating: UInt8(ascii: "x"), count: 256 * 1024 + 1).write(to: hugePrompt)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt-file", hugePrompt.path],
            environment: [:]
        ))

        let hugePre = tempDir.appendingPathComponent("huge-pre.sh")
        try Data(repeating: UInt8(ascii: "y"), count: 64 * 1024 + 1).write(to: hugePre)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt", "ok", "--precondition-file", hugePre.path],
            environment: [:]
        ))
    }

    @MainActor
    func testLocalControlScheduleAddShowUpdateDefaultsRoundTrip() async throws {
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.now = { self.shanghaiDate(2026, 12, 1, 8, 0) }

        func invoke(_ cliArgs: [String]) async throws -> (ControlCLIInvocation, [String: Any]) {
            let inv = try ControlCLIParser.parse(cliArgs, environment: [:])
            let sub = try XCTUnwrap(inv.request.action)
            let rawArgs = (inv.request.args ?? [:]).mapValues(\.jsonObjectValue)
            let handler = try LocalControlRouter.dispatchFeishuControl(subcommand: sub, args: rawArgs, bridge: coordinator)
            return (inv, try await handler())
        }

        // 1. Update global defaults via CLI -> LocalControl.
        let (_, defaultsResp) = try await invoke([
            "feishu", "schedule", "defaults",
            "--target", "oc_sched_default",
            "--title", "📅 {{name}} {{date}}",
            "--tab-idle-close-hours", "8"
        ])
        let defaultsText = ControlCLIFormatter.formatFeishu(defaultsResp, subcommand: "schedule.defaults")
        XCTAssertTrue(defaultsText.contains("oc_sched_default"))
        XCTAssertTrue(defaultsText.contains("📅 {{name}} {{date}}"))
        XCTAssertTrue(defaultsText.contains("8"))

        // Reject invalid template in defaults.
        do {
            _ = try await invoke(["feishu", "schedule", "defaults", "--title", "bad {{nope}}"])
            XCTFail("Expected invalid defaults title template to fail")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .badRequest)
            XCTAssertTrue(failure.message.contains("{{nope}}"))
        }

        // 2. Add task via CLI -> LocalControl.
        let (_, addResp) = try await invoke([
            "feishu", "schedule", "add",
            "--cron", "0 9 * * *",
            "--name", "Morning Brief",
            "--prompt", "Full morning brief prompt",
            "--precondition", "test -f /tmp/go",
            "--silent"
        ])
        let addedTask = try XCTUnwrap(addResp["task"] as? [String: Any])
        XCTAssertEqual(addedTask["target"] as? String, "inherit")
        XCTAssertEqual(addedTask["silent"] as? Bool, true)

        // This app's own scheduler starts agents under their usual names only: a task's own
        // command is refused, not dropped.
        for command in [["add", "--every", "30", "--prompt", "x"], ["update", "Morning Brief"]] {
            do {
                _ = try await invoke(["feishu", "schedule"] + command + ["--agent-command", "claude-work"])
                XCTFail("Expected --agent-command to be refused")
            } catch let failure as LocalControlFailure {
                XCTAssertEqual(failure.code, .badRequest)
                XCTAssertTrue(failure.message.contains("--agent-command needs fugue-server"), failure.message)
            }
        }

        // 3. Show task via CLI -> LocalControl and verify preview + formatting.
        let (_, showResp) = try await invoke(["feishu", "schedule", "show", "Morning Brief"])
        XCTAssertEqual(showResp["resolved_target"] as? String, "oc_sched_default")
        XCTAssertEqual(showResp["effective_title_template"] as? String, "📅 {{name}} {{date}}")
        XCTAssertNotNil(showResp["next_run_at"] as? String)
        let previewTitle = try XCTUnwrap(showResp["next_title_preview"] as? String)
        XCTAssertTrue(previewTitle.hasPrefix("📅 Morning Brief "))
        let showText = ControlCLIFormatter.formatFeishu(showResp, subcommand: "schedule.show")
        XCTAssertTrue(showText.contains("Full morning brief prompt"))
        XCTAssertTrue(showText.contains("test -f /tmp/go"))
        XCTAssertTrue(showText.contains("Next Title Preview: \(previewTitle)"))

        // 4. Update task in place via CLI -> LocalControl.
        let (_, updateResp) = try await invoke([
            "feishu", "schedule", "update", "Morning Brief",
            "--target", "dm",
            "--title", "🔔 {{name}} #{{run}}",
            "--precondition-enabled", "false",
            "--no-silent",
            "--tab-idle-close-hours", "0"
        ])
        let updatedTask = try XCTUnwrap(updateResp["task"] as? [String: Any])
        XCTAssertEqual(updatedTask["id"] as? String, addedTask["id"] as? String)
        XCTAssertEqual(updatedTask["target"] as? String, "direct")
        XCTAssertEqual(updatedTask["silent"] as? Bool, false)
        XCTAssertEqual(updatedTask["tab_idle_close_hours"] as? Double, 0)
        XCTAssertEqual((updatedTask["precondition"] as? [String: Any])?["enabled"] as? Bool, false)

        // 5. List formatting shows target hint and silent badge.
        let (_, listResp) = try await invoke(["feishu", "schedule", "ls"])
        let listText = ControlCLIFormatter.formatFeishu(listResp, subcommand: "schedule.list")
        XCTAssertTrue(listText.contains("target:dm"))
        XCTAssertFalse(listText.contains("[silent]"))
    }
}
