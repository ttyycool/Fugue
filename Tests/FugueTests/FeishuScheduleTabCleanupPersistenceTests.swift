import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleTabCleanupPersistenceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-p14-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p14-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func utcDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 9,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    private func basePrefs(ownerOpenID: String = "ou_owner_p14") -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p14"
        prefs.appSecret = "sec_p14"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.autoBindAgentPanes = true
        prefs.allowInboundControl = true
        return prefs
    }

    @MainActor
    private func makeCoordinator(
        modelsProvider: @escaping () -> [WorkspaceModel]
    ) -> FeishuBridgeCoordinator {
        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: "p2p",
            botOpenID: "ou_bot_fugue"
        )
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mock,
            modelsProvider: modelsProvider
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_fugue"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.setPreferences(basePrefs())
        coordinator.scheduleEngine.calendarFileURL = nil
        return coordinator
    }

    private func makeTopicBinding(
        paneID: UUID,
        rootMessageID: String,
        scheduledTaskID: String?,
        state: FeishuAgentActivityState = .done
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:" + paneID.uuidString.lowercased(),
            rootMessageID: rootMessageID,
            streamingMessageID: rootMessageID,
            workspaceName: "WS",
            tabTitle: "Tab",
            agentName: "Claude Code",
            displayPath: tempDir.path,
            activityState: state,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: nil,
            chatType: "p2p",
            scheduledTaskID: scheduledTaskID
        )
        binding.recordRootThread(
            messageID: rootMessageID,
            chatID: nil,
            chatType: "p2p",
            layout: .topic
        )
        return binding
    }

    // MARK: - 1. Persistence Round-Trip, Corrupt File Tolerance & Legacy Decoding

    @MainActor
    func testSettledTabsPersistenceRoundTripCorruptAndLegacyTolerance() throws {
        let fileURL = tempDir.appendingPathComponent("feishu-schedule-settled-tabs.json")

        // 1. Missing file -> empty list.
        let emptyStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(emptyStore.settledTabs.isEmpty)

        // 2. Round-trip persistence to disk file.
        let paneA = UUID()
        let paneB = UUID()
        let t0 = utcDate(2026, 12, 1, 8, 0, 0)
        let t1 = utcDate(2026, 12, 1, 8, 15, 0)
        let tMissing = utcDate(2026, 12, 1, 9, 0, 0)
        let entries = [
            FeishuScheduleSettledTab(
                runID: "run-a",
                taskID: "task-a",
                rootMessageID: "om_root_a",
                paneID: paneA,
                outcome: .completed,
                settledAt: t0,
                lastActivityAt: t1
            ),
            FeishuScheduleSettledTab(
                runID: "run-b",
                taskID: "task-b",
                rootMessageID: nil,
                paneID: paneB,
                outcome: .interrupted,
                settledAt: t0,
                lastActivityAt: t0,
                missingSince: tMissing
            )
        ]
        emptyStore.replaceSettledTabs(entries)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloaded.settledTabs, entries)

        // 3. Corrupt JSON file -> loads as empty list without throwing.
        try "{not-valid-json".write(to: fileURL, atomically: true, encoding: .utf8)
        let corruptStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(corruptStore.settledTabs.isEmpty)

        // 4. Wrong top-level JSON shape -> empty list.
        try "{\"unexpected\": true}".write(to: fileURL, atomically: true, encoding: .utf8)
        let wrongShapeStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(wrongShapeStore.settledTabs.isEmpty)

        // 5. Partial corruption + legacy minimal entry (missing optional lastActivityAt/rootMessageID/outcome/missingSince).
        let partialJSON = """
        [
          {
            "runID": "run-minimal",
            "taskID": "task-minimal",
            "paneID": "\(paneA.uuidString)",
            "settledAt": "2026-12-01T08:00:00Z"
          },
          {
            "broken": 123
          }
        ]
        """
        try partialJSON.write(to: fileURL, atomically: true, encoding: .utf8)
        let partialStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(partialStore.settledTabs.count, 1)
        let decodedMinimal = try XCTUnwrap(partialStore.settledTabs.first)
        XCTAssertEqual(decodedMinimal.runID, "run-minimal")
        XCTAssertEqual(decodedMinimal.taskID, "task-minimal")
        XCTAssertNil(decodedMinimal.rootMessageID)
        XCTAssertEqual(decodedMinimal.outcome, .completed)
        XCTAssertEqual(decodedMinimal.settledAt, t0)
        XCTAssertEqual(decodedMinimal.lastActivityAt, t0)
        XCTAssertNil(decodedMinimal.missingSince)

        // 6. UserDefaults-isolated storage round-trip (when storageDirectoryURL == nil and non-standard defaults).
        let udStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: nil)
        udStore.replaceSettledTabs(entries)
        let udReloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: nil)
        XCTAssertEqual(udReloaded.settledTabs, entries)
    }

    // MARK: - 2. Reclaiming Across Pane ID Changes & Multi-Restart

    @MainActor
    func testReclaimUpdatesPaneIDAcrossRestartsViaTopicBindingAndRunRecordPreservingActivity() async throws {
        var currentTime = utcDate(2026, 12, 1, 8, 0, 0)
        let pane1 = UUID()
        let pane2 = UUID()
        let pane3 = UUID()

        let store1 = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine1 = FeishuScheduleEngine(store: store1) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched, messageID: "om_sched_1", paneID: pane1, detail: "started")
        }
        engine1.calendarFileURL = nil
        engine1.now = { currentTime }

        let task = try engine1.addTask(
            name: "Daily Digest",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            workingDirectory: tempDir.path,
            prompt: "Summarize",
            tabIdleCloseHours: 2
        )

        var probeState: FeishuAgentActivityState = .working
        engine1.paneActivityProbe = { id in
            id == pane1 ? .activity(probeState) : .unavailable(reason: "gone")
        }
        let rawRun = await engine1.runTaskNow(idOrName: task.id)
        let run = try XCTUnwrap(rawRun)
        await engine1.tick(at: utcDate(2026, 12, 1, 8, 1, 0)) // observe working
        probeState = .done
        currentTime = utcDate(2026, 12, 1, 8, 5, 0) // settles at 08:05
        await engine1.tick(at: currentTime)
        XCTAssertEqual(engine1.settledTabs.count, 1)
        XCTAssertEqual(engine1.settledTabs.first?.rootMessageID, "om_sched_1")
        XCTAssertEqual(engine1.settledTabs.first?.lastActivityAt, currentTime)

        // User interacts at 08:30 -> persisted baseline moves to 08:30 (planned close = 10:30).
        currentTime = utcDate(2026, 12, 1, 8, 30, 0)
        engine1.tabCleanupInspector = { id in
            guard id == pane1 else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .done,
                lastActivityAt: currentTime,
                lastUserInputAt: currentTime
            )
        }
        await engine1.tick(at: currentTime)
        engine1.stop()

        // Restart #1 at 09:00: pane1 is gone; SessionRestore creates pane2, binding revives on tick 2.
        currentTime = utcDate(2026, 12, 1, 9, 0, 0)
        let store2 = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine2 = FeishuScheduleEngine(store: store2) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine2.calendarFileURL = nil
        engine2.now = { currentTime }
        var liveBoundPanes: [FeishuScheduleLiveBoundPane] = []
        var liveRestoredAt = currentTime
        var liveOutputAt: Date? = nil
        var closedPanes: [UUID] = []
        engine2.liveScheduledPaneProvider = { liveBoundPanes }
        engine2.tabCleanupInspector = { id in
            guard liveBoundPanes.contains(where: { $0.paneID == id }) else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .done,
                lastActivityAt: liveOutputAt ?? liveRestoredAt,
                restoredAt: liveRestoredAt,
                lastUserInputAt: nil,
                lastOutputAt: liveOutputAt
            )
        }
        engine2.tabCloser = { id in
            closedPanes.append(id)
            liveBoundPanes.removeAll { $0.paneID == id }
            return true
        }

        // Startup reconcile & first tick while binding hasn't revived yet -> entry MUST NOT be deleted!
        await engine2.reconcileOnStartup(at: currentTime)
        await engine2.tick(at: currentTime.addingTimeInterval(5))
        XCTAssertEqual(engine2.settledTabs.count, 1)
        XCTAssertEqual(engine2.settledTabs.first?.paneID, pane1)
        XCTAssertNotNil(engine2.settledTabs.first?.missingSince)

        // Binding revives on pane2 (restoredFromPaneID = nil to prove matching uses scheduledTaskID + rootMessageID).
        liveBoundPanes = [
            FeishuScheduleLiveBoundPane(
                paneID: pane2,
                scheduledTaskID: task.id,
                rootMessageID: "om_sched_1",
                allRootMessageIDs: ["om_sched_1"],
                restoredFromPaneID: nil
            )
        ]
        liveOutputAt = currentTime.addingTimeInterval(20) // inside 3m restore grace
        currentTime = utcDate(2026, 12, 1, 9, 1, 0)
        await engine2.tick(at: currentTime)
        XCTAssertEqual(engine2.settledTabs.count, 1)
        XCTAssertEqual(engine2.settledTabs.first?.runID, run.id)
        XCTAssertEqual(engine2.settledTabs.first?.paneID, pane2)
        XCTAssertNil(engine2.settledTabs.first?.missingSince)
        XCTAssertEqual(engine2.settledTabs.first?.lastActivityAt, utcDate(2026, 12, 1, 8, 30, 0),
                       "Persisted lastActivityAt (08:30) must be preserved across restart & grace-period output")
        XCTAssertTrue(closedPanes.isEmpty)
        engine2.stop()

        // Restart #2 at 10:00: pane2 -> pane3, still remembers 08:30 and closes right at 10:30!
        currentTime = utcDate(2026, 12, 1, 10, 0, 0)
        liveRestoredAt = currentTime
        liveOutputAt = currentTime.addingTimeInterval(30) // inside 3m grace
        liveBoundPanes = [
            FeishuScheduleLiveBoundPane(
                paneID: pane3,
                scheduledTaskID: task.id,
                rootMessageID: "om_sched_1",
                allRootMessageIDs: ["om_sched_1"],
                restoredFromPaneID: nil
            )
        ]
        let store3 = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine3 = FeishuScheduleEngine(store: store3) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine3.calendarFileURL = nil
        engine3.now = { currentTime }
        engine3.liveScheduledPaneProvider = { liveBoundPanes }
        engine3.tabCleanupInspector = { id in
            guard liveBoundPanes.contains(where: { $0.paneID == id }) else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .done,
                lastActivityAt: liveOutputAt ?? liveRestoredAt,
                restoredAt: liveRestoredAt,
                lastUserInputAt: nil,
                lastOutputAt: liveOutputAt
            )
        }
        engine3.tabCloser = { id in
            closedPanes.append(id)
            liveBoundPanes.removeAll { $0.paneID == id }
            return true
        }

        await engine3.reconcileOnStartup(at: currentTime)
        XCTAssertEqual(engine3.settledTabs.first?.paneID, pane3)

        // At 10:29:59 -> still 1 second short of 2h idle since 08:30 -> stays open.
        currentTime = utcDate(2026, 12, 1, 10, 29, 59)
        await engine3.tick(at: currentTime)
        XCTAssertTrue(closedPanes.isEmpty)

        // At 10:30:00 -> exactly 2h since 08:30 -> closes pane3 and removes entry from disk!
        currentTime = utcDate(2026, 12, 1, 10, 30, 0)
        await engine3.tick(at: currentTime)
        XCTAssertEqual(closedPanes, [pane3])
        XCTAssertTrue(engine3.settledTabs.isEmpty)

        let reloadedAfterClose = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(reloadedAfterClose.settledTabs.isEmpty)
    }

    // MARK: - 3. Legacy Pre-P14 Tab Reclaiming (No Persisted Settled Entry)

    @MainActor
    func testReclaimCreatesEntriesForPreP14LegacyTabsUsingCompletedAtOrFinishedAtFallback() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let tStart = utcDate(2026, 12, 1, 7, 0, 0)
        let tCompleted = utcDate(2026, 12, 1, 7, 10, 0)
        let tFinished = utcDate(2026, 12, 1, 7, 15, 0)

        let task = FeishuScheduledTask(
            id: "task-legacy",
            name: "Legacy Job",
            trigger: .cron(expression: "0 7 * * *", timeZoneID: "UTC"),
            prompt: "Run",
            tabIdleCloseHours: 2
        )
        store.replaceTasks([task])

        // Run A: has completedAt (07:10) and finishedAt (07:15) -> must use completedAt (07:10).
        store.appendRun(FeishuScheduleRunRecord(
            id: "run-legacy-a",
            taskID: task.id,
            taskName: task.name,
            startedAt: tStart,
            finishedAt: tFinished,
            completedAt: tCompleted,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_legacy_a",
            paneID: UUID()
        ))
        // Run B: completedAt is nil, outcome is .interrupted -> must fall back to finishedAt (07:15).
        store.appendRun(FeishuScheduleRunRecord(
            id: "run-legacy-b",
            taskID: task.id,
            taskName: task.name,
            startedAt: tStart,
            finishedAt: tFinished,
            completedAt: nil,
            triggerKind: .scheduled,
            outcome: .interrupted,
            messageID: "om_legacy_b",
            paneID: UUID()
        ))
        // Ensure no persisted settled-tabs file exists (pre-P14 state).
        XCTAssertTrue(store.settledTabs.isEmpty)

        let paneA = UUID()
        let paneB = UUID()
        var currentTime = utcDate(2026, 12, 1, 9, 10, 0) // exactly +2h after Run A's completedAt, 5m shy of Run B's finishedAt
        let restoredAt = utcDate(2026, 12, 1, 9, 9, 0)
        var closed: [UUID] = []

        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.liveScheduledPaneProvider = {
            [
                FeishuScheduleLiveBoundPane(paneID: paneA, scheduledTaskID: task.id, rootMessageID: "om_legacy_a"),
                FeishuScheduleLiveBoundPane(paneID: paneB, scheduledTaskID: task.id, rootMessageID: "om_legacy_b")
            ].filter { !closed.contains($0.paneID) }
        }
        engine.tabCleanupInspector = { id in
            guard !closed.contains(id) else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .idle,
                lastActivityAt: restoredAt.addingTimeInterval(15),
                restoredAt: restoredAt,
                lastUserInputAt: nil,
                lastOutputAt: restoredAt.addingTimeInterval(15)
            )
        }
        engine.tabCloser = { id in
            closed.append(id)
            return true
        }

        // First tick reclaims both legacy tabs (even though settledTabs started empty!) and closes paneA at 09:10.
        await engine.tick(at: currentTime)
        XCTAssertEqual(closed, [paneA])
        XCTAssertEqual(engine.settledTabs.count, 1)
        let entryB = try XCTUnwrap(engine.settledTabs.first)
        XCTAssertEqual(entryB.runID, "run-legacy-b")
        XCTAssertEqual(entryB.paneID, paneB)
        XCTAssertEqual(entryB.lastActivityAt, tFinished)
        XCTAssertEqual(entryB.outcome, .interrupted)

        // Advance to 09:15 -> paneB hits 2h idle since finishedAt and closes too!
        currentTime = utcDate(2026, 12, 1, 9, 15, 0)
        await engine.tick(at: currentTime)
        XCTAssertEqual(closed, [paneA, paneB])
        XCTAssertTrue(engine.settledTabs.isEmpty)
    }

    // MARK: - 4. Restore Grace Period Output vs User Input (Keyboard, Paste, Feishu Reply)

    func testEffectiveLastActivityAtRestoreGracePeriodAndUserInputRules() {
        let persisted = utcDate(2026, 12, 1, 8, 0, 0)
        let restoredAt = utcDate(2026, 12, 1, 9, 0, 0)
        let grace: TimeInterval = 180 // 3 minutes

        // 1. Output at +2m59s (inside 3m grace) -> IGNORED, baseline remains persisted (08:00).
        let snapInsideGrace = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: .idle,
            lastActivityAt: restoredAt.addingTimeInterval(179),
            restoredAt: restoredAt,
            lastUserInputAt: nil,
            lastOutputAt: restoredAt.addingTimeInterval(179)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: persisted,
                snapshot: snapInsideGrace,
                now: restoredAt.addingTimeInterval(180),
                restoreGraceInterval: grace
            ),
            persisted
        )

        // 2. Raw PTY output at +3m00s (even outside the old 3m grace, e.g. TUI status-bar refresh) -> IGNORED.
        let outsideOutput = restoredAt.addingTimeInterval(180)
        let snapOutsideGrace = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: .idle,
            lastActivityAt: outsideOutput,
            restoredAt: restoredAt,
            lastUserInputAt: nil,
            lastOutputAt: outsideOutput
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: persisted,
                snapshot: snapOutsideGrace,
                now: restoredAt.addingTimeInterval(200),
                restoreGraceInterval: grace
            ),
            persisted
        )

        // 2b. A new agent turn completing (or active working/blocked state) -> COUNTS!
        let snapNewTurn = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: .done,
            lastActivityAt: outsideOutput,
            restoredAt: restoredAt,
            lastUserInputAt: nil,
            lastAgentActivityAt: outsideOutput,
            lastOutputAt: outsideOutput
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: persisted,
                snapshot: snapNewTurn,
                now: restoredAt.addingTimeInterval(200),
                restoreGraceInterval: grace
            ),
            outsideOutput
        )
        let snapWorking = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: .working,
            lastActivityAt: persisted,
            restoredAt: restoredAt,
            lastUserInputAt: nil,
            lastOutputAt: nil
        )
        let workingNow = restoredAt.addingTimeInterval(200)
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: persisted,
                snapshot: snapWorking,
                now: workingNow,
                restoreGraceInterval: grace
            ),
            workingNow
        )

        // 3. User input at +30s (INSIDE grace) -> COUNTS, resets baseline to 09:00:30 (later raw output ignored)!
        let userInput = restoredAt.addingTimeInterval(30)
        let snapUserInputInGrace = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: .idle,
            lastActivityAt: restoredAt.addingTimeInterval(240),
            restoredAt: restoredAt,
            lastUserInputAt: userInput,
            lastOutputAt: restoredAt.addingTimeInterval(240)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: persisted,
                snapshot: snapUserInputInGrace,
                now: restoredAt.addingTimeInterval(300),
                restoreGraceInterval: grace
            ),
            userInput
        )

        // 4. Restoring guard blocks close while first-prompt resume command is still pending.
        let decisionRestoring = FeishuScheduleTabCleanup.evaluate(FeishuScheduleTabCleanupInput(
            runOutcome: .completed,
            isSchedulerCreatedPane: true,
            paneCountInTab: 1,
            activityState: .idle,
            lastActivityAt: persisted,
            now: utcDate(2026, 12, 1, 15, 0, 0),
            taskTabIdleCloseHours: 1,
            defaultTabIdleCloseHours: 12,
            isAwaitingRestoreStabilization: true
        ))
        XCTAssertEqual(decisionRestoring, .keep(.restoring))
    }

    @MainActor
    func testRestoredTerminalPaneIgnoresNonUserSendAndGraceOutputButResetsOnUserInputAndFeishuReply() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let userPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "User Tab"
        ))
        let restoredPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "⏰ Restored Sched"
        ))
        let readyDeadline = Date().addingTimeInterval(2.0)
        while Date() < readyDeadline,
              restoredPane.liveForegroundProcessForAgentCheck()?.interactiveShell != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let baseNow = Date().addingTimeInterval(-60) // restored 60s ago (still inside 3m grace window!)
        let settledAt = baseNow.addingTimeInterval(-90 * 60) // 1.5h before restore
        restoredPane.markRestoredOnLaunch(at: baseNow)
        XCTAssertEqual(restoredPane.restoredAt, baseNow)
        XCTAssertNil(restoredPane.lastUserInputAt)

        // Automated non-user sends (SessionRestore resume / focus events / VT query replies) MUST NOT set lastUserInputAt!
        XCTAssertTrue(restoredPane.send(Data(": restore probe\r".utf8), userInitiated: false))
        XCTAssertNil(restoredPane.lastUserInputAt)

        let coordinator = makeCoordinator(modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.restoredPaneOutputGraceInterval = 180

        let task = try coordinator.addScheduledTask(
            name: "Restored Grace Test",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            workingDirectory: tempDir.path,
            prompt: "Run",
            tabIdleCloseHours: 2 // planned close = settledAt + 2h = baseNow + 30m
        )
        let runRecord = FeishuScheduleRunRecord(
            id: "run-grace-1",
            taskID: task.id,
            taskName: task.name,
            startedAt: settledAt.addingTimeInterval(-60),
            finishedAt: settledAt,
            completedAt: settledAt,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_grace_1",
            paneID: UUID()
        )
        coordinator.scheduleEngine.store.appendRun(runRecord)
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: restoredPane.id, rootMessageID: "om_grace_1", scheduledTaskID: task.id, state: .done),
            for: restoredPane.id
        )

        // Simulate restore output at +45s (15s ago, well inside 3m grace) -> MUST NOT reset timer.
        restoredPane.lastOutputAt = baseNow.addingTimeInterval(45)
        var currentTime = Date()
        coordinator.scheduleEngine.now = { currentTime }
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.first?.paneID, restoredPane.id)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.first?.lastActivityAt, settledAt)

        // Feishu topic reply delivered via topicSharing.deliverText -> sets lastUserInputAt (now, still inside 3m grace!) and resets timer!
        coordinator.topicSharing.deliverText(to: restoredPane, text: "please also check errors", submit: false)
        let replyTime = try XCTUnwrap(restoredPane.lastUserInputAt)
        XCTAssertGreaterThanOrEqual(replyTime, baseNow)

        // Advance to baseNow + 40m (past original planned close of baseNow + 30m, but < 2h after Feishu reply) -> stays open!
        currentTime = baseNow.addingTimeInterval(40 * 60)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertFalse(restoredPane.isClosed, "Feishu reply inside restore grace must reset idle timer")
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.first?.lastActivityAt, replyTime)

        // Advance to replyTime + 2h + 1s -> now closes cleanly, leaving userPane untouched!
        currentTime = replyTime.addingTimeInterval(2 * 3600 + 1)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertTrue(restoredPane.isClosed)
        XCTAssertFalse(userPane.isClosed)
    }

    // MARK: - 5. Overdue While Fugue Was Closed -> Restart -> Wait Until Stable -> Close

    @MainActor
    func testOverdueDuringDowntimeClosesAfterRestartOnceAgentStabilizes() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let userPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "User Tab"
        ))
        let restoredPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "⏰ Overdue Task"
        ))

        let settledAt = utcDate(2026, 12, 1, 8, 0, 0)
        let restartAt = utcDate(2026, 12, 1, 14, 0, 0) // 6h later (well past 2h idle close!)
        restoredPane.markRestoredOnLaunch(at: restartAt)
        restoredPane.lastOutputAt = restartAt.addingTimeInterval(10) // restore output inside grace

        let coordinator = makeCoordinator(modelsProvider: { [model] })
        defer { coordinator.stop() }
        var currentTime = restartAt
        coordinator.scheduleEngine.now = { currentTime }

        let task = try coordinator.addScheduledTask(
            name: "Overdue Task",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            workingDirectory: tempDir.path,
            prompt: "Run",
            tabIdleCloseHours: 2
        )
        let runRecord = FeishuScheduleRunRecord(
            id: "run-overdue-1",
            taskID: task.id,
            taskName: task.name,
            startedAt: settledAt.addingTimeInterval(-120),
            finishedAt: settledAt,
            completedAt: settledAt,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_overdue_1",
            paneID: UUID()
        )
        coordinator.scheduleEngine.store.appendRun(runRecord)
        coordinator.scheduleEngine.trackSettledTab(FeishuScheduleSettledTab(
            runID: runRecord.id,
            taskID: task.id,
            rootMessageID: "om_overdue_1",
            paneID: UUID(), // old pre-restart pane ID
            outcome: .completed,
            settledAt: settledAt,
            lastActivityAt: settledAt
        ))

        // Revived binding starts as `.working` while `claude --resume` comes up.
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: restoredPane.id, rootMessageID: "om_overdue_1", scheduledTaskID: task.id, state: .working),
            for: restoredPane.id
        )

        // Tick 1: reclaimed to restoredPane, but `.working` blocks closing.
        currentTime = restartAt.addingTimeInterval(15)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.first?.paneID, restoredPane.id)
        XCTAssertFalse(restoredPane.isClosed, "Must not close while resumed agent is still working")

        // Tick 2: `.blocked` also blocks closing.
        if var b = coordinator.topicStore.binding(for: restoredPane.id) {
            b.activityState = .blocked
            coordinator.topicStore.setBinding(b, for: restoredPane.id)
        }
        currentTime = restartAt.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertFalse(restoredPane.isClosed, "Must not close while resumed agent is blocked")

        // Tick 3: pending first-prompt resume command blocks closing.
        if var b = coordinator.topicStore.binding(for: restoredPane.id) {
            b.activityState = .idle
            coordinator.topicStore.setBinding(b, for: restoredPane.id)
        }
        restoredPane.typeAtFirstPrompt("claude --resume dummy", fallback: 60)
        currentTime = restartAt.addingTimeInterval(45)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertFalse(restoredPane.isClosed, "Must not close while first-prompt resume command is still pending")

        // Tick 4: simulate first-prompt consumed (no longer pending) and agent stable (.idle) -> CLOSES!
        // Clear pending first-prompt via a non-closing restore reset:
        // Replace with a fresh stabilized restored pane state (here sendFirstPromptInput isn't public, so verify via separate pane or snapshot).
        // Let's clear firstPromptInput by opening a second overdue tab without pending first prompt to verify live close!
        let stabilizedPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "⏰ Stabilized Task"
        ))
        let stabDeadline = Date().addingTimeInterval(2.0)
        while Date() < stabDeadline,
              stabilizedPane.liveForegroundProcessForAgentCheck()?.interactiveShell != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        stabilizedPane.markRestoredOnLaunch(at: restartAt)
        stabilizedPane.lastOutputAt = restartAt.addingTimeInterval(20)
        let runRecord2 = FeishuScheduleRunRecord(
            id: "run-overdue-2",
            taskID: task.id,
            taskName: task.name,
            startedAt: settledAt.addingTimeInterval(-120),
            finishedAt: settledAt,
            completedAt: settledAt,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_overdue_2",
            paneID: UUID()
        )
        coordinator.scheduleEngine.store.appendRun(runRecord2)
        coordinator.scheduleEngine.trackSettledTab(FeishuScheduleSettledTab(
            runID: runRecord2.id,
            taskID: task.id,
            rootMessageID: "om_overdue_2",
            paneID: UUID(),
            outcome: .completed,
            settledAt: settledAt,
            lastActivityAt: settledAt
        ))
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: stabilizedPane.id, rootMessageID: "om_overdue_2", scheduledTaskID: task.id, state: .idle),
            for: stabilizedPane.id
        )

        currentTime = restartAt.addingTimeInterval(60)
        await coordinator.scheduleEngine.tick(at: currentTime)
        XCTAssertTrue(stabilizedPane.isClosed, "Overdue restored tab must close once agent stabilizes")
        XCTAssertNil(coordinator.topicStore.binding(for: stabilizedPane.id))
        XCTAssertFalse(userPane.isClosed)
    }

    // MARK: - 6. `tabIdleCloseHours = 0` & Ordinary Sessions Never Claimed

    @MainActor
    func testZeroIdleCloseHoursStaysOpenAndOrdinarySessionsAreNeverClaimed() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let ordinaryBoundPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "Ordinary Bound"
        ))
        let ordinaryUnboundPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "Ordinary Unbound"
        ))
        let zeroHoursPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "⏰ Keep Forever"
        ))

        let settledAt = utcDate(2026, 12, 1, 8, 0, 0)
        let restartAt = utcDate(2026, 12, 5, 8, 0, 0) // 4 days later!
        ordinaryBoundPane.markRestoredOnLaunch(at: restartAt)
        ordinaryUnboundPane.markRestoredOnLaunch(at: restartAt)
        ordinaryUnboundPane.restoredFromPaneID = UUID()
        zeroHoursPane.markRestoredOnLaunch(at: restartAt)

        let coordinator = makeCoordinator(modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { restartAt.addingTimeInterval(60) }

        let zeroTask = try coordinator.addScheduledTask(
            name: "Never Close",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            workingDirectory: tempDir.path,
            prompt: "Keep open",
            tabIdleCloseHours: 0
        )
        let zeroRun = FeishuScheduleRunRecord(
            id: "run-zero-1",
            taskID: zeroTask.id,
            taskName: zeroTask.name,
            startedAt: settledAt.addingTimeInterval(-60),
            finishedAt: settledAt,
            completedAt: settledAt,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_zero_1",
            paneID: UUID()
        )
        coordinator.scheduleEngine.store.appendRun(zeroRun)

        // Ordinary session has a Feishu topic binding, even with the same messageID shape, but scheduledTaskID == nil.
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: ordinaryBoundPane.id, rootMessageID: "om_user_topic", scheduledTaskID: nil, state: .done),
            for: ordinaryBoundPane.id
        )
        // Scheduled tab with tabIdleCloseHours == 0.
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: zeroHoursPane.id, rootMessageID: "om_zero_1", scheduledTaskID: zeroTask.id, state: .done),
            for: zeroHoursPane.id
        )

        await coordinator.scheduleEngine.tick(at: restartAt.addingTimeInterval(60))

        // Only zeroHoursPane was reclaimed; ordinary sessions are NEVER in settledTabs and NEVER closed.
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.map(\.paneID), [zeroHoursPane.id])
        XCTAssertFalse(ordinaryBoundPane.isClosed)
        XCTAssertFalse(ordinaryUnboundPane.isClosed)
        XCTAssertFalse(zeroHoursPane.isClosed, "Task with tabIdleCloseHours = 0 must never be closed after restart")
    }

    // MARK: - 7. Missing Pane Expiry (24h Retention & Pruning)

    @MainActor
    func testMissingPaneEntriesAreRetainedUntilExpiryWindowThenPruned() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let t0 = utcDate(2026, 12, 1, 8, 0, 0)
        var currentTime = t0
        let missingPaneID = UUID()
        let recoveredOldID = UUID()
        let recoveredNewID = UUID()

        let task = FeishuScheduledTask(
            id: "task-expire",
            name: "Expiry Task",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            prompt: "Run",
            tabIdleCloseHours: 48
        )
        store.replaceTasks([task])
        store.appendRun(FeishuScheduleRunRecord(
            id: "run-recovered",
            taskID: task.id,
            taskName: task.name,
            startedAt: t0,
            finishedAt: t0,
            completedAt: t0,
            triggerKind: .scheduled,
            outcome: .completed,
            messageID: "om_recovered",
            paneID: recoveredOldID
        ))
        store.replaceSettledTabs([
            FeishuScheduleSettledTab(
                runID: "run-missing",
                taskID: task.id,
                rootMessageID: "om_missing",
                paneID: missingPaneID,
                outcome: .completed,
                settledAt: t0,
                lastActivityAt: t0
            ),
            FeishuScheduleSettledTab(
                runID: "run-recovered",
                taskID: task.id,
                rootMessageID: "om_recovered",
                paneID: recoveredOldID,
                outcome: .completed,
                settledAt: t0,
                lastActivityAt: t0
            )
        ])

        var livePanes: [FeishuScheduleLiveBoundPane] = []
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.missingSettledTabExpiryInterval = 24 * 3600
        engine.liveScheduledPaneProvider = { livePanes }
        engine.tabCleanupInspector = { id in
            guard livePanes.contains(where: { $0.paneID == id }) else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .idle,
                lastActivityAt: t0,
                restoredAt: t0
            )
        }

        // Tick 1 at T0 + 1m: both missing -> neither pruned yet, both stamped with missingSince = T0 + 1m.
        let firstMissingAt = t0.addingTimeInterval(60)
        currentTime = firstMissingAt
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.settledTabs.count, 2)
        XCTAssertEqual(engine.settledTabs.first(where: { $0.runID == "run-missing" })?.missingSince, firstMissingAt)

        // Tick 2 at +12h: run-recovered reappears via reclaim -> missingSince cleared; run-missing still retained.
        livePanes = [
            FeishuScheduleLiveBoundPane(paneID: recoveredNewID, scheduledTaskID: task.id, rootMessageID: "om_recovered")
        ]
        currentTime = firstMissingAt.addingTimeInterval(12 * 3600)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.settledTabs.count, 2)
        let recoveredEntry = try XCTUnwrap(engine.settledTabs.first(where: { $0.runID == "run-recovered" }))
        XCTAssertEqual(recoveredEntry.paneID, recoveredNewID)
        XCTAssertNil(recoveredEntry.missingSince)

        // Tick 3 at +23h59m59s: run-missing STILL retained!
        currentTime = firstMissingAt.addingTimeInterval(24 * 3600 - 1)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.settledTabs.count, 2)

        // Tick 4 at +24h00m00s: run-missing expired and pruned (persisted to disk), run-recovered kept!
        currentTime = firstMissingAt.addingTimeInterval(24 * 3600)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.settledTabs.map(\.runID), ["run-recovered"])

        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloaded.settledTabs.map(\.runID), ["run-recovered"])
    }

    // MARK: - 8. Throttled Disk Writes for `lastActivityAt` & Flush on Stop

    @MainActor
    func testLastActivityAtPersistenceIsThrottledAndFlushedOnWindowOrStop() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let t0 = utcDate(2026, 12, 1, 9, 0, 0)
        var currentTime = t0
        let paneID = UUID()

        let task = FeishuScheduledTask(
            id: "task-throttle",
            name: "Throttle Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "UTC"),
            prompt: "Run",
            tabIdleCloseHours: 12
        )
        store.replaceTasks([task])

        var liveInputAt: Date? = nil
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.settledTabsActivityPersistInterval = 60 // at most 1 write per minute
        engine.tabCleanupInspector = { id in
            guard id == paneID else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .idle,
                lastActivityAt: liveInputAt ?? t0,
                restoredAt: nil,
                lastUserInputAt: liveInputAt,
                lastOutputAt: nil
            )
        }

        // Structural write #1: trackSettledTab persists immediately.
        engine.trackSettledTab(FeishuScheduleSettledTab(
            runID: "run-throttle-1",
            taskID: task.id,
            rootMessageID: "om_throttle_1",
            paneID: paneID,
            outcome: .completed,
            settledAt: t0,
            lastActivityAt: t0
        ))
        XCTAssertEqual(store.settledTabsSaveCount, 1)

        // Activity update #1 at T+10s -> leading-edge disk write (#2).
        currentTime = t0.addingTimeInterval(10)
        liveInputAt = currentTime
        await engine.tick(at: currentTime)
        XCTAssertEqual(store.settledTabsSaveCount, 2)
        XCTAssertEqual(store.settledTabs.first?.lastActivityAt, t0.addingTimeInterval(10))

        // Rapid activity updates at T+20s, T+35s, T+50s (all < 60s since T+10s) -> throttled (NO disk writes!).
        for offset in [20.0, 35.0, 50.0] {
            currentTime = t0.addingTimeInterval(offset)
            liveInputAt = currentTime
            await engine.tick(at: currentTime)
            XCTAssertEqual(store.settledTabsSaveCount, 2, "Updates within 60s throttle window must not write to disk")
            XCTAssertEqual(engine.settledTabs.first?.lastActivityAt, currentTime,
                           "In-memory lastActivityAt must still update immediately")
        }

        // At T+70s (60s elapsed since T+10s write), even with NO new input -> trailing flush writes T+50s (#3)!
        currentTime = t0.addingTimeInterval(70)
        await engine.tick(at: currentTime)
        XCTAssertEqual(store.settledTabsSaveCount, 3)
        XCTAssertEqual(store.settledTabs.first?.lastActivityAt, t0.addingTimeInterval(50))

        // Idle tick at T+85s with no activity change -> zero writes!
        currentTime = t0.addingTimeInterval(85)
        await engine.tick(at: currentTime)
        XCTAssertEqual(store.settledTabsSaveCount, 3)

        // New activity at T+90s (< 60s since T+70s flush) -> throttled in memory, then flushed on stop() (#4)!
        currentTime = t0.addingTimeInterval(90)
        liveInputAt = currentTime
        await engine.tick(at: currentTime)
        XCTAssertEqual(store.settledTabsSaveCount, 3)
        XCTAssertEqual(engine.settledTabs.first?.lastActivityAt, t0.addingTimeInterval(90))

        engine.stop()
        XCTAssertEqual(store.settledTabsSaveCount, 4)

        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloaded.settledTabs.first?.lastActivityAt, t0.addingTimeInterval(90))

        // Updating rootMessageID lazily (e.g. silent tab sends first message after settlement) persists immediately (#5).
        engine.recordTopicRootMessageID("om_lazy_root", forPaneID: paneID)
        XCTAssertEqual(store.settledTabsSaveCount, 5)
        let reloadedLazy = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloadedLazy.settledTabs.first?.rootMessageID, "om_lazy_root")
    }

    // MARK: - 9. Real SessionRestore Pane Re-creation + Shutdown Activity Sync

    @MainActor
    func testSessionRestoreMarksRestoredAtAndShutdownSyncCapturesUntickedUserInput() async throws {
        // 1. Verify WorkspaceModel.restore marks restored panes with `restoredAt` and `restoredOnLaunch`.
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let oldPaneID = UUID()
        let snapshot = SessionRestoreSnapshot.Session(
            name: "Restored WS",
            cwd: tempDir.path,
            tabs: [
                .init(
                    label: "User Tab",
                    layout: .pane(.init(cwd: tempDir.path, label: "User Tab", agent: nil, previousPaneID: UUID())),
                    floating: [],
                    focusedPane: 0
                ),
                .init(
                    label: "⏰ Restored Job",
                    layout: .pane(.init(cwd: tempDir.path, label: "⏰ Restored Job", agent: nil, previousPaneID: oldPaneID)),
                    floating: [],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )
        let beforeRestore = Date()
        let added = model.restore(snapshot)
        let afterRestore = Date()
        XCTAssertEqual(added, 2)

        let restoredPane = try XCTUnwrap(model.panes.values.first(where: { $0.restoredFromPaneID == oldPaneID }))
        let restoredAt = try XCTUnwrap(restoredPane.restoredAt)
        XCTAssertGreaterThanOrEqual(restoredAt, beforeRestore)
        XCTAssertLessThanOrEqual(restoredAt, afterRestore)
        XCTAssertTrue(restoredPane.restoredOnLaunch)
        XCTAssertNil(restoredPane.lastUserInputAt)

        // 2. Verify archiveActiveBindingsForShutdown flushes unticked user input into persisted settledTabs.
        let coordinator = makeCoordinator(modelsProvider: { [model] })
        defer { coordinator.stop() }
        let settledAt = beforeRestore.addingTimeInterval(-3600)
        coordinator.scheduleEngine.now = { Date() }
        coordinator.scheduleEngine.trackSettledTab(FeishuScheduleSettledTab(
            runID: "run-shutdown-sync",
            taskID: "task-shutdown-sync",
            rootMessageID: "om_shutdown_sync",
            paneID: restoredPane.id,
            outcome: .completed,
            settledAt: settledAt,
            lastActivityAt: settledAt
        ))
        // Simulate user typing right before Cmd+Q (before next 15s tick).
        XCTAssertTrue(restoredPane.send(Data("check status".utf8)))
        let inputTime = try XCTUnwrap(restoredPane.lastUserInputAt)
        coordinator.archiveActiveBindingsForShutdown()

        // Reload from isolated defaults -> persisted lastActivityAt reflects inputTime!
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: nil)
        let savedEntry = try XCTUnwrap(reloadedStore.settledTabs.first(where: { $0.runID == "run-shutdown-sync" }))
        XCTAssertEqual(savedEntry.lastActivityAt.timeIntervalSince1970, inputTime.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - 10. Interrupted Startup Run Reclaimed & Still-Active Dispatched Run Never Claimed

    @MainActor
    func testInterruptedStartupRunIsReclaimedAfterBindingRevivesAndActiveRunIsNeverClaimed() async throws {
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let tStart = utcDate(2026, 12, 1, 8, 0, 0)
        let tRestart = utcDate(2026, 12, 1, 9, 0, 0)
        let oldPaneInterrupted = UUID()
        let newPaneInterrupted = UUID()
        let activePane = UUID()

        let taskInterrupted = FeishuScheduledTask(
            id: "task-interrupted",
            name: "Interrupted Job",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            prompt: "Work",
            tabIdleCloseHours: 1
        )
        let taskActive = FeishuScheduledTask(
            id: "task-active",
            name: "Active Job",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            prompt: "Work",
            tabIdleCloseHours: 1
        )
        store.replaceTasks([taskInterrupted, taskActive])
        store.appendRun(FeishuScheduleRunRecord(
            id: "run-interrupted",
            taskID: taskInterrupted.id,
            taskName: taskInterrupted.name,
            startedAt: tStart,
            finishedAt: tStart,
            triggerKind: .scheduled,
            outcome: .dispatched,
            messageID: "om_interrupted",
            paneID: oldPaneInterrupted
        ))
        store.appendRun(FeishuScheduleRunRecord(
            id: "run-still-active",
            taskID: taskActive.id,
            taskName: taskActive.name,
            startedAt: tStart,
            finishedAt: tStart,
            triggerKind: .scheduled,
            outcome: .dispatched,
            messageID: "om_active",
            paneID: activePane
        ))
        store.replaceActiveRuns([
            FeishuScheduleActiveRun(
                runID: "run-interrupted",
                taskID: taskInterrupted.id,
                taskName: taskInterrupted.name,
                paneID: oldPaneInterrupted,
                messageID: "om_interrupted",
                startedAt: tStart,
                dispatchedAt: tStart
            ),
            FeishuScheduleActiveRun(
                runID: "run-still-active",
                taskID: taskActive.id,
                taskName: taskActive.name,
                paneID: activePane,
                messageID: "om_active",
                startedAt: tStart,
                dispatchedAt: tStart,
                hasObservedWorking: true
            )
        ])

        var currentTime = tRestart
        var liveBound: [FeishuScheduleLiveBoundPane] = [
            FeishuScheduleLiveBoundPane(paneID: activePane, scheduledTaskID: taskActive.id, rootMessageID: "om_active")
        ]
        var closed: [UUID] = []

        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "unused")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.paneActivityProbe = { id in
            if id == activePane { return .activity(.working) }
            return .unavailable(reason: "not revived yet")
        }
        engine.liveScheduledPaneProvider = { liveBound }
        engine.tabCleanupInspector = { id in
            guard liveBound.contains(where: { $0.paneID == id }) else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: id == activePane ? .working : .idle,
                lastActivityAt: tRestart,
                restoredAt: tRestart
            )
        }
        engine.tabCloser = { id in
            closed.append(id)
            liveBound.removeAll { $0.paneID == id }
            return true
        }

        // Startup marks run-interrupted as .interrupted (tracked in settledTabs) and keeps run-still-active in activeRuns.
        await engine.reconcileOnStartup(at: tRestart)
        XCTAssertEqual(engine.activeRuns.map(\.runID), ["run-still-active"])
        XCTAssertEqual(engine.settledTabs.map(\.runID), ["run-interrupted"])
        XCTAssertEqual(engine.settledTabs.first?.outcome, .interrupted)

        // Later, restored pane's topic binding revives with newPaneInterrupted -> reclaimed!
        liveBound.append(FeishuScheduleLiveBoundPane(
            paneID: newPaneInterrupted,
            scheduledTaskID: taskInterrupted.id,
            rootMessageID: "om_interrupted"
        ))
        currentTime = tRestart.addingTimeInterval(30)
        await engine.tick(at: currentTime)
        XCTAssertEqual(engine.settledTabs.map(\.runID), ["run-interrupted"])
        XCTAssertEqual(engine.settledTabs.first?.paneID, newPaneInterrupted)
        XCTAssertTrue(closed.isEmpty)

        // After 1h idle since interruption (10:00) -> newPaneInterrupted closes; activePane stays untouched!
        currentTime = tRestart.addingTimeInterval(3600)
        await engine.tick(at: currentTime)
        XCTAssertEqual(closed, [newPaneInterrupted])
        XCTAssertTrue(engine.settledTabs.isEmpty)
        XCTAssertEqual(engine.activeRuns.map(\.runID), ["run-still-active"])
    }

    @MainActor
    func testReclaimMigratesSettledTabWithRootMessageIDViaRestoredFromPaneIDAndTracksFailedDispatchPane() async throws {
        let oldPane = UUID()
        let newPane = UUID()
        let failedKeptPane = UUID()
        let t0 = utcDate(2026, 12, 1, 8, 0, 0)

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                messageID: nil,
                paneID: failedKeptPane,
                detail: "Failed to initialize Feishu topic card."
            )
        }
        engine.calendarFileURL = nil
        var currentTime = t0
        engine.now = { currentTime }

        let task = try engine.addTask(
            name: "Daily Task",
            trigger: .cron(expression: "0 8 * * *", timeZoneID: "UTC"),
            workingDirectory: tempDir.path,
            prompt: "Run",
            tabIdleCloseHours: 1
        )

        // 1. A failed dispatch that still holds a live pane (e.g. agent already started) must be tracked in settledTabs.
        let run = await engine.runTaskNow(idOrName: task.id)
        XCTAssertEqual(run?.outcome, .failed)
        XCTAssertTrue(
            engine.settledTabs.contains(where: { $0.paneID == failedKeptPane && $0.outcome == .failed }),
            "failed dispatch leaving a live pane must enter settledTabs"
        )

        // 2. A persisted settled tab with a rootMessageID whose restored pane lost its scheduledTaskID topic
        // must still reclaim via restoredFromPaneID.
        engine.trackSettledTab(FeishuScheduleSettledTab(
            runID: "run-orphan-root",
            taskID: task.id,
            rootMessageID: "om_old_root",
            paneID: oldPane,
            outcome: .failed,
            settledAt: t0,
            lastActivityAt: t0,
            missingSince: t0.addingTimeInterval(60)
        ))
        engine.liveScheduledPaneProvider = {
            [
                FeishuScheduleLiveBoundPane(
                    paneID: newPane,
                    scheduledTaskID: nil,
                    rootMessageID: "om_unrelated_autobound_root",
                    allRootMessageIDs: ["om_unrelated_autobound_root"],
                    restoredFromPaneID: oldPane
                )
            ]
        }
        var closed: [UUID] = []
        engine.tabCleanupInspector = { id in
            guard id == newPane else { return nil }
            return FeishuScheduleTabCleanupSnapshot(
                paneCountInTab: 1,
                activityState: .idle,
                lastActivityAt: currentTime,
                restoredAt: t0.addingTimeInterval(300),
                lastUserInputAt: nil,
                lastOutputAt: currentTime
            )
        }
        engine.tabCloser = { id in
            closed.append(id)
            return true
        }

        currentTime = t0.addingTimeInterval(30 * 60)
        await engine.tick(at: currentTime)
        let migrated = try XCTUnwrap(engine.settledTabs.first(where: { $0.runID == "run-orphan-root" }))
        XCTAssertEqual(migrated.paneID, newPane)
        XCTAssertNil(migrated.missingSince)
        XCTAssertEqual(migrated.lastActivityAt, t0, "raw output must not reset baseline")
        XCTAssertTrue(closed.isEmpty)

        currentTime = t0.addingTimeInterval(3601)
        await engine.tick(at: currentTime)
        XCTAssertEqual(closed, [newPane], "reclaimed settled tab closes once idle threshold passes")
    }
}
