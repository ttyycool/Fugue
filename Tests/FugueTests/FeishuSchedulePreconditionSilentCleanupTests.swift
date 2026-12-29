import Darwin
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuSchedulePreconditionSilentCleanupTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-p3b-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p3b-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func shanghaiDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 9,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        models: [WorkspaceModel] = []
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

    private func basePrefs(
        ownerOpenID: String = "ou_owner_p3b",
        groupLayout: FeishuSessionLayout = .topic
    ) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p3b"
        prefs.appSecret = "sec_p3b"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.autoBindAgentPanes = true
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = groupLayout
        return prefs
    }

    @MainActor
    private func runNow(
        _ engine: FeishuScheduleEngine,
        _ idOrName: String,
        skipPrecondition: Bool = false
    ) async throws -> FeishuScheduleRunRecord {
        let record = await engine.runTaskNow(idOrName: idOrName, skipPrecondition: skipPrecondition)
        return try XCTUnwrap(record)
    }

    @MainActor
    private func runNow(
        _ coordinator: FeishuBridgeCoordinator,
        _ idOrName: String,
        skipPrecondition: Bool = false
    ) async throws -> FeishuScheduleRunRecord {
        let record = await coordinator.runScheduledTaskNow(idOrName: idOrName, skipPrecondition: skipPrecondition)
        return try XCTUnwrap(record)
    }

    // MARK: - 1. Precondition Runner (Real Bash)

    func testPreconditionRunnerPassEnvPathTildeCwdAndClosedStdin() async throws {
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        let workDir = fakeHome.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let dumpURL = workDir.appendingPathComponent("env-dump.txt")

        // Verify augmentedPath includes all required directories without duplicates and keeps custom prefix first.
        let pathValue = FeishuSchedulePreconditionRunner.augmentedPath(
            existingPath: "/custom/bin:/usr/bin:/bin",
            homeDirectory: fakeHome.path
        )
        let parts = pathValue.split(separator: ":").map(String.init)
        XCTAssertEqual(parts.first, "/custom/bin")
        for required in [
            fakeHome.path + "/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ] {
            XCTAssertTrue(parts.contains(required), "Missing required PATH entry: \(required)")
        }
        XCTAssertEqual(parts.count, Set(parts).count, "PATH entries must be deduplicated")

        let fireAt = shanghaiDate(2026, 12, 1, 7, 30, 0)
        let script = """
        # Stdin must be closed (/dev/null) so `read` returns immediately with non-zero.
        if read -r stdin_line; then echo "stdin was open"; exit 0; fi
        {
          printf 'PWD=%s\\n' "$PWD"
          printf 'PATH=%s\\n' "$PATH"
          printf 'TASK_ID=%s\\n' "$FUGUE_SCHEDULE_TASK_ID"
          printf 'TASK_NAME=%s\\n' "$FUGUE_SCHEDULE_TASK_NAME"
          printf 'FIRE_AT=%s\\n' "$FUGUE_SCHEDULE_FIRE_AT"
          printf 'TRIGGER=%s\\n' "$FUGUE_SCHEDULE_TRIGGER"
        } > env-dump.txt
        printf '  1  \\n'
        """

        let result = await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: "~/repo",
            taskID: "task-abc-123",
            taskName: "Morning Brief",
            fireAt: fireAt,
            triggerKind: .scheduled,
            baseEnvironment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: fakeHome.path
        )
        XCTAssertEqual(result, .pass)

        let dumped = try String(contentsOf: dumpURL, encoding: .utf8)
        let expectedISO = ISO8601DateFormatter().string(from: fireAt)
        XCTAssertTrue(dumped.contains("TASK_ID=task-abc-123"))
        XCTAssertTrue(dumped.contains("TASK_NAME=Morning Brief"))
        XCTAssertTrue(dumped.contains("FIRE_AT=\(expectedISO)"))
        XCTAssertTrue(dumped.contains("TRIGGER=scheduled"))
        XCTAssertTrue(dumped.contains("/opt/homebrew/bin"))
        XCTAssertTrue(dumped.contains(fakeHome.path + "/.local/bin"))
        XCTAssertTrue(dumped.contains("repo"))

        // Manual trigger value
        let manualResult = await FeishuSchedulePreconditionRunner.run(
            script: #"[[ "$FUGUE_SCHEDULE_TRIGGER" == "manual" ]] && echo 1 || echo "wrong trigger: $FUGUE_SCHEDULE_TRIGGER""#,
            workingDirectory: workDir.path,
            taskID: "task-abc-123",
            taskName: "Morning Brief",
            fireAt: fireAt,
            triggerKind: .manual,
            homeDirectory: fakeHome.path
        )
        XCTAssertEqual(manualResult, .pass)
    }

    func testPreconditionRunnerSkipFirstLineTruncationAndEmptyOutput() async {
        let fireAt = shanghaiDate(2026, 12, 1, 8, 0)

        let skipMulti = await FeishuSchedulePreconditionRunner.run(
            script: #"printf 'skip: already ran today\nsecond line ignored\n'"#,
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "Brief",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        XCTAssertEqual(skipMulti, .skip(detail: "skip: already ran today"))

        let skipZero = await FeishuSchedulePreconditionRunner.run(
            script: "echo 0",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "Brief",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        XCTAssertEqual(skipZero, .skip(detail: "0"))

        let longText = String(repeating: "a", count: 260)
        let skipLong = await FeishuSchedulePreconditionRunner.run(
            script: "printf '%s\\n' '\(longText)'",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "Brief",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        if case .skip(let detail) = skipLong {
            XCTAssertLessThanOrEqual(detail.count, 200)
            XCTAssertTrue(detail.hasPrefix(String(repeating: "a", count: 50)))
            XCTAssertTrue(detail.hasSuffix("…"))
        } else {
            XCTFail("Expected .skip, got \(skipLong)")
        }

        let skipEmpty = await FeishuSchedulePreconditionRunner.run(
            script: ":",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "Brief",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        if case .skip(let detail) = skipEmpty {
            XCTAssertFalse(detail.isEmpty)
        } else {
            XCTFail("Expected .skip for empty output, got \(skipEmpty)")
        }
    }

    func testPreconditionRunnerFailuresMissingCwdNonZeroTimeoutKillsProcessGroupAndOutputLimit() async throws {
        let fireAt = shanghaiDate(2026, 12, 1, 8, 0)

        // 1. Missing working directory -> failed
        let missingCWD = await FeishuSchedulePreconditionRunner.run(
            script: "echo 1",
            workingDirectory: tempDir.appendingPathComponent("does-not-exist").path,
            taskID: "t1",
            taskName: "MissingDir",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        if case .failed(let detail) = missingCWD {
            XCTAssertTrue(detail.contains("does-not-exist"), detail)
        } else {
            XCTFail("Expected .failed for missing cwd, got \(missingCWD)")
        }

        // 2. Non-zero exit -> failed
        let nonZero = await FeishuSchedulePreconditionRunner.run(
            script: "echo 1; exit 7",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "NonZero",
            fireAt: fireAt,
            triggerKind: .scheduled
        )
        if case .failed(let detail) = nonZero {
            XCTAssertTrue(detail.contains("7"), detail)
        } else {
            XCTFail("Expected .failed for non-zero exit, got \(nonZero)")
        }

        // 3. Timeout kills entire process group (including grandchild `sleep 30`)
        let pidFile = tempDir.appendingPathComponent("grandchild.pid")
        let timeoutScript = """
        /bin/sleep 30 &
        child_pid=$!
        echo "$child_pid" > "\(pidFile.path)"
        wait "$child_pid"
        """
        let started = Date()
        let timedOut = await FeishuSchedulePreconditionRunner.run(
            script: timeoutScript,
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "Slow",
            fireAt: fireAt,
            triggerKind: .scheduled,
            timeout: 0.25
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3.0, "Timeout should abort promptly")
        if case .failed(let detail) = timedOut {
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("timed out"), detail)
        } else {
            XCTFail("Expected .failed on timeout, got \(timedOut)")
        }

        // Confirm grandchild process in the killed process group is dead.
        if let rawPID = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let childPID = pid_t(rawPID), childPID > 0 {
            // Brief grace for kernel to finalize SIGKILL delivery.
            var alive = true
            for _ in 0..<20 {
                if Darwin.kill(childPID, 0) != 0 && errno == ESRCH {
                    alive = false
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            if alive {
                _ = Darwin.kill(childPID, SIGKILL)
            }
            XCTAssertFalse(alive, "Grandchild process \(childPID) must be killed with the process group")
        } else {
            XCTFail("Timeout script did not write grandchild PID before timeout")
        }

        // 4. Combined stdout + stderr exceeding maxOutputBytes kills process group and fails.
        let stdoutOver = await FeishuSchedulePreconditionRunner.run(
            script: "head -c 1024 /dev/zero | tr '\\0' 'x'",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "LoudStdout",
            fireAt: fireAt,
            triggerKind: .scheduled,
            maxOutputBytes: 512
        )
        if case .failed(let detail) = stdoutOver {
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("output limit"), detail)
        } else {
            XCTFail("Expected .failed when stdout exceeds limit, got \(stdoutOver)")
        }

        let combinedOver = await FeishuSchedulePreconditionRunner.run(
            script: "head -c 300 /dev/zero | tr '\\0' 'a'; head -c 300 /dev/zero | tr '\\0' 'b' >&2",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "LoudCombined",
            fireAt: fireAt,
            triggerKind: .scheduled,
            maxOutputBytes: 512
        )
        if case .failed(let detail) = combinedOver {
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("output limit"), detail)
        } else {
            XCTFail("Expected .failed when stdout+stderr exceeds limit, got \(combinedOver)")
        }

        // Exact boundary (510 bytes stderr + "1\n" stdout = 512 bytes == maxOutputBytes) must pass.
        let exactLimitPass = await FeishuSchedulePreconditionRunner.run(
            script: "head -c 510 /dev/zero | tr '\\0' 'b' >&2; printf '1\\n'",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "ExactLimit",
            fireAt: fireAt,
            triggerKind: .scheduled,
            maxOutputBytes: 512
        )
        XCTAssertEqual(exactLimitPass, .pass)

        // 5. Background child holding stdout open after bash exits is reaped and does not hang.
        let orphanStart = Date()
        let orphanPass = await FeishuSchedulePreconditionRunner.run(
            script: "/bin/sleep 30 & echo 1",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "OrphanChild",
            fireAt: fireAt,
            triggerKind: .scheduled,
            timeout: 3.0
        )
        XCTAssertEqual(orphanPass, .pass)
        XCTAssertLessThan(Date().timeIntervalSince(orphanStart), 1.5)

        // 6. Running a precondition does not block MainActor.
        async let slowPass = FeishuSchedulePreconditionRunner.run(
            script: "/bin/sleep 0.2; echo 1",
            workingDirectory: tempDir.path,
            taskID: "t1",
            taskName: "NonBlocking",
            fireAt: fireAt,
            triggerKind: .scheduled,
            timeout: 3.0
        )
        let mainActorRanWhilePreconditionSlept = await MainActor.run { true }
        let nonBlockingResult = await slowPass
        XCTAssertTrue(mainActorRanWhilePreconditionSlept)
        XCTAssertEqual(nonBlockingResult, .pass)
    }

    func testPreconditionRealMigrationScriptMorningBriefStructure() async throws {
        // Mirrors /Users/developer/Documents/projects/AgentScratchpad/docs/fugue-schedule-migration/04-copilot-morning-brief.precondition.sh
        // using temp directories and deterministic env overrides for date/hour/week.
        let repoDir = tempDir.appendingPathComponent("copilot-repo", isDirectory: true)
        let ideasDir = repoDir.appendingPathComponent("ideas", isDirectory: true)
        let runsDir = tempDir.appendingPathComponent("brief-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: ideasDir, withIntermediateDirectories: true)
        try "# Placeholder idea\n".write(
            to: ideasDir.appendingPathComponent("01-notes.md"),
            atomically: true,
            encoding: .utf8
        )

        let script = """
        export LC_ALL=C
        week=${IDEAS_WEEK:-$(/bin/date +%G-W%V)}
        today=${BRIEF_DAY:-$(/bin/date +%F)}
        hour=${BRIEF_HOUR:-$(/bin/date +%H)}
        dir=${BRIEF_RUNS_DIR:-\(runsDir.path)}
        if [ -e "$dir/$today" ]; then echo "skip: brief already ran today"; exit 0; fi
        first=${IDEAS_FIRST_WEEK:-2026-W48}
        if [ "$hour" -lt 8 ] && ! [[ "$week" < "$first" ]] && ! /usr/bin/grep -Fqs "每周深挖（$week）" ideas/[0-9]*.md; then echo "skip: deep dive pending, brief moves to 08:30"; exit 0; fi
        /bin/mkdir -p "$dir"
        /usr/bin/find "$dir" -type f -mtime +30 -delete
        : > "$dir/$today"
        echo 1
        """

        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "IDEAS_WEEK": "2026-W49",
            "BRIEF_DAY": "2026-12-01",
            "BRIEF_HOUR": "07",
            "BRIEF_RUNS_DIR": runsDir.path,
            "IDEAS_FIRST_WEEK": "2026-W48"
        ]
        let fireAt = shanghaiDate(2026, 12, 1, 7, 30)

        // 1. At 07:30 before weekly deep dive exists -> skip, no marker file created.
        let firstAttempt = await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: repoDir.path,
            taskID: "brief-1",
            taskName: "Morning Brief",
            fireAt: fireAt,
            triggerKind: .scheduled,
            baseEnvironment: baseEnv
        )
        XCTAssertEqual(firstAttempt, .skip(detail: "skip: deep dive pending, brief moves to 08:30"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: runsDir.appendingPathComponent("2026-12-01").path))

        // 2. Once weekly deep dive is written into ideas/01-notes.md -> pass & create marker file!
        try "## 每周深挖（2026-W49）\nDone.\n".write(
            to: ideasDir.appendingPathComponent("01-notes.md"),
            atomically: true,
            encoding: .utf8
        )
        let secondAttempt = await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: repoDir.path,
            taskID: "brief-1",
            taskName: "Morning Brief",
            fireAt: fireAt,
            triggerKind: .scheduled,
            baseEnvironment: baseEnv
        )
        XCTAssertEqual(secondAttempt, .pass)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runsDir.appendingPathComponent("2026-12-01").path))

        // 3. Re-running later the same day (08:30) sees the marker file and skips.
        var laterEnv = baseEnv
        laterEnv["BRIEF_HOUR"] = "08"
        let thirdAttempt = await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: repoDir.path,
            taskID: "brief-1",
            taskName: "Morning Brief",
            fireAt: shanghaiDate(2026, 12, 1, 8, 30),
            triggerKind: .scheduled,
            baseEnvironment: laterEnv
        )
        XCTAssertEqual(thirdAttempt, .skip(detail: "skip: brief already ran today"))
    }

    // MARK: - 2. Engine, CLI, LocalControl, and Feishu `/schedule run --skip-precondition`

    @MainActor
    func testPreconditionIntegrationWithLedgerAndSkipPreconditionFlag() async throws {
        let currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        var dispatchCount = 0
        var sentAlerts: [FeishuScheduleFailureAlertContext] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            dispatchCount += 1
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.now = { currentTime }
        engine.failureAlertThresholdProvider = { 2 }
        engine.failureAlertSender = { ctx in
            sentAlerts.append(ctx)
            return true
        }

        // Task with real skipping precondition script
        let skipTask = try engine.addTask(
            name: "Gated Brief",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Run gated brief",
            deliveryMode: .notifyOnly,
            precondition: FeishuSchedulePrecondition(
                script: #"echo "skip: nothing new today""#,
                enabled: true
            )
        )

        // Scheduled tick -> skippedPrecondition, dispatcher NOT called, skipped+1, consecutiveFailures unchanged.
        var tasks = engine.store.tasks
        tasks[0].nextRunAt = currentTime
        engine.store.replaceTasks(tasks)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertEqual(engine.runs.first?.outcome, .skippedPrecondition)
        XCTAssertEqual(engine.runs.first?.detail, "skip: nothing new today")
        XCTAssertNil(engine.runs.first?.completedAt)
        var reloaded = try XCTUnwrap(engine.findTask(matching: skipTask.id))
        XCTAssertEqual(reloaded.stats.skipped, 1)
        XCTAssertEqual(reloaded.stats.failed, 0)
        XCTAssertEqual(reloaded.stats.consecutiveFailures, 0)

        // Manual run WITHOUT --skip-precondition STILL evaluates precondition -> skippedPrecondition.
        let manualSkip = try await runNow(engine, skipTask.id)
        XCTAssertEqual(manualSkip.outcome, .skippedPrecondition)
        XCTAssertEqual(dispatchCount, 0)
        reloaded = try XCTUnwrap(engine.findTask(matching: skipTask.id))
        XCTAssertEqual(reloaded.stats.skipped, 2)

        // Manual run WITH --skip-precondition bypasses precondition -> executes!
        let manualBypass = try await runNow(engine, skipTask.id, skipPrecondition: true)
        XCTAssertEqual(manualBypass.outcome, .completed)
        XCTAssertEqual(dispatchCount, 1)
        reloaded = try XCTUnwrap(engine.findTask(matching: skipTask.id))
        XCTAssertEqual(reloaded.stats.completed, 1)

        // Disabled precondition is bypassed even without skipPrecondition.
        _ = try engine.updateTask(idOrName: skipTask.id, patch: FeishuScheduledTaskPatch(precondition: .setEnabled(false)))
        let disabledRun = try await runNow(engine, skipTask.id)
        XCTAssertEqual(disabledRun.outcome, .completed)
        XCTAssertEqual(dispatchCount, 2)

        // Failing precondition (non-zero exit) increments failed & consecutiveFailures and triggers alert at threshold.
        _ = try engine.updateTask(
            idOrName: skipTask.id,
            patch: FeishuScheduledTaskPatch(precondition: .set(script: "exit 3", enabled: true))
        )
        let fail1 = try await runNow(engine, skipTask.id)
        XCTAssertEqual(fail1.outcome, .failed)
        XCTAssertEqual(dispatchCount, 2)
        XCTAssertTrue(sentAlerts.isEmpty)

        let fail2 = try await runNow(engine, skipTask.id)
        XCTAssertEqual(fail2.outcome, .failed)
        XCTAssertEqual(dispatchCount, 2)
        XCTAssertEqual(sentAlerts.count, 1)
        reloaded = try XCTUnwrap(engine.findTask(matching: skipTask.id))
        XCTAssertEqual(reloaded.stats.failed, 2)
        XCTAssertEqual(reloaded.stats.consecutiveFailures, 2)

        // CLI parser checks for `--skip-precondition`
        let parsedRun = try ControlCLIParser.parse(
            ["feishu", "schedule", "run", skipTask.shortID, "--skip-precondition", "--json"],
            environment: [:]
        )
        XCTAssertEqual(parsedRun.request.action, "schedule.run")
        XCTAssertEqual(parsedRun.request.args?["id"], .string(skipTask.shortID))
        XCTAssertEqual(parsedRun.request.args?["skip_precondition"], .bool(true))
        XCTAssertTrue(parsedRun.json)

        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "run", skipTask.shortID, "--skip-precondition=true"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "ls", "--skip-precondition"],
            environment: [:]
        ))

        // LocalControl & Feishu slash `/schedule run --skip-precondition` integration via coordinator
        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: basePrefs())
        defer { coordinator.stop() }
        let coordTask = try coordinator.addScheduledTask(
            name: "Slash Precond",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Notify me",
            target: .direct,
            deliveryMode: .notifyOnly,
            precondition: FeishuSchedulePrecondition(script: #"echo "skip: gated""#, enabled: true)
        )

        // LocalControl without skip_precondition -> skipped_precondition, 0 cards posted.
        let lcSkipped = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.run",
            args: ["id": coordTask.id],
            bridge: coordinator
        )()
        XCTAssertEqual((lcSkipped["run"] as? [String: Any])?["outcome"] as? String, "skipped_precondition")
        XCTAssertEqual(mock.postedCards.count, 0)

        // LocalControl with skip_precondition: true -> completed, 1 reminder card posted.
        let lcForced = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.run",
            args: ["id": coordTask.id, "skip_precondition": true],
            bridge: coordinator
        )()
        XCTAssertEqual((lcForced["run"] as? [String: Any])?["outcome"] as? String, "completed")
        XCTAssertEqual(mock.postedCards.count, 1)

        // Feishu `/schedule run <id>` -> skipped_precondition (only status reply card, NOT reminder card).
        let beforeSlashSkip = mock.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_skip",
            messageID: "om_slash_skip",
            chatID: "p2p_owner",
            chatType: "p2p",
            senderOpenID: "ou_owner_p3b",
            text: "/schedule run \(coordTask.shortID)"
        )))
        XCTAssertEqual(coordinator.scheduleEngine.runs.first?.outcome, .skippedPrecondition)
        XCTAssertEqual(mock.postedCards.count, beforeSlashSkip + 1) // status reply only

        // Feishu `/schedule run <id> --skip-precondition` -> completed (posts reminder card + status reply).
        let beforeSlashForce = mock.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_force",
            messageID: "om_slash_force",
            chatID: "p2p_owner",
            chatType: "p2p",
            senderOpenID: "ou_owner_p3b",
            text: "/schedule run \(coordTask.shortID) --skip-precondition"
        )))
        XCTAssertEqual(coordinator.scheduleEngine.runs.first?.outcome, .completed)
        XCTAssertEqual(mock.postedCards.count, beforeSlashForce + 2) // reminder card + status reply

        // Also accepts flag before ID: `/schedule run --skip-precondition <id>`
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_force_prefix",
            messageID: "om_slash_force_prefix",
            chatID: "p2p_owner",
            chatType: "p2p",
            senderOpenID: "ou_owner_p3b",
            text: "/schedule run --skip-precondition \(coordTask.shortID)"
        )))
        XCTAssertEqual(coordinator.scheduleEngine.runs.first?.outcome, .completed)
    }

    // MARK: - 3. Silent Mode

    @MainActor
    func testSilentModeSuppressesStartupCardsAndAutoBindAndLazilyCreatesTopicOnFirstSend() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "User Tab"
        ))

        let prefs = basePrefs(ownerOpenID: "ou_owner_silent")
        let (coordinator, mock, delivered) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }
        let fixedNow = shanghaiDate(2026, 12, 1, 7, 30)
        coordinator.scheduleEngine.now = { fixedNow }

        let task = try coordinator.addScheduledTask(
            name: "Silent Radar",
            trigger: .cron(expression: "30 7 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: "Check alerts and only notify if anomalies exist.",
            target: .direct,
            deliveryMode: .launchAgent,
            titleTemplate: "🛰️ {{name}} {{date}} #{{run}}",
            silent: true
        )

        let run = try await runNow(coordinator, task.id)
        XCTAssertEqual(run.outcome, .dispatched)
        XCTAssertNil(run.messageID, "Silent dispatch must not post a root card")
        let paneID = try XCTUnwrap(run.paneID)

        // Zero cards posted, zero bindings created, auto-bind suppressed!
        XCTAssertTrue(mock.postedCards.isEmpty)
        XCTAssertTrue(mock.repliedCards.isEmpty)
        XCTAssertNil(coordinator.topicStore.binding(for: paneID))
        XCTAssertTrue(coordinator.hasPendingSilentScheduledTopic(for: paneID))
        XCTAssertFalse(coordinator.syncEngine.mayCreateTopic(for: paneID))

        // Delivered command uses short file-backed invocation whose prompt file holds the exact silent prefix (English whatever the UI language, as the server's) and task prompt.
        let sentLaunch = try XCTUnwrap(delivered().first(where: { $0.paneID == paneID }))
        let extractedSilent = try extractLaunchPromptFile(from: sentLaunch.text)
        XCTAssertEqual(extractedSilent.prefix, "TZ='Asia/Shanghai' claude --")
        XCTAssertEqual(
            extractedSilent.contents,
            "This is a silent run: do not send progress messages. Use `fugue feishu send` to send a message only when the notification condition stated in the task is met.\n\nCheck alerts and only notify if anomalies exist."
        )

        // Running syncEngine tick must NOT auto-bind the silent pane even with autoBindAgentPanes == true.
        if let silentPane = model.panes[paneID] {
            silentPane.statuses["claude"] = ProgramStatus(
                id: "claude",
                state: 1,
                kind: 0,
                progress: -1,
                app: "Claude Code",
                message: "Working"
            )
        }
        await coordinator.tickStreamingLoop()
        XCTAssertTrue(mock.postedCards.isEmpty, "autoBindAgentPanes must not post cards for a silent scheduled pane")
        XCTAssertNil(coordinator.topicStore.binding(for: paneID))

        // First `fugue feishu send` from that pane lazily creates the topic root card with rendered title,
        // binds the pane in `.topic` layout, and sends the message inside the thread!
        let firstResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: ["text": .string("Anomaly detected: latency spike")],
            paneID: paneID,
            coordinator: coordinator
        )
        XCTAssertEqual(mock.postedCards.count, 1, "First send must post exactly one topic root card")
        let postedRoot = try XCTUnwrap(mock.postedCards.first)
        XCTAssertEqual(postedRoot.receiveID, "ou_owner_silent")
        XCTAssertEqual(postedRoot.receiveType, "open_id")
        let rootJSON = String(decoding: postedRoot.data, as: UTF8.self)
        XCTAssertTrue(rootJSON.contains("🛰️ Silent Radar 2026-12-01 #1"), rootJSON)

        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: paneID))
        XCTAssertEqual(binding.scheduledTaskID, task.id)
        XCTAssertEqual(binding.activeLayout, .topic)
        XCTAssertEqual(binding.customTopicTitle, "🛰️ Silent Radar 2026-12-01 #1")
        XCTAssertFalse(coordinator.hasPendingSilentScheduledTopic(for: paneID))

        XCTAssertEqual(mock.repliedCards.count, 1, "First message must be sent into the newly created topic thread")
        XCTAssertEqual(mock.repliedCards.first?.rootID, binding.rootMessageID)
        XCTAssertEqual(firstResp["delivery"] as? String, "thread")
        XCTAssertEqual(firstResp["reply_to"] as? String, binding.rootMessageID)

        // Persisted run record and active run are updated with the materialized rootMessageID.
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run.id })?.messageID, binding.rootMessageID)
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first(where: { $0.runID == run.id })?.messageID, binding.rootMessageID)

        // Second `fugue feishu send` reuses the existing topic without posting a second root card.
        let secondResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: ["text": .string("Follow-up metrics")],
            paneID: paneID,
            coordinator: coordinator
        )
        XCTAssertEqual(mock.postedCards.count, 1, "Second send must NOT post another root card")
        XCTAssertEqual(mock.repliedCards.count, 2)
        XCTAssertEqual(mock.repliedCards.last?.rootID, binding.rootMessageID)
        XCTAssertEqual(secondResp["delivery"] as? String, "thread")
    }

    @MainActor
    func testSilentModeDedicatedGroupUsesTopicLayoutAndExplicitExternalChatDoesNotMaterializeTopic() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))

        // Even when global groupSessionLayout is `.flat`, scheduled silent topics MUST use `.topic` layout.
        let prefs = basePrefs(groupLayout: .flat)
        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: prefs, models: [model])
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { self.shanghaiDate(2026, 12, 1, 9, 0) }

        let task = try coordinator.addScheduledTask(
            name: "Group Silent",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Silent group check",
            target: .group(chatID: "oc_sched_silent_group"),
            titleTemplate: "🔔 {{name}}",
            silent: true
        )

        let run = try await runNow(coordinator, task.id)
        let paneID = try XCTUnwrap(run.paneID)
        XCTAssertTrue(mock.postedCards.isEmpty)

        // Explicit --chat sends directly to the external chat without materializing the silent scheduled topic.
        _ = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string("Direct ping"),
                "chat_id": .string("oc_external_chat")
            ],
            paneID: paneID,
            coordinator: coordinator
        )
        XCTAssertEqual(mock.postedCards.count, 1)
        XCTAssertEqual(mock.postedCards.last?.receiveID, "oc_external_chat")
        XCTAssertNil(coordinator.topicStore.binding(for: paneID))
        XCTAssertTrue(coordinator.hasPendingSilentScheduledTopic(for: paneID))

        // Subsequent normal `fugue feishu send` materializes the dedicated group topic in `.topic` layout.
        let groupSendResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: ["text": .string("Actual alert")],
            paneID: paneID,
            coordinator: coordinator
        )
        XCTAssertEqual(mock.postedCards.count, 2)
        XCTAssertEqual(mock.postedCards.last?.receiveID, "oc_sched_silent_group")
        XCTAssertEqual(mock.postedCards.last?.receiveType, "chat_id")
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: paneID))
        XCTAssertEqual(binding.activeLayout, .topic)
        XCTAssertEqual(binding.chatID, "oc_sched_silent_group")
        XCTAssertEqual(mock.repliedCards.count, 1)
        XCTAssertEqual(mock.repliedCards.last?.rootID, binding.rootMessageID)
        XCTAssertEqual(groupSendResp["delivery"] as? String, "thread")
    }

    @MainActor
    func testSilentModeLifecycleCompletionErrorClosedAndTimeoutWithoutTopicBinding() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))

        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        let (coordinator, mock, _) = makeCoordinatorHarness(prefs: basePrefs(), models: [model])
        defer { coordinator.stop() }
        coordinator.scheduleEngine.now = { currentTime }
        coordinator.scheduleEngine.maxRunHoursProvider = { 2 }

        let task = try coordinator.addScheduledTask(
            name: "Silent Probe",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Silent run",
            target: .direct,
            silent: true
        )

        // 1. Working (observed via $statuses Combine sink) -> Done => .completed with 0 Feishu cards!
        let run1 = try await runNow(coordinator, task.id)
        let pane1 = try XCTUnwrap(run1.paneID.flatMap { model.panes[$0] })
        pane1.statuses["claude"] = ProgramStatus(id: "claude", state: 1, kind: 0, progress: -1, app: "Claude Code", message: "")
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first?.hasObservedWorking, true)

        pane1.statuses["claude"] = ProgramStatus(id: "claude", state: 2, kind: 0, progress: -1, app: "Claude Code", message: "")
        currentTime = currentTime.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick()
        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty)
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run1.id })?.outcome, .completed)
        XCTAssertTrue(mock.postedCards.isEmpty)

        // 2. Error status on silent pane => .failed
        let run2 = try await runNow(coordinator, task.id)
        let pane2 = try XCTUnwrap(run2.paneID.flatMap { model.panes[$0] })
        pane2.statuses["claude"] = ProgramStatus(id: "claude", state: 4, kind: 0, progress: -1, app: "Claude Code", message: "boom")
        currentTime = currentTime.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run2.id })?.outcome, .failed)

        // 3. Pane closed before completion => .failed
        let run3 = try await runNow(coordinator, task.id)
        let pane3ID = try XCTUnwrap(run3.paneID)
        if let tab3 = model.tabs.first(where: { $0.paneIDs.contains(pane3ID) }) {
            model.closeTab(tab3.id)
        }
        currentTime = currentTime.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run3.id })?.outcome, .failed)

        // 4. Silent run exceeding scheduleMaxRunHours => .timedOut
        let run4 = try await runNow(coordinator, task.id)
        let pane4 = try XCTUnwrap(run4.paneID.flatMap { model.panes[$0] })
        pane4.statuses["claude"] = ProgramStatus(id: "claude", state: 1, kind: 0, progress: -1, app: "Claude Code", message: "")
        currentTime = currentTime.addingTimeInterval(2 * 3600 + 5)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run4.id })?.outcome, .timedOut)
    }

    // MARK: - 4. Tab Idle Auto-Close (Pure Function & Live Integration)

    func testTabCleanupPureDecisionCoversAllRulesAndBoundaries() {
        let base = shanghaiDate(2026, 12, 1, 10, 0)
        let after12h = base.addingTimeInterval(12 * 3600)
        let after11h59m = base.addingTimeInterval(12 * 3600 - 1)

        func makeInput(
            outcome: FeishuScheduleRunRecord.Outcome = .completed,
            isSchedulerCreated: Bool = true,
            paneCount: Int = 1,
            state: FeishuAgentActivityState? = .done,
            lastActivity: Date = base,
            now: Date = after12h,
            taskHours: Double? = nil,
            defaultHours: Double = 12,
            hasBusyForegroundProcess: Bool = false
        ) -> FeishuScheduleTabCleanupInput {
            FeishuScheduleTabCleanupInput(
                runOutcome: outcome,
                isSchedulerCreatedPane: isSchedulerCreated,
                paneCountInTab: paneCount,
                activityState: state,
                lastActivityAt: lastActivity,
                now: now,
                taskTabIdleCloseHours: taskHours,
                defaultTabIdleCloseHours: defaultHours,
                hasBusyForegroundProcess: hasBusyForegroundProcess
            )
        }

        // Eligible outcomes
        for outcome in [FeishuScheduleRunRecord.Outcome.completed, .failed, .timedOut, .interrupted] {
            XCTAssertEqual(FeishuScheduleTabCleanup.evaluate(makeInput(outcome: outcome)), .close)
        }
        // Ineligible outcomes
        for outcome in [
            FeishuScheduleRunRecord.Outcome.dispatched,
            .skippedCalendar,
            .skippedPrecondition,
            .skippedOverlap,
            .missed
        ] {
            XCTAssertEqual(
                FeishuScheduleTabCleanup.evaluate(makeInput(outcome: outcome)),
                .keep(.ineligibleOutcome)
            )
        }

        // Non-scheduler-created pane
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(isSchedulerCreated: false)),
            .keep(.notSchedulerCreatedPane)
        )

        // Multi-pane split tab (and 0-pane edge)
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(paneCount: 2)),
            .keep(.tabHasMultiplePanes)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(paneCount: 0)),
            .keep(.tabHasMultiplePanes)
        )

        // Busy activity states block closing; non-busy states allow closing
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(state: .working)),
            .keep(.busy(.working))
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(state: .blocked)),
            .keep(.busy(.blocked))
        )
        for nonBusy: FeishuAgentActivityState? in [.idle, .done, .error, .exited, nil] {
            XCTAssertEqual(FeishuScheduleTabCleanup.evaluate(makeInput(state: nonBusy)), .close)
        }

        // Threshold resolution & 0 disables auto-close
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(taskHours: 0, defaultHours: 12)),
            .keep(.disabled)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(taskHours: nil, defaultHours: 0)),
            .keep(.disabled)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(now: base.addingTimeInterval(2 * 3600), taskHours: 2, defaultHours: 12)),
            .close
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(now: after11h59m, taskHours: nil, defaultHours: 12)),
            .keep(.notIdleLongEnough(remaining: 1))
        )

        // Busy foreground process blocks closing; Working/Blocked remains more specific when both apply.
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(state: nil, hasBusyForegroundProcess: true)),
            .keep(.busyForegroundProcess)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(state: .done, hasBusyForegroundProcess: true)),
            .keep(.busyForegroundProcess)
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.evaluate(makeInput(state: .working, hasBusyForegroundProcess: true)),
            .keep(.busy(.working))
        )
        let busySnap = FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: 1,
            activityState: nil,
            lastActivityAt: base,
            hasBusyForegroundProcess: true
        )
        XCTAssertEqual(
            FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: base,
                snapshot: busySnap,
                now: after12h
            ),
            after12h
        )
    }

    @MainActor
    func testTabCleanupClosesIdleSchedulerTabRespectsActivitySplitBusyAndFinalizesTopic() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let userPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "User Workspace"
        ))

        var currentTime = shanghaiDate(2026, 12, 1, 9, 0)
        let (coordinator, _, _) = makeCoordinatorHarness(prefs: basePrefs(), models: [model])
        defer { coordinator.stop() }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
                label: label,
                focus: true
            )
        }
        coordinator.scheduleEngine.now = { currentTime }

        // Task A: closes after 2 idle hours.
        let taskA = try coordinator.addScheduledTask(
            name: "AutoClose Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Do work",
            target: .direct,
            tabIdleCloseHours: 2
        )
        // Task B: 0 disables auto-close.
        let taskB = try coordinator.addScheduledTask(
            name: "KeepOpen Task",
            trigger: .cron(expression: "0 10 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Stay open",
            target: .direct,
            tabIdleCloseHours: 0
        )

        let runA = try await runNow(coordinator, taskA.id)
        let paneAID = try XCTUnwrap(runA.paneID)
        let paneA = try XCTUnwrap(model.panes[paneAID])

        let runB = try await runNow(coordinator, taskB.id)
        let paneBID = try XCTUnwrap(runB.paneID)
        let paneB = try XCTUnwrap(model.panes[paneBID])

        // Transition both runs: working -> done so both settle as `.completed` and enter `settledTabs`.
        if var bA = coordinator.topicStore.binding(for: paneAID) {
            bA.activityState = .working
            bA.hasObservedTurnWorkingOrOutput = true
            bA.hasObservedForegroundAgent = true
            coordinator.topicStore.setBinding(bA, for: paneAID)
        }
        if var bB = coordinator.topicStore.binding(for: paneBID) {
            bB.activityState = .working
            bB.hasObservedTurnWorkingOrOutput = true
            bB.hasObservedForegroundAgent = true
            coordinator.topicStore.setBinding(bB, for: paneBID)
        }
        if var bA = coordinator.topicStore.binding(for: paneAID) {
            bA.activityState = .done
            coordinator.topicStore.setBinding(bA, for: paneAID)
        }
        if var bB = coordinator.topicStore.binding(for: paneBID) {
            bB.activityState = .done
            coordinator.topicStore.setBinding(bB, for: paneBID)
        }

        currentTime = currentTime.addingTimeInterval(60)
        paneA.lastActivityAt = currentTime
        paneB.lastActivityAt = currentTime
        await coordinator.scheduleEngine.tick()
        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty)
        XCTAssertEqual(coordinator.scheduleEngine.settledTabs.count, 2)

        // 1. After 1 hour (< 2h threshold): neither tab is closed.
        currentTime = currentTime.addingTimeInterval(3600)
        await coordinator.scheduleEngine.tick()
        XCTAssertFalse(paneA.isClosed)
        XCTAssertFalse(paneB.isClosed)

        // 2. Verify terminal input updates `pane.lastActivityAt` and `pane.lastUserInputAt`.
        let oldTimestamp = shanghaiDate(2026, 11, 1, 0, 0)
        paneA.lastActivityAt = oldTimestamp
        paneA.lastUserInputAt = nil
        _ = paneA.send(Data("ping".utf8))
        XCTAssertGreaterThan(paneA.lastActivityAt, oldTimestamp)
        XCTAssertNotNil(paneA.lastUserInputAt)

        // 3. Advance clock past 2h idle since settlement (3h total), but binding is `.working` -> MUST NOT close!
        currentTime = currentTime.addingTimeInterval(2 * 3600)
        paneA.lastActivityAt = currentTime.addingTimeInterval(-3 * 3600)
        paneA.lastUserInputAt = nil
        paneA.lastOutputAt = nil
        if var bA = coordinator.topicStore.binding(for: paneAID) {
            bA.activityState = .working
            coordinator.topicStore.setBinding(bA, for: paneAID)
        }
        await coordinator.scheduleEngine.tick()
        XCTAssertFalse(paneA.isClosed, "Working pane must not be closed")

        // 4. Past 2h idle, binding is `.blocked` -> MUST NOT close!
        if var bA = coordinator.topicStore.binding(for: paneAID) {
            bA.activityState = .blocked
            coordinator.topicStore.setBinding(bA, for: paneAID)
        }
        await coordinator.scheduleEngine.tick()
        XCTAssertFalse(paneA.isClosed, "Blocked pane must not be closed")

        // 5. Split paneA's tab (2 panes in tab) + `.done` -> MUST NOT close!
        if var bA = coordinator.topicStore.binding(for: paneAID) {
            bA.activityState = .done
            coordinator.topicStore.setBinding(bA, for: paneAID)
        }
        let tabA = try XCTUnwrap(model.tabs.first(where: { $0.paneIDs.contains(paneAID) }))
        model.selectTab(tabA.id)
        _ = model.split(
            .right,
            pane: paneAID,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            cwd: tempDir.path
        )
        let splitTabA = try XCTUnwrap(model.tabs.first(where: { $0.id == tabA.id }))
        XCTAssertEqual(splitTabA.paneIDs.count, 2)
        await coordinator.scheduleEngine.tick()
        XCTAssertFalse(paneA.isClosed, "Multi-pane tab must not be closed")

        // Close the added split sibling so tabA returns to 1 pane.
        let siblingID = try XCTUnwrap(splitTabA.paneIDs.first(where: { $0 != paneAID }))
        model.closePaneInTab(tabA.id, pane: siblingID)
        XCTAssertEqual(model.tabs.first(where: { $0.id == tabA.id })?.paneIDs.count, 1)

        // 6. Right after `.working`/`.blocked` returns to `.done`, the tab must NOT close immediately
        // because genuine busy activity just happened; after another 2h idle -> closes tab AND finalizes topic binding!
        await coordinator.scheduleEngine.tick()
        XCTAssertFalse(paneA.isClosed, "Tab that just finished working must not close immediately")

        currentTime = currentTime.addingTimeInterval(2 * 3600)
        paneA.lastActivityAt = currentTime.addingTimeInterval(-3 * 3600)
        paneB.lastActivityAt = currentTime.addingTimeInterval(-100 * 3600)
        await coordinator.scheduleEngine.tick()

        XCTAssertTrue(paneA.isClosed, "Idle scheduler-created tab must be closed")
        XCTAssertNil(model.panes[paneAID])
        XCTAssertNil(coordinator.topicStore.binding(for: paneAID), "Topic binding must be finalized on tab close")

        // Unrelated user tab and taskB (`tabIdleCloseHours == 0`) remain open!
        XCTAssertFalse(userPane.isClosed, "Unrelated user tab must never be closed")
        XCTAssertFalse(paneB.isClosed, "Task with tabIdleCloseHours == 0 must stay open")
    }

    @MainActor
    func testTabCleanupKeepsBusyForegroundCommandsEditorAndUnreportedAgentWhileClosingQuiescentAgentAndIdleShell() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let userPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "User Tab"
        ))

        // Symlink /bin/sleep under recognized names (`vim`, `claude`) so the real macOS kernel
        // process inspection (`tc_process_info_foreground` + `tc_process_describe`) sees them live.
        let fakeBinDir = tempDir.appendingPathComponent("fake-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
        let fakeVim = fakeBinDir.appendingPathComponent("vim")
        let fakeClaude = fakeBinDir.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: fakeVim.path, withDestinationPath: "/bin/sleep")
        try FileManager.default.createSymbolicLink(atPath: fakeClaude.path, withDestinationPath: "/bin/sleep")

        // (a) Continuous-output command (reviewer probe B).
        let loopPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-c", "while :; do echo building...; sleep 0.2; done"]),
            label: "⏰ Build Loop"
        ))
        // (b) Silent long-running command.
        let sleepPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sleep", "60"]),
            label: "⏰ Long Sleep"
        ))
        // (c) Open editor (`vim`), even with stale `.done` binding from an earlier agent turn.
        let vimPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: [fakeVim.path, "60"]),
            label: "⏰ Open Vim"
        ))
        // (d) Recognized agent (`claude`) with NO reported status.
        let unreportedAgentPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: [fakeClaude.path, "60"]),
            label: "⏰ Unreported Agent"
        ))
        // (e) Recognized agent (`claude`) explicitly reporting `.idle` via OSC status while status bar refreshes PTY output.
        let idleAgentPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: [fakeClaude.path, "60"]),
            label: "⏰ Idle Agent"
        ))
        // (f) Plain idle interactive shell at prompt.
        let idleShellPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "⏰ Idle Shell"
        ))

        // Wait briefly for spawned children to complete exec().
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let ready = [loopPane, sleepPane, vimPane, unreportedAgentPane, idleAgentPane, idleShellPane].allSatisfy { pane in
                pane.controlMetrics.pid > 0 && pane.liveForegroundProcessForAgentCheck() != nil
            }
            if ready,
               idleShellPane.liveForegroundProcessForAgentCheck()?.interactiveShell == true,
               vimPane.liveForegroundProcessForAgentCheck()?.program == "vim",
               unreportedAgentPane.liveForegroundProcessForAgentCheck()?.program == "claude",
               idleAgentPane.liveForegroundProcessForAgentCheck()?.program == "claude" {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let (coordinator, _, _) = makeCoordinatorHarness(prefs: basePrefs(), models: [model])
        defer { coordinator.stop() }
        let settledAt = shanghaiDate(2026, 12, 1, 9, 0)
        let evalAt = settledAt.addingTimeInterval(3 * 3600)
        coordinator.scheduleEngine.now = { evalAt }

        let task = try coordinator.addScheduledTask(
            name: "Foreground Guard Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            workingDirectory: tempDir.path,
            prompt: "Run",
            target: .direct,
            tabIdleCloseHours: 1
        )

        // Seed stale `.done` binding on the vim pane to verify live foreground process wins over stale topic state.
        coordinator.topicStore.setBinding(
            FeishuTopicBinding(
                paneID: vimPane.id,
                blockID: "block:" + vimPane.id.uuidString.lowercased(),
                rootMessageID: "om_vim_stale",
                streamingMessageID: "om_vim_stale",
                workspaceName: "WS",
                tabTitle: "Open Vim",
                agentName: "Claude Code",
                displayPath: tempDir.path,
                activityState: .done,
                lastSignature: "",
                lastUpdatedAt: settledAt,
                chatID: nil,
                chatType: "p2p",
                scheduledTaskID: task.id
            ),
            for: vimPane.id
        )

        // Explicit OSC Idle status on `idleAgentPane`, plus simulated continuous status-bar output refreshes.
        idleAgentPane.statuses = [
            "claude": ProgramStatus(id: "claude", state: 0, kind: 0, progress: -1, app: "claude", message: "Idle", since: settledAt)
        ]
        idleAgentPane.lastOutputAt = evalAt.addingTimeInterval(-1)
        idleAgentPane.lastUserInputAt = nil

        for (idx, pane) in [loopPane, sleepPane, vimPane, unreportedAgentPane, idleAgentPane, idleShellPane].enumerated() {
            pane.lastUserInputAt = nil
            coordinator.scheduleEngine.trackSettledTab(FeishuScheduleSettledTab(
                runID: "run-fg-\(idx)",
                taskID: task.id,
                rootMessageID: nil,
                paneID: pane.id,
                outcome: .completed,
                settledAt: settledAt,
                lastActivityAt: settledAt
            ))
        }

        XCTAssertTrue(coordinator.hasBusyForegroundProcessForCleanup(pane: loopPane))
        XCTAssertTrue(coordinator.hasBusyForegroundProcessForCleanup(pane: sleepPane))
        XCTAssertTrue(coordinator.hasBusyForegroundProcessForCleanup(pane: vimPane))
        XCTAssertTrue(coordinator.hasBusyForegroundProcessForCleanup(pane: unreportedAgentPane))
        XCTAssertFalse(coordinator.hasBusyForegroundProcessForCleanup(pane: idleAgentPane))
        XCTAssertFalse(coordinator.hasBusyForegroundProcessForCleanup(pane: idleShellPane))

        await coordinator.scheduleEngine.tick(at: evalAt)

        XCTAssertFalse(loopPane.isClosed, "Continuous-output command tab must stay open past idle hours")
        XCTAssertFalse(sleepPane.isClosed, "Silent sleep command tab must stay open past idle hours")
        XCTAssertFalse(vimPane.isClosed, "Open editor (vim) tab must stay open past idle hours even with stale Done binding")
        XCTAssertFalse(unreportedAgentPane.isClosed, "Unreported recognized agent tab must stay open past idle hours")
        XCTAssertTrue(idleAgentPane.isClosed, "Explicitly Idle agent with status-bar PTY output must still close on schedule")
        XCTAssertTrue(idleShellPane.isClosed, "Idle interactive shell tab must still close on schedule")
        XCTAssertFalse(userPane.isClosed, "Unrelated user tab must never be closed")
    }

    // MARK: - 5. Legacy JSON Backward Compatibility & Localization

    @MainActor
    func testLegacyJSONDecodingAndChineseLocalizationForP3bStrings() throws {
        // Legacy tasks JSON missing precondition, silent, tabIdleCloseHours, stats.
        let legacyTasksJSON = """
        [
          {
            "id": "legacy-p3b-1",
            "name": "Old Task",
            "prompt": "Check logs",
            "trigger": { "interval": { "minutes": 60 } }
          }
        ]
        """
        try legacyTasksJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedules.json"),
            atomically: true,
            encoding: .utf8
        )

        // Legacy runs JSON containing skipped_precondition alongside older minimal records.
        let legacyRunsJSON = """
        [
          {
            "detail": "skip: already ran",
            "finishedAt": "2026-11-30T08:00:00Z",
            "id": "run-precond-1",
            "outcome": "skipped_precondition",
            "startedAt": "2026-11-30T08:00:00Z",
            "taskID": "legacy-p3b-1",
            "taskName": "Old Task",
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
        let loaded = try XCTUnwrap(store.tasks.first)
        XCTAssertNil(loaded.precondition)
        XCTAssertFalse(loaded.silent)
        XCTAssertNil(loaded.tabIdleCloseHours)
        XCTAssertEqual(loaded.stats, .empty)
        XCTAssertEqual(store.runs.first?.outcome, .skippedPrecondition)
        XCTAssertEqual(store.runs.first?.detail, "skip: already ran")

        // Verify Simplified Chinese translations exist for new P3b strings.
        Localization.shared.set(.simplifiedChinese)
        XCTAssertNotEqual(L("Precondition returned empty output."), "Precondition returned empty output.")
        XCTAssertTrue(L(format: "Precondition exited with status %d.", 2).contains("2"))
        XCTAssertTrue(L(format: "Started %@ silently in %@", "Claude Code", "WS").contains("静默"))
    }
}
