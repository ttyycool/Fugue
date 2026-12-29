import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

private final class NoOpFeishuTransport: FeishuLongConnectionTransport, @unchecked Sendable {
    var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
    var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
    func start(preferences: FeishuBridgePreferences) {}
    func stop() {}
}

private final class TerminateSelectorSpy: NSObject {
    var callCount = 0
    var onTerminate: (() -> Void)?

    @objc func terminate(_ sender: Any?) {
        callCount += 1
        onTerminate?()
    }
}

final class AppLifecycleKeepRunningTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("fugue-lifecycle-keep-running-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-lifecycle-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        defaults.removeTestSuite(named: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Pure Decision Function

    func testLastWindowClosedDecisionAllCases() {
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: true, activeScheduledTaskCount: 0),
            .keepRunning
        )
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: true, activeScheduledTaskCount: 4),
            .keepRunning
        )
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: false, activeScheduledTaskCount: 0),
            .terminate
        )
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: false, activeScheduledTaskCount: -2),
            .terminate
        )
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: false, activeScheduledTaskCount: 1),
            .askUser
        )
        XCTAssertEqual(
            AppDelegate.lastWindowClosedDecision(keepRunning: false, activeScheduledTaskCount: 5),
            .askUser
        )
    }

    // MARK: - Alert Copy & Outcome Mapping

    @MainActor
    func testLastWindowClosedAlertCopyAndOutcomes() {
        Localization.shared.set(.english)
        let singleAlert = LastWindowClosedConfirmation.makeAlert(activeTaskCount: 1)
        XCTAssertEqual(singleAlert.messageText, "Keep Fugue running in the background?")
        XCTAssertEqual(
            singleAlert.informativeText,
            "There is 1 active scheduled task. It will not run if you quit Fugue."
        )
        XCTAssertEqual(singleAlert.buttons.map(\.title), ["Keep Running in Background", "Quit"])
        XCTAssertTrue(singleAlert.showsSuppressionButton)
        XCTAssertEqual(singleAlert.suppressionButton?.title, "Always keep running in the background")

        let multiAlert = LastWindowClosedConfirmation.makeAlert(activeTaskCount: 3)
        XCTAssertEqual(
            multiAlert.informativeText,
            "There are 3 active scheduled tasks. They will not run if you quit Fugue."
        )

        Localization.shared.set(.simplifiedChinese)
        let zhSingleAlert = LastWindowClosedConfirmation.makeAlert(activeTaskCount: 1)
        XCTAssertEqual(zhSingleAlert.informativeText, "还有 1 个启用中的定时任务，退出后它们不会执行。")
        XCTAssertEqual(zhSingleAlert.buttons.map(\.title), ["在后台继续运行", "退出"])
        XCTAssertEqual(zhSingleAlert.suppressionButton?.title, "以后都在后台继续运行")

        let zhMultiAlert = LastWindowClosedConfirmation.makeAlert(activeTaskCount: 3)
        XCTAssertEqual(zhMultiAlert.informativeText, "还有 3 个启用中的定时任务，退出后它们不会执行。")

        XCTAssertEqual(
            LastWindowClosedConfirmation.outcome(response: .alertFirstButtonReturn, suppressionChecked: false),
            LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: false)
        )
        XCTAssertEqual(
            LastWindowClosedConfirmation.outcome(response: .alertFirstButtonReturn, suppressionChecked: true),
            LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: true)
        )
        XCTAssertEqual(
            LastWindowClosedConfirmation.outcome(response: .alertSecondButtonReturn, suppressionChecked: false),
            LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
        )
        XCTAssertEqual(
            LastWindowClosedConfirmation.outcome(response: .alertSecondButtonReturn, suppressionChecked: true),
            LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false),
            "Choosing Quit must not enable keep-running even if the suppression checkbox was ticked"
        )
    }

    // MARK: - Preference Persistence, Legacy Compatibility & Sync

    func testKeepRunningPreferenceDefaultsFalsePersistsAndSyncsAcrossStores() {
        // Simulate legacy UserDefaults written before keepRunningAfterLastWindowClosed existed.
        defaults.set(false, forKey: "showWindowOnLaunch")
        XCTAssertNil(defaults.object(forKey: WorkspacePreferencesStore.keepRunningAfterLastWindowClosedKey))

        let storeA = WorkspacePreferencesStore(defaults: defaults)
        let storeB = WorkspacePreferencesStore(defaults: defaults)
        defer {
            storeA.close()
            storeB.close()
        }

        XCTAssertFalse(storeA.showWindowOnLaunch, "Legacy showWindowOnLaunch remains readable")
        XCTAssertFalse(storeA.keepRunningAfterLastWindowClosed, "Default value must be false")
        XCTAssertFalse(storeB.keepRunningAfterLastWindowClosed)
        XCTAssertFalse(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: WorkspacePreferencesStore.localInteractionPreferencesDidChange,
            object: defaults,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        storeA.keepRunningAfterLastWindowClosed = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(storeB.keepRunningAfterLastWindowClosed, "Shared store must sync via notification")
        XCTAssertEqual(notifications, 1, "Other stores applying shared preference must not echo notifications")

        // New store reading back from persisted defaults.
        let reopened = WorkspacePreferencesStore(defaults: defaults)
        defer { reopened.close() }
        XCTAssertTrue(reopened.keepRunningAfterLastWindowClosed)

        // Turning it back off persists cleanly.
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertTrue(model.keepRunningAfterLastWindowClosed)
        model.keepRunningAfterLastWindowClosed = false
        XCTAssertFalse(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))

        let reopenedOff = WorkspacePreferencesStore(defaults: defaults)
        defer { reopenedOff.close() }
        XCTAssertFalse(reopenedOff.keepRunningAfterLastWindowClosed)
    }

    func testSettingsSearchPaletteKeywordsAndChineseLocalization() {
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(
            L("Keep running after the last window closes"),
            "关闭最后一个窗口后继续在后台运行"
        )
        XCTAssertEqual(
            L("Enable Keep Running After Last Window Closes"),
            "启用关闭最后一个窗口后继续在后台运行"
        )
        XCTAssertEqual(
            L("Disable Keep Running After Last Window Closes"),
            "停用关闭最后一个窗口后继续在后台运行"
        )

        let nav = SettingsNavigation()
        nav.query = "关闭最后一个窗口"
        XCTAssertTrue(nav.results.contains {
            $0.id == "keep-running-after-last-window-closed" && $0.page == .interface && $0.target == "startup"
        })
        Localization.shared.set(.english)
        nav.query = "keep running"
        XCTAssertTrue(nav.results.contains {
            $0.id == "keep-running-after-last-window-closed" && $0.page == .interface && $0.target == "startup"
        })

        let keywords = PaletteKeywords.forPin("toggleKeepRunningAfterLastWindowClosed")
        XCTAssertFalse(keywords.isEmpty)
        XCTAssertNotNil(
            PaletteSearch.score(
                title: "Enable Keep Running After Last Window Closes",
                keywords: keywords,
                query: "background scheduled"
            )
        )
    }

    // MARK: - ScheduleKeepAlive Controller

    func testScheduleKeepAliveBeginEndIdempotencyAndDeinitCleanup() {
        var begins: [(options: ProcessInfo.ActivityOptions, reason: String, token: NSObject)] = []
        var endedTokens: [NSObject] = []

        do {
            let keepAlive = ScheduleKeepAlive(
                reason: "Test schedule keep-alive",
                beginActivity: { options, reason in
                    let token = NSObject()
                    begins.append((options, reason, token))
                    return token
                },
                endActivity: { token in
                    if let obj = token as? NSObject {
                        endedTokens.append(obj)
                    }
                }
            )

            XCTAssertFalse(keepAlive.isActive)

            // Bridge disabled with active tasks -> must not begin.
            keepAlive.update(bridgeEnabled: false, activeTaskCount: 2)
            XCTAssertFalse(keepAlive.isActive)
            XCTAssertEqual(begins.count, 0)

            // Bridge enabled with 0 active tasks -> must not begin.
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 0)
            XCTAssertFalse(keepAlive.isActive)
            XCTAssertEqual(begins.count, 0)

            // Condition becomes true -> begins once with expected options.
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 1)
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(begins.count, 1)
            XCTAssertEqual(begins[0].options, .userInitiatedAllowingIdleSystemSleep)
            XCTAssertEqual(begins[0].reason, "Test schedule keep-alive")
            XCTAssertEqual(endedTokens.count, 0)

            // Repeated updates while condition stays true -> idempotent (no duplicate begin).
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 1)
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 5)
            keepAlive.updateActiveTaskCount(2)
            keepAlive.updateBridgeEnabled(true)
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(begins.count, 1)
            XCTAssertEqual(endedTokens.count, 0)

            // Active count drops to 0 -> ends exact token once.
            keepAlive.updateActiveTaskCount(0)
            XCTAssertFalse(keepAlive.isActive)
            XCTAssertEqual(endedTokens.count, 1)
            XCTAssertTrue(endedTokens[0] === begins[0].token)

            // Repeated end/false updates -> idempotent (no duplicate end).
            keepAlive.updateActiveTaskCount(0)
            keepAlive.updateBridgeEnabled(false)
            keepAlive.stop()
            XCTAssertEqual(endedTokens.count, 1)

            // Re-activating begins a fresh token; stopping bridge ends it even while tasks exist.
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 3)
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(begins.count, 2)

            keepAlive.updateBridgeEnabled(false)
            XCTAssertFalse(keepAlive.isActive)
            XCTAssertEqual(endedTokens.count, 2)
            XCTAssertTrue(endedTokens[1] === begins[1].token)

            // Leave active at end of scope so deinit cleanup is exercised.
            keepAlive.update(bridgeEnabled: true, activeTaskCount: 1)
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(begins.count, 3)
        }

        XCTAssertEqual(endedTokens.count, 3, "deinit must release any still-held activity token")
        XCTAssertTrue(endedTokens[2] === begins[2].token)
    }

    @MainActor
    func testFeishuBridgeCoordinatorHooksSyncScheduleKeepAlive() throws {
        var beginCount = 0
        var endCount = 0
        let transport = NoOpFeishuTransport()
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: MockFeishuMessaging(),
            transport: transport,
            modelsProvider: { [] }
        )
        coordinator.scheduleKeepAlive = ScheduleKeepAlive(
            beginActivity: { _, _ in
                beginCount += 1
                return NSObject()
            },
            endActivity: { _ in
                endCount += 1
            }
        )
        defer { coordinator.stop() }

        // Bridge disabled initially -> adding a task does not begin activity and active count reports 0.
        let task = try coordinator.addScheduledTask(
            name: "Daily Standup",
            trigger: .interval(minutes: 60),
            prompt: "Summarize updates",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 0)
        XCTAssertFalse(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(beginCount, 0)

        // Enabling bridge with credentials starts schedule engine & keep-alive.
        var enabledPrefs = FeishuBridgePreferences.standard
        enabledPrefs.enabled = true
        enabledPrefs.appID = "cli_keep_alive"
        enabledPrefs.appSecret = "secret_keep_alive"
        enabledPrefs.allowInboundControl = false
        enabledPrefs.webShellEnabled = false
        coordinator.setPreferences(enabledPrefs)

        XCTAssertEqual(coordinator.activeScheduledTaskCount, 1)
        XCTAssertTrue(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(beginCount, 1)
        XCTAssertEqual(endCount, 0)

        // Pausing the only active task releases keep-alive.
        XCTAssertNotNil(coordinator.setScheduledTaskPaused(true, idOrName: task.id))
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 0)
        XCTAssertFalse(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(endCount, 1)

        // Resuming the task acquires keep-alive again.
        XCTAssertNotNil(coordinator.setScheduledTaskPaused(false, idOrName: task.id))
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 1)
        XCTAssertTrue(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(beginCount, 2)

        // Stopping the coordinator releases keep-alive.
        coordinator.stop()
        XCTAssertFalse(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(endCount, 2)

        // Starting again re-acquires; deleting the last task releases.
        coordinator.startIfEnabled()
        XCTAssertTrue(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(beginCount, 3)

        XCTAssertNotNil(coordinator.deleteScheduledTask(idOrName: task.id))
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 0)
        XCTAssertFalse(coordinator.scheduleKeepAlive.isActive)
        XCTAssertEqual(endCount, 3)
    }

    // MARK: - AppDelegate Last Window Closed & Async Prompt

    func testAppDelegateLastWindowClosedBranchesAndNonInteractiveGuard() {
        let app = NSApplication.shared

        // 1. Preference enabled -> keep running without asking.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(true, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 2 }
            delegate.confirmLastWindowClosed = { _ in
                XCTFail("Must not ask when keepRunningAfterLastWindowClosed is true")
                return LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
            }
            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
        }

        // 2. Preference disabled & 0 active tasks -> terminate immediately without asking.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 0 }
            delegate.confirmLastWindowClosed = { _ in
                XCTFail("Must not ask when there are no active scheduled tasks")
                return LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: false)
            }
            XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
        }

        // 3. Preference disabled & active tasks > 0 -> ask asynchronously; keep running + remember sets preference true.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 3 }
            var askedCount: Int?
            var terminated = false
            delegate.confirmLastWindowClosed = { count in
                askedCount = count
                return LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: true)
            }
            delegate.terminateAfterLastWindowClosed = { terminated = true }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            XCTAssertNil(askedCount, "Prompt must be presented asynchronously")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(askedCount, 3)
            XCTAssertFalse(terminated)
            XCTAssertTrue(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))
        }

        // 4. Ask asynchronously -> user chooses Keep Running without checkbox -> stays false & does not terminate.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 1 }
            var askedCount: Int?
            var terminated = false
            delegate.confirmLastWindowClosed = { count in
                askedCount = count
                return LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = { terminated = true }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(askedCount, 1)
            XCTAssertFalse(terminated)
            XCTAssertFalse(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))
        }

        // 5. Ask asynchronously -> user chooses Quit -> invokes terminate and leaves preference false.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 2 }
            var terminated = false
            delegate.confirmLastWindowClosed = { _ in
                LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = { terminated = true }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(terminated)
            XCTAssertFalse(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))
        }

        // 6. Non-interactive debug execution modes must never present an alert.
        #if DEBUG
        for mode in [DebugExecutionMode.background, .passive] {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            delegate.debugExecutionMode = mode
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 2 }
            delegate.confirmLastWindowClosed = { _ in
                XCTFail("Must not prompt in \(mode.rawValue) execution mode")
                return LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: false)
            }
            XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        #endif
    }

    // MARK: - Dock Reopen After Last Window Closed

    func testDockReopenOpensNewWindowWhenKeepRunningIsOnAndRestoreIsOff() throws {
        let app = NSApplication.shared
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer {
            if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        }

        WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(true, in: defaults)
        SessionRestore.setEnabled(false, defaults: defaults)

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        #if DEBUG
        delegate.debugExecutionMode = .background
        #endif
        defer { for window in Array(delegate.windows) { window.close() } }

        let initial = delegate.createWorkspaceWindow(directory: tempDir.path)!
        XCTAssertEqual(delegate.windows.count, 1)
        initial.close()
        XCTAssertTrue(delegate.windows.isEmpty)
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))

        XCTAssertTrue(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
        XCTAssertEqual(delegate.windows.count, 1, "Clicking the Dock icon must open a new window when no saved session exists")
    }

    func testDockReopenRepeatedlyRestoresSavedSessionWhenKeepRunningIsOn() throws {
        let app = NSApplication.shared
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer {
            if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        }

        let dirA = tempDir.appendingPathComponent("alpha", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(true, in: defaults)
        SessionRestore.setEnabled(true, defaults: defaults)

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        #if DEBUG
        delegate.debugExecutionMode = .background
        #endif
        defer { for window in Array(delegate.windows) { window.close() } }

        let initial = delegate.createWorkspaceWindow(directory: dirA.path)!
        XCTAssertNotNil(initial.model.newTab(cwd: dirB.path))
        XCTAssertEqual(initial.model.tabs.count, 2)

        // Repeat close-last-window -> Dock reopen 3 times (> maximumUnconfirmedRestores = 2)
        // to confirm clean window close confirms the restore and does not drop the snapshot.
        for cycle in 1...3 {
            let current = try XCTUnwrap(delegate.windows.first)
            current.close()
            XCTAssertTrue(delegate.windows.isEmpty, "cycle \(cycle)")
            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app), "cycle \(cycle)")

            XCTAssertTrue(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false), "cycle \(cycle)")
            XCTAssertEqual(delegate.windows.count, 1, "cycle \(cycle)")
            let restored = try XCTUnwrap(delegate.windows.first)
            XCTAssertEqual(restored.model.tabs.count, 2, "cycle \(cycle) must restore both tabs")
        }
    }

    // MARK: - RunLoop Scheduling & Quit Deadlock Prevention (P12)

    func testAskUserSchedulesPromptAndTerminationViaRunLoopClosure() {
        let app = NSApplication.shared

        // 1. User chooses Quit: both prompt and termination go through scheduleOnMainRunLoop,
        //    never DispatchQueue.main.async or synchronous terminate.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 6 }

            var scheduled: [() -> Void] = []
            var promptCount = 0
            var terminateCount = 0
            delegate.scheduleOnMainRunLoop = { action in
                scheduled.append(action)
            }
            delegate.confirmLastWindowClosed = { count in
                XCTAssertEqual(count, 6)
                promptCount += 1
                return LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = {
                terminateCount += 1
            }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            // Duplicate close signal while prompt is pending must not queue a second prompt.
            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            XCTAssertEqual(scheduled.count, 1, "Prompt must be queued on scheduleOnMainRunLoop")
            XCTAssertEqual(promptCount, 0)
            XCTAssertEqual(terminateCount, 0)

            // Draining DispatchQueue.main must NOT fire the prompt or termination.
            let mainDrain1 = expectation(description: "main queue drained before prompt")
            DispatchQueue.main.async { mainDrain1.fulfill() }
            wait(for: [mainDrain1], timeout: 1.0)
            XCTAssertEqual(promptCount, 0, "Prompt must not run via DispatchQueue.main.async")
            XCTAssertEqual(terminateCount, 0)

            // Execute scheduled prompt -> chooses Quit -> queues termination on scheduleOnMainRunLoop.
            scheduled[0]()
            XCTAssertEqual(promptCount, 1)
            XCTAssertEqual(terminateCount, 0, "Quit must schedule termination via run loop, not synchronously")
            XCTAssertEqual(scheduled.count, 2, "Termination must be queued on scheduleOnMainRunLoop")

            // Draining DispatchQueue.main must NOT fire termination either.
            let mainDrain2 = expectation(description: "main queue drained before termination")
            DispatchQueue.main.async { mainDrain2.fulfill() }
            wait(for: [mainDrain2], timeout: 1.0)
            XCTAssertEqual(terminateCount, 0, "Termination must not run via DispatchQueue.main.async")

            // Execute scheduled termination.
            scheduled[1]()
            XCTAssertEqual(terminateCount, 1)
            XCTAssertFalse(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))
        }

        // 2. Active scheduled task count drops to 0 before prompt fires -> still schedules
        //    termination via scheduleOnMainRunLoop without presenting an alert.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            var activeCount = 2
            delegate.activeScheduledTaskCountProvider = { activeCount }

            var scheduled: [() -> Void] = []
            var promptCount = 0
            var terminateCount = 0
            delegate.scheduleOnMainRunLoop = { scheduled.append($0) }
            delegate.confirmLastWindowClosed = { _ in
                promptCount += 1
                return LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = { terminateCount += 1 }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            XCTAssertEqual(scheduled.count, 1)

            activeCount = 0
            scheduled[0]()
            XCTAssertEqual(promptCount, 0)
            XCTAssertEqual(terminateCount, 0, "Fallback .terminate branch must also schedule via run loop")
            XCTAssertEqual(scheduled.count, 2)

            scheduled[1]()
            XCTAssertEqual(terminateCount, 1)
        }

        // 3. Keep running + remember checkbox -> does not schedule termination and persists preference.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 1 }

            var scheduled: [() -> Void] = []
            var terminateCount = 0
            delegate.scheduleOnMainRunLoop = { scheduled.append($0) }
            delegate.confirmLastWindowClosed = { _ in
                LastWindowClosedPromptOutcome(shouldTerminate: false, rememberKeepRunning: true)
            }
            delegate.terminateAfterLastWindowClosed = { terminateCount += 1 }

            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            XCTAssertEqual(scheduled.count, 1)
            scheduled[0]()
            XCTAssertEqual(scheduled.count, 1, "Keep Running must not schedule termination")
            XCTAssertEqual(terminateCount, 0)
            XCTAssertTrue(WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults))
        }
    }

    func testDefaultRunLoopSchedulersRunOutsideMainDispatchQueue() {
        // 1. Default main-run-loop scheduler (`RunLoop.main.perform(inModes: [.default])`):
        //    even when enqueued from a DispatchQueue.main.async block, its body executes outside
        //    `_dispatch_main_queue_drain` so nested modal run loops still service DispatchQueue.main
        //    and @MainActor tasks.
        do {
            var ranSynchronouslyInsideMainQueueBlock = false
            var modalMainQueueServiced = false
            var modalMainActorServiced = false
            let finished = expectation(description: "defaultScheduleOnMainRunLoop completed")

            DispatchQueue.main.async {
                var ran = false
                AppDelegate.defaultScheduleOnMainRunLoop {
                    ran = true
                    XCTAssertTrue(Thread.isMainThread)
                    MainActor.assumeIsolated {
                        // Confirms MainActor.assumeIsolated succeeds from RunLoop.main.perform.
                    }
                    DispatchQueue.main.async {
                        modalMainQueueServiced = true
                    }
                    Task { @MainActor in
                        modalMainActorServiced = true
                    }
                    let deadline = Date().addingTimeInterval(1.0)
                    while (!modalMainQueueServiced || !modalMainActorServiced) && Date() < deadline {
                        _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                    }
                    finished.fulfill()
                }
                ranSynchronouslyInsideMainQueueBlock = ran
            }

            wait(for: [finished], timeout: 2.0)
            XCTAssertFalse(ranSynchronouslyInsideMainQueueBlock)
            XCTAssertTrue(modalMainQueueServiced, "DispatchQueue.main must remain live inside nested .modalPanel loop")
            XCTAssertTrue(modalMainActorServiced, "@MainActor tasks must remain live inside nested .modalPanel loop")
        }

        // 2. Default termination trigger (`perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)`):
        //    deferred onto the main run loop so its selector runs outside `_dispatch_main_queue_drain`.
        do {
            let spy = TerminateSelectorSpy()
            var ranSynchronouslyInsideMainQueueBlock = false
            var mainQueueServicedDuringTerminate = false
            var mainActorServicedDuringTerminate = false
            let finished = expectation(description: "defaultTerminateApplication selector invoked")

            spy.onTerminate = {
                XCTAssertTrue(Thread.isMainThread)
                DispatchQueue.main.async {
                    mainQueueServicedDuringTerminate = true
                }
                Task { @MainActor in
                    mainActorServicedDuringTerminate = true
                }
                let deadline = Date().addingTimeInterval(1.0)
                while (!mainQueueServicedDuringTerminate || !mainActorServicedDuringTerminate) && Date() < deadline {
                    _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                finished.fulfill()
            }

            DispatchQueue.main.async {
                AppDelegate.defaultTerminateApplication(spy)
                ranSynchronouslyInsideMainQueueBlock = spy.callCount > 0
            }

            wait(for: [finished], timeout: 2.0)
            XCTAssertFalse(ranSynchronouslyInsideMainQueueBlock)
            XCTAssertEqual(spy.callCount, 1)
            XCTAssertTrue(mainQueueServicedDuringTerminate, "DispatchQueue.main must drain during run-loop-scheduled terminate:")
            XCTAssertTrue(mainActorServicedDuringTerminate, "@MainActor tasks must drain during run-loop-scheduled terminate:")
        }
    }

    func testLastWindowQuitDeadlockReproductionOldMainQueueVsNewRunLoop() {
        let app = NSApplication.shared

        // Part A (Control — reproduces the build 263 deadlock):
        // Calling `applicationShouldTerminate` -> `.terminateLater` and entering AppKit's nested
        // run loop from inside a serial `DispatchQueue.main.async` block deadlocks both the
        // `@MainActor` Feishu shutdown finalizer and the `DispatchQueue.main.asyncAfter` deadline.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            delegate.shutdownFinalizationDeadline = 0.08
            delegate.feishuShutdownFinalizer = {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }

            var replied = false
            let unwoundReply = expectation(description: "reply fires only after serial main-queue block unwinds")
            delegate.replyToTermination = { _, allow in
                XCTAssertTrue(allow)
                replied = true
                unwoundReply.fulfill()
            }

            var decisionInsideMainQueue: NSApplication.TerminateReply?
            var repliedDuringNestedLoop = false
            let controlBlockDone = expectation(description: "control main-queue block finished")

            DispatchQueue.main.async {
                decisionInsideMainQueue = delegate.applicationShouldTerminate(app)
                // Spin nested RunLoop for 0.25s (> 10ms finalizer AND > 80ms deadline), simulating
                // AppKit's `-[NSApplication _shouldTerminate]` waiting for replyToApplicationShouldTerminate:.
                let probeEnd = Date().addingTimeInterval(0.25)
                while !replied && Date() < probeEnd {
                    _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                repliedDuringNestedLoop = replied
                controlBlockDone.fulfill()
            }

            wait(for: [controlBlockDone], timeout: 2.0)
            XCTAssertEqual(decisionInsideMainQueue, .terminateLater)
            XCTAssertFalse(
                repliedDuringNestedLoop,
                "Old DispatchQueue.main.async path must deadlock: neither @MainActor finalizer nor asyncAfter deadline can run while inside _dispatch_main_queue_drain"
            )
            // Once the serial main-queue block unwinds, the queued finalizer/deadline drains cleanly.
            wait(for: [unwoundReply], timeout: 2.0)
        }

        // Part B (Fixed flow — normal Feishu shutdown finalizer):
        // Even when `applicationShouldTerminateAfterLastWindowClosed` is triggered from a main-queue
        // block, both the modal alert and Quit termination run via RunLoop.main, so:
        // 1. Main-queue and @MainActor work keep running during the modal alert.
        // 2. `.terminateLater` finalizer completes and replies promptly inside the nested quit loop.
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 6 }
            delegate.shutdownFinalizationDeadline = 0.8

            var modalMainQueueServiced = false
            var modalMainActorServiced = false
            var finalizerCompleted = false
            var replied = false
            var repliedAllow: Bool?
            var terminateDecision: NSApplication.TerminateReply?
            let quitCompleted = expectation(description: "run-loop scheduled last-window quit completed")

            delegate.feishuShutdownFinalizer = {
                try? await Task.sleep(nanoseconds: 20_000_000)
                finalizerCompleted = true
            }
            delegate.replyToTermination = { _, allow in
                repliedAllow = allow
                replied = true
            }
            delegate.confirmLastWindowClosed = { count in
                XCTAssertEqual(count, 6)
                // Simulate NSAlert.runModal() running in .modalPanel mode while main-queue work arrives.
                DispatchQueue.main.async { modalMainQueueServiced = true }
                Task { @MainActor in modalMainActorServiced = true }
                let modalDeadline = Date().addingTimeInterval(1.0)
                while (!modalMainQueueServiced || !modalMainActorServiced) && Date() < modalDeadline {
                    _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                }
                return LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = {
                // Simulate AppKit's `NSApp.terminate(nil)` -> `applicationShouldTerminate` -> nested loop.
                let decision = delegate.applicationShouldTerminate(app)
                terminateDecision = decision
                if decision == .terminateLater {
                    let quitDeadline = Date().addingTimeInterval(1.5)
                    while !replied && Date() < quitDeadline {
                        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                    }
                }
                quitCompleted.fulfill()
            }

            let start = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            }

            wait(for: [quitCompleted], timeout: 3.0)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertTrue(modalMainQueueServiced, "Main queue must stay live while last-window confirmation is open")
            XCTAssertTrue(modalMainActorServiced, "@MainActor tasks must stay live while last-window confirmation is open")
            XCTAssertEqual(terminateDecision, .terminateLater)
            XCTAssertTrue(finalizerCompleted, "Feishu @MainActor shutdown finalizer must run to completion")
            XCTAssertTrue(replied, "replyToTermination must be invoked inside nested .terminateLater loop")
            XCTAssertEqual(repliedAllow, true)
            XCTAssertLessThan(elapsed, 0.8, "Finalizer should complete well before the fallback deadline")
        }

        // Part C (Fixed flow — hung finalizer hits bounded DispatchQueue.main.asyncAfter deadline):
        do {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(false, in: defaults)
            delegate.activeScheduledTaskCountProvider = { 2 }
            delegate.shutdownFinalizationDeadline = 0.1

            var taskCancelled = false
            var replied = false
            let deadlineQuitCompleted = expectation(description: "deadline fallback completed inside nested quit loop")

            delegate.feishuShutdownFinalizer = {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    taskCancelled = Task.isCancelled
                }
            }
            delegate.replyToTermination = { _, allow in
                XCTAssertTrue(allow)
                replied = true
            }
            delegate.confirmLastWindowClosed = { _ in
                LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
            }
            delegate.terminateAfterLastWindowClosed = {
                let decision = delegate.applicationShouldTerminate(app)
                XCTAssertEqual(decision, .terminateLater)
                let quitDeadline = Date().addingTimeInterval(1.5)
                while !replied && Date() < quitDeadline {
                    _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                deadlineQuitCompleted.fulfill()
            }

            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(app))

            wait(for: [deadlineQuitCompleted], timeout: 3.0)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertTrue(replied, "Deadline fallback must fire and reply inside nested .terminateLater loop")
            XCTAssertLessThan(elapsed, 1.0, "Deadline fallback must bound termination time")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(taskCancelled, "Hung finalizer task must be cancelled by the deadline")
        }
    }
}
