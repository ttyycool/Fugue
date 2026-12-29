import Combine
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleTimeZoneTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-p13-tz-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p13-tz-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        let drained = expectation(description: "PTY fixtures reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int = 0,
        _ second: Int = 0,
        timeZoneID: String = "UTC"
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID)!
        return cal.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    private func basePrefs(
        ownerOpenID: String = "ou_owner_p13",
        defaultTimeZone: String? = nil
    ) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p13"
        prefs.appSecret = "sec_p13"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        prefs.scheduleDefaultTimeZone = defaultTimeZone
        return prefs
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        models: [WorkspaceModel] = [],
        systemTimeZone: TimeZone = TimeZone(identifier: "America/Los_Angeles")!
    ) -> (
        coordinator: FeishuBridgeCoordinator,
        mock: MockFeishuMessaging,
        delivered: () -> [(paneID: UUID, text: String)]
    ) {
        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: "p2p",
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
        coordinator.scheduleEngine.systemTimeZoneProvider = { systemTimeZone }
        return (coordinator, mock, { delivered })
    }

    // MARK: - 1. IANA Time Zone Validation

    func testTimeZoneIdentifierValidationAcceptsIANAAndRejectsInvalidOrAmbiguous() {
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Asia/Singapore"), "Asia/Singapore")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("  Asia/Shanghai  "), "Asia/Shanghai")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("America/Los_Angeles"), "America/Los_Angeles")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("UTC"), "UTC")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("GMT"), "GMT")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Etc/UTC"), "Etc/UTC")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Etc/GMT-8"), "Etc/GMT-8")

        for invalid in [
            "",
            "   ",
            "system",
            "Mars/Olympus",
            "Etc/Unknown",
            "GMT+8",
            "UTC+8",
            "PST",
            "../etc/passwd",
            "/Asia/Singapore",
            "Asia/Singapore; rm -rf /",
            "Asia/Singapore\n"
        ] {
            XCTAssertNil(
                FugueScheduleTimeZone.validatedIdentifier(invalid),
                "Expected '\(invalid)' to be rejected as an invalid IANA time zone"
            )
        }
    }

    // MARK: - 2. Preferences & Legacy JSON Backward Compatibility

    func testPreferencesAndLegacyScheduleJSONBackwardCompatibility() throws {
        // Legacy preferences JSON without `scheduleDefaultTimeZone` must decode cleanly as nil.
        let legacyPrefsJSON = """
        {
          "format": "fugue-feishu-bridge-v1",
          "enabled": true,
          "appID": "cli_legacy",
          "targetID": "ou_legacy",
          "scheduleDefaultTarget": "direct",
          "scheduleDefaultTitleTemplate": "⏰ {{name}} {{date}}"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(legacyPrefsJSON.utf8))
        XCTAssertTrue(decodedLegacy.enabled)
        XCTAssertEqual(decodedLegacy.appID, "cli_legacy")
        XCTAssertNil(decodedLegacy.scheduleDefaultTimeZone)

        // Invalid time zone in stored JSON falls back safely to nil instead of breaking decode.
        let badTZPrefsJSON = """
        {
          "format": "fugue-feishu-bridge-v1",
          "scheduleDefaultTimeZone": "Mars/Olympus"
        }
        """
        let decodedBadTZ = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(badTZPrefsJSON.utf8))
        XCTAssertNil(decodedBadTZ.scheduleDefaultTimeZone)

        // Valid `scheduleDefaultTimeZone` persists through UserDefaults save/load.
        var prefs = FeishuBridgePreferences.standard
        prefs.scheduleDefaultTimeZone = "Asia/Singapore"
        prefs.save(defaults, postNotification: false)
        let reloaded = FeishuBridgePreferences.load(defaults)
        XCTAssertEqual(reloaded.scheduleDefaultTimeZone, "Asia/Singapore")

        // Resetting back to nil persists cleanly.
        var cleared = reloaded
        cleared.scheduleDefaultTimeZone = nil
        cleared.save(defaults, postNotification: false)
        XCTAssertNil(FeishuBridgePreferences.load(defaults).scheduleDefaultTimeZone)

        // Legacy `feishu-schedules.json` with a cron task missing `timeZoneID`, plus once and interval tasks.
        let legacySchedulesJSON = """
        [
          {
            "id": "legacy-cron-no-tz",
            "name": "Legacy Cron",
            "trigger": { "cron": { "expression": "0 9 * * *" } },
            "prompt": "morning check"
          },
          {
            "id": "legacy-interval-1",
            "name": "Legacy Interval",
            "trigger": { "interval": { "minutes": 30 } },
            "prompt": "ping"
          },
          {
            "id": "legacy-once-1",
            "name": "Legacy Once",
            "trigger": { "once": { "at": "2026-12-15T01:00:00Z" } },
            "prompt": "remind"
          }
        ]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedTasks = try decoder.decode([FeishuScheduledTask].self, from: Data(legacySchedulesJSON.utf8))
        XCTAssertEqual(decodedTasks.count, 3)

        let la = TimeZone(identifier: "America/Los_Angeles")!
        XCTAssertEqual(
            decodedTasks[0].runtimeTimeZoneIdentifier(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la),
            "Asia/Singapore"
        )
        XCTAssertEqual(
            decodedTasks[0].runtimeTimeZoneIdentifier(defaultTimeZoneID: nil, systemTimeZone: la),
            "America/Los_Angeles"
        )
        XCTAssertEqual(
            decodedTasks[1].runtimeTimeZoneIdentifier(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la),
            "Asia/Singapore"
        )
        XCTAssertEqual(
            decodedTasks[2].runtimeTimeZoneIdentifier(defaultTimeZoneID: nil, systemTimeZone: la),
            "America/Los_Angeles"
        )
    }

    // MARK: - 3. Unified Runtime Time Zone Helper

    func testUnifiedRuntimeTimeZoneResolutionAcrossAllTriggerTypes() {
        let la = TimeZone(identifier: "America/Los_Angeles")!

        let explicitCron = FeishuScheduledTask(
            id: "t-cron",
            name: "Cron",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            prompt: "hi"
        )
        let legacyNilCron = FeishuScheduledTask(
            id: "t-legacy-cron",
            name: "Legacy",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: nil),
            prompt: "hi"
        )
        let intervalTask = FeishuScheduledTask(
            id: "t-interval",
            name: "Interval",
            trigger: .interval(minutes: 60),
            prompt: "hi"
        )
        let onceTask = FeishuScheduledTask(
            id: "t-once",
            name: "Once",
            trigger: .once(at: makeDate(2026, 12, 10, 1, 0)),
            prompt: "hi"
        )

        // Explicit cron time zone always wins over default and system time zones.
        XCTAssertEqual(explicitCron.runtimeTimeZoneIdentifier(defaultTimeZoneID: "America/New_York", systemTimeZone: la), "Asia/Singapore")
        XCTAssertEqual(explicitCron.runtimeTimeZone(defaultTimeZoneID: "America/New_York", systemTimeZone: la).identifier, "Asia/Singapore")
        XCTAssertEqual(explicitCron.resolvedTimeZoneSource(defaultTimeZoneID: "America/New_York"), "task")

        // Interval, once, and legacy nil-tz cron use global default when configured, otherwise system time zone.
        for task in [legacyNilCron, intervalTask, onceTask] {
            XCTAssertEqual(task.runtimeTimeZoneIdentifier(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la), "Asia/Singapore")
            XCTAssertEqual(task.resolvedTimeZoneSource(defaultTimeZoneID: "Asia/Singapore"), "default")
            XCTAssertEqual(task.runtimeTimeZoneIdentifier(defaultTimeZoneID: nil, systemTimeZone: la), "America/Los_Angeles")
            XCTAssertEqual(task.resolvedTimeZoneSource(defaultTimeZoneID: nil), "system")
        }
    }

    // MARK: - 4. Engine Add / Update Time Zone Rules

    @MainActor
    func testAddAndUpdateTimeZoneRulesPreserveOriginalRecomputeNextRunAndRejectInvalid() throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let fixedNow = makeDate(2026, 12, 1, 0, 30, 0, timeZoneID: "UTC") // 08:30 SG / 16:30 Nov 30 LA
        var configuredDefaultTZ: String? = nil

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { fixedNow }
        engine.systemTimeZoneProvider = { la }
        engine.defaultTimeZoneProvider = { configuredDefaultTZ }

        // 1. Add without --tz and without global default -> uses injected system time zone (America/Los_Angeles).
        let sysTask = try engine.addTask(
            name: "System Fallback",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: nil),
            prompt: "hi"
        )
        XCTAssertEqual(sysTask.trigger, .cron(expression: "0 9 * * *", timeZoneID: "America/Los_Angeles"))
        XCTAssertEqual(sysTask.nextRunAt, makeDate(2026, 12, 1, 9, 0, 0, timeZoneID: "America/Los_Angeles"))

        // 2. Configure global default -> add without --tz uses scheduleDefaultTimeZone (Asia/Singapore).
        configuredDefaultTZ = "Asia/Singapore"
        let sgTask = try engine.addTask(
            name: "SG Default",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: nil),
            prompt: "hi"
        )
        XCTAssertEqual(sgTask.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"))
        XCTAssertEqual(sgTask.nextRunAt, makeDate(2026, 12, 1, 9, 0, 0, timeZoneID: "Asia/Singapore"))

        // 3. Explicit --tz overrides global default.
        let tokyoTask = try engine.addTask(
            name: "Tokyo Explicit",
            trigger: .cron(expression: "0 10 * * *", timeZoneID: "Asia/Tokyo"),
            prompt: "hi"
        )
        XCTAssertEqual(tokyoTask.trigger, .cron(expression: "0 10 * * *", timeZoneID: "Asia/Tokyo"))

        // 4. Invalid time zone on add fails.
        XCTAssertThrowsError(try engine.addTask(
            name: "Bad TZ",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Mars/Olympus"),
            prompt: "hi"
        )) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .invalidTimeZone("Mars/Olympus"))
        }

        // 5. Update ONLY --cron (timeZoneID nil) preserves original task's Asia/Singapore even if default/system differ!
        configuredDefaultTZ = "Europe/London"
        let cronOnlyUpdated = try engine.updateTask(
            idOrName: sgTask.id,
            patch: FeishuScheduledTaskPatch(trigger: .cron(expression: "30 9 * * *", timeZoneID: nil))
        )
        XCTAssertEqual(cronOnlyUpdated.trigger, .cron(expression: "30 9 * * *", timeZoneID: "Asia/Singapore"))
        XCTAssertEqual(cronOnlyUpdated.nextRunAt, makeDate(2026, 12, 1, 9, 30, 0, timeZoneID: "Asia/Singapore"))

        // 6. Update ONLY --tz (trigger nil) keeps expression and recomputes nextRunAt in the new time zone.
        let tzOnlyUpdated = try engine.updateTask(
            idOrName: sgTask.id,
            patch: FeishuScheduledTaskPatch(timeZoneID: "America/New_York")
        )
        XCTAssertEqual(tzOnlyUpdated.trigger, .cron(expression: "30 9 * * *", timeZoneID: "America/New_York"))
        XCTAssertEqual(tzOnlyUpdated.nextRunAt, makeDate(2026, 12, 1, 9, 30, 0, timeZoneID: "America/New_York"))

        // 7. Update BOTH --cron and --tz applies both.
        let bothUpdated = try engine.updateTask(
            idOrName: sgTask.id,
            patch: FeishuScheduledTaskPatch(
                trigger: .cron(expression: "15 8 * * *", timeZoneID: nil),
                timeZoneID: "Asia/Singapore"
            )
        )
        XCTAssertEqual(bothUpdated.trigger, .cron(expression: "15 8 * * *", timeZoneID: "Asia/Singapore"))
        // 08:15 SG on Dec 1 already passed at 08:30 SG, so next run is Dec 2 08:15 SG.
        XCTAssertEqual(bothUpdated.nextRunAt, makeDate(2026, 12, 2, 8, 15, 0, timeZoneID: "Asia/Singapore"))

        // 8. Invalid --tz on update throws.
        XCTAssertThrowsError(try engine.updateTask(
            idOrName: sgTask.id,
            patch: FeishuScheduledTaskPatch(timeZoneID: "GMT+8")
        )) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .invalidTimeZone("GMT+8"))
        }

        // 9. Setting --tz on an interval or once task throws `.timeZoneUnsupportedForNonCron`.
        let intervalTask = try engine.addTask(
            name: "Every 30m",
            trigger: .interval(minutes: 30),
            prompt: "ping"
        )
        XCTAssertThrowsError(try engine.updateTask(
            idOrName: intervalTask.id,
            patch: FeishuScheduledTaskPatch(timeZoneID: "Asia/Singapore")
        )) { error in
            XCTAssertEqual(error as? FeishuScheduleEngine.LocalScheduleError, .timeZoneUnsupportedForNonCron)
        }

        // 10. Switching interval -> cron without --tz adopts global default time zone (Europe/London).
        let switchedToCron = try engine.updateTask(
            idOrName: intervalTask.id,
            patch: FeishuScheduledTaskPatch(trigger: .cron(expression: "0 12 * * *", timeZoneID: nil))
        )
        XCTAssertEqual(switchedToCron.trigger, .cron(expression: "0 12 * * *", timeZoneID: "Europe/London"))
    }

    // MARK: - 5. Firing Under America/Los_Angeles System Time Zone

    @MainActor
    func testTaskStillFiresOnAsiaSingaporeTimeWhenSystemTimeZoneIsLosAngeles() async throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        // 2026-12-01 08:55 Asia/Singapore = 2026-11-30 16:55 America/Los_Angeles = 2026-12-01 00:55 UTC
        var currentNow = makeDate(2026, 12, 1, 8, 55, 0, timeZoneID: "Asia/Singapore")
        var firedAt: [Date] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _, scheduledAt in
            firedAt.append(scheduledAt)
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentNow }
        engine.systemTimeZoneProvider = { la }

        let task = try engine.addTask(
            name: "SG 9AM",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            prompt: "morning"
        )
        let expectedFirstFire = makeDate(2026, 12, 1, 9, 0, 0, timeZoneID: "Asia/Singapore")
        XCTAssertEqual(task.nextRunAt, expectedFirstFire)

        // Before 09:00 SG (16:59 LA): does NOT fire.
        currentNow = makeDate(2026, 12, 1, 8, 59, 0, timeZoneID: "Asia/Singapore")
        await engine.tick()
        XCTAssertTrue(firedAt.isEmpty)

        // At 09:00 SG (= 17:00 LA): fires accurately!
        currentNow = makeDate(2026, 12, 1, 9, 0, 10, timeZoneID: "Asia/Singapore")
        await engine.tick()
        XCTAssertEqual(firedAt, [expectedFirstFire])

        // Next run advances to Dec 2 09:00 Asia/Singapore (NOT Dec 2 09:00 LA).
        let updated = try XCTUnwrap(engine.findTask(matching: task.id))
        let expectedSecondFire = makeDate(2026, 12, 2, 9, 0, 0, timeZoneID: "Asia/Singapore")
        XCTAssertEqual(updated.nextRunAt, expectedSecondFire)

        // At 09:00 LA on Dec 1 (= 01:00 SG on Dec 2): must NOT fire.
        currentNow = makeDate(2026, 12, 1, 9, 0, 0, timeZoneID: "America/Los_Angeles")
        await engine.tick()
        XCTAssertEqual(firedAt.count, 1)
    }

    // MARK: - 6. Precondition Script Real Bash TZ & FUGUE_SCHEDULE_TIME_ZONE

    func testPreconditionRealBashUsesTaskTimeZoneForDateAndPreservesScheduleEnv() async throws {
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        let workDir = fakeHome.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // 2026-12-01 18:30:00 UTC:
        //   - America/Los_Angeles: 2026-12-01 10:30 (2026-W49)
        //   - Asia/Singapore:      2026-12-02 02:30 (2026-W49)
        let crossDayInstant = makeDate(2026, 12, 1, 18, 30, 0, timeZoneID: "UTC")
        let epoch = Int(crossDayInstant.timeIntervalSince1970)

        let sgDump = workDir.appendingPathComponent("sg.txt")
        let script = """
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s' \
          "$TZ" \
          "$FUGUE_SCHEDULE_TIME_ZONE" \
          "$(/bin/date -r \(epoch) +%F)" \
          "$(/bin/date -r \(epoch) +%H)" \
          "$(/bin/date -r \(epoch) +%G-W%V)" \
          "$(/bin/date +%H)" \
          "$FUGUE_SCHEDULE_TASK_ID" \
          "$FUGUE_SCHEDULE_TASK_NAME" \
          "$FUGUE_SCHEDULE_TRIGGER" > "\(sgDump.path)"
        printf '%s' "$PATH" > "\(workDir.appendingPathComponent("path.txt").path)"
        echo 1
        """

        // Deliberately pass TZ=America/Los_Angeles in baseEnvironment to verify runner overrides it.
        let resultSG = await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: workDir.path,
            taskID: "task-sg",
            taskName: "SG Check",
            fireAt: crossDayInstant,
            triggerKind: .scheduled,
            timeZoneID: "Asia/Singapore",
            baseEnvironment: ["PATH": "/usr/bin:/bin", "TZ": "America/Los_Angeles"],
            homeDirectory: fakeHome.path
        )
        XCTAssertEqual(resultSG, .pass)

        let sgFields = try String(contentsOf: sgDump, encoding: .utf8).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(sgFields.count, 9)
        XCTAssertEqual(sgFields[0], "Asia/Singapore")
        XCTAssertEqual(sgFields[1], "Asia/Singapore")
        XCTAssertEqual(sgFields[2], "2026-12-02")
        XCTAssertEqual(sgFields[3], "02")
        XCTAssertEqual(sgFields[4], "2026-W49")
        XCTAssertEqual(sgFields[6], "task-sg")
        XCTAssertEqual(sgFields[7], "SG Check")
        XCTAssertEqual(sgFields[8], "scheduled")

        // Verify live `date +%H` inside bash matches Asia/Singapore vs America/Los_Angeles (never equal: 15-16h apart).
        let liveOutputSG = await FeishuSchedulePreconditionRunner.run(
            script: #"printf '%s|%s\n' "$TZ" "$(/bin/date +%H)""#,
            workingDirectory: workDir.path,
            taskID: "task-sg",
            taskName: "SG",
            fireAt: crossDayInstant,
            triggerKind: .scheduled,
            timeZoneID: "Asia/Singapore",
            baseEnvironment: ["PATH": "/usr/bin:/bin", "TZ": "America/Los_Angeles"],
            homeDirectory: fakeHome.path
        )
        let liveOutputLA = await FeishuSchedulePreconditionRunner.run(
            script: #"printf '%s|%s\n' "$TZ" "$(/bin/date +%H)""#,
            workingDirectory: workDir.path,
            taskID: "task-la",
            taskName: "LA",
            fireAt: crossDayInstant,
            triggerKind: .scheduled,
            timeZoneID: "America/Los_Angeles",
            baseEnvironment: ["PATH": "/usr/bin:/bin", "TZ": "Asia/Singapore"],
            homeDirectory: fakeHome.path
        )
        guard case .skip(let sgLine) = liveOutputSG, case .skip(let laLine) = liveOutputLA else {
            return XCTFail("Expected .skip outputs for live date check: sg=\(liveOutputSG) la=\(liveOutputLA)")
        }
        XCTAssertTrue(sgLine.hasPrefix("Asia/Singapore|"), sgLine)
        XCTAssertTrue(laLine.hasPrefix("America/Los_Angeles|"), laLine)
        let sgHour = sgLine.split(separator: "|").last.map(String.init)
        let laHour = laLine.split(separator: "|").last.map(String.init)
        XCTAssertNotEqual(sgHour, laHour, "Live /bin/date +%H must reflect different task time zones")

        let dumpedPath = try String(contentsOf: workDir.appendingPathComponent("path.txt"), encoding: .utf8)
        XCTAssertTrue(dumpedPath.contains("/opt/homebrew/bin"))
        XCTAssertTrue(dumpedPath.contains(fakeHome.path + "/.local/bin"))
    }

    @MainActor
    func testEnginePassesTaskRuntimeTimeZoneToRealBashPreconditionForCronAndInterval() async throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ran")
        }
        engine.calendarFileURL = nil
        engine.systemTimeZoneProvider = { la }
        engine.defaultTimeZoneProvider = { "Asia/Singapore" }

        let checkScript = #"if [ "$TZ" = "Asia/Singapore" ] && [ "$FUGUE_SCHEDULE_TIME_ZONE" = "Asia/Singapore" ]; then echo 1; else printf 'bad=%s|%s\n' "$TZ" "$FUGUE_SCHEDULE_TIME_ZONE"; fi"#

        // Cron task with explicit Asia/Singapore
        let cronTask = try engine.addTask(
            name: "Cron Pre",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            workingDirectory: tempDir.path,
            prompt: "go",
            precondition: FeishuSchedulePrecondition(script: checkScript, enabled: true)
        )
        let rawCronRun = await engine.runTaskNow(idOrName: cronTask.id)
        let cronRun = try XCTUnwrap(rawCronRun)
        XCTAssertEqual(cronRun.outcome, .completed, cronRun.detail)

        // Interval task inherits global default Asia/Singapore even though system TZ is America/Los_Angeles.
        let intervalTask = try engine.addTask(
            name: "Interval Pre",
            trigger: .interval(minutes: 60),
            workingDirectory: tempDir.path,
            prompt: "go",
            precondition: FeishuSchedulePrecondition(script: checkScript, enabled: true)
        )
        let rawIntervalRun = await engine.runTaskNow(idOrName: intervalTask.id)
        let intervalRun = try XCTUnwrap(rawIntervalRun)
        XCTAssertEqual(intervalRun.outcome, .completed, intervalRun.detail)
    }

    // MARK: - 7. Agent Launch Command TZ Prefix (< 512 bytes) & Regular Chat Exclusion

    @MainActor
    func testScheduledLaunchCommandPrefixesTZForNormalSilentAndIntervalUnder512BytesWhileRegularChatDoesNot() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "User Tab"
        ))

        let la = TimeZone(identifier: "America/Los_Angeles")!
        let prefs = basePrefs(ownerOpenID: "ou_owner_launch", defaultTimeZone: "Asia/Singapore")
        let (coordinator, _, delivered) = makeCoordinatorHarness(prefs: prefs, models: [model], systemTimeZone: la)
        defer { coordinator.stop() }
        coordinator.topicSharing.shellReadinessProbe = { _ in true }
        coordinator.topicSharing.agentLaunchConfirmTimeout = 0.05
        coordinator.topicSharing.agentLaunchConfirmPollInterval = 0.01
        coordinator.topicSharing.agentStartupCheckProvider = { _ in true }

        let longPrompt = String(repeating: "检查今日日报并按 date +%u 判断工作日。", count: 140)
        XCTAssertGreaterThan(longPrompt.utf8.count, 4000)

        // 1. Normal scheduled cron task (Asia/Tokyo explicit)
        let normalTask = try coordinator.addScheduledTask(
            name: "Normal Tokyo",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Tokyo"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: longPrompt,
            target: .direct,
            deliveryMode: .launchAgent,
            silent: false
        )
        let rawNormalRun = await coordinator.runScheduledTaskNow(idOrName: normalTask.id)
        let normalRun = try XCTUnwrap(rawNormalRun)
        XCTAssertEqual(normalRun.outcome, .dispatched)
        let normalPaneID = try XCTUnwrap(normalRun.paneID)
        let normalCmd = try XCTUnwrap(delivered().first(where: { $0.paneID == normalPaneID })?.text)
        XCTAssertTrue(normalCmd.hasPrefix("TZ='Asia/Tokyo' claude "), normalCmd)
        XCTAssertTrue(normalCmd.contains("\"$(/bin/cat '"), normalCmd)
        XCTAssertLessThan(normalCmd.utf8.count, 512, "Scheduled command must stay under 512 bytes")

        // 2. Silent scheduled cron task (Asia/Singapore)
        let silentTask = try coordinator.addScheduledTask(
            name: "Silent SG",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: longPrompt,
            target: .direct,
            deliveryMode: .launchAgent,
            silent: true
        )
        let rawSilentRun = await coordinator.runScheduledTaskNow(idOrName: silentTask.id)
        let silentRun = try XCTUnwrap(rawSilentRun)
        XCTAssertEqual(silentRun.outcome, .dispatched)
        let silentPaneID = try XCTUnwrap(silentRun.paneID)
        let silentCmd = try XCTUnwrap(delivered().first(where: { $0.paneID == silentPaneID })?.text)
        XCTAssertTrue(silentCmd.hasPrefix("TZ='Asia/Singapore' claude "), silentCmd)
        XCTAssertTrue(silentCmd.contains("\"$(/bin/cat '"), silentCmd)
        XCTAssertLessThan(silentCmd.utf8.count, 512)

        // 3. Interval scheduled task inherits global default Asia/Singapore
        let intervalTask = try coordinator.addScheduledTask(
            name: "Interval SG",
            trigger: .interval(minutes: 60),
            agent: .codex,
            workingDirectory: tempDir.path,
            prompt: longPrompt,
            target: .direct,
            deliveryMode: .launchAgent,
            silent: false
        )
        let rawIntervalRun = await coordinator.runScheduledTaskNow(idOrName: intervalTask.id)
        let intervalRun = try XCTUnwrap(rawIntervalRun)
        XCTAssertEqual(intervalRun.outcome, .dispatched)
        let intervalPaneID = try XCTUnwrap(intervalRun.paneID)
        let intervalCmd = try XCTUnwrap(delivered().first(where: { $0.paneID == intervalPaneID })?.text)
        XCTAssertTrue(intervalCmd.hasPrefix("TZ='Asia/Singapore' codex "), intervalCmd)
        XCTAssertLessThan(intervalCmd.utf8.count, 512)

        // 4. Regular Feishu session launch (non-scheduled) MUST NOT have TZ= prefix!
        let regularCmd = coordinator.topicSharing.prepareLaunchCommand(
            for: .claude,
            model: nil,
            effort: nil,
            fastMode: false,
            initialPrompt: longPrompt
        )
        XCTAssertTrue(regularCmd.hasPrefix("claude "), regularCmd)
        XCTAssertFalse(regularCmd.contains("TZ="), "Regular Feishu session launch must not prefix TZ=")

        // 5. POSIX single-quote escaping helper handles quotes properly.
        XCTAssertEqual(
            FeishuBridgeTopicSharing.prefixLaunchCommandWithTimeZone("claude hi", timeZoneID: "Asia/Singapore"),
            "TZ='Asia/Singapore' claude hi"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.prefixLaunchCommandWithTimeZone("claude hi", timeZoneID: "A'B"),
            "TZ='A'\\''B' claude hi"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.prefixLaunchCommandWithTimeZone("claude hi", timeZoneID: nil),
            "claude hi"
        )
    }

    func testRealZshPTYReceivesPrefixedTZEnvironmentVariableInLaunchedAgentProcess() throws {
        let binDir = tempDir.appendingPathComponent("probe-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        // 2026-12-01 18:30 UTC -> 2026-12-02 02 in Asia/Singapore, 2026-12-01 10 in America/Los_Angeles.
        let epoch = Int(makeDate(2026, 12, 1, 18, 30, 0, timeZoneID: "UTC").timeIntervalSince1970)
        let probe = binDir.appendingPathComponent("claude")
        let probeScript = """
        #!/bin/sh
        /usr/bin/printf '%s|%s' "$TZ" "$(/bin/date -r \(epoch) '+%F %H')" > "$PROBE_OUT"
        """
        try probeScript.write(to: probe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe.path)

        let promptStore = FeishuLaunchPromptStore(directoryURL: tempDir.appendingPathComponent("prompts", isDirectory: true))
        let promptURL = try promptStore.writePrompt("Check date +%u")
        let baseCmd = CodingAgent.claude.buildLaunchCommandLine(model: "haiku", promptFilePath: promptURL.path)
        let prefixedCmd = FeishuBridgeTopicSharing.prefixLaunchCommandWithTimeZone(baseCmd, timeZoneID: "Asia/Singapore")
        XCTAssertTrue(prefixedCmd.hasPrefix("TZ='Asia/Singapore' claude "))
        XCTAssertLessThan(prefixedCmd.utf8.count, 512)

        let outFile = tempDir.appendingPathComponent("pty-tz-out.txt")
        let pane = try TerminalPane(
            cwd: "/private/tmp",
            launchCommand: TerminalLaunchCommand(arguments: ["/bin/zsh", "-f", "-i"]),
            environmentOverrides: [
                "PATH": "\(binDir.path):/usr/bin:/bin",
                "TZ": "America/Los_Angeles",
                "PROBE_OUT": outFile.path,
                "HISTFILE": "/dev/null"
            ]
        )
        defer { pane.close() }

        let marker = "P13_TZ_PTY_DONE_" + UUID().uuidString
        let done = expectation(description: "PTY executed TZ-prefixed launch command")
        let sub = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in done.fulfill() }
        defer { sub.cancel() }

        pane.send(Data("\(prefixedCmd); /usr/bin/printf '\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [done], timeout: 10)

        let output = try String(contentsOf: outFile, encoding: .utf8)
        XCTAssertEqual(output, "Asia/Singapore|2026-12-02 02")
    }

    // MARK: - 8. Title Template Rendering Uses Task Runtime Time Zone

    @MainActor
    func testTitleTemplatePreviewAndDispatchUseTaskRuntimeTimeZoneWhenSystemIsLosAngeles() async throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        // 2026-12-01 18:30 UTC: LA = 2026-12-01 10:30 Tue, SG = 2026-12-02 02:30 Wed
        let crossDayInstant = makeDate(2026, 12, 1, 18, 30, 0, timeZoneID: "UTC")

        let cronTask = FeishuScheduledTask(
            id: "tpl-cron",
            name: "Brief",
            trigger: .cron(expression: "30 2 * * *", timeZoneID: "Asia/Singapore"),
            agent: .claude,
            prompt: "hi",
            titleTemplate: "⏰ {{name}} {{date}} {{time}} {{weekday}} {{week}}"
        )
        XCTAssertEqual(
            FeishuScheduleTitleTemplate.preview(
                for: cronTask,
                nextRunAt: crossDayInstant,
                defaultTimeZoneID: nil,
                systemTimeZone: la,
                language: .english
            ),
            "⏰ Brief 2026-12-02 02:30 Wed 2026-W49"
        )

        let intervalTask = FeishuScheduledTask(
            id: "tpl-interval",
            name: "Ping",
            trigger: .interval(minutes: 60),
            agent: .claude,
            prompt: "hi",
            titleTemplate: "⏰ {{name}} {{date}} {{time}} {{weekday}}"
        )
        // Interval task uses default time zone Asia/Singapore when set...
        XCTAssertEqual(
            FeishuScheduleTitleTemplate.preview(
                for: intervalTask,
                nextRunAt: crossDayInstant,
                defaultTimeZoneID: "Asia/Singapore",
                systemTimeZone: la,
                language: .english
            ),
            "⏰ Ping 2026-12-02 02:30 Wed"
        )
        // ...and falls back to injected system time zone when default is nil.
        XCTAssertEqual(
            FeishuScheduleTitleTemplate.preview(
                for: intervalTask,
                nextRunAt: crossDayInstant,
                defaultTimeZoneID: nil,
                systemTimeZone: la,
                language: .english
            ),
            "⏰ Ping 2026-12-01 10:30 Tue"
        )

        // End-to-end notifyOnly dispatch renders card header in task runtime time zone.
        let prefs = basePrefs(ownerOpenID: "ou_owner_tpl", defaultTimeZone: "Asia/Singapore")
        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, systemTimeZone: la)
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { crossDayInstant }

        let dispatchedTask = try coordinator.addScheduledTask(
            name: "CrossDay",
            trigger: .interval(minutes: 60),
            prompt: "ping",
            target: .direct,
            deliveryMode: .notifyOnly,
            titleTemplate: "⏰ {{name}} {{date}} {{time}}"
        )
        let rawRun = await coordinator.runScheduledTaskNow(idOrName: dispatchedTask.id)
        let run = try XCTUnwrap(rawRun)
        XCTAssertEqual(run.outcome, .completed)
        let cardJSON = String(decoding: try XCTUnwrap(mock.postedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(cardJSON.contains("⏰ CrossDay 2026-12-02 02:30"), cardJSON)
    }

    // MARK: - 9. CLI, LocalControl, Slash Command & Settings Form Flows

    @MainActor
    func testCLILocalControlAndFormatterTimeZoneRoundTrip() async throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let fixedNow = makeDate(2026, 12, 1, 0, 30, 0, timeZoneID: "UTC")
        let prefs = basePrefs(ownerOpenID: "ou_owner_cli")
        let (coordinator, _, _) = makeCoordinatorHarness(prefs: prefs, systemTimeZone: la)
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { fixedNow }

        func invoke(_ cliArgs: [String]) async throws -> [String: Any] {
            let inv = try ControlCLIParser.parse(cliArgs, environment: [:])
            let sub = try XCTUnwrap(inv.request.action)
            let rawArgs = (inv.request.args ?? [:]).mapValues(\.jsonObjectValue)
            let handler = try LocalControlRouter.dispatchFeishuControl(subcommand: sub, args: rawArgs, bridge: coordinator)
            return try await handler()
        }

        // 1. Initial defaults show system (America/Los_Angeles).
        let initDefaults = try await invoke(["feishu", "schedule", "defaults"])
        let initDefaultsDict = try XCTUnwrap(initDefaults["defaults"] as? [String: Any])
        XCTAssertTrue(initDefaultsDict["time_zone"] is NSNull)
        XCTAssertEqual(initDefaultsDict["effective_time_zone"] as? String, "America/Los_Angeles")
        let initDefaultsText = ControlCLIFormatter.formatFeishu(initDefaults, subcommand: "schedule.defaults")
        XCTAssertTrue(initDefaultsText.contains("Default Time Zone: system (America/Los_Angeles)"), initDefaultsText)

        // 2. Set default time zone to Asia/Singapore via CLI.
        let setDefaults = try await invoke(["feishu", "schedule", "defaults", "--time-zone", "Asia/Singapore"])
        let setDefaultsDict = try XCTUnwrap(setDefaults["defaults"] as? [String: Any])
        XCTAssertEqual(setDefaultsDict["time_zone"] as? String, "Asia/Singapore")
        XCTAssertEqual(coordinator.preferences.scheduleDefaultTimeZone, "Asia/Singapore")
        let setDefaultsText = ControlCLIFormatter.formatFeishu(setDefaults, subcommand: "schedule.defaults")
        XCTAssertTrue(setDefaultsText.contains("Default Time Zone: Asia/Singapore"), setDefaultsText)

        // 3. Invalid time zones rejected by CLI parser (for both defaults and add/update).
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--time-zone", "Mars/Olympus"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--time-zone", "GMT+8"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--tz", "system", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--every", "30", "--tz", "Asia/Singapore", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "Brief", "--every", "30", "--tz", "Asia/Singapore"],
            environment: [:]
        ))

        // 4. Add cron without --tz -> adopts global default Asia/Singapore.
        let addResp = try await invoke([
            "feishu", "schedule", "add",
            "--cron", "0 9 * * *",
            "--name", "SG Brief",
            "--prompt", "Daily brief"
        ])
        let addedTask = try XCTUnwrap(addResp["task"] as? [String: Any])
        XCTAssertEqual(addedTask["time_zone"] as? String, "Asia/Singapore")
        let addedNextISO = try XCTUnwrap(addedTask["next_run_at"] as? String)
        XCTAssertEqual(addedNextISO, ISO8601DateFormatter().string(from: makeDate(2026, 12, 1, 9, 0, 0, timeZoneID: "Asia/Singapore")))

        // 5. Reset global default to system; updating ONLY --cron must STILL preserve Asia/Singapore!
        _ = try await invoke(["feishu", "schedule", "defaults", "--time-zone", "system"])
        XCTAssertNil(coordinator.preferences.scheduleDefaultTimeZone)

        let cronUpdateResp = try await invoke([
            "feishu", "schedule", "update", "SG Brief",
            "--cron", "30 9 * * *"
        ])
        let cronUpdatedTask = try XCTUnwrap(cronUpdateResp["task"] as? [String: Any])
        XCTAssertEqual(cronUpdatedTask["time_zone"] as? String, "Asia/Singapore")
        XCTAssertEqual(
            cronUpdatedTask["next_run_at"] as? String,
            ISO8601DateFormatter().string(from: makeDate(2026, 12, 1, 9, 30, 0, timeZoneID: "Asia/Singapore"))
        )

        // 6. Update ONLY --tz changes time zone and recomputes next_run_at.
        let tzUpdateResp = try await invoke([
            "feishu", "schedule", "update", "SG Brief",
            "--tz", "Asia/Tokyo"
        ])
        let tzUpdatedTask = try XCTUnwrap(tzUpdateResp["task"] as? [String: Any])
        XCTAssertEqual(tzUpdatedTask["time_zone"] as? String, "Asia/Tokyo")
        XCTAssertEqual(
            tzUpdatedTask["next_run_at"] as? String,
            ISO8601DateFormatter().string(from: makeDate(2026, 12, 2, 9, 30, 0, timeZoneID: "Asia/Tokyo"))
        )

        // 7. Add interval task while global default is restored to Asia/Singapore and verify ls + show (text & JSON).
        _ = try await invoke(["feishu", "schedule", "defaults", "--time-zone", "Asia/Singapore"])
        let intervalAddResp = try await invoke([
            "feishu", "schedule", "add",
            "--every", "60",
            "--name", "Hourly Ping",
            "--prompt", "ping"
        ])
        let intervalObj = try XCTUnwrap(intervalAddResp["task"] as? [String: Any])
        XCTAssertEqual(intervalObj["time_zone"] as? String, "Asia/Singapore")

        let listResp = try await invoke(["feishu", "schedule", "ls"])
        let listText = ControlCLIFormatter.formatFeishu(listResp, subcommand: "schedule.list")
        XCTAssertTrue(listText.contains("tz:Asia/Tokyo"), listText)
        XCTAssertTrue(listText.contains("tz:Asia/Singapore"), listText)

        let showCronResp = try await invoke(["feishu", "schedule", "show", "SG Brief"])
        XCTAssertEqual(showCronResp["effective_time_zone"] as? String, "Asia/Tokyo")
        XCTAssertEqual(showCronResp["time_zone_source"] as? String, "task")
        let showCronText = ControlCLIFormatter.formatFeishu(showCronResp, subcommand: "schedule.show")
        XCTAssertTrue(showCronText.contains("Time Zone: Asia/Tokyo"), showCronText)

        let showIntervalResp = try await invoke(["feishu", "schedule", "show", "Hourly Ping"])
        XCTAssertEqual(showIntervalResp["effective_time_zone"] as? String, "Asia/Singapore")
        XCTAssertEqual(showIntervalResp["time_zone_source"] as? String, "default")
        let showIntervalText = ControlCLIFormatter.formatFeishu(showIntervalResp, subcommand: "schedule.show")
        XCTAssertTrue(showIntervalText.contains("Time Zone: Asia/Singapore (default)"), showIntervalText)
    }

    @MainActor
    func testFeishuSlashCommandsAndSettingsFormDraftTimeZoneRules() async throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let fixedNow = makeDate(2026, 12, 1, 0, 30, 0, timeZoneID: "UTC")

        // 1. Slash command parser tests
        let addWithTZ = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle(#"--cron "0 9 * * *" --tz Asia/Singapore --name "Morning" "hello""#)
        )
        XCTAssertEqual(addWithTZ.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"))

        let addWithoutTZ = try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            FeishuBridgeSlashHandlers.tokenizeShellStyle(#"--cron "0 9 * * *" "hello""#)
        )
        XCTAssertEqual(addWithoutTZ.trigger, .cron(expression: "0 9 * * *", timeZoneID: nil))

        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            ["--cron", "0 9 * * *", "--tz", "Bad/Zone", "hello"]
        ))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleAddCommand(
            ["--every", "30", "--tz", "Asia/Singapore", "hello"]
        ))

        let updateCronOnly = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            ["Morning", "--cron", "30 9 * * *"]
        )
        XCTAssertEqual(updateCronOnly.patch.trigger, .cron(expression: "30 9 * * *", timeZoneID: nil))
        XCTAssertNil(updateCronOnly.patch.timeZoneID)

        let updateTZOnly = try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            ["Morning", "--tz", "Asia/Tokyo"]
        )
        XCTAssertNil(updateTZOnly.patch.trigger)
        XCTAssertEqual(updateTZOnly.patch.timeZoneID, "Asia/Tokyo")

        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            ["Morning", "--tz", "GMT+8"]
        ))
        XCTAssertThrowsError(try FeishuBridgeSlashHandlers.parseScheduleUpdateCommand(
            ["Morning", "--every", "30", "--tz", "Asia/Singapore"]
        ))

        // 2. End-to-end slash commands through Coordinator (preserving TZ on cron-only update & displaying TZ in ls/show).
        let prefs = basePrefs(ownerOpenID: "ou_owner_slash", defaultTimeZone: "Asia/Singapore")
        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, systemTimeZone: la)
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { fixedNow }

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_tz_add",
            messageID: "om_tz_add",
            chatID: "p2p_tz",
            chatType: "p2p",
            senderOpenID: "ou_owner_slash",
            text: #"/schedule add --cron "0 9 * * *" --name "SG Slash" "brief""#
        )))
        let created = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(created.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"))

        // Change global default away from SG, then update ONLY --cron via slash command -> SG must stay!
        try coordinator.updateScheduleDefaults(timeZone: .useSystem)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_tz_upd_cron",
            messageID: "om_tz_upd_cron",
            chatID: "p2p_tz",
            chatType: "p2p",
            senderOpenID: "ou_owner_slash",
            text: #"/schedule update "SG Slash" --cron "45 9 * * *""#
        )))
        let afterCronOnly = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(afterCronOnly.trigger, .cron(expression: "45 9 * * *", timeZoneID: "Asia/Singapore"))

        // Update ONLY --tz via slash command
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_tz_upd_tz",
            messageID: "om_tz_upd_tz",
            chatID: "p2p_tz",
            chatType: "p2p",
            senderOpenID: "ou_owner_slash",
            text: #"/schedule update "SG Slash" --tz Asia/Tokyo"#
        )))
        let afterTZOnly = try XCTUnwrap(coordinator.scheduledTasks.first)
        XCTAssertEqual(afterTZOnly.trigger, .cron(expression: "45 9 * * *", timeZoneID: "Asia/Tokyo"))

        // Verify `/schedule ls` and `/schedule show` cards show task time zone (in English and Chinese).
        let listMD = FeishuBridgeSlashHandlers.formatScheduleListMarkdown(
            tasks: [afterTZOnly],
            preferences: coordinator.preferences,
            systemTimeZone: la,
            calendarStatusProvider: { _ in nil }
        )
        XCTAssertTrue(listMD.contains("Asia/Tokyo"), listMD)

        Localization.shared.set(.simplifiedChinese)
        let showMD = FeishuBridgeSlashHandlers.formatScheduleShowMarkdown(
            task: afterTZOnly,
            preferences: coordinator.preferences,
            nextRunAt: afterTZOnly.nextRunAt,
            nextTitlePreview: nil,
            calendarStatus: nil,
            calendarCheck: nil,
            systemTimeZone: la
        )
        XCTAssertTrue(showMD.contains("时区"), showMD)
        XCTAssertTrue(showMD.contains("Asia/Tokyo"), showMD)
        XCTAssertTrue(FeishuBridgeSlashHandlers.scheduleUsageMarkdown.contains("[--tz IANA]"))
        XCTAssertFalse(mock.postedCards.isEmpty)
        Localization.shared.set(.english)

        // 3. Settings form draft (`FeishuScheduleFormDraft`) & defaults draft (`FeishuScheduleDefaultsDraft`)
        var newDraft = FeishuScheduleFormDraft.newTask(defaultAgent: .claude)
        newDraft.name = "Form SG"
        newDraft.triggerKind = .cron
        newDraft.triggerExpression = "0 9 * * *"
        newDraft.timeZoneIDText = "" // Blank = default
        newDraft.prompt = "check"
        let createdInputDefault = try newDraft.buildCreateInput(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la)
        XCTAssertEqual(createdInputDefault.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"))

        let createdInputSystem = try newDraft.buildCreateInput(defaultTimeZoneID: nil, systemTimeZone: la)
        XCTAssertEqual(createdInputSystem.trigger, .cron(expression: "0 9 * * *", timeZoneID: "America/Los_Angeles"))

        newDraft.timeZoneIDText = "Invalid/TZ"
        XCTAssertThrowsError(try newDraft.buildCreateInput(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la))

        // Editing an existing Asia/Singapore task preserves Asia/Singapore when only cron changes.
        let origSG = FeishuScheduledTask(
            id: "form-orig-1",
            name: "Orig",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            prompt: "check"
        )
        var editDraft = FeishuScheduleFormDraft.editing(origSG)
        XCTAssertEqual(editDraft.timeZoneIDText, "Asia/Singapore")
        editDraft.triggerExpression = "30 9 * * *"
        let cronPatch = try editDraft.buildUpdatePatch(against: origSG, defaultTimeZoneID: nil, systemTimeZone: la)
        XCTAssertEqual(cronPatch.trigger, .cron(expression: "30 9 * * *", timeZoneID: "Asia/Singapore"))

        // Changing only timeZoneIDText updates trigger time zone.
        var tzEditDraft = FeishuScheduleFormDraft.editing(origSG)
        tzEditDraft.timeZoneIDText = "Asia/Tokyo"
        let tzPatch = try tzEditDraft.buildUpdatePatch(against: origSG, defaultTimeZoneID: nil, systemTimeZone: la)
        XCTAssertEqual(tzPatch.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Asia/Tokyo"))

        // Clearing timeZoneIDText falls back to global default (or system time zone).
        var clearTZDraft = FeishuScheduleFormDraft.editing(origSG)
        clearTZDraft.timeZoneIDText = ""
        let clearPatch = try clearTZDraft.buildUpdatePatch(against: origSG, defaultTimeZoneID: "Europe/London", systemTimeZone: la)
        XCTAssertEqual(clearPatch.trigger, .cron(expression: "0 9 * * *", timeZoneID: "Europe/London"))

        // Defaults draft validation & dirty tracking
        var defaultsDraft = FeishuScheduleDefaultsDraft(preferences: FeishuBridgePreferences())
        XCTAssertEqual(defaultsDraft.defaultTimeZoneText, "")
        XCTAssertFalse(defaultsDraft.isDirty(comparedTo: FeishuBridgePreferences()))

        defaultsDraft.defaultTimeZoneText = "Asia/Singapore"
        XCTAssertTrue(defaultsDraft.isDirty(comparedTo: FeishuBridgePreferences()))
        let validDefaultsInput = try defaultsDraft.buildUpdateInput()
        XCTAssertEqual(validDefaultsInput.timeZone, "Asia/Singapore")

        defaultsDraft.defaultTimeZoneText = "system"
        XCTAssertNil(try defaultsDraft.buildUpdateInput().timeZone)

        defaultsDraft.defaultTimeZoneText = "Not/ATimeZone"
        XCTAssertThrowsError(try defaultsDraft.buildUpdateInput())
    }
}
