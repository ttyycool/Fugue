import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleMissedAlertTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue.tests.feishu.schedule.missed.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-missed-alert-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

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

    // MARK: - 1. Tick Missed Alerts (Per-Task, Toggle, Non-Blocking Scheduling)

    @MainActor
    func testTickMissedAlertsSendPerTaskRespectToggleAndDoNotBlockScheduling() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 8, 50)
        var dispatchedIDs: [String] = []
        var receivedContexts: [FeishuScheduleMissedAlertContext] = []
        var pendingContinuations: [CheckedContinuation<Bool, Never>] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { task, _, _ in
            dispatchedIDs.append(task.id)
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.defaultTargetProvider = { .group(chatID: "oc_sched_main") }
        engine.missedAlertSender = { context in
            receivedContexts.append(context)
            return await withCheckedContinuation { continuation in
                pendingContinuations.append(continuation)
            }
        }

        // Two recurring tasks with missedAlert=true (cron every 10m -> grace = 5m, nextRunAt = 09:00).
        let taskA = try engine.addTask(
            name: "Alpha Sync",
            trigger: .cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run Alpha",
            target: .inherit,
            deliveryMode: .notifyOnly,
            missedAlert: true
        )
        let taskB = try engine.addTask(
            name: "Beta Sync",
            trigger: .cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run Beta",
            target: .group(chatID: "oc_sched_main"),
            deliveryMode: .notifyOnly,
            missedAlert: true
        )
        // One recurring task with missedAlert=false.
        let taskMuted = try engine.addTask(
            name: "Muted Sync",
            trigger: .cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run Muted",
            target: .inherit,
            deliveryMode: .notifyOnly,
            missedAlert: false
        )
        // One daily task at 09:00 (grace = 2h) that will STILL be within grace at 10:30 and MUST dispatch immediately!
        let taskDue = try engine.addTask(
            name: "Daily Within Grace",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run Daily",
            target: .inherit,
            deliveryMode: .notifyOnly
        )

        // Jump to 10:30: taskA, taskB, taskMuted exceed 5m grace -> missed; taskDue is 1h30m late (<= 2h grace) -> due!
        currentTime = shanghaiDate(2026, 12, 1, 10, 30)
        await engine.tick()

        // Scheduling MUST NOT be blocked while missedAlertSender is still suspended on its continuations!
        XCTAssertEqual(dispatchedIDs, [taskDue.id], "Due task must execute without waiting for slow missed alert sends")
        XCTAssertEqual(engine.findTask(matching: taskA.id)?.stats.missed, 1)
        XCTAssertEqual(engine.findTask(matching: taskB.id)?.stats.missed, 1)
        XCTAssertEqual(engine.findTask(matching: taskMuted.id)?.stats.missed, 1)

        // Tick must produce ONE alert card PER missed task (not merged), and skip taskMuted!
        XCTAssertEqual(receivedContexts.count, 2, "Expected 2 separate tick alerts (taskMuted excluded)")
        XCTAssertTrue(receivedContexts.allSatisfy { $0.source == .tick && $0.items.count == 1 })
        XCTAssertEqual(Set(receivedContexts.compactMap { $0.items.first?.task.id }), Set([taskA.id, taskB.id]))
        XCTAssertEqual(pendingContinuations.count, 2, "Both alert sends should still be suspended in-flight")

        // Resume both slow alert sends and confirm queue drains cleanly.
        for continuation in pendingContinuations {
            continuation.resume(returning: true)
        }
        pendingContinuations.removeAll()
        await engine.waitForInFlightMissedAlerts()
        XCTAssertEqual(engine.pendingMissedAlertCount, 0)
        XCTAssertEqual(engine.abandonedMissedAlertCount, 0)
    }

    // MARK: - 2. Startup Reconciliation Batch Merging & Coordinator Card Delivery

    @MainActor
    func testStartupReconciliationMergesMissedAlertsPerDestinationAndSkipsDisabled() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 8, 50)
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let seedEngine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        seedEngine.calendarFileURL = nil
        seedEngine.now = { currentTime }

        let groupTaskInherit = try seedEngine.addTask(
            name: "Morning Brief",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Brief",
            target: .inherit,
            deliveryMode: .notifyOnly,
            precondition: FeishuSchedulePrecondition(script: "echo 1", enabled: true),
            missedAlert: true
        )
        let groupTaskExplicit = try seedEngine.addTask(
            name: "Status Digest",
            trigger: .cron(expression: "30 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Digest",
            target: .group(chatID: "oc_sched_team"),
            deliveryMode: .notifyOnly,
            precondition: FeishuSchedulePrecondition(script: "echo 1", enabled: false),
            missedAlert: true
        )
        let dmTask = try seedEngine.addTask(
            name: "Private Check",
            trigger: .cron(expression: "15 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Check",
            target: .direct,
            deliveryMode: .notifyOnly,
            missedAlert: true
        )
        let mutedTask = try seedEngine.addTask(
            name: "Silent Missed",
            trigger: .cron(expression: "45 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Muted",
            target: .inherit,
            deliveryMode: .notifyOnly,
            missedAlert: false
        )

        // Simulate app restart 2 days later via coordinator using the same persisted store directory.
        currentTime = shanghaiDate(2026, 12, 3, 15, 0)
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }

        // Seed the coordinator's engine with the persisted tasks from disk.
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        coordinator.scheduleEngine.store.replaceTasks(reloadedStore.tasks)
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.now = { currentTime }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_startup",
            appSecret: "sec_startup",
            targetID: "oc_unrelated",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_startup",
            scheduleDefaultTarget: .group(chatID: "oc_sched_team")
        ))

        Localization.shared.set(.simplifiedChinese)
        await coordinator.scheduleEngine.reconcileOnStartup(at: currentTime)
        await coordinator.scheduleEngine.waitForInFlightMissedAlerts()

        // All 4 tasks must be marked missed in stats/runs.
        XCTAssertEqual(coordinator.findScheduledTask(matching: groupTaskInherit.id)?.stats.missed, 1)
        XCTAssertEqual(coordinator.findScheduledTask(matching: groupTaskExplicit.id)?.stats.missed, 1)
        XCTAssertEqual(coordinator.findScheduledTask(matching: dmTask.id)?.stats.missed, 1)
        XCTAssertEqual(coordinator.findScheduledTask(matching: mutedTask.id)?.stats.missed, 1)

        // Exactly 2 top-level cards posted:
        // 1) ONE merged card for oc_sched_team containing both Morning Brief & Status Digest
        // 2) ONE single-task card for ou_owner_startup (DM) containing Private Check
        // Silent Missed (missedAlert=false) must NOT appear in any card.
        XCTAssertEqual(mock.postedCards.count, 2, "Startup missed alerts must merge per destination conversation")

        let groupCard = try XCTUnwrap(mock.postedCards.first { $0.receiveID == "oc_sched_team" })
        XCTAssertEqual(groupCard.receiveType, "chat_id")
        let groupText = String(decoding: groupCard.data, as: UTF8.self)
        XCTAssertTrue(groupText.contains("Morning Brief"), groupText)
        XCTAssertTrue(groupText.contains("Status Digest"), groupText)
        XCTAssertFalse(groupText.contains("Private Check"), groupText)
        XCTAssertFalse(groupText.contains("Silent Missed"), groupText)
        XCTAssertTrue(groupText.contains("Fugue 当时没有运行，或电脑在睡眠/离线"), groupText)
        XCTAssertTrue(groupText.contains("该任务配置了前置条件和多次触发，后续触发可能会自动补上"), groupText)
        XCTAssertTrue(groupText.contains("/schedule run"), groupText)
        XCTAssertTrue(groupText.contains("fugue feishu schedule run"), groupText)
        XCTAssertTrue(groupText.contains("<at id=ou_owner_startup></at>"), groupText)

        // Verify precondition note appears ONLY once (for groupTaskInherit where enabled=true, NOT groupTaskExplicit where enabled=false).
        let preNoteOccurrences = groupText.components(separatedBy: "该任务配置了前置条件和多次触发，后续触发可能会自动补上").count - 1
        XCTAssertEqual(preNoteOccurrences, 1, "Precondition hint must only appear for tasks with an enabled precondition")

        let dmCard = try XCTUnwrap(mock.postedCards.first { $0.receiveID == "ou_owner_startup" })
        XCTAssertEqual(dmCard.receiveType, "open_id")
        let dmText = String(decoding: dmCard.data, as: UTF8.self)
        XCTAssertTrue(dmText.contains("Private Check"), dmText)
        XCTAssertFalse(dmText.contains("Morning Brief"), dmText)
        XCTAssertFalse(dmText.contains("Silent Missed"), dmText)
        XCTAssertTrue(dmText.contains("Fugue 当时没有运行，或电脑在睡眠/离线"), dmText)
        XCTAssertFalse(dmText.contains("该任务配置了前置条件和多次触发，后续触发可能会自动补上"), dmText)
        XCTAssertTrue(dmText.contains("/schedule run \\\"Private Check\\\""), dmText)
        XCTAssertTrue(dmText.contains("fugue feishu schedule run \\\"Private Check\\\""), dmText)
        XCTAssertTrue(dmText.contains("<at id=ou_owner_startup></at>"), dmText)
    }

    // MARK: - 3. Single & Merged Card Formatting (EN & ZH, Precondition Note)

    func testMissedAlertCardContentEnglishAndChineseWithAndWithoutPrecondition() throws {
        let missedAt = shanghaiDate(2026, 12, 2, 9, 0)
        let nextAt = shanghaiDate(2026, 12, 3, 9, 0)
        let expectedMissedTS = FeishuScheduleTrigger.formatLocalTimestamp(missedAt)
        let expectedNextTS = FeishuScheduleTrigger.formatLocalTimestamp(nextAt)

        let taskWithPre = FeishuScheduledTask(
            id: "11111111-2222-3333-4444-555555555555",
            name: "DailyReport",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Report",
            precondition: FeishuSchedulePrecondition(script: "echo 1", enabled: true),
            nextRunAt: nextAt
        )
        let taskWithoutPre = FeishuScheduledTask(
            id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            name: "Plain Sync",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Sync",
            precondition: nil,
            nextRunAt: nextAt
        )

        let ctxWithPre = FeishuScheduleMissedAlertContext(
            source: .tick,
            items: [FeishuScheduleMissedAlertItem(
                runID: "run-1",
                task: taskWithPre,
                scheduledFor: missedAt,
                nextRunAt: nextAt,
                recordedAt: shanghaiDate(2026, 12, 2, 12, 0)
            )],
            destinationKey: "oc_team"
        )
        let ctxWithoutPre = FeishuScheduleMissedAlertContext(
            source: .tick,
            items: [FeishuScheduleMissedAlertItem(
                runID: "run-2",
                task: taskWithoutPre,
                scheduledFor: missedAt,
                nextRunAt: nextAt,
                recordedAt: shanghaiDate(2026, 12, 2, 12, 0)
            )],
            destinationKey: "oc_team"
        )

        // English
        Localization.shared.set(.english)
        let enWith = try XCTUnwrap(FeishuBridgeCoordinator.buildScheduledMissedAlertCardContent(ctxWithPre))
        XCTAssertTrue(enWith.title.contains("DailyReport"))
        XCTAssertTrue(enWith.bodyMarkdown.contains(expectedMissedTS))
        XCTAssertTrue(enWith.bodyMarkdown.contains(expectedNextTS))
        XCTAssertTrue(enWith.bodyMarkdown.contains("Fugue was not running"))
        XCTAssertTrue(enWith.bodyMarkdown.contains("/schedule run DailyReport"))
        XCTAssertTrue(enWith.bodyMarkdown.contains("fugue feishu schedule run DailyReport"))
        XCTAssertTrue(enWith.bodyMarkdown.contains("precondition and multiple triggers"))

        let enWithout = try XCTUnwrap(FeishuBridgeCoordinator.buildScheduledMissedAlertCardContent(ctxWithoutPre))
        XCTAssertTrue(enWithout.bodyMarkdown.contains("/schedule run \"Plain Sync\""))
        XCTAssertTrue(enWithout.bodyMarkdown.contains("fugue feishu schedule run \"Plain Sync\""))
        XCTAssertFalse(enWithout.bodyMarkdown.contains("precondition and multiple triggers"))

        // Simplified Chinese
        Localization.shared.set(.simplifiedChinese)
        let zhWith = try XCTUnwrap(FeishuBridgeCoordinator.buildScheduledMissedAlertCardContent(ctxWithPre))
        XCTAssertTrue(zhWith.title.contains("定时任务错过执行：DailyReport"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("错过的计划时间"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("下一次计划时间"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("Fugue 当时没有运行，或电脑在睡眠/离线"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("该任务配置了前置条件和多次触发，后续触发可能会自动补上"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("/schedule run DailyReport"))
        XCTAssertTrue(zhWith.bodyMarkdown.contains("fugue feishu schedule run DailyReport"))

        let zhWithout = try XCTUnwrap(FeishuBridgeCoordinator.buildScheduledMissedAlertCardContent(ctxWithoutPre))
        XCTAssertFalse(zhWithout.bodyMarkdown.contains("该任务配置了前置条件和多次触发，后续触发可能会自动补上"))
    }

    // MARK: - 4. Retry Up To 3 Attempts Then Abandon

    @MainActor
    func testMissedAlertRetriesOnNextTickUpToThreeTimesThenAbandons() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 8, 50)
        var attemptsByTaskID: [String: Int] = [:]
        var succeedOnAttemptByTaskID: [String: Int] = [:]

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.missedAlertSender = { context in
            let id = context.items.first?.task.id ?? "unknown"
            let attempt = (attemptsByTaskID[id] ?? 0) + 1
            attemptsByTaskID[id] = attempt
            if let targetAttempt = succeedOnAttemptByTaskID[id], attempt == targetAttempt {
                return true
            }
            return false
        }

        // Daily tasks at 09:00 (grace = 2h). After missing at 12:00, nextRunAt jumps to Dec 2 09:00 so
        // subsequent ticks at 12:01, 12:02, 12:03 only retry the existing missed alert without triggering new misses.
        let retryThenSucceed = try engine.addTask(
            name: "Recover On Attempt 2",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run 1",
            deliveryMode: .notifyOnly
        )
        let alwaysFail = try engine.addTask(
            name: "Always Failing Send",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run 2",
            deliveryMode: .notifyOnly
        )
        succeedOnAttemptByTaskID[retryThenSucceed.id] = 2

        // Tick 1 (12:00): both tasks miss -> attempt #1 fails for both.
        currentTime = shanghaiDate(2026, 12, 1, 12, 0)
        await engine.tick()
        await engine.waitForInFlightMissedAlerts()
        XCTAssertEqual(attemptsByTaskID[retryThenSucceed.id], 1)
        XCTAssertEqual(attemptsByTaskID[alwaysFail.id], 1)
        XCTAssertEqual(engine.pendingMissedAlertCount, 2)
        XCTAssertEqual(engine.abandonedMissedAlertCount, 0)

        // Tick 2 (12:01): attempt #2 -> retryThenSucceed succeeds, alwaysFail fails again.
        currentTime = shanghaiDate(2026, 12, 1, 12, 1)
        await engine.tick()
        await engine.waitForInFlightMissedAlerts()
        XCTAssertEqual(attemptsByTaskID[retryThenSucceed.id], 2)
        XCTAssertEqual(attemptsByTaskID[alwaysFail.id], 2)
        XCTAssertEqual(engine.pendingMissedAlertCount, 1)
        XCTAssertEqual(engine.abandonedMissedAlertCount, 0)

        // Tick 3 (12:02): attempt #3 -> alwaysFail fails 3rd time and is abandoned!
        currentTime = shanghaiDate(2026, 12, 1, 12, 2)
        await engine.tick()
        await engine.waitForInFlightMissedAlerts()
        XCTAssertEqual(attemptsByTaskID[retryThenSucceed.id], 2, "Succeeded alert must not retry")
        XCTAssertEqual(attemptsByTaskID[alwaysFail.id], 3)
        XCTAssertEqual(engine.pendingMissedAlertCount, 0)
        XCTAssertEqual(engine.abandonedMissedAlertCount, 1)

        // Tick 4 (12:03): abandoned alert must NOT be retried again.
        currentTime = shanghaiDate(2026, 12, 1, 12, 3)
        await engine.tick()
        await engine.waitForInFlightMissedAlerts()
        XCTAssertEqual(attemptsByTaskID[alwaysFail.id], 3, "Abandoned alert must not exceed 3 attempts")
        XCTAssertEqual(engine.abandonedMissedAlertCount, 1)

        // Startup reconciliation failed send also retries across ticks up to 3 attempts total, then abandons.
        currentTime = shanghaiDate(2026, 12, 4, 15, 0)
        var startupAttempts = 0
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let restartedEngine = FeishuScheduleEngine(store: reloadedStore) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        restartedEngine.calendarFileURL = nil
        restartedEngine.now = { currentTime }
        restartedEngine.missedAlertSender = { context in
            XCTAssertEqual(context.source, .startupReconciliation)
            XCTAssertEqual(context.items.count, 2)
            startupAttempts += 1
            return false
        }

        await restartedEngine.reconcileOnStartup(at: currentTime)
        await restartedEngine.waitForInFlightMissedAlerts()
        XCTAssertEqual(startupAttempts, 1)
        XCTAssertEqual(restartedEngine.pendingMissedAlertCount, 1)

        currentTime = shanghaiDate(2026, 12, 4, 15, 1)
        await restartedEngine.tick()
        await restartedEngine.waitForInFlightMissedAlerts()
        XCTAssertEqual(startupAttempts, 2)

        currentTime = shanghaiDate(2026, 12, 4, 15, 2)
        await restartedEngine.tick()
        await restartedEngine.waitForInFlightMissedAlerts()
        XCTAssertEqual(startupAttempts, 3)
        XCTAssertEqual(restartedEngine.pendingMissedAlertCount, 0)
        XCTAssertEqual(restartedEngine.abandonedMissedAlertCount, 1)

        currentTime = shanghaiDate(2026, 12, 4, 15, 3)
        await restartedEngine.tick()
        await restartedEngine.waitForInFlightMissedAlerts()
        XCTAssertEqual(startupAttempts, 3)
    }

    // MARK: - 5. Alert Target Resolution & Fallback To Owner DM With @ Owner

    func testPureAlertDestinationResolutionAndFallback() throws {
        var prefs = FeishuBridgePreferences.standard
        prefs.ownerOpenID = "ou_owner_pure"
        prefs.scheduleDefaultTarget = .group(chatID: "oc_default_sched")

        // inherit -> default group
        let r1 = try FeishuScheduleRouting.resolveAlertDestination(for: .inherit, preferences: prefs)
        XCTAssertEqual(r1.destination, .group(chatID: "oc_default_sched"))
        XCTAssertFalse(r1.usedFallbackToDirect)

        // explicit direct overrides group default
        let r2 = try FeishuScheduleRouting.resolveAlertDestination(for: .direct, preferences: prefs)
        XCTAssertEqual(r2.destination, .direct(openID: "ou_owner_pure"))
        XCTAssertFalse(r2.usedFallbackToDirect)

        // explicit group overrides default
        prefs.scheduleDefaultTarget = .direct
        let r3 = try FeishuScheduleRouting.resolveAlertDestination(for: .group(chatID: "oc_task_only"), preferences: prefs)
        XCTAssertEqual(r3.destination, .group(chatID: "oc_task_only"))
        XCTAssertFalse(r3.usedFallbackToDirect)

        // invalid group ID falls back to owner DM
        let r4 = try FeishuScheduleRouting.resolveAlertDestination(for: .group(chatID: "bad_group"), preferences: prefs)
        XCTAssertEqual(r4.destination, .direct(openID: "ou_owner_pure"))
        XCTAssertTrue(r4.usedFallbackToDirect)
        XCTAssertNotNil(r4.fallbackReason)

        // group rejected by validator (e.g. session-bound) falls back to owner DM
        let r5 = try FeishuScheduleRouting.resolveAlertDestination(
            for: .group(chatID: "oc_session_bound"),
            preferences: prefs,
            groupValidator: { $0 == "oc_session_bound" ? "Group is bound to a regular session" : nil }
        )
        XCTAssertEqual(r5.destination, .direct(openID: "ou_owner_pure"))
        XCTAssertTrue(r5.usedFallbackToDirect)
        XCTAssertEqual(r5.fallbackReason, "Group is bound to a regular session")

        // missing owner throws when fallback to DM is required
        prefs.ownerOpenID = ""
        prefs.targetID = "oc_group_only"
        XCTAssertThrowsError(try FeishuScheduleRouting.resolveAlertDestination(for: .group(chatID: "bad_group"), preferences: prefs)) { err in
            XCTAssertEqual(err as? FeishuScheduleTargetResolutionError, .missingOwner)
        }
    }

    @MainActor
    func testAllAlertTypesRouteToTargetWithOwnerMentionAndFallBackToOwnerDM() async throws {
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.botOpenID = "ou_bot_self"
        coordinator.scheduleEngine.calendarFileURL = nil

        var prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_routing",
            appSecret: "sec_routing",
            targetID: "oc_unrelated_chat",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_alert",
            scheduleDefaultTarget: .group(chatID: "oc_default_sched_grp")
        )
        coordinator.setPreferences(prefs)

        // Bind oc_session_conflict as a regular session group so alerts targeting it MUST fall back to owner DM.
        coordinator.topicStore.setGroupBinding(
            chatID: "oc_session_conflict",
            chatName: "Regular Session",
            paneID: UUID()
        )

        let inheritTask = FeishuScheduledTask(
            id: "task-inherit-1",
            name: "Inherit Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "p",
            target: .inherit
        )
        let directTask = FeishuScheduledTask(
            id: "task-direct-1",
            name: "Direct Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "p",
            target: .direct
        )
        let explicitGroupTask = FeishuScheduledTask(
            id: "task-group-1",
            name: "Explicit Group Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "p",
            target: .group(chatID: "oc_explicit_sched_grp")
        )
        let conflictGroupTask = FeishuScheduledTask(
            id: "task-conflict-1",
            name: "Conflict Group Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "p",
            target: .group(chatID: "oc_session_conflict")
        )
        let invalidGroupTask = FeishuScheduledTask(
            id: "task-invalid-1",
            name: "Invalid Group Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "p",
            target: .group(chatID: "not_a_group")
        )

        func makeMissedCtx(_ task: FeishuScheduledTask) -> FeishuScheduleMissedAlertContext {
            FeishuScheduleMissedAlertContext(
                source: .tick,
                items: [FeishuScheduleMissedAlertItem(
                    runID: "run-\(task.id)",
                    task: task,
                    scheduledFor: shanghaiDate(2026, 12, 2, 9, 0),
                    nextRunAt: shanghaiDate(2026, 12, 3, 9, 0),
                    recordedAt: shanghaiDate(2026, 12, 2, 12, 0)
                )],
                destinationKey: task.target.jsonValue
            )
        }

        // A. inherit -> scheduleDefaultTarget (group) for failure, blocked, missed
        let inheritFailSent = await coordinator.sendScheduledFailureAlertCard(FeishuScheduleFailureAlertContext(
            task: inheritTask, consecutiveFailures: 3, threshold: 3, recentFailures: []
        ))
        XCTAssertTrue(inheritFailSent)
        let inheritBlockedSent = await coordinator.sendScheduledBlockedReminderCard(FeishuScheduleBlockedReminderContext(
            task: inheritTask,
            activeRun: FeishuScheduleActiveRun(runID: "r1", taskID: inheritTask.id, taskName: inheritTask.name, startedAt: Date()),
            blockedDuration: 900
        ))
        XCTAssertTrue(inheritBlockedSent)
        let inheritMissedSent = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(inheritTask))
        XCTAssertTrue(inheritMissedSent)

        for posted in mock.postedCards {
            XCTAssertEqual(posted.receiveID, "oc_default_sched_grp")
            XCTAssertEqual(posted.receiveType, "chat_id")
            let body = String(decoding: posted.data, as: UTF8.self)
            XCTAssertTrue(body.contains("<at id=ou_owner_alert></at>"), body)
        }
        mock.postedCards.removeAll()

        // B. explicit .direct overrides group default for failure, blocked, missed
        let directFailSent = await coordinator.sendScheduledFailureAlertCard(FeishuScheduleFailureAlertContext(
            task: directTask, consecutiveFailures: 3, threshold: 3, recentFailures: []
        ))
        XCTAssertTrue(directFailSent)
        let directBlockedSent = await coordinator.sendScheduledBlockedReminderCard(FeishuScheduleBlockedReminderContext(
            task: directTask,
            activeRun: FeishuScheduleActiveRun(runID: "r2", taskID: directTask.id, taskName: directTask.name, startedAt: Date()),
            blockedDuration: 900
        ))
        XCTAssertTrue(directBlockedSent)
        let directMissedSent = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(directTask))
        XCTAssertTrue(directMissedSent)

        for posted in mock.postedCards {
            XCTAssertEqual(posted.receiveID, "ou_owner_alert")
            XCTAssertEqual(posted.receiveType, "open_id")
            let body = String(decoding: posted.data, as: UTF8.self)
            XCTAssertTrue(body.contains("<at id=ou_owner_alert></at>"), body)
        }
        mock.postedCards.removeAll()

        // C. explicit .group overrides DM default for failure, blocked, missed
        prefs.scheduleDefaultTarget = .direct
        coordinator.setPreferences(prefs)
        let groupFailSent = await coordinator.sendScheduledFailureAlertCard(FeishuScheduleFailureAlertContext(
            task: explicitGroupTask, consecutiveFailures: 3, threshold: 3, recentFailures: []
        ))
        XCTAssertTrue(groupFailSent)
        let groupBlockedSent = await coordinator.sendScheduledBlockedReminderCard(FeishuScheduleBlockedReminderContext(
            task: explicitGroupTask,
            activeRun: FeishuScheduleActiveRun(runID: "r3", taskID: explicitGroupTask.id, taskName: explicitGroupTask.name, startedAt: Date()),
            blockedDuration: 900
        ))
        XCTAssertTrue(groupBlockedSent)
        let groupMissedSent = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(explicitGroupTask))
        XCTAssertTrue(groupMissedSent)

        for posted in mock.postedCards {
            XCTAssertEqual(posted.receiveID, "oc_explicit_sched_grp")
            XCTAssertEqual(posted.receiveType, "chat_id")
            let body = String(decoding: posted.data, as: UTF8.self)
            XCTAssertTrue(body.contains("<at id=ou_owner_alert></at>"), body)
        }
        mock.postedCards.removeAll()

        // D. Resolution failures (session-bound group & invalid group ID) fall back to owner DM with @ owner
        let conflictFailSent = await coordinator.sendScheduledFailureAlertCard(FeishuScheduleFailureAlertContext(
            task: conflictGroupTask, consecutiveFailures: 3, threshold: 3, recentFailures: []
        ))
        XCTAssertTrue(conflictFailSent)
        let invalidBlockedSent = await coordinator.sendScheduledBlockedReminderCard(FeishuScheduleBlockedReminderContext(
            task: invalidGroupTask,
            activeRun: FeishuScheduleActiveRun(runID: "r4", taskID: invalidGroupTask.id, taskName: invalidGroupTask.name, startedAt: Date()),
            blockedDuration: 900
        ))
        XCTAssertTrue(invalidBlockedSent)
        let conflictMissedSent = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(conflictGroupTask))
        XCTAssertTrue(conflictMissedSent)

        XCTAssertEqual(mock.postedCards.count, 3)
        for posted in mock.postedCards {
            XCTAssertEqual(posted.receiveID, "ou_owner_alert")
            XCTAssertEqual(posted.receiveType, "open_id")
            let body = String(decoding: posted.data, as: UTF8.self)
            XCTAssertTrue(body.contains("<at id=ou_owner_alert></at>"), body)
        }
        mock.postedCards.removeAll()

        // E. Runtime Feishu API group-unavailable error (230002: bot not in chat) falls back to owner DM
        mock.failSend(
            .post,
            call: 1,
            times: 1,
            with: FeishuBridgeError.apiError(230002, "Bot/User can NOT be out of the chat.")
        )
        let apiFallbackSent = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(explicitGroupTask))
        XCTAssertTrue(apiFallbackSent)
        XCTAssertEqual(mock.postedCards.count, 1)
        XCTAssertEqual(mock.postedCards[0].receiveID, "ou_owner_alert")
        XCTAssertEqual(mock.postedCards[0].receiveType, "open_id")
        XCTAssertTrue(String(decoding: mock.postedCards[0].data, as: UTF8.self).contains("<at id=ou_owner_alert></at>"))
        mock.postedCards.removeAll()

        // F. Transient error (rate limit) does NOT silently hijack to DM; returns false so engine retries
        mock.failSend(.post, call: 1, times: 1, with: MockFeishuMessaging.rateLimit)
        let transientResult = await coordinator.sendScheduledMissedAlertCard(makeMissedCtx(explicitGroupTask))
        XCTAssertFalse(transientResult)
        XCTAssertTrue(mock.postedCards.isEmpty)

        // G. Calendar alerts (expiringSoon + outOfCoverage): follow scheduleDefaultTarget (group, direct, and fallback)
        let calExpiring = FeishuScheduleCalendarAlertContext(
            kind: .expiringSoon,
            calendarID: "cn",
            calendarDisplayName: "China Statutory Work Calendar",
            coverageEnd: "2027-12-31",
            daysRemaining: 10,
            affectedTasks: [inheritTask],
            outOfCoverageDate: nil,
            autoUpdateEnabled: true
        )
        let calOut = FeishuScheduleCalendarAlertContext(
            kind: .outOfCoverage,
            calendarID: "cn",
            calendarDisplayName: "China Statutory Work Calendar",
            coverageEnd: "2027-12-31",
            daysRemaining: nil,
            affectedTasks: [inheritTask],
            outOfCoverageDate: "2028-01-05",
            autoUpdateEnabled: true
        )

        // 1) scheduleDefaultTarget == .direct -> sends to owner DM
        prefs.scheduleDefaultTarget = .direct
        coordinator.setPreferences(prefs)
        let calDirectSent = await coordinator.sendScheduledCalendarAlertCard(calExpiring)
        XCTAssertTrue(calDirectSent)
        XCTAssertEqual(mock.postedCards.last?.receiveID, "ou_owner_alert")
        XCTAssertEqual(mock.postedCards.last?.receiveType, "open_id")
        XCTAssertTrue(String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self).contains("<at id=ou_owner_alert></at>"))

        // 2) scheduleDefaultTarget == .group -> sends to default group with @ owner
        prefs.scheduleDefaultTarget = .group(chatID: "oc_default_sched_grp")
        coordinator.setPreferences(prefs)
        let calGroupSent = await coordinator.sendScheduledCalendarAlertCard(calOut)
        XCTAssertTrue(calGroupSent)
        XCTAssertEqual(mock.postedCards.last?.receiveID, "oc_default_sched_grp")
        XCTAssertEqual(mock.postedCards.last?.receiveType, "chat_id")
        XCTAssertTrue(String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self).contains("<at id=ou_owner_alert></at>"))

        // 3) scheduleDefaultTarget == session-bound group -> falls back to owner DM with @ owner
        prefs.scheduleDefaultTarget = .group(chatID: "oc_session_conflict")
        coordinator.setPreferences(prefs)
        let calFallbackSent = await coordinator.sendScheduledCalendarAlertCard(calExpiring)
        XCTAssertTrue(calFallbackSent)
        XCTAssertEqual(mock.postedCards.last?.receiveID, "ou_owner_alert")
        XCTAssertEqual(mock.postedCards.last?.receiveType, "open_id")
        XCTAssertTrue(String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self).contains("<at id=ou_owner_alert></at>"))
    }

    // MARK: - 6. Backward-Compatible Persistence

    @MainActor
    func testLegacySchedulesJSONWithoutMissedAlertDecodesAsTrueAndRoundTripsFalse() throws {
        // Legacy JSON written before `missedAlert` existed (no `missedAlert` key).
        let legacyJSON = """
        [
          {
            "id": "legacy-task-1",
            "name": "Legacy Daily",
            "state": "active",
            "trigger": {
              "cron": {
                "expression": "0 9 * * 1-5",
                "timeZoneID": "Asia/Shanghai"
              }
            },
            "calendarDayType": "workday",
            "agent": "claude",
            "workingDirectory": "~",
            "prompt": "Check inbox",
            "target": "inherit",
            "deliveryMode": "launchAgent",
            "silent": false,
            "createdAt": "2026-11-01T09:00:00Z",
            "updatedAt": "2026-11-01T09:00:00Z"
          }
        ]
        """
        let schedulesFile = tempDir.appendingPathComponent("feishu-schedules.json")
        try Data(legacyJSON.utf8).write(to: schedulesFile)

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        let decoded = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(decoded.id, "legacy-task-1")
        XCTAssertTrue(decoded.missedAlert, "Legacy task JSON missing missedAlert must default to true")

        // Mutate to missedAlert=false, save, and reload from disk.
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        let updated = try engine.updateTask(
            idOrName: "legacy-task-1",
            patch: FeishuScheduledTaskPatch(missedAlert: false)
        )
        XCTAssertFalse(updated.missedAlert)

        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloaded.tasks.first?.missedAlert, false)

        // Also strip `missedAlert` from a freshly persisted JSON file and confirm it decodes cleanly as true.
        let rawData = try Data(contentsOf: schedulesFile)
        var arr = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [[String: Any]])
        XCTAssertEqual(arr.first?["missedAlert"] as? Bool, false)
        arr[0].removeValue(forKey: "missedAlert")
        try JSONSerialization.data(withJSONObject: arr).write(to: schedulesFile)
        let strippedReloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(strippedReloaded.tasks.first?.missedAlert, true)
    }

    // MARK: - 7. CLI, LocalControl, Slash Commands & Settings Form Draft

    @MainActor
    func testCLIMissedAlertFlagParsingLocalControlAndFormatter() async throws {
        let addInv = try ControlCLIParser.parse(
            [
                "feishu", "schedule", "add",
                "--cron", "0 9 * * 1-5",
                "--name", "Morning Digest",
                "--missed-alert", "false",
                "--prompt", "Summarize",
                "--json"
            ],
            environment: [:]
        )
        XCTAssertEqual(addInv.request.action, "schedule.add")
        XCTAssertEqual(addInv.request.args?["missed_alert"], .bool(false))

        let updateInv = try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "Morning Digest", "--missed-alert=true"],
            environment: [:]
        )
        XCTAssertEqual(updateInv.request.action, "schedule.update")
        XCTAssertEqual(updateInv.request.args?["missed_alert"], .bool(true))

        // Invalid value and unsupported subcommands are rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--missed-alert", "maybe", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "ls", "--missed-alert", "false"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "show", "Morning Digest", "--missed-alert", "false"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--missed-alert", "false"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "pause", "Morning Digest", "--missed-alert", "false"],
            environment: [:]
        ))

        // End-to-end LocalControl dispatch + ls --json + show formatting.
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil

        let addResp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.add",
            args: addInv.request.args?.mapValues(\.jsonObjectValue) ?? [:],
            bridge: coordinator
        )()
        let addedTask = try XCTUnwrap(addResp["task"] as? [String: Any])
        XCTAssertEqual(addedTask["missed_alert"] as? Bool, false)
        let taskID = try XCTUnwrap(addedTask["id"] as? String)

        // `ls --json` exposes `missed_alert`.
        let listResp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.list",
            args: [:],
            bridge: coordinator
        )()
        let listTasks = try XCTUnwrap(listResp["tasks"] as? [[String: Any]])
        XCTAssertEqual(listTasks.first?["missed_alert"] as? Bool, false)

        // `show` exposes `missed_alert` in JSON and `Missed Alert: false` in text.
        let showResp1 = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.show",
            args: ["id": taskID],
            bridge: coordinator
        )()
        let showText1 = ControlCLIFormatter.formatFeishu(showResp1, subcommand: "schedule.show")
        XCTAssertTrue(showText1.contains("Missed Alert: false"), showText1)

        // `update --missed-alert=true` flips it back to true.
        let updResp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.update",
            args: ["id": taskID, "missed_alert": true],
            bridge: coordinator
        )()
        let updTask = try XCTUnwrap(updResp["task"] as? [String: Any])
        XCTAssertEqual(updTask["missed_alert"] as? Bool, true)

        let showResp2 = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.show",
            args: ["id": taskID],
            bridge: coordinator
        )()
        let showText2 = ControlCLIFormatter.formatFeishu(showResp2, subcommand: "schedule.show")
        XCTAssertTrue(showText2.contains("Missed Alert: true"), showText2)
    }

    func testSlashCommandAndFormDraftMissedAlertSupport() throws {
        // `/schedule add` default & explicit flag
        let defaultParsed = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("--cron \"0 9 * * *\" \"Hello\"")
        )
        XCTAssertTrue(defaultParsed.missedAlert)

        let disabledParsed = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("--cron \"0 9 * * *\" --missed-alert false \"Hello\"")
        )
        XCTAssertFalse(disabledParsed.missedAlert)

        let inlineTrueParsed = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("--cron \"0 9 * * *\" --missed-alert=true \"Hello\"")
        )
        XCTAssertTrue(inlineTrueParsed.missedAlert)

        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("--cron \"0 9 * * *\" --missed-alert invalid \"Hello\"")
        ))

        // `/schedule update`
        let updFalse = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("task-1 --missed-alert false")
        )
        XCTAssertEqual(updFalse.patch.missedAlert, false)

        let updTrue = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("task-1 --missed-alert=true")
        )
        XCTAssertEqual(updTrue.patch.missedAlert, true)

        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle("task-1 --missed-alert nope")
        ))

        // `/schedule show` markdown displays Missed Alert in EN & ZH; usage includes --missed-alert.
        let sampleTask = FeishuScheduledTask(
            id: "abcd1234-0000-0000-0000-000000000000",
            name: "Digest",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run",
            missedAlert: false
        )
        Localization.shared.set(.english)
        let showEN = FeishuBridgeSlashHandlers.formatScheduleShowMarkdown(
            task: sampleTask,
            preferences: .standard,
            nextRunAt: nil,
            nextTitlePreview: nil,
            calendarStatus: nil,
            calendarCheck: nil
        )
        XCTAssertTrue(showEN.contains("Missed Alert: Disabled"), showEN)
        XCTAssertTrue(FeishuBridgeSlashHandlers.scheduleUsageMarkdown.contains("--missed-alert true|false"))

        Localization.shared.set(.simplifiedChinese)
        let showZH = FeishuBridgeSlashHandlers.formatScheduleShowMarkdown(
            task: sampleTask,
            preferences: .standard,
            nextRunAt: nil,
            nextTitlePreview: nil,
            calendarStatus: nil,
            calendarCheck: nil
        )
        XCTAssertTrue(showZH.contains("错过提醒: 已停用") || showZH.contains("错过提醒"), showZH)

        // Settings form draft: defaults true, works for both launchAgent and notifyOnly modes.
        var createDraft = FeishuScheduleFormDraft.newTask()
        XCTAssertTrue(createDraft.missedAlert)
        createDraft.prompt = "Check"
        createDraft.deliveryMode = .notifyOnly
        createDraft.missedAlert = false
        let createInput = try createDraft.buildCreateInput()
        XCTAssertFalse(createInput.missedAlert)

        var editDraft = FeishuScheduleFormDraft.editing(sampleTask)
        XCTAssertFalse(editDraft.missedAlert)
        XCTAssertEqual(try editDraft.buildUpdatePatch(against: sampleTask), FeishuScheduledTaskPatch())
        editDraft.deliveryMode = .notifyOnly
        editDraft.missedAlert = true
        let patch = try editDraft.buildUpdatePatch(against: sampleTask)
        XCTAssertEqual(patch.missedAlert, true)
        XCTAssertEqual(patch.deliveryMode, .notifyOnly)
    }
}
