import Combine
import Darwin
import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleLaunchReliabilityTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-launch-p10-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p10-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        let drained = expectation(description: "PTY fixtures reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        defaults.removeTestSuite(named: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func makeLongSpecialCharPrompt() -> String {
        let header = """
        这是周一到周五 09:00 的 NoteBook 笔记整理简报任务（含单引号 'single'、双引号 "double"、反引号与变量展开测试）：
        1. 命令：`hours=$([ "$(date +%u)" = 1 ] && echo 72 || echo 24); ~/.local/bin/notebook daily digest --since "$(date -u -v-${hours}H +%Y-%m-%dT%H:%M:%SZ)"`
        2. 禁止展开：$HOME / ${USER} / $(echo SHOULD_NOT_EXECUTE) / `echo BACKTICK_NOT_EXECUTED` / \\n \\\\ 'a'\\''b'
        3. 引号组合："nested 'single' inside double" 与 'nested "double" inside single'
        """
        var body = header
        var idx = 1
        while body.utf8.count < 4200 {
            body += "\n第 \(idx) 条规则：检查 `notebook rules` 输出并按 '--text \"原样保留 $VAR 与 $(cmd)\"' 处理，不要改写。"
            idx += 1
        }
        return body
    }

    private func posixMode(of path: String) throws -> mode_t {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        return st.st_mode & 0o777
    }

    private func basePrefs(ownerOpenID: String = "ou_owner_p10") -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p10"
        prefs.appSecret = "sec_p10"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        return prefs
    }

    private func withEnvironment(_ values: [String: String], run: () async throws -> Void) async rethrows {
        let previous = ProcessInfo.processInfo.environment
        for (key, value) in values { setenv(key, value, 1) }
        defer {
            for key in values.keys {
                if let value = previous[key] { setenv(key, value, 1) }
                else { unsetenv(key) }
            }
        }
        try await run()
    }

    // MARK: - 1. Prompt File Storage, Escaping, Permissions, Length & 24h Cleanup

    func testPromptFileStoreLongMultilineSpecialCharsPermissionsAndCleanup() throws {
        let prompt = makeLongSpecialCharPrompt()
        XCTAssertGreaterThan(prompt.utf8.count, 4000)

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        // Directory path intentionally contains BOTH spaces and a single quote.
        let promptDir = tempDir.appendingPathComponent("launch prompt's dir with spaces", isDirectory: true)
        let store = FeishuLaunchPromptStore(
            directoryURL: promptDir,
            maxAge: FeishuLaunchPromptStore.defaultMaxAge,
            now: { baseTime }
        )

        // Seed an expired (>24h) file and a recent (<24h) file before launching.
        try store.ensureDirectory()
        XCTAssertEqual(try posixMode(of: promptDir.path), 0o700)

        let expiredURL = promptDir.appendingPathComponent("expired-old.txt")
        let recentURL = promptDir.appendingPathComponent("recent-keep.txt")
        try Data("old".utf8).write(to: expiredURL)
        try Data("recent".utf8).write(to: recentURL)
        try FileManager.default.setAttributes(
            [.modificationDate: baseTime.addingTimeInterval(-(24 * 3600 + 60))],
            ofItemAtPath: expiredURL.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: baseTime.addingTimeInterval(-(23 * 3600))],
            ofItemAtPath: recentURL.path
        )

        let fileURL = try store.writePromptAndCleanup(prompt, referenceDate: baseTime)

        // Verify cleanup removed only >24h old file.
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path), "Files older than 24h must be deleted on launch")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentURL.path), "Files younger than 24h must be preserved")

        // Verify 0600 file permissions and byte-for-byte identical contents.
        XCTAssertEqual(try posixMode(of: fileURL.path), 0o600)
        let savedBytes = try Data(contentsOf: fileURL)
        XCTAssertEqual(savedBytes, Data(prompt.utf8), "Prompt file content must match original prompt byte-for-byte")

        // Verify escaped path handles space and single quote cleanly inside "$(/bin/cat '...')".
        let expectedPathExpr = CodingAgent.promptFileShellExpression(path: fileURL.path)
        XCTAssertTrue(expectedPathExpr.contains("launch prompt'\\''s dir with spaces"), expectedPathExpr)
        XCTAssertTrue(expectedPathExpr.hasPrefix("\"$(/bin/cat '"))
        XCTAssertTrue(expectedPathExpr.hasSuffix("')\""))

        // Verify ALL CodingAgent cases produce short (<512 bytes) launch commands referencing the prompt file.
        for agent in CodingAgent.allCases {
            let cmd = agent.buildLaunchCommandLine(
                model: "haiku",
                effort: "high",
                fastMode: true,
                promptFilePath: fileURL.path
            )
            XCTAssertLessThan(cmd.utf8.count, 512, "Launch command for \(agent.rawValue) exceeded 512 bytes: \(cmd.utf8.count)")
            XCTAssertTrue(cmd.contains(expectedPathExpr), "Launch command for \(agent.rawValue) must pass prompt file: \(cmd)")
            XCTAssertFalse(cmd.contains("SHOULD_NOT_EXECUTE"), "Raw prompt body must not be inlined for \(agent.rawValue)")
        }

        // Verify resumable agents' resumeCommand also produces short (<512 bytes) file-backed commands.
        let sessionID = "123e4567-e89b-42d3-a456-426614174000"
        for agent in [CodingAgent.claude, .codex, .traex, .agy, .cursor] {
            let resume = try XCTUnwrap(agent.resumeCommand(sessionID: sessionID, promptFilePath: fileURL.path))
            XCTAssertLessThan(resume.utf8.count, 512, "Resume command for \(agent.rawValue) exceeded 512 bytes")
            XCTAssertTrue(resume.contains(expectedPathExpr), resume)
        }
    }

    // MARK: - 2. Real zsh -f and /bin/sh PTY Integration Tests

    func testRealZshAndShPTYReceiveExactLongSpecialCharPromptFromShortCommand() throws {
        let prompt = makeLongSpecialCharPrompt()
        XCTAssertGreaterThan(prompt.utf8.count, 4000)

        let promptDir = tempDir.appendingPathComponent("pty prompt's space dir", isDirectory: true)
        let store = FeishuLaunchPromptStore(directoryURL: promptDir)
        let fileURL = try store.writePrompt(prompt)

        // Create probe executables (`claude` and `agy`) in a dedicated bin directory so the exact
        // generated short command line executes unmodified inside real PTY shells.
        let binDir = tempDir.appendingPathComponent("probe-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let claudeProbe = binDir.appendingPathComponent("claude")
        let claudeScript = """
        #!/bin/sh
        while [ $# -gt 1 ]; do shift; done
        /usr/bin/printf '%s' "$1" > "$PROBE_OUT"
        """
        try claudeScript.write(to: claudeProbe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeProbe.path)

        let agyProbe = binDir.appendingPathComponent("agy")
        let agyScript = """
        #!/bin/sh
        while [ $# -gt 0 ]; do
            if [ "$1" = "-i" ]; then
                shift
                /usr/bin/printf '%s' "$1" > "$PROBE_OUT"
                exit 0
            fi
            shift
        done
        exit 1
        """
        try agyScript.write(to: agyProbe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agyProbe.path)

        let claudeCmd = CodingAgent.claude.buildLaunchCommandLine(model: "haiku", promptFilePath: fileURL.path)
        let agyCmd = CodingAgent.agy.buildLaunchCommandLine(model: "gemini-4-carbon", effort: "high", promptFilePath: fileURL.path)
        XCTAssertLessThan(claudeCmd.utf8.count, 512)
        XCTAssertLessThan(agyCmd.utf8.count, 512)

        func verifyInRealPTY(shellArgs: [String], command: String, setupLine: String?, label: String) throws {
            let outFile = tempDir.appendingPathComponent("out-\(label)-\(UUID().uuidString).txt")
            let pane = try TerminalPane(
                cwd: "/private/tmp",
                launchCommand: TerminalLaunchCommand(arguments: shellArgs),
                environmentOverrides: [
                    "PATH": "\(binDir.path):/usr/bin:/bin",
                    "PROBE_OUT": outFile.path,
                    "HISTFILE": "/dev/null"
                ]
            )
            defer { pane.close() }

            let marker = "P10_PTY_DONE_" + UUID().uuidString
            let done = expectation(description: "PTY \(label) completed probe command")
            let sub = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in done.fulfill() }
            defer { sub.cancel() }

            if let setupLine {
                pane.send(Data((setupLine + "\n").utf8))
            }
            pane.send(Data("\(command); /usr/bin/printf '\\033]2;\(marker)\\007'\n".utf8))
            wait(for: [done], timeout: 10)

            let received = try Data(contentsOf: outFile)
            XCTAssertEqual(received, Data(prompt.utf8), "PTY \(label) probe argument must match original prompt byte-for-byte")
        }

        // 1. Real zsh -f with a hostile `alias cat=...` to prove `/bin/cat` bypasses shell aliases.
        try verifyInRealPTY(
            shellArgs: ["/bin/zsh", "-f", "-i"],
            command: claudeCmd,
            setupLine: "alias cat='echo WRONG_CAT_ALIAS'",
            label: "zsh-claude"
        )
        try verifyInRealPTY(
            shellArgs: ["/bin/zsh", "-f", "-i"],
            command: agyCmd,
            setupLine: nil,
            label: "zsh-agy"
        )

        // 2. Real POSIX /bin/sh.
        try verifyInRealPTY(
            shellArgs: ["/bin/sh", "-i"],
            command: claudeCmd,
            setupLine: nil,
            label: "sh-claude"
        )
    }

    // MARK: - 3. Shell Readiness Wait (Probe, Timeout Fallback & Real Slow .zshrc)

    @MainActor
    func testShellReadinessWaitsBeforeTypingAndProceedsAfterTimeoutAndRealSlowZshrc() async throws {
        // Subtest A & B: Deterministic probe wait + timeout fallback with fake clock.
        do {
            let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
            defer { model.closeAll() }
            let paneA = try XCTUnwrap(model.newTab(
                cwd: tempDir.path,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
            ))

            let mock = MockFeishuMessaging()
            let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [model] })
            defer { coordinator.stop() }
            coordinator.setPreferences(basePrefs())

            var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
            var deliveredAt: [Date] = []
            coordinator.launchClock = { fakeNow }
            coordinator.launchSleep = { dt in fakeNow = fakeNow.addingTimeInterval(dt) }
            coordinator.textDeliveryObserver = { _, _, _ in deliveredAt.append(fakeNow) }
            coordinator.agentStartupCheckProvider = { _ in true }

            var polls = 0
            coordinator.shellReadinessTimeout = 20.0
            coordinator.shellReadinessPollInterval = 1.0
            coordinator.shellReadinessProbe = { _ in
                polls += 1
                return polls >= 4 // Ready after 3 sleeps (= +3.0s).
            }

            let launched = await coordinator.topicSharing.launchAgentAndBindTopic(
                selectedAgent: .claude,
                resolvedModel: "haiku",
                resolvedEffort: nil,
                resolvedFastMode: false,
                effectiveLaunchPrompt: "hello ready",
                effectivePendingPrompt: "hello ready",
                targetPane: paneA,
                targetSession: model,
                chatID: "",
                chatType: "p2p",
                requesterOpenID: "ou_owner_p10",
                messageID: "",
                baselineCleanLines: [],
                desiredTabLabel: "Test"
            )
            XCTAssertNotNil(launched)
            XCTAssertEqual(polls, 4)
            XCTAssertEqual(deliveredAt.count, 1)
            XCTAssertEqual(deliveredAt[0].timeIntervalSince(Date(timeIntervalSince1970: 1_800_000_000)), 3.0, accuracy: 0.001)

            // Subtest B: Timeout (20s) still proceeds to type the launch command.
            let paneB = try XCTUnwrap(model.newTab(
                cwd: tempDir.path,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
            ))
            let timeoutStart = fakeNow
            coordinator.shellReadinessProbe = { _ in false }
            let launchedAfterTimeout = await coordinator.topicSharing.launchAgentAndBindTopic(
                selectedAgent: .claude,
                resolvedModel: "haiku",
                resolvedEffort: nil,
                resolvedFastMode: false,
                effectiveLaunchPrompt: "proceed after timeout",
                effectivePendingPrompt: "proceed after timeout",
                targetPane: paneB,
                targetSession: model,
                chatID: "",
                chatType: "p2p",
                requesterOpenID: "ou_owner_p10",
                messageID: "",
                baselineCleanLines: [],
                desiredTabLabel: "Timeout"
            )
            XCTAssertNotNil(launchedAfterTimeout)
            XCTAssertEqual(deliveredAt.count, 2)
            XCTAssertGreaterThanOrEqual(deliveredAt[1].timeIntervalSince(timeoutStart), 20.0)
        }

        // Subtest C: Real zsh pane with a slow `.zshrc` (`sleep 0.35`) emitting OSC 133;A only after init finishes.
        do {
            let zdotdir = tempDir.appendingPathComponent("slow-zdotdir", isDirectory: true)
            try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
            try "sleep 0.35\nPS1='slow-ready> '\nHISTFILE=/dev/null\n"
                .write(to: zdotdir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

            try await withEnvironment(["ZDOTDIR": zdotdir.path, "HISTFILE": "/dev/null"]) {
                let pane = try TerminalPane(cwd: "/private/tmp", shell: "/bin/zsh")
                defer { pane.close() }
                XCTAssertTrue(pane.expectsShellIntegrationPrompt)
                XCTAssertFalse(pane.hasObservedShellPrompt, "Prompt must not be observed while slow .zshrc is running")

                let mock = MockFeishuMessaging()
                let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
                defer { coordinator.stop() }
                coordinator.shellReadinessTimeout = 10.0
                coordinator.shellReadinessPollInterval = 0.03
                coordinator.shellReadinessSettleDelay = 0.02

                let start = Date()
                let ready = await coordinator.topicSharing.waitForShellReady(for: pane)
                let elapsed = Date().timeIntervalSince(start)
                XCTAssertTrue(ready, "waitForShellReady must observe OSC 133;A once slow .zshrc completes")
                XCTAssertTrue(pane.hasObservedShellPrompt)
                XCTAssertGreaterThanOrEqual(elapsed, 0.25, "Must wait for slow .zshrc rather than returning immediately")
            }
        }
    }

    // MARK: - 4. Launch Confirmation, Retry Enter & Scheduled vs Normal Handling

    @MainActor
    func testLaunchConfirmationRetriesEnterAndFailsScheduledRunWhenAgentNeverStarts() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))

        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.setPreferences(basePrefs())
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.terminalCaptureProvider = { _ in "user@mac % " }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/env", "-i", "PATH=/var/empty", "/bin/zsh", "-f"]),
                label: label,
                focus: true
            )
        }

        var fakeNow = Date(timeIntervalSince1970: 1_800_100_000)
        coordinator.scheduleEngine.now = { fakeNow }
        coordinator.launchClock = { fakeNow }
        coordinator.launchSleep = { dt in fakeNow = fakeNow.addingTimeInterval(dt) }
        coordinator.shellReadinessProbe = { _ in true }
        coordinator.agentLaunchConfirmTimeout = 20.0
        coordinator.agentLaunchConfirmPollInterval = 5.0
        coordinator.agentStartupCheckProvider = { _ in false }

        var keysSentByPane: [UUID: [String]] = [:]
        coordinator.keyDeliveryObserver = { paneID, keySpec in
            keysSentByPane[paneID, default: []].append(keySpec)
        }

        // A) Non-silent scheduled task: foreground stays shell -> retry Enter -> still shell -> failed!
        let task = try coordinator.addScheduledTask(
            name: "Stuck Shell Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            model: "haiku",
            workingDirectory: tempDir.path,
            prompt: makeLongSpecialCharPrompt(),
            target: .direct
        )

        let rawRun = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let run = try XCTUnwrap(rawRun)
        XCTAssertEqual(run.outcome, .dispatched)
        let paneID = try XCTUnwrap(run.paneID)

        await coordinator.waitForLaunchConfirmation(for: paneID)

        XCTAssertTrue(keysSentByPane[paneID]?.contains("enter") == true, "Must send retry Enter after first window expires")
        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty, "Failed launch must settle active run")
        let settled = try XCTUnwrap(coordinator.scheduleEngine.runs.first(where: { $0.id == run.id }))
        XCTAssertEqual(settled.outcome, .failed)
        XCTAssertEqual(settled.detail, L("Agent did not start."))

        let updatedTask = try XCTUnwrap(coordinator.findScheduledTask(matching: task.id))
        XCTAssertEqual(updatedTask.stats.failed, 1)
        XCTAssertEqual(updatedTask.stats.consecutiveFailures, 1)
        XCTAssertNil(coordinator.topicStore.binding(for: paneID), "Failed scheduled topic binding must be finalized")

        // Verify Simplified Chinese translation exists for failure detail.
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Agent did not start."), "Agent 未能启动。")
        Localization.shared.set(.english)

        // B) Silent scheduled task: foreground stays shell -> retry Enter -> still shell -> failed & cleaned up!
        let silentTask = try coordinator.addScheduledTask(
            name: "Stuck Silent Task",
            trigger: .cron(expression: "0 10 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: "Silent stuck check",
            target: .direct,
            silent: true
        )
        let rawSilentRun = await coordinator.runScheduledTaskNow(idOrName: silentTask.id)
        let silentRun = try XCTUnwrap(rawSilentRun)
        let silentPaneID = try XCTUnwrap(silentRun.paneID)

        await coordinator.waitForLaunchConfirmation(for: silentPaneID)

        XCTAssertTrue(keysSentByPane[silentPaneID]?.contains("enter") == true)
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == silentRun.id })?.outcome, .failed)
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == silentRun.id })?.detail, L("Agent did not start."))
        XCTAssertFalse(coordinator.hasPendingSilentScheduledTopic(for: silentPaneID))
        XCTAssertEqual(coordinator.findScheduledTask(matching: silentTask.id)?.stats.consecutiveFailures, 1)

        // C) Retry Enter succeeds in Window 2 -> agent runs and completes!
        var allowAgentInWindow2 = false
        coordinator.keyDeliveryObserver = { paneID, keySpec in
            keysSentByPane[paneID, default: []].append(keySpec)
            if keySpec == "enter" {
                allowAgentInWindow2 = true
                if let pane = model.panes[paneID] {
                    pane.statuses["claude"] = ProgramStatus(
                        id: "claude", state: 1, kind: 0, progress: -1, app: "Claude Code", message: "Working"
                    )
                }
            }
        }
        coordinator.agentStartupCheckProvider = { _ in allowAgentInWindow2 }

        let rawRetryRun = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let retryRun = try XCTUnwrap(rawRetryRun)
        let retryPaneID = try XCTUnwrap(retryRun.paneID)

        await coordinator.waitForLaunchConfirmation(for: retryPaneID)

        XCTAssertTrue(allowAgentInWindow2, "Retry Enter must have fired before Window 2 succeeded")
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first(where: { $0.runID == retryRun.id })?.hasObservedWorking, true)

        if let retryPane = model.panes[retryPaneID] {
            retryPane.statuses["claude"] = ProgramStatus(
                id: "claude", state: 2, kind: 0, progress: -1, app: "Claude Code", message: "Done"
            )
        }
        if var b = coordinator.topicStore.binding(for: retryPaneID) {
            b.activityState = .done
            coordinator.topicStore.setBinding(b, for: retryPaneID)
        }
        fakeNow = fakeNow.addingTimeInterval(30)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == retryRun.id })?.outcome, .completed)
        XCTAssertEqual(coordinator.findScheduledTask(matching: task.id)?.stats.consecutiveFailures, 0)

        // D) Normal (non-scheduled) Feishu session: retry Enter fires, still not started -> logs only, no scheduled failure!
        coordinator.agentStartupCheckProvider = { _ in false }
        let runsBeforeNormal = coordinator.scheduleEngine.runs.count
        let normalPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/env", "-i", "PATH=/var/empty", "/bin/zsh", "-f"])
        ))
        let normalLaunched = await coordinator.topicSharing.launchAgentAndBindTopic(
            selectedAgent: .claude,
            resolvedModel: nil,
            resolvedEffort: nil,
            resolvedFastMode: false,
            effectiveLaunchPrompt: "normal session test",
            effectivePendingPrompt: "normal session test",
            targetPane: normalPane,
            targetSession: model,
            chatID: "",
            chatType: "p2p",
            requesterOpenID: "ou_owner_p10",
            messageID: "",
            baselineCleanLines: [],
            desiredTabLabel: "Normal"
        )
        XCTAssertNotNil(normalLaunched)
        await coordinator.waitForLaunchConfirmation(for: normalPane.id)
        XCTAssertTrue(keysSentByPane[normalPane.id]?.contains("enter") == true)
        XCTAssertEqual(coordinator.scheduleEngine.runs.count, runsBeforeNormal, "Normal session must not alter schedule ledger")
    }

    // MARK: - 5. F10b: Shell-Only Output Never Falsely Completes; Observed Agent -> Idle Completes

    @MainActor
    func testF10bShellOnlyOutputNeverMarksCompletedAndAgentObservationCompletes() async throws {
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))

        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.setPreferences(basePrefs())
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.agentStartupTimeout = 45.0
        coordinator.shellReadinessProbe = { _ in true }
        // Disable confirmation monitor auto-fail here so we specifically test F10b sync + engine behavior.
        coordinator.agentStartupCheckProvider = { _ in true }

        var fakeNow = Date(timeIntervalSince1970: 1_800_200_000)
        coordinator.scheduleEngine.now = { fakeNow }

        var capturedText = ""
        coordinator.terminalCaptureProvider = { _ in capturedText }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/env", "-i", "PATH=/var/empty", "/bin/zsh", "-f"]),
                label: label,
                focus: true
            )
        }

        let task = try coordinator.addScheduledTask(
            name: "F10b Guard Task",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: "Verify F10b guard",
            target: .direct
        )

        // Part 1: Shell-only output (simulating truncated command echo + quote> prompt) -> NEVER completed!
        let rawRun1 = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let run1 = try XCTUnwrap(rawRun1)
        let pane1ID = try XCTUnwrap(run1.paneID)
        let pane1 = try XCTUnwrap(model.panes[pane1ID])
        try await waitForProcess(in: pane1)

        // Simulate shell printing truncated command and zsh prompt, causing syncEngine to see text change -> idle.
        capturedText = "developer@Mac % claude --model haiku $'truncated...\nquote> "
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: true, allowCreateTopic: false)
        if var b = coordinator.topicStore.binding(for: pane1ID) {
            b.hasObservedTurnWorkingOrOutput = true
            b.activityState = .working
            coordinator.topicStore.setBinding(b, for: pane1ID)
            b.activityState = .idle
            coordinator.topicStore.setBinding(b, for: pane1ID)
        }

        XCTAssertEqual(coordinator.probeScheduledRunPane(pane1ID), .awaitingAgent)
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first?.hasObservedWorking, false)

        // At +15s and +30s: MUST NOT falsely settle as `.completed`!
        fakeNow = fakeNow.addingTimeInterval(15)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.count, 1, "Shell-only output at +15s must not complete the run")
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run1.id })?.outcome, .dispatched)

        fakeNow = fakeNow.addingTimeInterval(15)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.count, 1, "Shell-only output at +30s must not complete the run")
        XCTAssertEqual(coordinator.scheduleEngine.runs.first(where: { $0.id == run1.id })?.outcome, .dispatched)

        // Past startup window (+50s >= 45s): MUST settle as `.failed` ("Agent did not start.")!
        fakeNow = fakeNow.addingTimeInterval(20)
        await coordinator.scheduleEngine.tick()
        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty)
        let settled1 = try XCTUnwrap(coordinator.scheduleEngine.runs.first(where: { $0.id == run1.id }))
        XCTAssertEqual(settled1.outcome, .failed)
        XCTAssertEqual(settled1.detail, L("Agent did not start."))
        XCTAssertEqual(coordinator.findScheduledTask(matching: task.id)?.stats.failed, 1)
        XCTAssertEqual(coordinator.findScheduledTask(matching: task.id)?.stats.completed, 0)

        // Part 2: Real agent observed (foreground agent process / OSC 7501 status) -> working -> idle => `.completed`!
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(cwd: cwd, command: .testAgent("claude"), label: label, focus: true)
        }
        let rawRun2 = await coordinator.runScheduledTaskNow(idOrName: task.id)
        let run2 = try XCTUnwrap(rawRun2)
        let pane2ID = try XCTUnwrap(run2.paneID)
        let pane2 = try XCTUnwrap(model.panes[pane2ID])
        try await waitForProcess(in: pane2)

        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane2))
        XCTAssertEqual(coordinator.probeScheduledRunPane(pane2ID), .activity(.working))

        fakeNow = fakeNow.addingTimeInterval(15)
        await coordinator.scheduleEngine.tick()
        XCTAssertEqual(coordinator.scheduleEngine.activeRuns.first(where: { $0.runID == run2.id })?.hasObservedWorking, true)

        if var b2 = coordinator.topicStore.binding(for: pane2ID) {
            b2.activityState = .idle
            coordinator.topicStore.setBinding(b2, for: pane2ID)
        }
        fakeNow = fakeNow.addingTimeInterval(15)
        await coordinator.scheduleEngine.tick()

        XCTAssertTrue(coordinator.scheduleEngine.activeRuns.isEmpty)
        let settled2 = try XCTUnwrap(coordinator.scheduleEngine.runs.first(where: { $0.id == run2.id }))
        XCTAssertEqual(settled2.outcome, .completed)
        XCTAssertEqual(coordinator.findScheduledTask(matching: task.id)?.stats.completed, 1)
        XCTAssertEqual(coordinator.findScheduledTask(matching: task.id)?.stats.consecutiveFailures, 0)
    }

    // MARK: - 6. Backward Compatibility for Persisted Active Runs JSON

    @MainActor
    func testLegacyActiveRunsJSONWithoutDispatchedAtDecodesCleanly() async throws {
        let paneID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_800_300_000)
        let iso = ISO8601DateFormatter().string(from: startedAt)
        let legacyActiveRunsJSON = """
        [
          {
            "runID": "run-legacy-active-1",
            "taskID": "task-legacy-1",
            "taskName": "Legacy Active",
            "paneID": "\(paneID.uuidString)",
            "startedAt": "\(iso)",
            "triggerKind": "scheduled",
            "hasObservedWorking": false
          }
        ]
        """
        try legacyActiveRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-active-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.activeRuns.count, 1)
        let loaded = try XCTUnwrap(store.activeRuns.first)
        XCTAssertEqual(loaded.runID, "run-legacy-active-1")
        XCTAssertNil(loaded.dispatchedAt)
        XCTAssertFalse(loaded.hasObservedWorking)

        // Engine falls back to `startedAt` when `dispatchedAt` is nil.
        var currentTime = startedAt.addingTimeInterval(50)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .dispatched)
        }
        engine.now = { currentTime }
        engine.agentStartupTimeout = 45.0
        engine.paneActivityProbe = { _ in .awaitingAgent }

        await engine.evaluateActiveRuns()
        XCTAssertTrue(engine.activeRuns.isEmpty)
        XCTAssertEqual(engine.runs.first?.outcome, .failed)
        XCTAssertEqual(engine.runs.first?.detail, L("Agent did not start."))
        currentTime = currentTime.addingTimeInterval(1)
        _ = currentTime
    }
}
