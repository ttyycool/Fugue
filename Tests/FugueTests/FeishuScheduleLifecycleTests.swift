import Foundation
import FugueCodingAgents
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleLifecycleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-lifecycle-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0, _ second: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    @MainActor
    private func runNow(_ engine: FeishuScheduleEngine, _ idOrName: String) async throws -> FeishuScheduleRunRecord {
        let record = await engine.runTaskNow(idOrName: idOrName)
        return try XCTUnwrap(record)
    }

    @MainActor
    private func runNow(_ coordinator: FeishuBridgeCoordinator, _ idOrName: String) async throws -> FeishuScheduleRunRecord {
        let record = await coordinator.runScheduledTaskNow(idOrName: idOrName)
        return try XCTUnwrap(record)
    }

    // MARK: - 1. Ledger Counting Rules & Monotonic {{run}} Numbering

    @MainActor
    func testLedgerCountingRulesAcrossAllOutcomes() async throws {
        var currentTime = shanghaiDate(2026, 5, 5, 9, 0) // Rest day (Labor Day) in CN 2026
        var nextDispatchResult = FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "sent")
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            nextDispatchResult
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }

        let task = try engine.addTask(
            name: "Ledger Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Run ledger check",
            deliveryMode: .notifyOnly
        )

        // 1) Launch/notify failure -> failed+1, consecutiveFailures+1, dispatched unchanged, runNumber nil.
        nextDispatchResult = FeishuScheduleEngine.DispatchResult(outcome: .failed, detail: "network down")
        let fail1 = try await runNow(engine, task.id)
        XCTAssertEqual(fail1.outcome, .failed)
        XCTAssertNil(fail1.runNumber)
        XCTAssertEqual(fail1.completedAt, currentTime)
        var t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.stats.dispatched, 0)
        XCTAssertEqual(t.stats.completed, 0)
        XCTAssertEqual(t.stats.failed, 1)
        XCTAssertEqual(t.stats.consecutiveFailures, 1)
        XCTAssertEqual(engine.nextDispatchedRunNumber(for: task.id), 1)

        // 2) Calendar skip (non-target day) -> skipped+1, consecutiveFailures UNCHANGED.
        var forcedTasks = engine.store.tasks
        forcedTasks[0].nextRunAt = shanghaiDate(2026, 5, 5, 9, 0) // Labor Day rest day
        engine.store.replaceTasks(forcedTasks)
        await engine.tick()
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.stats.skipped, 1)
        XCTAssertEqual(t.stats.consecutiveFailures, 1)
        XCTAssertEqual(engine.runs.first?.outcome, .skippedCalendar)
        XCTAssertEqual(engine.runs.first?.scheduledFor, shanghaiDate(2026, 5, 5, 9, 0))
        XCTAssertNil(engine.runs.first?.completedAt)
        XCTAssertNil(engine.runs.first?.runNumber)

        // 3) Calendar error (out of coverage 2028) -> failed+1, consecutiveFailures+1.
        currentTime = shanghaiDate(2028, 1, 5, 9, 0)
        forcedTasks = engine.store.tasks
        forcedTasks[0].nextRunAt = currentTime
        engine.store.replaceTasks(forcedTasks)
        await engine.tick()
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.stats.failed, 2)
        XCTAssertEqual(t.stats.consecutiveFailures, 2)
        XCTAssertEqual(engine.runs.first?.outcome, .failed)
        XCTAssertEqual(engine.runs.first?.completedAt, currentTime)

        // 4) notifyOnly completion -> dispatched+1, completed+1, consecutiveFailures reset to 0, failureAlertSentAt cleared.
        forcedTasks = engine.store.tasks
        forcedTasks[0].stats.failureAlertSentAt = currentTime
        engine.store.replaceTasks(forcedTasks)

        nextDispatchResult = FeishuScheduleEngine.DispatchResult(outcome: .completed, messageID: "om_ok_1", detail: "sent")
        let okRun = try await runNow(engine, task.id)
        XCTAssertEqual(okRun.outcome, .completed)
        XCTAssertEqual(okRun.runNumber, 1)
        XCTAssertEqual(okRun.completedAt, currentTime)
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.stats.dispatched, 1)
        XCTAssertEqual(t.stats.completed, 1)
        XCTAssertEqual(t.stats.failed, 2)
        XCTAssertEqual(t.stats.skipped, 1)
        XCTAssertEqual(t.stats.consecutiveFailures, 0)
        XCTAssertNil(t.stats.failureAlertSentAt)
        XCTAssertEqual(engine.nextDispatchedRunNumber(for: task.id), 2)
    }

    @MainActor
    func testRunNumberUsesStatsDispatchedMonotonicallyBeyond200RunCapAndInShowPreview() async throws {
        let mock = MockFeishuMessaging()
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_runnum"
        prefs.appSecret = "sec_runnum"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        prefs.receiveIDType = .openID
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.setPreferences(prefs)
        let fixedNow = shanghaiDate(2026, 12, 1, 8, 0)
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.now = { fixedNow }

        let task = try coordinator.addScheduledTask(
            name: "High Volume",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Ping",
            target: .direct,
            deliveryMode: .notifyOnly,
            titleTemplate: "📌 {{name}} #{{run}}"
        )

        // Run 205 times -> store.runs caps at 200, yet stats.dispatched reaches 205 and {{run}} never regresses!
        for expectedRun in 1...205 {
            let run = try await runNow(coordinator, task.id)
            XCTAssertEqual(run.outcome, .completed)
            XCTAssertEqual(run.runNumber, expectedRun)
        }
        XCTAssertEqual(coordinator.scheduleEngine.runs.count, FeishuScheduleStore.maxPersistedRuns)
        let after205 = try XCTUnwrap(coordinator.findScheduledTask(matching: task.id))
        XCTAssertEqual(after205.stats.dispatched, 205)
        XCTAssertEqual(after205.stats.completed, 205)
        XCTAssertEqual(coordinator.scheduleEngine.nextDispatchedRunNumber(for: task.id), 206)

        // Verify schedule.show preview uses stats.dispatched + 1 (= 206).
        let showHandler = try LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.show",
            args: ["id": task.id],
            bridge: coordinator
        )
        let showPayload = try await showHandler()
        XCTAssertEqual(showPayload["next_title_preview"] as? String, "📌 High Volume #206")

        // A failed attempt must NOT advance dispatched or the next {{run}} preview.
        mock.failSend(.post, times: 1)
        let failedRun = try await runNow(coordinator, task.id)
        XCTAssertEqual(failedRun.outcome, .failed)
        XCTAssertNil(failedRun.runNumber)
        XCTAssertEqual(coordinator.scheduleEngine.nextDispatchedRunNumber(for: task.id), 206)

        // Next successful run uses #206 on its card title and advances dispatched to 206.
        let run206 = try await runNow(coordinator, task.id)
        XCTAssertEqual(run206.outcome, .completed)
        XCTAssertEqual(run206.runNumber, 206)
        let card206 = try XCTUnwrap(mock.postedCards.last)
        XCTAssertTrue(String(decoding: card206.data, as: UTF8.self).contains("📌 High Volume #206"))
    }

    // MARK: - 2. LaunchAgent Completion / Failure / Timeout / Blocked / Startup Recovery

    @MainActor
    func testLaunchAgentProbeTransitionsCompletedFailedExitedUnavailableAndTimeout() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        var probeByPane: [UUID: FeishuSchedulePaneActivityProbeResult] = [:]
        var nextPaneID = UUID()

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(
                outcome: .dispatched,
                messageID: "om_root_\(nextPaneID.uuidString.prefix(4))",
                paneID: nextPaneID,
                detail: "Started agent"
            )
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.paneActivityProbe = { paneID in
            probeByPane[paneID] ?? .unavailable(reason: "Pane missing")
        }
        engine.maxRunHoursProvider = { 4.0 }

        let task = try engine.addTask(
            name: "Agent Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Do work",
            deliveryMode: .launchAgent
        )

        // A) idle & done BEFORE working -> must stay dispatched; working -> done -> completed (same run record updated).
        let paneA = UUID()
        nextPaneID = paneA
        probeByPane[paneA] = .activity(.idle)
        let runA = try await runNow(engine, task.id)
        XCTAssertEqual(runA.outcome, .dispatched)
        XCTAssertEqual(runA.runNumber, 1)
        XCTAssertNil(runA.completedAt)
        XCTAssertEqual(engine.activeRuns.count, 1)

        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.activeRuns.count, 1, "Initial idle before working must not complete the run")
        XCTAssertEqual(engine.runs.first(where: { $0.id == runA.id })?.outcome, .dispatched)

        probeByPane[paneA] = .activity(.done)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.activeRuns.count, 1, "done before working must not complete the run")

        probeByPane[paneA] = .activity(.working)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.activeRuns.first?.hasObservedWorking, true)

        probeByPane[paneA] = .activity(.done)
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertTrue(engine.activeRuns.isEmpty)
        let settledA = try XCTUnwrap(engine.runs.first(where: { $0.id == runA.id }))
        XCTAssertEqual(settledA.outcome, .completed)
        XCTAssertEqual(settledA.completedAt, currentTime)
        XCTAssertEqual(settledA.runNumber, 1)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.dispatched, 1)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.completed, 1)

        // B) working -> idle -> completed.
        let paneB = UUID()
        nextPaneID = paneB
        probeByPane[paneB] = .activity(.working)
        let runB = try await runNow(engine, task.id)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        probeByPane[paneB] = .activity(.idle)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.runs.first(where: { $0.id == runB.id })?.outcome, .completed)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.completed, 2)

        // C) error -> failed.
        let paneC = UUID()
        nextPaneID = paneC
        probeByPane[paneC] = .activity(.error)
        let runC = try await runNow(engine, task.id)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.runs.first(where: { $0.id == runC.id })?.outcome, .failed)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.failed, 1)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.consecutiveFailures, 1)

        // D) exited -> failed.
        let paneD = UUID()
        nextPaneID = paneD
        probeByPane[paneD] = .activity(.exited)
        let runD = try await runNow(engine, task.id)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        XCTAssertEqual(engine.runs.first(where: { $0.id == runD.id })?.outcome, .failed)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.failed, 2)

        // E) pane closed / unavailable -> failed with detail.
        let paneE = UUID()
        nextPaneID = paneE
        probeByPane[paneE] = .unavailable(reason: "Pane closed by user")
        let runE = try await runNow(engine, task.id)
        currentTime = currentTime.addingTimeInterval(30)
        await engine.tick()
        let settledE = try XCTUnwrap(engine.runs.first(where: { $0.id == runE.id }))
        XCTAssertEqual(settledE.outcome, .failed)
        XCTAssertEqual(settledE.detail, "Pane closed by user")
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.failed, 3)

        // F) timeout after scheduleMaxRunHours (4h) -> timedOut.
        let paneF = UUID()
        nextPaneID = paneF
        probeByPane[paneF] = .activity(.working)
        let runF = try await runNow(engine, task.id)
        currentTime = currentTime.addingTimeInterval(3 * 3600 + 59 * 60)
        await engine.tick()
        XCTAssertEqual(engine.activeRuns.count, 1, "Should still be active just under 4 hours")

        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertTrue(engine.activeRuns.isEmpty)
        let settledF = try XCTUnwrap(engine.runs.first(where: { $0.id == runF.id }))
        XCTAssertEqual(settledF.outcome, .timedOut)
        XCTAssertEqual(settledF.completedAt, currentTime)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.failed, 4)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.consecutiveFailures, 4)
    }

    @MainActor
    func testBlockedReminderSentAtMostOnceAfter15ContinuousMinutes() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        let paneID = UUID()
        var currentState: FeishuAgentActivityState = .working
        var reminderEvents: [FeishuScheduleBlockedReminderContext] = []
        var allowReminderSend = false

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, paneID: paneID, detail: "Started")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.paneActivityProbe = { _ in .activity(currentState) }
        engine.blockedReminderSender = { ctx in
            reminderEvents.append(ctx)
            return allowReminderSend
        }

        let task = try engine.addTask(
            name: "Interactive Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Need approval",
            deliveryMode: .launchAgent
        )
        let run = try await runNow(engine, task.id)

        // Enter blocked for 10 min, then working -> continuous timer MUST reset.
        currentState = .blocked
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        currentTime = currentTime.addingTimeInterval(10 * 60)
        await engine.tick()
        XCTAssertTrue(reminderEvents.isEmpty)

        currentState = .working
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertNil(engine.activeRuns.first?.blockedSince)

        // Enter blocked again: 14 min -> still no reminder.
        currentState = .blocked
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        currentTime = currentTime.addingTimeInterval(14 * 60)
        await engine.tick()
        XCTAssertTrue(reminderEvents.isEmpty)

        // 15 min reached: first send attempt fails -> blockedReminderSent stays false so next tick retries.
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertEqual(reminderEvents.count, 1)
        XCTAssertEqual(engine.activeRuns.first?.blockedReminderSent, false)
        XCTAssertEqual(engine.activeRuns.count, 1, "Blocked reminder must keep run waiting")

        // Next tick retries and succeeds -> blockedReminderSent flips to true.
        allowReminderSend = true
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertEqual(reminderEvents.count, 2)
        XCTAssertEqual(engine.activeRuns.first?.blockedReminderSent, true)

        // Staying blocked or re-entering blocked for another 20 min MUST NOT send again for this run.
        currentTime = currentTime.addingTimeInterval(20 * 60)
        await engine.tick()
        currentState = .working
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        currentState = .blocked
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        currentTime = currentTime.addingTimeInterval(20 * 60)
        await engine.tick()
        XCTAssertEqual(reminderEvents.count, 2, "Blocked reminder must be sent at most once per run")

        // Eventually completes cleanly.
        currentState = .done
        currentTime = currentTime.addingTimeInterval(60)
        await engine.tick()
        XCTAssertTrue(engine.activeRuns.isEmpty)
        XCTAssertEqual(engine.runs.first(where: { $0.id == run.id })?.outcome, .completed)
    }

    @MainActor
    func testStartupReconciliationMarksMissingActiveRunsInterruptedAndKeepsRestoredBindings() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        let missingPane = UUID()
        let restoredPane = UUID()

        let store1 = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        var paneToReturn = missingPane
        let engine1 = FeishuScheduleEngine(store: store1) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, paneID: paneToReturn, detail: "Started")
        }
        engine1.calendarFileURL = nil
        engine1.now = { currentTime }

        let taskInterrupted = try engine1.addTask(
            name: "Interrupted Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Work 1",
            deliveryMode: .launchAgent
        )
        let taskRestored = try engine1.addTask(
            name: "Restored Job",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Work 2",
            deliveryMode: .launchAgent
        )

        // Seed 2 prior consecutive failures on taskInterrupted so startup interruption hits threshold 3!
        var seeded = store1.tasks
        if let idx = seeded.firstIndex(where: { $0.id == taskInterrupted.id }) {
            seeded[idx].stats.failed = 2
            seeded[idx].stats.consecutiveFailures = 2
            store1.replaceTasks(seeded)
        }

        paneToReturn = missingPane
        let runInterrupted = try await runNow(engine1, taskInterrupted.id)
        paneToReturn = restoredPane
        let runRestored = try await runNow(engine1, taskRestored.id)
        XCTAssertEqual(engine1.activeRuns.count, 2)

        // Simulate app restart with fresh store & engine loading persisted active runs from disk.
        currentTime = shanghaiDate(2026, 12, 1, 9, 20)
        let store2 = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store2.activeRuns.count, 2, "Persisted active runs must survive restart")

        var restoredState: FeishuAgentActivityState = .working
        var alerts: [FeishuScheduleFailureAlertContext] = []
        let engine2 = FeishuScheduleEngine(store: store2) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, detail: "unused")
        }
        engine2.calendarFileURL = nil
        engine2.now = { currentTime }
        engine2.paneActivityProbe = { paneID in
            if paneID == restoredPane {
                return .activity(restoredState)
            }
            return .unavailable(reason: "Pane gone after restart")
        }
        engine2.failureAlertSender = { ctx in
            alerts.append(ctx)
            return true
        }

        await engine2.reconcileOnStartup()

        // Missing pane -> interrupted (counts as failure + triggers alert at streak 3).
        let updatedInterruptedRun = try XCTUnwrap(engine2.runs.first(where: { $0.id == runInterrupted.id }))
        XCTAssertEqual(updatedInterruptedRun.outcome, .interrupted)
        XCTAssertEqual(updatedInterruptedRun.completedAt, currentTime)
        let t1 = try XCTUnwrap(engine2.findTask(matching: taskInterrupted.id))
        XCTAssertEqual(t1.stats.failed, 3)
        XCTAssertEqual(t1.stats.consecutiveFailures, 3)
        XCTAssertEqual(t1.stats.failureAlertSentAt, currentTime)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.task.id, taskInterrupted.id)

        // Restored pane -> remains tracked in activeRuns and later completes cleanly.
        XCTAssertEqual(engine2.activeRuns.map(\.runID), [runRestored.id])
        XCTAssertEqual(engine2.activeRuns.first?.hasObservedWorking, true)

        restoredState = .done
        currentTime = shanghaiDate(2026, 12, 1, 9, 25)
        await engine2.tick()
        XCTAssertTrue(engine2.activeRuns.isEmpty)
        XCTAssertEqual(engine2.runs.first(where: { $0.id == runRestored.id })?.outcome, .completed)
        XCTAssertEqual(engine2.findTask(matching: taskRestored.id)?.stats.completed, 1)
    }

    // MARK: - 4. Grace Window & Missed Executions (Tick + Startup + One-Shot)

    func testDynamicCatchUpGraceWindowCalculation() {
        let base = shanghaiDate(2026, 12, 1, 9, 0)

        // Interval triggers: half of period, clamped to [120s, 7200s].
        XCTAssertEqual(FeishuScheduleTrigger.interval(minutes: 1).catchUpGraceWindow(from: base), 120)
        XCTAssertEqual(FeishuScheduleTrigger.interval(minutes: 4).catchUpGraceWindow(from: base), 120)
        XCTAssertEqual(FeishuScheduleTrigger.interval(minutes: 30).catchUpGraceWindow(from: base), 900)
        XCTAssertEqual(FeishuScheduleTrigger.interval(minutes: 360).catchUpGraceWindow(from: base), 7200)

        // Cron triggers: half of interval between scheduledAt and next trigger, clamped to [120s, 7200s].
        XCTAssertEqual(
            FeishuScheduleTrigger.cron(expression: "*/2 * * * *", timeZoneID: "Asia/Shanghai").catchUpGraceWindow(from: base),
            120
        )
        XCTAssertEqual(
            FeishuScheduleTrigger.cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai").catchUpGraceWindow(from: base),
            300
        )
        XCTAssertEqual(
            FeishuScheduleTrigger.cron(expression: "0 * * * *", timeZoneID: "Asia/Shanghai").catchUpGraceWindow(from: base),
            1800
        )
        XCTAssertEqual(
            FeishuScheduleTrigger.cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai").catchUpGraceWindow(from: base),
            7200
        )

        // One-shot trigger: nil (unlimited grace; always executes no matter how late).
        XCTAssertNil(FeishuScheduleTrigger.once(at: base).catchUpGraceWindow(from: base))
    }

    @MainActor
    func testMissedExecutionInTickOnStartupAndOneShotNeverMisses() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 8, 50)
        var dispatchedIDs: [String] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { task, _, _ in
            dispatchedIDs.append(task.id)
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }

        // Task 1: every 10 min cron (grace = 300s = 5 min). Next = 09:00.
        let cron10 = try engine.addTask(
            name: "Every 10m",
            trigger: .cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Tick",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(cron10.nextRunAt, shanghaiDate(2026, 12, 1, 9, 0))

        // Task 2: daily 09:00 cron (grace = 2h). Next = 09:00.
        let daily = try engine.addTask(
            name: "Daily 9am",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Daily",
            deliveryMode: .notifyOnly
        )

        // Task 3: one-shot at 09:00.
        let oneShot = try engine.addTask(
            name: "OneShot",
            trigger: .once(at: shanghaiDate(2026, 12, 1, 9, 0)),
            prompt: "Do once",
            deliveryMode: .notifyOnly
        )

        // Case A: At 09:04 (lag = 4m <= 5m grace for cron10), cron10 fires normally; daily & oneShot also fire.
        currentTime = shanghaiDate(2026, 12, 1, 9, 4)
        await engine.tick()
        XCTAssertEqual(Set(dispatchedIDs), Set([cron10.id, daily.id, oneShot.id]))
        XCTAssertEqual(engine.findTask(matching: cron10.id)?.nextRunAt, shanghaiDate(2026, 12, 1, 9, 10))
        XCTAssertEqual(engine.findTask(matching: daily.id)?.nextRunAt, shanghaiDate(2026, 12, 2, 9, 0))
        XCTAssertEqual(engine.findTask(matching: oneShot.id)?.state, .completed)

        // Case B: Sleep for 3 hours until 12:05 -> cron10 missed 09:10 (lag = 2h55m > 5m grace).
        // Must fast-forward to 12:10 and record ONLY ONE missed run (scheduledFor = 09:10), without dispatching.
        dispatchedIDs.removeAll()
        currentTime = shanghaiDate(2026, 12, 1, 12, 5)
        await engine.tick()
        XCTAssertTrue(dispatchedIDs.isEmpty)
        let cronAfterSleep = try XCTUnwrap(engine.findTask(matching: cron10.id))
        XCTAssertEqual(cronAfterSleep.nextRunAt, shanghaiDate(2026, 12, 1, 12, 10))
        XCTAssertEqual(cronAfterSleep.stats.missed, 1)
        XCTAssertEqual(cronAfterSleep.stats.lastMissedAt, shanghaiDate(2026, 12, 1, 9, 10))
        XCTAssertEqual(cronAfterSleep.stats.consecutiveFailures, 0)
        let missedRec = try XCTUnwrap(engine.runs.first { $0.taskID == cron10.id && $0.outcome == .missed })
        XCTAssertEqual(missedRec.scheduledFor, shanghaiDate(2026, 12, 1, 9, 10))
        XCTAssertNil(missedRec.runNumber)

        // Case C: App restart 3 days later (Dec 4 15:00) with a second overdue one-shot task & overdue daily task.
        let lateOneShot = try engine.addTask(
            name: "Late OneShot",
            trigger: .once(at: shanghaiDate(2026, 12, 1, 13, 0)),
            prompt: "Never skip me",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(lateOneShot.nextRunAt, shanghaiDate(2026, 12, 1, 13, 0))

        // Reload on Dec 4 15:00 and run startup reconciliation.
        currentTime = shanghaiDate(2026, 12, 4, 15, 0)
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        var restartedDispatches: [String] = []
        let restartedEngine = FeishuScheduleEngine(store: reloadedStore) { task, _, _ in
            restartedDispatches.append(task.id)
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        restartedEngine.calendarFileURL = nil
        restartedEngine.now = { currentTime }

        await restartedEngine.reconcileOnStartup()

        // Daily task (nextRunAt Dec 2 09:00) -> missed ONCE (not 3 times!) and fast-forwarded to Dec 5 09:00.
        let dailyAfterStartup = try XCTUnwrap(restartedEngine.findTask(matching: daily.id))
        XCTAssertEqual(dailyAfterStartup.stats.missed, 1)
        XCTAssertEqual(dailyAfterStartup.stats.lastMissedAt, shanghaiDate(2026, 12, 2, 9, 0))
        XCTAssertEqual(dailyAfterStartup.nextRunAt, shanghaiDate(2026, 12, 5, 9, 0))
        let dailyMissedRun = try XCTUnwrap(restartedEngine.runs.first { $0.taskID == daily.id && $0.outcome == .missed })
        XCTAssertEqual(dailyMissedRun.scheduledFor, shanghaiDate(2026, 12, 2, 9, 0))

        // cron10 (nextRunAt Dec 1 12:10) -> missed +1 (total 2) and fast-forwarded to Dec 4 15:10.
        let cronAfterStartup = try XCTUnwrap(restartedEngine.findTask(matching: cron10.id))
        XCTAssertEqual(cronAfterStartup.stats.missed, 2)
        XCTAssertEqual(cronAfterStartup.nextRunAt, shanghaiDate(2026, 12, 4, 15, 10))

        // Late one-shot (3 days late!) MUST NOT be marked missed; next tick MUST execute it!
        let oneShotAfterStartup = try XCTUnwrap(restartedEngine.findTask(matching: lateOneShot.id))
        XCTAssertEqual(oneShotAfterStartup.state, .active)
        XCTAssertEqual(oneShotAfterStartup.stats.missed, 0)
        XCTAssertEqual(oneShotAfterStartup.nextRunAt, shanghaiDate(2026, 12, 1, 13, 0))

        await restartedEngine.tick()
        XCTAssertEqual(restartedDispatches, [lateOneShot.id])
        XCTAssertEqual(restartedEngine.findTask(matching: lateOneShot.id)?.state, .completed)
    }

    // MARK: - 5. Overlap Detection (`skippedOverlap`)

    @MainActor
    func testOverlapSkipsWithoutDispatchingUntilPreviousRunFinishes() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 8, 55)
        var dispatchCount = 0
        let pane1 = UUID()
        let pane2 = UUID()
        var stateByPane: [UUID: FeishuAgentActivityState] = [pane1: .working, pane2: .working]

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            dispatchCount += 1
            let assigned = dispatchCount == 1 ? pane1 : pane2
            return FeishuScheduleEngine.DispatchResult(outcome: .dispatched, paneID: assigned, detail: "Started #\(dispatchCount)")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.paneActivityProbe = { paneID in
            if let state = stateByPane[paneID] {
                return .activity(state)
            }
            return .unavailable(reason: "missing")
        }

        let task = try engine.addTask(
            name: "Overlap Job",
            trigger: .cron(expression: "*/10 * * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run every 10m",
            deliveryMode: .launchAgent
        )
        // Seed a consecutive failure to verify overlap skip does NOT alter consecutiveFailures.
        var seeded = store.tasks
        seeded[0].stats.consecutiveFailures = 2
        store.replaceTasks(seeded)

        // 09:00 -> Run #1 dispatches.
        currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(engine.activeRuns.count, 1)
        XCTAssertEqual(engine.findTask(matching: task.id)?.nextRunAt, shanghaiDate(2026, 12, 1, 9, 10))

        // 09:05 -> observe working so Run #1 can later complete.
        currentTime = shanghaiDate(2026, 12, 1, 9, 5)
        await engine.tick()
        XCTAssertEqual(engine.activeRuns.first?.hasObservedWorking, true)

        // 09:10 -> still working -> MUST record skippedOverlap, NOT dispatch, advance nextRunAt to 09:20, keep consecutiveFailures = 2.
        currentTime = shanghaiDate(2026, 12, 1, 9, 10)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 1, "Overlap must not launch a new agent/tab")
        let overlapRun = try XCTUnwrap(engine.runs.first)
        XCTAssertEqual(overlapRun.outcome, .skippedOverlap)
        XCTAssertEqual(overlapRun.scheduledFor, shanghaiDate(2026, 12, 1, 9, 10))
        let midTask = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(midTask.stats.skipped, 1)
        XCTAssertEqual(midTask.stats.consecutiveFailures, 2)
        XCTAssertEqual(midTask.nextRunAt, shanghaiDate(2026, 12, 1, 9, 20))

        // Manual run while active also skips with skippedOverlap.
        let manualOverlap = try await runNow(engine, task.id)
        XCTAssertEqual(manualOverlap.outcome, .skippedOverlap)
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.skipped, 2)

        // 09:20 -> Run #1 finishes (.done) at the start of tick() -> Run #2 dispatches cleanly!
        stateByPane[pane1] = .done
        currentTime = shanghaiDate(2026, 12, 1, 9, 20)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 2)
        XCTAssertEqual(engine.activeRuns.count, 1)
        XCTAssertEqual(engine.activeRuns.first?.paneID, pane2)
        let afterRun2 = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(afterRun2.stats.dispatched, 2)
        XCTAssertEqual(afterRun2.stats.completed, 1)
        XCTAssertEqual(afterRun2.stats.consecutiveFailures, 0)
    }

    // MARK: - 6. Consecutive Failure Alerts (Send Once, Reset on Complete, Retry on Send Error, Owner DM Routing)

    @MainActor
    func testConsecutiveFailureAlertSendsOnceResetsOnCompletionAndRetriesOnSendFailure() async throws {
        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        var shouldSucceedRun = false
        var runCounter = 0
        var alertDeliveries: [FeishuScheduleFailureAlertContext] = []
        var alertSendSucceeds = false

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            runCounter += 1
            if shouldSucceedRun {
                return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok #\(runCounter)")
            }
            return FeishuScheduleEngine.DispatchResult(outcome: .failed, detail: "boom #\(runCounter)")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.failureAlertThresholdProvider = { 3 }
        engine.failureAlertSender = { ctx in
            alertDeliveries.append(ctx)
            return alertSendSucceeds
        }

        let task = try engine.addTask(
            name: "Flaky Sync",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Sync",
            deliveryMode: .notifyOnly
        )

        // Failures 1 & 2: below threshold -> no alert.
        _ = await engine.runTaskNow(idOrName: task.id)
        currentTime = currentTime.addingTimeInterval(60)
        _ = await engine.runTaskNow(idOrName: task.id)
        XCTAssertTrue(alertDeliveries.isEmpty)
        XCTAssertNil(engine.findTask(matching: task.id)?.stats.failureAlertSentAt)

        // Failure 3: reaches threshold 3, send FAILS -> failureAlertSentAt stays nil so next failure retries!
        currentTime = currentTime.addingTimeInterval(60)
        _ = await engine.runTaskNow(idOrName: task.id)
        XCTAssertEqual(alertDeliveries.count, 1)
        XCTAssertEqual(alertDeliveries[0].consecutiveFailures, 3)
        XCTAssertEqual(alertDeliveries[0].recentFailures.map(\.detail), ["boom #3", "boom #2", "boom #1"])
        XCTAssertNil(engine.findTask(matching: task.id)?.stats.failureAlertSentAt)

        // Failure 4: retries send and SUCCEEDS -> sets failureAlertSentAt!
        alertSendSucceeds = true
        currentTime = currentTime.addingTimeInterval(60)
        _ = await engine.runTaskNow(idOrName: task.id)
        XCTAssertEqual(alertDeliveries.count, 2)
        XCTAssertEqual(alertDeliveries[1].consecutiveFailures, 4)
        XCTAssertEqual(alertDeliveries[1].recentFailures.map(\.detail), ["boom #4", "boom #3", "boom #2"])
        XCTAssertEqual(engine.findTask(matching: task.id)?.stats.failureAlertSentAt, currentTime)

        // Failure 5: already sent in this streak -> MUST NOT send again!
        currentTime = currentTime.addingTimeInterval(60)
        _ = await engine.runTaskNow(idOrName: task.id)
        XCTAssertEqual(alertDeliveries.count, 2)

        // One successful completion -> resets consecutiveFailures and failureAlertSentAt.
        shouldSucceedRun = true
        currentTime = currentTime.addingTimeInterval(60)
        _ = await engine.runTaskNow(idOrName: task.id)
        let recovered = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(recovered.stats.consecutiveFailures, 0)
        XCTAssertNil(recovered.stats.failureAlertSentAt)

        // 3 more failures -> sends alert again!
        shouldSucceedRun = false
        for _ in 0..<3 {
            currentTime = currentTime.addingTimeInterval(60)
            _ = await engine.runTaskNow(idOrName: task.id)
        }
        XCTAssertEqual(alertDeliveries.count, 3)
        XCTAssertEqual(alertDeliveries[2].consecutiveFailures, 3)
        XCTAssertNotNil(engine.findTask(matching: task.id)?.stats.failureAlertSentAt)
    }

    @MainActor
    func testCoordinatorSendsFailureAlertAndBlockedReminderCardsToTaskTargetWithOwnerMention() async throws {
        let mock = MockFeishuMessaging()
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_alert"
        prefs.appSecret = "sec_alert"
        prefs.ownerOpenID = "ou_real_owner"
        prefs.targetID = "oc_general_group"
        prefs.receiveIDType = .chatID
        prefs.scheduleDefaultTarget = .group(chatID: "oc_sched_group")
        prefs.scheduleFailureAlertThreshold = 2

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.setPreferences(prefs)
        coordinator.scheduleEngine.calendarFileURL = nil

        let task = try coordinator.addScheduledTask(
            name: "Nightly Pipeline",
            trigger: .cron(expression: "0 2 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run pipeline",
            target: .group(chatID: "oc_sched_group"),
            deliveryMode: .notifyOnly
        )

        // Fail 2 notifyOnly posts (threshold = 2): posts 1 & 2 fail, post 3 is the failure alert card to the task's group!
        mock.failSend(.post, call: 1, times: 2)
        let r1 = try await runNow(coordinator, task.id)
        XCTAssertEqual(r1.outcome, .failed)
        XCTAssertTrue(mock.postedCards.isEmpty)

        let r2 = try await runNow(coordinator, task.id)
        XCTAssertEqual(r2.outcome, .failed)

        XCTAssertEqual(mock.postedCards.count, 1)
        let alertCard = try XCTUnwrap(mock.postedCards.first)
        XCTAssertEqual(alertCard.receiveID, "oc_sched_group", "Failure alert must route to task's target conversation")
        XCTAssertEqual(alertCard.receiveType, "chat_id")
        let alertText = String(decoding: alertCard.data, as: UTF8.self)
        XCTAssertTrue(alertText.contains("Nightly Pipeline"), alertText)
        XCTAssertTrue(alertText.contains("fugue feishu schedule runs \(task.shortID)"), alertText)
        XCTAssertTrue(alertText.contains("The message has been recalled."), alertText)
        XCTAssertTrue(alertText.contains("<at id=ou_real_owner></at>"), alertText)
        XCTAssertNotNil(coordinator.findScheduledTask(matching: task.id)?.stats.failureAlertSentAt)

        // Blocked reminder card also delivers to the task's target conversation with @ owner mention.
        let blockedRun = FeishuScheduleActiveRun(
            runID: "run_blocked_1",
            taskID: task.id,
            taskName: task.name,
            paneID: UUID(),
            startedAt: Date().addingTimeInterval(-1200)
        )
        let sentBlocked = await coordinator.sendScheduledBlockedReminderCard(FeishuScheduleBlockedReminderContext(
            task: task,
            activeRun: blockedRun,
            blockedDuration: 15 * 60
        ))
        XCTAssertTrue(sentBlocked)
        let blockedCard = try XCTUnwrap(mock.postedCards.last)
        XCTAssertEqual(blockedCard.receiveID, "oc_sched_group")
        XCTAssertEqual(blockedCard.receiveType, "chat_id")
        let blockedText = String(decoding: blockedCard.data, as: UTF8.self)
        XCTAssertTrue(blockedText.contains("Nightly Pipeline"), blockedText)
        XCTAssertTrue(blockedText.contains("15"), blockedText)
        XCTAssertTrue(blockedText.contains("<at id=ou_real_owner></at>"), blockedText)

        // Missing owner on a DM-targeted task returns false cleanly so engine retries later.
        let dmTask = try coordinator.addScheduledTask(
            name: "Direct Pipeline",
            trigger: .cron(expression: "0 3 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Run DM pipeline",
            target: .direct,
            deliveryMode: .notifyOnly
        )
        prefs.ownerOpenID = ""
        coordinator.setPreferences(prefs)
        let noOwnerResult = await coordinator.sendScheduledFailureAlertCard(FeishuScheduleFailureAlertContext(
            task: dmTask,
            consecutiveFailures: 2,
            threshold: 2,
            recentFailures: [r2, r1]
        ))
        XCTAssertFalse(noOwnerResult)
    }

    // MARK: - 7. Preferences (`scheduleMaxRunHours`), CLI Defaults & CLI Formatting

    @MainActor
    func testScheduleMaxRunHoursPreferencesAndCLIDefaultsAndFormatting() async throws {
        // Preferences default, round-trip, legacy compatibility, and invalid sanitization.
        XCTAssertEqual(FeishuBridgePreferences.standard.scheduleMaxRunHours, 4)

        var prefs = FeishuBridgePreferences.standard
        prefs.scheduleMaxRunHours = 2.5
        prefs.scheduleFailureAlertThreshold = 5
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: encoded)
        XCTAssertEqual(decoded.scheduleMaxRunHours, 2.5)
        XCTAssertEqual(decoded.scheduleFailureAlertThreshold, 5)

        var legacyDict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyDict.removeValue(forKey: "scheduleMaxRunHours")
        let legacyDecoded = try JSONDecoder().decode(
            FeishuBridgePreferences.self,
            from: JSONSerialization.data(withJSONObject: legacyDict)
        )
        XCTAssertEqual(legacyDecoded.scheduleMaxRunHours, 4)

        legacyDict["scheduleMaxRunHours"] = -1
        legacyDict["scheduleFailureAlertThreshold"] = 0
        let sanitized = try JSONDecoder().decode(
            FeishuBridgePreferences.self,
            from: JSONSerialization.data(withJSONObject: legacyDict)
        )
        XCTAssertEqual(sanitized.scheduleMaxRunHours, 4)
        XCTAssertEqual(sanitized.scheduleFailureAlertThreshold, 3)

        // CLI parser for schedule defaults --max-run-hours & --failure-alert-threshold.
        let parsed = try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--max-run-hours", "2.5", "--failure-alert-threshold", "5", "--json"],
            environment: [:]
        )
        XCTAssertEqual(parsed.request.action, "schedule.defaults")
        XCTAssertEqual(parsed.request.args?["max_run_hours"], .number(2.5))
        XCTAssertEqual(parsed.request.args?["failure_alert_threshold"], .number(5))

        // Invalid values and misplaced flags must be rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--max-run-hours", "0"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--max-run-hours", "-3"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--failure-alert-threshold", "0"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--failure-alert-threshold", "1.5"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt", "hi", "--max-run-hours", "2"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "Task", "--failure-alert-threshold", "4"],
            environment: [:]
        ))

        // LocalControl round-trip & CLI Formatter output for defaults, ls, show, and runs.
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil

        let defaultsHandler = try LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.defaults",
            args: ["max_run_hours": 2.5, "failure_alert_threshold": 5],
            bridge: coordinator
        )
        let defaultsResp = try await defaultsHandler()
        let defaultsObj = try XCTUnwrap(defaultsResp["defaults"] as? [String: Any])
        XCTAssertEqual((defaultsObj["max_run_hours"] as? NSNumber)?.doubleValue, 2.5)
        XCTAssertEqual((defaultsObj["failure_alert_threshold"] as? NSNumber)?.intValue, 5)
        let defaultsText = ControlCLIFormatter.formatFeishu(defaultsResp, subcommand: "schedule.defaults")
        XCTAssertTrue(defaultsText.contains("Max Run Hours: 2.5"), defaultsText)
        XCTAssertTrue(defaultsText.contains("Failure Alert Threshold: 5"), defaultsText)

        // Populate a task with rich stats and multiple new run outcomes, then verify ls / show / runs formatting & JSON.
        let sampleTime = shanghaiDate(2026, 12, 1, 9, 0)
        var task = try coordinator.addScheduledTask(
            name: "Monitor",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Monitor health",
            deliveryMode: .launchAgent
        )
        task.stats = FeishuScheduleStats(
            dispatched: 4,
            completed: 2,
            skipped: 1,
            failed: 2,
            missed: 1,
            consecutiveFailures: 2,
            lastMissedAt: sampleTime,
            failureAlertSentAt: sampleTime.addingTimeInterval(600)
        )
        task.lastRunAt = sampleTime.addingTimeInterval(300)
        task.lastRunOutcome = .timedOut
        task.lastRunSummary = "Timed out"
        coordinator.scheduleEngine.store.replaceTasks([task])

        coordinator.scheduleEngine.store.appendRun(FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: sampleTime,
            finishedAt: sampleTime.addingTimeInterval(60),
            scheduledFor: sampleTime,
            completedAt: sampleTime.addingTimeInterval(60),
            runNumber: 3,
            triggerKind: .scheduled,
            outcome: .timedOut,
            detail: "Timed out after 4 hours"
        ))
        coordinator.scheduleEngine.store.appendRun(FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: sampleTime.addingTimeInterval(120),
            finishedAt: sampleTime.addingTimeInterval(120),
            scheduledFor: sampleTime.addingTimeInterval(120),
            triggerKind: .scheduled,
            outcome: .skippedOverlap,
            detail: "Still running"
        ))
        coordinator.scheduleEngine.store.appendRun(FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: sampleTime.addingTimeInterval(180),
            finishedAt: sampleTime.addingTimeInterval(180),
            scheduledFor: sampleTime.addingTimeInterval(60),
            triggerKind: .scheduled,
            outcome: .missed,
            detail: "Missed fire window"
        ))

        let listResp = try await LocalControlRouter.dispatchFeishuControl(subcommand: "schedule.list", args: [:], bridge: coordinator)()
        let listText = ControlCLIFormatter.formatFeishu(listResp, subcommand: "schedule.list")
        XCTAssertTrue(listText.contains("last:timed_out"), listText)
        XCTAssertTrue(listText.contains("dispatched=4,completed=2,failed=2,skipped=1,missed=1,consecutive_failures=2"), listText)

        let showResp = try await LocalControlRouter.dispatchFeishuControl(subcommand: "schedule.show", args: ["id": task.id], bridge: coordinator)()
        let showText = ControlCLIFormatter.formatFeishu(showResp, subcommand: "schedule.show")
        XCTAssertTrue(showText.contains("Stats: dispatched=4 completed=2 failed=2 skipped=1 missed=1 consecutive_failures=2"), showText)
        XCTAssertTrue(showText.contains("Last Missed:"), showText)
        XCTAssertTrue(showText.contains("Failure Alert Sent:"), showText)
        let showTaskJSON = try XCTUnwrap(showResp["task"] as? [String: Any])
        let showStatsJSON = try XCTUnwrap(showTaskJSON["stats"] as? [String: Any])
        XCTAssertEqual((showStatsJSON["dispatched"] as? NSNumber)?.intValue, 4)
        XCTAssertEqual((showStatsJSON["missed"] as? NSNumber)?.intValue, 1)

        let runsResp = try await LocalControlRouter.dispatchFeishuControl(subcommand: "schedule.runs", args: ["id": task.id], bridge: coordinator)()
        let runsText = ControlCLIFormatter.formatFeishu(runsResp, subcommand: "schedule.runs")
        XCTAssertTrue(runsText.contains("[timed_out]"), runsText)
        XCTAssertTrue(runsText.contains("#3"), runsText)
        XCTAssertTrue(runsText.contains("completed:"), runsText)
        XCTAssertTrue(runsText.contains("[skipped_overlap]"), runsText)
        XCTAssertTrue(runsText.contains("[missed]"), runsText)
        XCTAssertTrue(runsText.contains("scheduled:"), runsText)
    }

    // MARK: - 8. Backward Compatibility & Unknown Outcome Fault Tolerance

    @MainActor
    func testLegacyRunsJSONAndUnknownFutureOutcomeDecodeWithoutFailingFile() throws {
        // Legacy feishu-schedules.json without `stats` and with an unknown future `lastRunOutcome`.
        let legacyTasksJSON = """
        [
          {
            "id": "legacy-task-1",
            "name": "Legacy Task",
            "prompt": "Check",
            "trigger": { "interval": { "minutes": 30 } },
            "lastRunOutcome": "some_future_outcome_v9"
          }
        ]
        """
        try legacyTasksJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedules.json"),
            atomically: true,
            encoding: .utf8
        )

        // Legacy feishu-schedule-runs.json without scheduledFor/completedAt/runNumber,
        // plus one record with an unknown future outcome and one with new P3a fields.
        let legacyRunsJSON = """
        [
          {
            "detail": "Old dispatched run",
            "finishedAt": "2026-11-01T01:05:00Z",
            "id": "run-legacy-1",
            "outcome": "dispatched",
            "startedAt": "2026-11-01T01:00:00Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "scheduled"
          },
          {
            "detail": "From newer Fugue version",
            "finishedAt": "2026-11-02T01:05:00Z",
            "id": "run-future-2",
            "outcome": "cancelled_by_future_version",
            "startedAt": "2026-11-02T01:00:00Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "manual"
          },
          {
            "completedAt": "2026-11-03T01:10:00Z",
            "detail": "Completed run",
            "finishedAt": "2026-11-03T01:10:00Z",
            "id": "run-new-3",
            "outcome": "completed",
            "runNumber": 7,
            "scheduledFor": "2026-11-03T01:00:00Z",
            "startedAt": "2026-11-03T01:00:05Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "scheduled"
          }
        ]
        """
        try legacyRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        let loadedTask = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(loadedTask.stats, .empty)
        XCTAssertEqual(loadedTask.lastRunOutcome, .failed, "Unknown future lastRunOutcome falls back safely to .failed")

        XCTAssertEqual(store.runs.count, 3, "Unknown outcome must not fail decoding of the entire runs file")
        XCTAssertEqual(store.runs[0].id, "run-legacy-1")
        XCTAssertEqual(store.runs[0].outcome, .dispatched)
        XCTAssertNil(store.runs[0].scheduledFor)
        XCTAssertNil(store.runs[0].completedAt)
        XCTAssertNil(store.runs[0].runNumber)

        XCTAssertEqual(store.runs[1].id, "run-future-2")
        XCTAssertEqual(store.runs[1].outcome, .failed, "Unknown future run outcome must degrade to .failed")

        XCTAssertEqual(store.runs[2].id, "run-new-3")
        XCTAssertEqual(store.runs[2].outcome, .completed)
        XCTAssertEqual(store.runs[2].runNumber, 7)
        XCTAssertNotNil(store.runs[2].scheduledFor)
        XCTAssertNotNil(store.runs[2].completedAt)

        XCTAssertTrue(store.activeRuns.isEmpty, "Missing active-runs file loads cleanly as empty")
    }

    @MainActor
    func testCoordinatorProbeScheduledRunPaneAndTopicStoreWorkingObservation() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let livePane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        let restoredPane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        let oldPaneID = UUID()
        restoredPane.restoredFromPaneID = oldPaneID

        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil

        // Unbound live pane -> unavailable.
        if case .unavailable = coordinator.probeScheduledRunPane(livePane.id) {
            // expected
        } else {
            XCTFail("Expected unbound pane to be unavailable")
        }

        // Bind livePane in working state WITHOUT observing an agent -> probe reports .awaitingAgent
        // so shell-only output / launch placeholder never falsely marks a run working or completed.
        var liveBinding = FeishuTopicBinding(
            paneID: livePane.id,
            blockID: "block:\(livePane.id.uuidString.lowercased())",
            rootMessageID: "om_root_live",
            streamingMessageID: "om_seg_live",
            workspaceName: model.workspaceName,
            tabTitle: "Live",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .working,
            lastSignature: "",
            lastUpdatedAt: Date(),
            hasObservedTurnWorkingOrOutput: true,
            scheduledTaskID: "task-1"
        )
        coordinator.topicStore.setBinding(liveBinding, for: livePane.id)
        XCTAssertEqual(coordinator.probeScheduledRunPane(livePane.id), .awaitingAgent)

        // Once the foreground agent has been observed, probe returns .activity(.working).
        liveBinding.hasObservedForegroundAgent = true
        coordinator.topicStore.setBinding(liveBinding, for: livePane.id)
        XCTAssertEqual(coordinator.probeScheduledRunPane(livePane.id), .activity(.working))

        // Restored pane claiming oldPaneID with active binding -> probe resolves oldPaneID through restored pane!
        let restoredBinding = FeishuTopicBinding(
            paneID: restoredPane.id,
            blockID: "block:\(restoredPane.id.uuidString.lowercased())",
            rootMessageID: "om_root_restored",
            streamingMessageID: "om_seg_restored",
            workspaceName: model.workspaceName,
            tabTitle: "Restored",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .blocked,
            lastSignature: "",
            lastUpdatedAt: Date(),
            hasObservedForegroundAgent: true,
            scheduledTaskID: "task-2"
        )
        coordinator.topicStore.setBinding(restoredBinding, for: restoredPane.id)
        XCTAssertEqual(coordinator.probeScheduledRunPane(oldPaneID), .activity(.blocked))

        // Missing pane -> unavailable.
        if case .unavailable = coordinator.probeScheduledRunPane(UUID()) {
            // expected
        } else {
            XCTFail("Expected unknown pane to be unavailable")
        }

        // Fast-turn test: topicStore.onBoundTopicsChanged observing .working WITH observed agent
        // marks the active run observed working so a subsequent .idle tick settles as .completed.
        let task = try coordinator.addScheduledTask(
            name: "Fast Turn",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            prompt: "Quick check",
            deliveryMode: .launchAgent
        )
        let runRecord = FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: Date(),
            finishedAt: Date(),
            runNumber: 1,
            triggerKind: .manual,
            outcome: .dispatched,
            paneID: livePane.id,
            detail: "Started"
        )
        coordinator.scheduleEngine.store.appendRun(runRecord)
        coordinator.scheduleEngine.store.replaceActiveRuns([
            FeishuScheduleActiveRun(
                runID: runRecord.id,
                taskID: task.id,
                taskName: task.name,
                paneID: livePane.id,
                startedAt: Date(),
                runNumber: 1
            )
        ])

        // Trigger onBoundTopicsChanged with working + hasObservedForegroundAgent == true.
        coordinator.topicStore.setBinding(liveBinding, for: livePane.id)
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first?.hasObservedWorking, true)

        // Transition binding to idle and tick -> must complete!
        var idleBinding = liveBinding
        idleBinding.activityState = .idle
        coordinator.topicStore.setBinding(idleBinding, for: livePane.id)
        await coordinator.scheduleEngine.tick()
        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty)
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == runRecord.id })?.outcome, .completed)
    }
}
