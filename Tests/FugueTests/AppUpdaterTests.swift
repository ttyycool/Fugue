import AppKit
import Sparkle
import XCTest
@testable import Fugue
import FugueTestDefaults

final class AppUpdaterTests: XCTestCase {
    func testVersionComparatorHandlesBuildNumbersAndSemVer() {
        XCTAssertTrue(AppUpdateVersionComparator.isVersion("138", newerThan: "137"))
        XCTAssertFalse(AppUpdateVersionComparator.isVersion("137", newerThan: "137"))
        XCTAssertFalse(AppUpdateVersionComparator.isVersion("136", newerThan: "137"))
        XCTAssertTrue(AppUpdateVersionComparator.isVersion("0.2.0", newerThan: "0.1.9"))
        XCTAssertTrue(AppUpdateVersionComparator.isVersion("1.0.1", newerThan: "1.0"))
        XCTAssertFalse(AppUpdateVersionComparator.isVersion("1.0.0", newerThan: "1.0"))
    }

    func testAppcastParserExtractsFirstItemVersionSignatureAndDescription() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>Fugue</title>
            <item>
              <title>Version 0.2.0 (150)</title>
              <description>Faster startup and cursor shader polish.</description>
              <enclosure
                url="https://lf3-cdn-tos.bytegoofy.com/obj/bucket/pid/sparkle/abc12345/Fugue-0.2.0.dmg"
                sparkle:version="150"
                sparkle:shortVersionString="0.2.0"
                sparkle:edSignature="BASE64SIG=="
                length="6543210"
                type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
        let item = try XCTUnwrap(AppUpdateAppcastParser.parseFirstItem(from: Data(xml.utf8)))
        XCTAssertEqual(item.buildVersion, "150")
        XCTAssertEqual(item.shortVersion, "0.2.0")
        XCTAssertEqual(item.downloadURL, "https://lf3-cdn-tos.bytegoofy.com/obj/bucket/pid/sparkle/abc12345/Fugue-0.2.0.dmg")
        XCTAssertEqual(item.edSignature, "BASE64SIG==")
        XCTAssertEqual(item.length, 6_543_210)
        XCTAssertEqual(item.releaseSummary, "Faster startup and cursor shader polish.")
    }

    func testNetworkPolicyPausesBackgroundDownloadsOnHotspotAndLowDataButAllowsManualOverride() {
        XCTAssertNil(AppUpdateNetworkPolicy.pauseReason(isExpensive: false, isConstrained: false, userInitiated: false))
        XCTAssertEqual(AppUpdateNetworkPolicy.pauseReason(isExpensive: true, isConstrained: false, userInitiated: false), .hotspot)
        XCTAssertEqual(AppUpdateNetworkPolicy.pauseReason(isExpensive: false, isConstrained: true, userInitiated: false), .lowDataMode)
        XCTAssertEqual(AppUpdateNetworkPolicy.pauseReason(isExpensive: true, isConstrained: true, userInitiated: false), .lowDataMode)
        XCTAssertNil(AppUpdateNetworkPolicy.pauseReason(isExpensive: true, isConstrained: true, userInitiated: true))
    }

    func testIdlePolicyDefersWhenBusyAndAllowsOnlyWhenFullyIdle() {
        let base = AppUpdateIdleContext(
            automation: .install,
            userRequestedIdleInstall: false,
            hasReadyUpdate: true,
            anyWindowVisible: false,
            anyWindowFullScreen: false,
            anyModalOrSheetPresented: false,
            anyAgentWorking: false
        )
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(base), .installNow)

        var noUpdate = base; noUpdate.hasReadyUpdate = false
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(noUpdate), .deferInstall(reason: "noUpdateReady"))

        var manualMode = base; manualMode.automation = .download
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(manualMode), .deferInstall(reason: "automationOff"))
        manualMode.userRequestedIdleInstall = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(manualMode), .installNow)

        var modal = base; modal.anyModalOrSheetPresented = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(modal), .deferInstall(reason: "modalPresented"))

        var full = base; full.anyWindowFullScreen = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(full), .deferInstall(reason: "fullScreen"))

        var visible = base; visible.anyWindowVisible = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(visible), .deferInstall(reason: "windowVisible"))

        var working = base; working.anyAgentWorking = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(working), .deferInstall(reason: "agentWorking"))

        // Hidden with `ssh`, an editor or a dev server running is not idle: relaunching ends them.
        var program = base; program.anyForegroundProgramRunning = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(program), .deferInstall(reason: "programRunning"))
        program.userRequestedIdleInstall = true
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(program), .deferInstall(reason: "programRunning"),
                       "Relaunch when Idle waits for the program too")
    }

    /// Leaving coding agents open is the normal way to use Fugue, and the relaunch resumes their
    /// conversations through session restore. Only what would be lost for good holds the install up.
    func testIdleInstallWaitsForProgramsTheRelaunchWouldEndButNotForResumableAgents() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-updater-idle-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-updater-idle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer {
            for window in Array(delegate.windows) { window.close() }
            defaults.removeTestSuite(named: suite); try? FileManager.default.removeItem(at: directory)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        // Stands in for an agent CLI: restore recognises it by name and reads its conversation from `--resume`.
        let claude = directory.appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)

        let window = delegate.createWorkspaceWindow(directory: directory.path)!
        window.orderOut(nil)
        let model = window.model
        let shell = try XCTUnwrap(model.focusedPane)
        waitUntil("the shell is in the foreground") { shell.isForegroundInteractiveShell(live: true) }
        func context(ready: Bool = true) -> AppUpdateIdleContext {
            delegate.updateIdleContext(automation: .install, userRequestedIdleInstall: false, hasReadyUpdate: ready)
        }
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .installNow, "hidden, every terminal at its shell")

        model.newTab(command: TerminalLaunchCommand(arguments: [claude.path, "--resume", "88a1c9d0-1234-4b56-89ab-cdef01234567"]))
        let agent = try XCTUnwrap(model.focusedPane)
        XCTAssertFalse(agent === shell)
        waitUntil("the agent's conversation is found") { SessionRestoreSnapshot.Pane.capture(agent).agent != nil }
        XCTAssertTrue(agent.runsForegroundProgram)
        XCTAssertFalse(agent.relaunchWouldEndItsProgram, "session restore resumes it after the relaunch")
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .installNow, "an idle resumable agent does not hold the install up")

        model.newTab(command: TerminalLaunchCommand(arguments: [claude.path]))
        let unresumable = try XCTUnwrap(model.focusedPane)
        let unresumableTab = try XCTUnwrap(model.selectedTab)
        waitUntil("the second agent is in the foreground") { unresumable.runsForegroundProgram }
        XCTAssertNil(SessionRestoreSnapshot.Pane.capture(unresumable).agent, "no conversation that restore could reopen")
        XCTAssertTrue(unresumable.relaunchWouldEndItsProgram)
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .deferInstall(reason: "programRunning"))
        XCTAssertFalse(context(ready: false).anyForegroundProgramRunning, "processes are not read when no update is ready")
        model.closeTab(unresumableTab)
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .installNow)

        shell.send(Data("sleep 30\n".utf8))
        waitUntil("the program is in the foreground") { shell.runsForegroundProgram }
        XCTAssertTrue(shell.relaunchWouldEndItsProgram)
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .deferInstall(reason: "programRunning"), "an ordinary program still does")

        window.orderFront(nil)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(context()), .deferInstall(reason: "windowVisible"))
        XCTAssertFalse(context().anyForegroundProgramRunning, "nor when a visible window already defers the install")
    }

    func testPaneAtItsInteractiveShellIsIdleAndAForegroundProgramIsNot() throws {
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") } }
        let pane = try TerminalPane(cwd: "/tmp")
        waitUntil("the shell is in the foreground") { pane.isForegroundInteractiveShell(live: true) }
        XCTAssertFalse(pane.runsForegroundProgram, "a shell waiting at its prompt does not hold up an update")

        pane.send(Data("sleep 30\n".utf8))
        waitUntil("the program is in the foreground") { pane.runsForegroundProgram }

        pane.send(Data([0x03]))
        waitUntil("the shell is back in the foreground") { !pane.runsForegroundProgram }

        pane.close()
        XCTAssertFalse(pane.runsForegroundProgram, "a closed pane has nothing to end")
    }

    @MainActor
    func testUpdaterStateMachineNotifyDownloadHotspotPauseResumeAndInstallFlow() throws {
        let suite = TestDefaults.name("fugue-updater-test-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let updater = FugueAppUpdater(
            defaults: defaults,
            feedURLOverride: "https://lf3-cdn-tos.bytegoofy.com/obj/bucket/pid/sparkle/appcast.xml",
            publicKeyOverride: "TESTPUBLICKEY=="
        )
        XCTAssertTrue(updater.isConfigured)
        XCTAssertEqual(updater.automation, .download)

        // 1. Notify mode pauses at .available until user taps Download Update.
        updater.automation = .notify
        var foundChoice: SPUUserUpdateChoice?
        updater.driverDidFindUpdate(version: "0.2.0", build: "150", releaseSummary: "Polish") { foundChoice = $0 }
        XCTAssertEqual(updater.phase, .available(version: "0.2.0", build: "150", releaseSummary: "Polish"))
        XCTAssertNotNil(updater.visibleNoticePhase)
        XCTAssertNil(foundChoice)

        updater.downloadUpdate()
        XCTAssertEqual(foundChoice, .install)
        XCTAssertEqual(updater.phase, .downloading(version: "0.2.0", build: "150", received: 0, expected: 0))

        // 2. Download progress -> extraction -> ready to install.
        updater.driverDidStartDownload(cancel: {})
        updater.driverDidReceiveExpectedLength(10_000)
        updater.driverDidReceiveBytes(10_000)
        XCTAssertEqual(updater.phase, .downloading(version: "0.2.0", build: "150", received: 10_000, expected: 10_000))

        updater.driverDidStartExtracting()
        updater.driverDidUpdateExtraction(progress: 0.5)
        XCTAssertEqual(updater.phase, .preparing(version: "0.2.0", build: "150", progress: 0.5))

        var installChoice: SPUUserUpdateChoice?
        var beforeInstallFired = false
        updater.onBeforeInstallRelaunch = { beforeInstallFired = true }
        updater.driverDidBecomeReadyToInstall { installChoice = $0 }
        XCTAssertEqual(updater.phase, .readyToInstall(version: "0.2.0", build: "150", scheduledOnIdle: false))
        XCTAssertEqual(updater.phase.menuItemTitle, "Restart to Update Fugue…")

        // Dismissing the notice keeps the staged update ready for menu / Shift-Cmd-U install.
        updater.dismissNotice()
        XCTAssertNil(updater.visibleNoticePhase)
        XCTAssertTrue(updater.phase.isReadyToInstall)

        XCTAssertTrue(updater.installUpdateNow())
        XCTAssertTrue(beforeInstallFired, "Installing an update must fire one-shot SessionRestore hook before relaunch")
        XCTAssertEqual(installChoice, .install)
        XCTAssertEqual(updater.phase, .installing(version: "0.2.0", build: "150"))

        // 3. Download mode pauses on hotspot and auto-resumes when network becomes unmetered.
        updater.driverDidDismissInstallation()
        updater.automation = .download
        updater.updateNetworkConditions(isExpensive: true, isConstrained: false)
        var resumedChoice: SPUUserUpdateChoice?
        updater.driverDidFindUpdate(version: "0.2.1", build: "151", releaseSummary: nil) { resumedChoice = $0 }
        XCTAssertEqual(updater.phase, .pausedNetwork(reason: .hotspot, version: "0.2.1", build: "151"))
        XCTAssertNil(resumedChoice)

        updater.updateNetworkConditions(isExpensive: false, isConstrained: false)
        XCTAssertEqual(resumedChoice, .install, "Returning to unmetered Wi-Fi must automatically resume paused background download")
        XCTAssertEqual(updater.phase, .downloading(version: "0.2.1", build: "151", received: 0, expected: 0))

        // 4. Schedule relaunch when idle waits until idleStateProvider reports idle.
        var idleInstallChoice: SPUUserUpdateChoice?
        var windowVisible = true
        updater.idleStateProvider = {
            AppUpdateIdleContext(
                automation: updater.automation,
                userRequestedIdleInstall: updater.phase.isScheduledOnIdle,
                hasReadyUpdate: updater.phase.isReadyToInstall,
                anyWindowVisible: windowVisible,
                anyWindowFullScreen: false,
                anyModalOrSheetPresented: false,
                anyAgentWorking: false
            )
        }
        updater.driverDidBecomeReadyToInstall { idleInstallChoice = $0 }
        XCTAssertTrue(updater.scheduleRelaunchWhenIdle())
        XCTAssertTrue(updater.phase.isScheduledOnIdle)
        XCTAssertNil(updater.visibleNoticePhase)
        XCTAssertNil(idleInstallChoice)

        windowVisible = false
        XCTAssertEqual(updater.evaluateIdleInstallIfNeeded(), .installNow)
        XCTAssertEqual(idleInstallChoice, .install)
    }

    /// Sparkle installs a staged update when the app quits without calling
    /// `updater(_:willInstallUpdate:)`: quitting then keeps the running bundle's files, once.
    @MainActor
    func testQuittingWithAStagedUpdateKeepsTheRunningBundleOnce() throws {
        let suite = TestDefaults.name("fugue-updater-quit-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let updater = FugueAppUpdater(
            defaults: defaults,
            feedURLOverride: "https://updates.example.com/sparkle/appcast.xml",
            publicKeyOverride: "TESTPUBLICKEY=="
        )
        let kept = Kept()
        updater.snapshotRunningBundle = { bundle, _ in kept.add(bundle, onMain: Thread.isMainThread); return nil }
        let bundle = URL(fileURLWithPath: "/Volumes/FugueUpdaterTests/Fugue.app", isDirectory: true)
        updater.runningBundle = bundle

        updater.applicationWillTerminate()
        XCTAssertEqual(kept.bundles, [], "nothing staged: Sparkle replaces nothing")
        updater.driverDidFindUpdate(version: "0.2.0", build: "150", releaseSummary: nil) { _ in }
        updater.driverDidStartDownload(cancel: {})
        updater.applicationWillTerminate()
        XCTAssertEqual(kept.bundles, [], "still downloading")

        // Staged: the snapshot starts at once, off the main thread, before any quit.
        updater.driverDidBecomeReadyToInstall { _ in }
        XCTAssertTrue(updater.phase.isReadyToInstall)
        XCTAssertTrue(updater.keepRunningBundleForInstall(wait: 5), "done in the background")
        XCTAssertEqual(kept.bundles, [bundle])
        XCTAssertEqual(kept.onMain, [false])
        updater.applicationWillTerminate()
        XCTAssertEqual(kept.bundles, [bundle], "once per install: quitting and willInstallUpdate find it done")
        XCTAssertTrue(FugueAppUpdater.installsOnQuit(.installing(version: "0.2.0", build: "150")))
        XCTAssertFalse(FugueAppUpdater.installsOnQuit(.available(version: "0.2.0", build: "150", releaseSummary: nil)))
    }

    /// A snapshot held up (an endpoint security scanner can hold `link(2)` for a minute) holds the
    /// quit for `runningBundleSnapshotWait` at most; it is then stopped, and the app quits.
    @MainActor
    func testQuittingWaitsForASlowSnapshotOnlyBriefly() throws {
        let suite = TestDefaults.name("fugue-updater-slow-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let updater = FugueAppUpdater(
            defaults: defaults,
            feedURLOverride: "https://updates.example.com/sparkle/appcast.xml",
            publicKeyOverride: "TESTPUBLICKEY=="
        )
        let stopped = Kept()
        updater.runningBundle = URL(fileURLWithPath: "/Volumes/FugueUpdaterTests/Fugue.app", isDirectory: true)
        updater.snapshotRunningBundle = { bundle, isCancelled in
            let deadline = Date().addingTimeInterval(60)
            while !isCancelled() && Date() < deadline { usleep(10_000) }
            stopped.add(bundle, onMain: false)
            return nil
        }
        updater.driverDidFindUpdate(version: "0.2.0", build: "150", releaseSummary: nil) { _ in }
        updater.driverDidBecomeReadyToInstall { _ in }
        let start = Date()
        updater.applicationWillTerminate()
        let waited = Date().timeIntervalSince(start)
        XCTAssertLessThan(waited, FugueAppUpdater.runningBundleSnapshotWait + 1.0)
        XCTAssertGreaterThanOrEqual(waited, FugueAppUpdater.runningBundleSnapshotWait - 0.1)
        XCTAssertEqual(stopped.bundles.count, 1, "stopped when the wait ran out")
    }

    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var bundles: [URL] = []
        private(set) var onMain: [Bool] = []
        func add(_ bundle: URL, onMain main: Bool) { lock.lock(); bundles.append(bundle); onMain.append(main); lock.unlock() }
    }

    @MainActor
    func testUnconfiguredLocalBuildReportsClearErrorWithoutCrashing() throws {
        let suite = TestDefaults.name("fugue-updater-unconfigured-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let updater = FugueAppUpdater(defaults: defaults, feedURLOverride: "", publicKeyOverride: "")
        XCTAssertFalse(updater.isConfigured)
        updater.checkForUpdates()
        if case .error(let msg, let userInitiated) = updater.phase {
            XCTAssertTrue(userInitiated)
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Expected clear error state for unconfigured build, got \(updater.phase)")
        }
        let snapshot = updater.statusSnapshot()
        XCTAssertEqual(snapshot["configured"] as? Bool, false)
        XCTAssertEqual(snapshot["phase"] as? String, "error")
    }

    func testSessionRestoreOneShotUpdateFlagPersistsOnceEvenWhenSettingIsOff() throws {
        let suite = TestDefaults.name("fugue-updater-restore-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        XCTAssertFalse(SessionRestore.isEnabled(defaults))
        XCTAssertFalse(SessionRestore.shouldSaveOnShutdown(defaults))

        SessionRestore.markOneShotUpdateRestore(defaults)
        XCTAssertTrue(SessionRestore.hasOneShotUpdateRestore(defaults))
        XCTAssertTrue(SessionRestore.shouldSaveOnShutdown(defaults))

        // Consuming once returns true, then clears so subsequent normal launches stay off.
        XCTAssertTrue(SessionRestore.consumeOneShotUpdateRestore(defaults))
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults))
        XCTAssertFalse(SessionRestore.consumeOneShotUpdateRestore(defaults))
        XCTAssertFalse(SessionRestore.shouldSaveOnShutdown(defaults))
    }

    func testUpdateAutomationPreferenceSyncsAcrossModelsAndSurfacesInSettingsSearchAndPalette() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-updater-pref-sync-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }

        XCTAssertEqual(first.updateAutomation, .download)
        first.updateAutomation = .install
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(second.updateAutomation, .install)

        let nav = SettingsNavigation()
        nav.query = "automatic updates"
        XCTAssertEqual(nav.results.first?.id, "automatic-updates")
        XCTAssertEqual(nav.results.first?.page, .interface)
        XCTAssertEqual(nav.results.first?.section, "Updates")

        XCTAssertEqual(PaletteChoice.chip("updateAutomation"), "Automatic Updates")
        XCTAssertEqual(PaletteChoice.placeholder("updateAutomation"), "Select Automatic Updates…")
        let choices = first.paletteChoices("updateAutomation")
        XCTAssertEqual(choices.map(\.label), ["Notify", "Download", "Install when Idle"])
        try XCTUnwrap(choices.first { $0.label == "Notify" }).apply()
        XCTAssertEqual(first.updateAutomation, .notify)
    }

    @MainActor
    func testLaunchBackgroundCheckTriggersWhenIdleAndSkipsOverlappingSessions() throws {
        let suite = TestDefaults.name("fugue-updater-launch-check-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let updater = FugueAppUpdater(
            defaults: defaults,
            feedURLOverride: "https://lf3-cdn-tos.bytegoofy.com/obj/bucket/pid/sparkle/appcast.xml",
            publicKeyOverride: "TESTPUBLICKEY=="
        )

        var triggerCount = 0

        // 1. Fresh launch while idle triggers a silent background check (no UI notice shown).
        XCTAssertTrue(updater.performLaunchBackgroundCheck(sessionInProgress: false, canCheckForUpdates: true) {
            triggerCount += 1
        })
        XCTAssertEqual(triggerCount, 1)
        XCTAssertEqual(updater.phase, .idle)
        XCTAssertNil(updater.visibleNoticePhase)

        // Background check finding no update or failing stays completely silent.
        var acks = 0
        updater.driverDidFindNoUpdate { acks += 1 }
        XCTAssertEqual(acks, 1)
        XCTAssertEqual(updater.phase, .idle)
        XCTAssertNil(updater.visibleNoticePhase)

        updater.driverDidFail(message: "Offline") { acks += 1 }
        XCTAssertEqual(acks, 2)
        XCTAssertEqual(updater.phase, .idle)
        XCTAssertNil(updater.visibleNoticePhase)

        // 2. Skips when Sparkle already has a session in progress or cannot check yet.
        XCTAssertFalse(updater.performLaunchBackgroundCheck(sessionInProgress: true, canCheckForUpdates: true) {
            triggerCount += 1
        })
        XCTAssertFalse(updater.performLaunchBackgroundCheck(sessionInProgress: false, canCheckForUpdates: false) {
            triggerCount += 1
        })
        XCTAssertEqual(triggerCount, 1)

        // 3. Skips if the user already started a manual check before the 4s timer fired.
        updater.driverDidStartUserCheck(cancel: {})
        XCTAssertFalse(updater.performLaunchBackgroundCheck(sessionInProgress: false, canCheckForUpdates: true) {
            triggerCount += 1
        })
        XCTAssertEqual(triggerCount, 1)
    }

    @MainActor
    func testUpdateChannelResolvesBetaFeedWithoutTouchingStableAndSupportsCustomFeedOverride() throws {
        let suite = TestDefaults.name("fugue-updater-channel-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let stableFeed = "https://lf3-cdn-tos.bytegoofy.com/obj/fugue-cdn/fugue/sparkle/appcast.xml"
        let betaFeed = "https://lf3-cdn-tos.bytegoofy.com/obj/fugue-cdn/fugue/sparkle/appcast-beta.xml"

        let updater = FugueAppUpdater(
            defaults: defaults,
            feedURLOverride: stableFeed,
            publicKeyOverride: "TESTPUBLICKEY=="
        )
        XCTAssertEqual(updater.effectiveChannel, .stable)
        XCTAssertEqual(updater.resolvedFeedURLString, stableFeed)
        XCTAssertEqual(updater.statusSnapshot()["channel"] as? String, "stable")

        // Live `defaults write local.fugue.terminal updateChannel beta` switches feed immediately without touching stable.
        defaults.set("beta", forKey: FugueAppUpdater.channelDefaultsKey)
        XCTAssertEqual(updater.effectiveChannel, .beta)
        XCTAssertEqual(updater.resolvedFeedURLString, betaFeed)
        XCTAssertEqual(updater.statusSnapshot()["channel"] as? String, "beta")

        // Switching back to stable restores appcast.xml.
        updater.channel = .beta
        updater.channel = .stable
        XCTAssertEqual(updater.effectiveChannel, .stable)
        XCTAssertEqual(updater.resolvedFeedURLString, stableFeed)

        // Custom updateFeedURL override works for valid http(s) URLs and ignores invalid schemes.
        defaults.set("javascript:alert(1)", forKey: FugueAppUpdater.feedURLDefaultsKey)
        XCTAssertEqual(updater.resolvedFeedURLString, stableFeed)
        defaults.set("https://internal.example.com/custom-appcast.xml", forKey: FugueAppUpdater.feedURLDefaultsKey)
        XCTAssertEqual(updater.resolvedFeedURLString, "https://internal.example.com/custom-appcast.xml")

        // Edge URL rewrites for beta channel.
        XCTAssertEqual(
            AppUpdateChannel.feedURLString(baseFeedURL: stableFeed + "?env=cn", channel: .beta),
            betaFeed + "?env=cn"
        )
        XCTAssertEqual(
            AppUpdateChannel.feedURLString(baseFeedURL: betaFeed, channel: .beta),
            betaFeed
        )
    }
}
