import Foundation
import XCTest
@testable import Fugue
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// What the Terminal decides when its install changed under it (`InstallCatchUp.swift`): what
/// waits, when it applies, what the notice shows and how the app reopens itself. Pure values and
/// a controller fed by hand: no server, no window.
final class InstallCatchUpTests: XCTestCase {
    private let stale = ServerFreshness.stale(
        running: ServerBuildIdentity(build: "100", revision: "aaa", executable: "/Volumes/FugueCatchUpTests/Fugue.app/x"),
        installed: ServerBuildIdentity(build: "101", revision: "bbb", executable: "/Volumes/FugueCatchUpTests/Fugue.app/x"))

    private func defaults() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-catch-up-\(UUID().uuidString)")
        let value = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { value.removePersistentDomain(forName: suite) }
        return value
    }

    private func busy(_ reason: String) -> ServerBusyTerminalDTO {
        ServerBusyTerminalDTO(block_id: "block:1", name: "claude review", reason: reason, agent: "claude")
    }

    // MARK: - Restarting the server

    func testWhatARestartWouldLoseForGood() {
        XCTAssertTrue(ServerRestartRisk(busy: []).losesNothingForGood)
        XCTAssertFalse(ServerRestartRisk(busy: nil).losesNothingForGood, "A server that cannot say is not known to be safe")
        XCTAssertFalse(ServerRestartRisk(busy: [busy("working")]).losesNothingForGood)
        XCTAssertFalse(ServerRestartRisk(busy: [busy("blocked")]).losesNothingForGood)
        XCTAssertTrue(ServerRestartRisk(busy: [busy("unseen")]).losesNothingForGood, "An unseen reply comes back with its conversation")
        XCTAssertFalse(ServerRestartRisk(busy: [], unresumable: ["ssh build"]).losesNothingForGood)
        XCTAssertFalse(ServerRestartRisk(busy: [], unsaved: 1).losesNothingForGood)
    }

    func testARestartTheUserChoseAsksOnlyWhenItCosts() {
        XCTAssertFalse(ServerRestartRisk(busy: []).needsConfirmation)
        XCTAssertTrue(ServerRestartRisk(busy: nil).needsConfirmation)
        XCTAssertTrue(ServerRestartRisk(busy: [busy("unseen")]).needsConfirmation, "The reply nobody has seen is named")
        XCTAssertTrue(ServerRestartRisk(busy: [], unresumable: ["vim"]).needsConfirmation)
        XCTAssertTrue(ServerRestartRisk(busy: [], unsaved: 2).needsConfirmation)
        let detail = ServerUpdateConfirmation.detail(ServerRestartRisk(busy: [busy("working")], unresumable: ["ssh build"], unsaved: 2))
        XCTAssertTrue(detail.contains("ssh build"))
        XCTAssertTrue(detail.contains("claude"))
        XCTAssertTrue(detail.contains("2"))
    }

    func testAtLaunchAStaleServerIsFinishedOnlyAfterAnUpdateRelaunchThatLosesNothing() {
        let safe = { ServerRestartRisk(busy: []) }
        func decide(_ freshness: ServerFreshness, terminals: Int, follows: Bool, saved: Bool = true,
                    risk: @escaping () -> ServerRestartRisk) -> ServerUpdateDecision {
            ServerUpdatePolicy.atLaunch(freshness: freshness, terminals: terminals, followsUpdateRelaunch: follows,
                                        hasSavedSessions: saved, risk: risk)
        }
        XCTAssertEqual(decide(.current, terminals: 3, follows: true, risk: safe), .nothing)
        XCTAssertEqual(decide(.foreign(executable: "/tmp/dev/fugue-server"), terminals: 0, follows: true, risk: safe), .nothing, "Another install's server is left alone")
        XCTAssertEqual(decide(.unknown, terminals: 0, follows: true, risk: safe), .nothing)
        XCTAssertEqual(decide(stale, terminals: 0, follows: false, risk: safe), .restartSilently, "No terminal: at once, at any launch")
        XCTAssertEqual(decide(stale, terminals: 3, follows: true, risk: safe), .restartAndRestore)
        XCTAssertEqual(decide(stale, terminals: 3, follows: false, risk: safe), .nothing, "A launch by hand attaches as usual")
        XCTAssertEqual(decide(stale, terminals: 3, follows: true, saved: false, risk: safe), .nothing, "Nothing saved to restore")
        XCTAssertEqual(decide(stale, terminals: 3, follows: true) { ServerRestartRisk(busy: [self.busy("working")]) }, .nothing,
                       "Relaunch to Update never ends a working agent")
        XCTAssertEqual(decide(stale, terminals: 3, follows: true) { ServerRestartRisk(busy: [], unresumable: ["ssh"]) }, .nothing,
                       "nor an ssh session")
        XCTAssertEqual(decide(stale, terminals: 3, follows: true) { ServerRestartRisk(busy: nil) }, .nothing)
        var asked = false
        _ = decide(stale, terminals: 3, follows: false) { asked = true; return ServerRestartRisk(busy: []) }
        XCTAssertFalse(asked, "The risk is read only when it decides")
    }

    func testWhileRunningTheServerUpdateFollowsTheUpdateSetting() {
        func decide(_ freshness: ServerFreshness, terminals: Int?, _ automation: AppUpdateAutomation, whenIdle: Bool = false,
                    idle: AppUpdateIdleDecision = .installNow) -> ServerUpdateDecision {
            ServerUpdatePolicy.whileRunning(freshness: freshness, terminals: terminals, automation: automation,
                                            userRequestedWhenIdle: whenIdle, idle: { idle })
        }
        XCTAssertEqual(decide(.current, terminals: 2, .install), .nothing)
        XCTAssertEqual(decide(.foreign(executable: "/tmp/dev/fugue-server"), terminals: 0, .install), .nothing)
        XCTAssertEqual(decide(.unknown, terminals: 0, .install), .nothing)
        XCTAssertEqual(decide(stale, terminals: nil, .install), .nothing, "No server answers")
        for automation in [AppUpdateAutomation.notify, .download, .install] {
            XCTAssertEqual(decide(stale, terminals: 0, automation), .restartSilently)
        }
        XCTAssertEqual(decide(stale, terminals: 2, .install), .restartAndRestore)
        XCTAssertEqual(decide(stale, terminals: 2, .install, idle: .deferInstall(reason: "agentWorking")), .wait(reason: "agentWorking"))
        XCTAssertEqual(decide(stale, terminals: 2, .download), .ask)
        XCTAssertEqual(decide(stale, terminals: 2, .notify), .ask)
        XCTAssertEqual(decide(stale, terminals: 2, .notify, whenIdle: true), .restartAndRestore, "The notice's Restart when Idle")
        XCTAssertEqual(decide(stale, terminals: 2, .download, whenIdle: true, idle: .deferInstall(reason: "windowVisible")),
                       .wait(reason: "windowVisible"))
    }

    /// A server whose terminals run in PTY holders keeps them across the restart: it is
    /// restarted without a word, at launch and while running, whatever runs in its terminals and
    /// whatever the update setting says, once no agent is in the middle of a turn. While one is,
    /// or `server.busy_terminals` cannot be read, it waits (a reply nobody has seen does not).
    func testAServerWhoseTerminalsSurviveIsRestartedOnceNoAgentIsMidTurn() {
        func atLaunch(_ risk: ServerRestartRisk, follows: Bool = false) -> ServerUpdateDecision {
            ServerUpdatePolicy.atLaunch(freshness: stale, terminals: 3, terminalsSurviveRestart: true,
                                        followsUpdateRelaunch: follows, hasSavedSessions: false, risk: { risk })
        }
        for follows in [true, false] {
            XCTAssertEqual(atLaunch(ServerRestartRisk(busy: [], unresumable: ["ssh"], unsaved: 2), follows: follows), .restartSilently,
                           "Nothing ends: programs that could not be resumed are no reason to wait")
            XCTAssertEqual(atLaunch(ServerRestartRisk(busy: [busy("unseen")]), follows: follows), .restartSilently)
            XCTAssertEqual(atLaunch(ServerRestartRisk(busy: [busy("working")]), follows: follows), .nothing, "An agent mid-turn: later")
            XCTAssertEqual(atLaunch(ServerRestartRisk(busy: [busy("blocked")]), follows: follows), .nothing)
            XCTAssertEqual(atLaunch(ServerRestartRisk(busy: nil), follows: follows), .nothing, "Cannot say: not known to be safe")
        }
        var asked = false
        XCTAssertEqual(ServerUpdatePolicy.atLaunch(freshness: stale, terminals: 0, terminalsSurviveRestart: true, followsUpdateRelaunch: false,
                                                   hasSavedSessions: false, risk: { asked = true; return ServerRestartRisk(busy: nil) }),
                       .restartSilently, "No terminal: at once")
        XCTAssertFalse(asked)
        XCTAssertEqual(ServerUpdatePolicy.atLaunch(freshness: .current, terminals: 3, terminalsSurviveRestart: true,
                                                   followsUpdateRelaunch: true, hasSavedSessions: true, risk: { ServerRestartRisk(busy: []) }), .nothing)

        func running(_ busy: [ServerBusyTerminalDTO]?, _ automation: AppUpdateAutomation = .download, terminals: Int? = 2) -> ServerUpdateDecision {
            ServerUpdatePolicy.whileRunning(freshness: stale, terminals: terminals, terminalsSurviveRestart: true, busyTerminals: { busy },
                                            automation: automation, userRequestedWhenIdle: false, idle: { .deferInstall(reason: "inUse") })
        }
        for automation in [AppUpdateAutomation.notify, .download, .install] {
            XCTAssertEqual(running([], automation), .restartSilently, "\(automation)")
            XCTAssertEqual(running([busy("unseen")], automation), .restartSilently, "\(automation): an unseen reply is no turn")
            XCTAssertEqual(running([busy("working")], automation), .wait(reason: "agentWorking"), "\(automation)")
            XCTAssertEqual(running([busy("blocked"), busy("unseen")], automation), .wait(reason: "agentWorking"))
            XCTAssertEqual(running(nil, automation), .wait(reason: "busyUnknown"), "\(automation): cannot say")
        }
        var read = false
        XCTAssertEqual(ServerUpdatePolicy.whileRunning(freshness: stale, terminals: 0, terminalsSurviveRestart: true,
                                                       busyTerminals: { read = true; return nil }, automation: .download,
                                                       userRequestedWhenIdle: false, idle: { .installNow }), .restartSilently)
        XCTAssertFalse(read, "No terminal: nothing to read")
        XCTAssertEqual(running([], terminals: nil), .nothing, "No server answers")
        XCTAssertEqual(ServerUpdatePolicy.whileRunning(freshness: .foreign(executable: "/tmp/dev/fugue-server"), terminals: 2,
                                                       terminalsSurviveRestart: true, busyTerminals: { [] }, automation: .install,
                                                       userRequestedWhenIdle: false, idle: { .installNow }), .nothing)
        // Without holders, as before.
        XCTAssertEqual(ServerUpdatePolicy.whileRunning(freshness: stale, terminals: 2, automation: .download,
                                                       userRequestedWhenIdle: false, idle: { .installNow }), .ask)
    }

    func testAnUnaskedServerUpdateIsTriedOncePerInstall() throws {
        let defaults = try defaults()
        XCTAssertTrue(ServerUpdateAttempt.allows(defaults, revision: "bbb"))
        XCTAssertFalse(ServerUpdateAttempt.allows(defaults, revision: nil), "An install that does not say what it carries")
        XCTAssertFalse(ServerUpdateAttempt.allows(defaults, revision: ""))
        ServerUpdateAttempt.note(defaults, revision: "bbb")
        XCTAssertFalse(ServerUpdateAttempt.allows(defaults, revision: "bbb"), "A restart that left it stale is not repeated")
        XCTAssertTrue(ServerUpdateAttempt.allows(defaults, revision: "ccc"), "The next update is")
    }

    // MARK: - Reopening the app

    func testTheAppRelaunchWaitsOnlyForTheAppNotBeingInUse() {
        func context(_ automation: AppUpdateAutomation = .install, active: Bool = true, key: Bool = true,
                     quiet: TimeInterval = 5, modal: Bool = false, local: Bool = false) -> AppRelaunchIdleContext {
            AppRelaunchIdleContext(automation: automation, appIsActive: active, hasKeyWindow: key,
                                   secondsSinceUserInput: quiet, anyModalOrSheetPresented: modal, endsLocalPrograms: local)
        }
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context()), .deferInstall(reason: "inUse"))
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(quiet: 61)), .installNow, "A window left open is not in use")
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(active: false)), .installNow, "The user is in another app")
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(key: false)), .installNow)
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(active: false, modal: true)), .deferInstall(reason: "modalPresented"))
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(active: false, local: true)), .deferInstall(reason: "programRunning"))
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(.download, active: false)), .deferInstall(reason: "automationOff"))
        XCTAssertEqual(AppRelaunchIdlePolicy.evaluate(context(.notify, active: false)), .deferInstall(reason: "automationOff"))
    }

    func testTheRelaunchOpensTheBundleOnDiskWithoutThisProcessEnvironment() {
        let environment = ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "FUGUE_BLOCK_ID": "block:1", "FUGUE_SOCKET": "/tmp/x.sock",
                           "FUGUE_STATE_DIR": "", "NO_COLOR": "1", "LANG": "en_US.UTF-8"]
        let command = AppRelaunchCommand.make(bundlePath: "/Applications/Fugue.app", pid: 4242, activate: true,
                                              arguments: ["/Applications/Fugue.app/Contents/MacOS/Fugue"], environment: environment)
        XCTAssertEqual(command.executable, "/bin/sh")
        XCTAssertEqual(command.arguments, ["-c", AppRelaunchCommand.script, "fugue-relaunch", "4242", "/Applications/Fugue.app"])
        XCTAssertEqual(command.environment, ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "LANG": "en_US.UTF-8"])
        XCTAssertTrue(AppRelaunchCommand.script.contains("until /usr/bin/open \"$@\"; do"))
        XCTAssertTrue(AppRelaunchCommand.script.contains("kill -0 \"$1\""), "It waits for this process to be gone")

        let quiet = AppRelaunchCommand.make(bundlePath: "/Applications/Fugue.app", pid: 1, activate: false, hidden: true,
                                            arguments: ["Fugue", "-psn_0_1234", "--cwd", "/tmp"], environment: [:])
        XCTAssertEqual(Array(quiet.arguments.dropFirst(4)), ["-g", "-j", "/Applications/Fugue.app", "--args", "--cwd", "/tmp"],
                       "Behind what the user is doing, and hidden as it was")
    }

    /// The script itself, with `open` replaced: it runs what follows the pid only once that
    /// process is gone, and nothing when it never goes.
    func testTheRelaunchScriptWaitsForTheProcessToExit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-relaunch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("opened").path
        let script = AppRelaunchCommand.script.replacingOccurrences(of: "/usr/bin/open \"$@\"", with: "printf '%s\\n' \"$@\" > '\(marker)'")
        XCTAssertNotEqual(script, AppRelaunchCommand.script)

        let waited = Process()
        waited.executableURL = URL(fileURLWithPath: "/bin/sleep")
        waited.arguments = ["30"]
        try waited.run()
        defer { if waited.isRunning { waited.terminate() } }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", script, "fugue-relaunch", String(waited.processIdentifier), "-g", "/Applications/Some Fugue.app"]
        try relaunch.run()
        defer { if relaunch.isRunning { relaunch.terminate() } }
        XCTAssertFalse(pollUntil(timeout: 0.6) { FileManager.default.fileExists(atPath: marker) }, "Not while the app still runs")
        waited.terminate()
        waited.waitUntilExit()
        XCTAssertTrue(pollUntil(timeout: 5) { !relaunch.isRunning })
        XCTAssertEqual(relaunch.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOfFile: marker, encoding: .utf8), "-g\n/Applications/Some Fugue.app\n")
    }

    func testOnlyAnAppThatCanComeBackAsItIsReopensItself() {
        func can(_ bundle: String = "/Applications/Fugue.app", _ arguments: [String] = ["Fugue"], _ environment: [String: String] = [:]) -> Bool {
            AppRelaunchCommand.canRelaunch(bundlePath: bundle, arguments: arguments, environment: environment)
        }
        XCTAssertTrue(can())
        XCTAssertTrue(can("/Applications/Fugue.app", ["Fugue"], ["FUGUE_STATE_DIR": ""]))
        XCTAssertFalse(can("/Users/someone/Fugue/.build/debug"), "swift run is no app bundle")
        XCTAssertFalse(can("/Applications/Fugue.app", ["Fugue", "--debug-socket", "/tmp/d.sock"]))
        XCTAssertFalse(can("/Applications/Fugue.app", ["Fugue", "--demo"]))
        XCTAssertFalse(can("/Applications/Fugue.app", ["Fugue", "--qa"]))
        XCTAssertFalse(can("/Applications/Fugue.app", ["Fugue"], ["FUGUE_STATE_DIR": "/tmp/state"]), "Its state would not come with it")
        XCTAssertFalse(can("/Applications/Fugue.app", ["Fugue"], ["FUGUE_SERVER_BIN": "/tmp/fugue-server"]))
    }

    func testTheRelaunchStampIsReadOnceByTheLaunchThatFollows() throws {
        let defaults = try defaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(AppRelaunchStamp.take(from: defaults, now: now))
        let stamp = AppRelaunchStamp(at: now, reason: .serverUpdate, activate: false, reopensWindows: true)
        stamp.write(to: defaults)
        XCTAssertEqual(AppRelaunchStamp.take(from: defaults, now: now.addingTimeInterval(4)), stamp)
        XCTAssertNil(AppRelaunchStamp.take(from: defaults, now: now.addingTimeInterval(5)), "Spent by the launch that read it")

        stamp.write(to: defaults)
        XCTAssertNil(AppRelaunchStamp.take(from: defaults, now: now.addingTimeInterval(AppRelaunchStamp.maximumAge + 1)),
                     "Opened by hand long after: not the launch it was left for")
        XCTAssertNil(defaults.object(forKey: AppRelaunchStamp.defaultsKey), "and it is gone")
    }

    func testUnaskedRelaunchesAreLimited() throws {
        let defaults = try defaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in 0..<AutoRelaunchBudget.limit {
            XCTAssertTrue(AutoRelaunchBudget.allows(defaults, now: now.addingTimeInterval(Double(offset))))
            AutoRelaunchBudget.note(defaults, now: now.addingTimeInterval(Double(offset)))
        }
        XCTAssertFalse(AutoRelaunchBudget.allows(defaults, now: now.addingTimeInterval(10)), "A server that keeps restarting")
        XCTAssertTrue(AutoRelaunchBudget.allows(defaults, now: now.addingTimeInterval(AutoRelaunchBudget.window + 10)))
    }

    // MARK: - Sessions saved for a server that goes away

    func testTheServerRestartMarkerLastsUntilTheMacRestarts() throws {
        let defaults = try defaults()
        let boot = Date(timeIntervalSince1970: 1_800_000_000)
        let marker = ServerRestartRestore(savedAt: boot.addingTimeInterval(3600), bootTime: boot, armedOneShot: true)
        XCTAssertTrue(marker.isCurrent(bootTime: boot.addingTimeInterval(2)), "The same boot, read a little differently")
        XCTAssertFalse(marker.isCurrent(bootTime: boot.addingTimeInterval(86_400)), "The Mac restarted since")
        XCTAssertTrue(marker.isCurrent(bootTime: nil))

        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))
        SessionRestore.markOneShotUpdateRestore(defaults)
        SessionRestore.save(SessionRestoreSnapshot(windows: [window(["a"])]), to: defaults)
        SessionRestore.markServerRestart(marker, in: defaults)
        XCTAssertEqual(SessionRestore.pendingServerRestart(defaults), marker)

        // Expired with the setting off: the one-shot it armed and the snapshot kept for it go too.
        SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults))
        XCTAssertNil(SessionRestore.saved(in: defaults))
    }

    func testClearingTheMarkerLeavesAnUpdateRelaunchsOneShotAndTheSettingsSnapshot() throws {
        let defaults = try defaults()
        SessionRestore.setEnabled(true, defaults: defaults)
        SessionRestore.markOneShotUpdateRestore(defaults)
        SessionRestore.save(SessionRestoreSnapshot(windows: [window(["a"])]), to: defaults)
        // The one-shot was armed before (an app update's relaunch): not this marker's to spend.
        SessionRestore.markServerRestart(ServerRestartRestore(savedAt: Date(), bootTime: nil, armedOneShot: false), in: defaults)
        SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
        XCTAssertTrue(SessionRestore.hasOneShotUpdateRestore(defaults))
        XCTAssertNotNil(SessionRestore.saved(in: defaults), "Restore on Launch keeps its snapshot")
    }

    private var paneIDs: [String: UUID] = [:]
    private func pane(_ name: String) -> SessionRestoreSnapshot.Layout {
        let id = paneIDs[name] ?? UUID()
        paneIDs[name] = id
        return .pane(SessionRestoreSnapshot.Pane(cwd: "/tmp", label: name, agent: nil, previousPaneID: id))
    }
    private func session(_ name: String, panes: [String]) -> SessionRestoreSnapshot.Session {
        SessionRestoreSnapshot.Session(name: name, cwd: "/tmp", tabs: panes.map {
            SessionRestoreSnapshot.Tab(label: $0, layout: pane($0), floating: [], focusedPane: 0)
        }, selectedTab: 0)
    }
    private func window(_ sessions: [String], active: Int = 0) -> SessionRestoreSnapshot.Window {
        SessionRestoreSnapshot.Window(frame: nil, sessions: sessions.map { session($0, panes: [$0 + "1", $0 + "2"]) }, activeSession: active)
    }

    func testSessionsTheServerStillRunsAreLeftOutOfTheRestore() {
        var mirror = SessionRestoreSnapshot.Window(frame: nil, sessions: [], activeSession: 2)
        mirror.mirrorOf = 0
        mirror.mirrorSelectedTabs = [0, 1, 1]
        var orphan = SessionRestoreSnapshot.Window(frame: nil, sessions: [], activeSession: 0)
        orphan.mirrorOf = 1
        let snapshot = SessionRestoreSnapshot(windows: [window(["a", "b", "c"], active: 2), window(["d"]), mirror, orphan])
        XCTAssertEqual(Set(snapshot.savedPanes.keys), Set(paneIDs.values))
        XCTAssertEqual(snapshot.savedPanes.count, 8)

        XCTAssertEqual(snapshot.droppingSessions(runningIn: []), snapshot)
        XCTAssertEqual(snapshot.droppingSessions(runningIn: [UUID()]), snapshot, "Terminals another client made")

        // The server runs one pane of `a` and all of `d`: those sessions are attached, not made again.
        let left = snapshot.droppingSessions(runningIn: [paneIDs["a2"]!, paneIDs["d1"]!, paneIDs["d2"]!])
        XCTAssertEqual(left.windows.count, 2, "The window of `d` and its mirror are gone")
        XCTAssertEqual(left.windows[0].sessions.map(\.name), ["b", "c"])
        XCTAssertEqual(left.windows[0].activeSession, 1, "`c` is still the one shown")
        XCTAssertEqual(left.windows[1].mirrorOf, 0)
        XCTAssertEqual(left.windows[1].activeSession, 1)
        XCTAssertEqual(left.windows[1].mirrorSelectedTabs, [1, 1])

        XCTAssertTrue(snapshot.droppingSessions(runningIn: Set(paneIDs.values)).windows.isEmpty, "The server still runs everything")
    }

    // MARK: - The notice

    func testTheNoticeSaysWhatWaitsAndWhatItOffers() {
        func visible(_ state: InstallCatchUpState, work: InstallCatchUpWork? = nil, _ automation: AppUpdateAutomation = .download,
                     dismissed: Set<InstallCatchUpNotice.Kind> = [], serverWhenIdle: Bool = false,
                     refused: Bool = false) -> InstallCatchUpNotice? {
            let notices = all(state, work: work, automation, dismissed: dismissed, serverWhenIdle: serverWhenIdle, refused: refused)
            XCTAssertLessThanOrEqual(notices.count, 1)
            return notices.first
        }
        func all(_ state: InstallCatchUpState, work: InstallCatchUpWork? = nil, _ automation: AppUpdateAutomation = .download,
                 dismissed: Set<InstallCatchUpNotice.Kind> = [], serverWhenIdle: Bool = false, refused: Bool = false) -> [InstallCatchUpNotice] {
            InstallCatchUpNotice.visible(state: state, work: work, automation: automation, dismissed: dismissed,
                                         serverWhenIdle: serverWhenIdle, serverAutomaticRefused: refused)
        }
        XCTAssertNil(visible(InstallCatchUpState()))
        XCTAssertNil(visible(InstallCatchUpState(server: .current, serverTerminals: 3)))
        XCTAssertNil(visible(InstallCatchUpState(server: .foreign(executable: "/tmp/dev/fugue-server"), serverTerminals: 3)))

        let server = InstallCatchUpState(server: stale, serverTerminals: 3)
        let notice = visible(server)
        XCTAssertEqual(notice, .serverUpdate(build: "101"))
        XCTAssertEqual(notice?.title, "Fugue Server Update Ready")
        XCTAssertEqual(notice?.detail, "Restarting closes your terminals and restores them")
        XCTAssertEqual(notice?.actions, [.restartServerWhenIdle, .restartServerNow])
        XCTAssertEqual(notice?.actions.map(\.title), ["Restart when Idle", "Restart Now"])
        XCTAssertEqual(notice?.actions.map(\.isProminent), [false, true])
        XCTAssertEqual(notice?.canBeDismissed, true)
        XCTAssertEqual(visible(server, .notify), notice)
        XCTAssertNil(visible(server, .install), "Install when Idle does it unasked")
        XCTAssertEqual(visible(server, .install, refused: true), notice, "unless that will not be tried")
        XCTAssertNil(visible(server, serverWhenIdle: true), "Restart when Idle was chosen")
        XCTAssertNil(visible(server, dismissed: [.serverUpdate]))
        XCTAssertNil(visible(InstallCatchUpState(server: stale, serverTerminals: 0)), "No terminal: restarted without a word")
        XCTAssertNil(visible(InstallCatchUpState(server: stale, serverTerminals: nil)))
        var surviving = server
        surviving.serverTerminalsSurviveRestart = true
        for automation in [AppUpdateAutomation.notify, .download, .install] {
            XCTAssertNil(visible(surviving, automation), "Its terminals keep running: restarted without a word")
            XCTAssertNil(visible(surviving, automation, refused: true))
        }

        var both = server
        both.replacedApp = RunningBuild(running: "100", onDisk: "101")
        XCTAssertEqual(all(both), [.appReplaced(build: "101"), .serverUpdate(build: "101")], "Both, the app's own nearest the edge")
        let app = visible(both, dismissed: [.serverUpdate])
        XCTAssertEqual(app, .appReplaced(build: "101"))
        XCTAssertEqual(app?.actions, [.relaunchNow], "Relaunching ends nothing, so nothing is offered but now")
        XCTAssertEqual(visible(both, dismissed: [.appReplaced]), notice)
        XCTAssertNil(visible(both, .install))

        var waiting = both
        waiting.sessionsAwaitRelaunch = true
        XCTAssertEqual(visible(waiting, .install), .sessionsAwaitRelaunch, "Dead terminals are said in every mode")
        XCTAssertEqual(visible(waiting, .install)?.actions, [.relaunchNow])

        XCTAssertEqual(all(both, work: .restartingServer), [.appReplaced(build: "101"), .working(.restartingServer)],
                       "in the place of the server's own notice")
        XCTAssertEqual(all(both, work: .restartingServer).map(\.subject), all(both).map(\.subject))
        let working = visible(waiting, work: .restartingServer, dismissed: [.working, .appReplaced])
        XCTAssertEqual(working, .working(.restartingServer))
        XCTAssertEqual(working?.actions, [])
        XCTAssertEqual(working?.canBeDismissed, false)
        XCTAssertEqual(visible(both, work: .relaunching)?.title, "Relaunching Fugue…")
    }

    /// Every string the notice, the menu and the confirmation show has its Chinese.
    func testEveryCatchUpStringIsTranslated() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Fugue/Localization/zh-Hans.lproj/Localizable.strings")
        let table = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        let notices: [InstallCatchUpNotice] = [.appReplaced(build: "1"), .serverUpdate(build: "1"), .serverUpdateWaiting(build: "1"),
                                               .sessionsAwaitRelaunch, .working(.restartingServer), .working(.relaunching)]
        var strings = notices.map(\.title) + notices.compactMap(\.detail)
        strings += [InstallCatchUpAction.restartServerNow, .restartServerWhenIdle, .relaunchNow].map(\.title)
        strings += ["Update Fugue Server…", "Relaunch Updated Fugue", "Update Server",
                    "Restarting the server closes its terminals. Fugue then reopens your windows, tabs and splits and resumes agent conversations.",
                    "These programs cannot be resumed and will end:", "and %d more",
                    "%d terminals are not open in Fugue and will not come back."]
        for string in strings {
            let translated = try XCTUnwrap(table[string], "No Chinese for “\(string)”")
            XCTAssertNotEqual(translated, string)
        }
    }
}

/// `InstallCatchUpController` fed by hand: what it knows from the disk and from `server.info`,
/// and what it has the app do.
@MainActor
final class InstallCatchUpControllerTests: XCTestCase {
    private var controller: InstallCatchUpController!
    private var disk = InstallCatchUpController.DiskReading(app: nil, server: nil)
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var automation = AppUpdateAutomation.download
    private var serverIdle = AppUpdateIdleDecision.installNow
    private var appIdle = AppUpdateIdleDecision.installNow
    private var silentRestarts = 0
    private var silentRestartSucceeds = true
    private var serverUpdates: [Bool] = []
    private var relaunches: [AppRelaunchReason] = []
    private var confirmations = 0
    private var confirm = true
    private var applies = true
    private var sessionsWait = false
    private var statusCalls: [Bool] = []

    /// Nowhere on this Mac: the comparison resolves paths, and no real install is looked at.
    private let installPath = "/Volumes/FugueCatchUpTests/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"

    override func setUp() async throws {
        try await super.setUp()
        setUpController()
    }

    private func setUpController() {
        let controller = InstallCatchUpController()
        controller.readDisk = { [unowned self] in self.disk }
        controller.now = { [unowned self] in self.clock }
        controller.automation = { [unowned self] in self.automation }
        var actions = InstallCatchUpController.Actions()
        actions.serverRestartIdle = { [unowned self] _, _ in self.serverIdle }
        actions.appRelaunchIdle = { [unowned self] _ in self.appIdle }
        actions.restartServerSilently = { [unowned self] done in
            self.silentRestarts += 1
            done(self.silentRestartSucceeds)
        }
        actions.confirmServerUpdate = { [unowned self] in self.confirmations += 1; return self.confirm }
        actions.applyServerUpdate = { [unowned self] userInitiated in self.serverUpdates.append(userInitiated); return self.applies }
        actions.relaunch = { [unowned self] reason, _ in self.relaunches.append(reason); return true }
        actions.serverStatusChanged = { [unowned self] running in self.statusCalls.append(running); return self.sessionsWait }
        controller.actions = actions
        self.controller = controller
    }

    private func installed(_ revision: String, build: String = "101") -> ServerBuildIdentity {
        ServerBuildIdentity(build: build, revision: revision, executable: installPath)
    }

    private func info(revision: String?, terminals: Int, executable: String? = nil, reports: Bool = true) -> Fugue.ServerInfoDTO {
        var info = Fugue.ServerInfoDTO(protocolVersion: 1, server_pid: 7, version: "0.9.1", uptime_seconds: 1, state_dir: "/tmp",
                                 session_count: terminals > 0 ? 1 : 0, window_count: terminals, block_count: terminals,
                                 feishu_enabled: false, feishu_state: "off", feishu_bindings: 0)
        info.features = reports ? [FugueServerSettingsKit.ServerInfoDTO.buildIdentityFeature] : []
        info.build = "100"
        info.revision = revision
        info.executable = executable ?? installPath
        return info
    }

    /// The first reading, as at launch: the install as this process started from it.
    private func launch(server revision: String = "aaa") {
        disk = .init(app: RunningBuild(running: "100", onDisk: "100"), server: installed(revision, build: "100"))
        controller.checkDisk()
    }

    /// An update replaced the bundle, and the reading has settled.
    private func update(server revision: String = "bbb", app build: String = "101") {
        disk = .init(app: RunningBuild(running: "100", onDisk: build), server: installed(revision, build: build))
        controller.checkDisk()
        clock += controller.settleTime + 1
        controller.checkDisk()
    }

    func testAServerOfThisInstallThatFallsBehindIsStale() {
        launch()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        XCTAssertEqual(controller.state.server, .current)
        XCTAssertFalse(controller.offersServerUpdate)
        XCTAssertNil(controller.visibleNotices.first)

        update(server: "bbb", app: "100")
        XCTAssertTrue(controller.state.server.isStale)
        XCTAssertEqual(controller.state.serverTerminals, 2)
        XCTAssertNil(controller.state.replacedApp)
        XCTAssertTrue(controller.offersServerUpdate)
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))
        XCTAssertEqual(serverUpdates, [], "Download Automatically asks")

        // The update restarted it: nothing waits.
        controller.serverStatusChanged(.running(info(revision: "bbb", terminals: 2)))
        XCTAssertEqual(controller.state.server, .current)
        XCTAssertNil(controller.visibleNotices.first)
    }

    /// Another program restarted the server right after an update was put on disk, before that
    /// reading settled: the server is the install's, so no notice stays and it is not restarted.
    func testAServerRestartedRightAfterAnUpdateIsCurrentAtOnce() {
        launch()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        update(server: "bbb", app: "100")
        XCTAssertNotNil(controller.visibleNotices.first)

        disk = .init(app: RunningBuild(running: "100", onDisk: "100"), server: installed("ccc", build: "102"))
        controller.serverStatusChanged(.running(info(revision: "ccc", terminals: 0)))
        XCTAssertEqual(controller.state.server, .current)
        XCTAssertNil(controller.visibleNotices.first)
        XCTAssertEqual(silentRestarts, 0)

        // A server that is not the disk's either says nothing about it.
        disk = .init(app: RunningBuild(running: "100", onDisk: "100"), server: installed("ddd", build: "103"))
        controller.serverStatusChanged(.running(info(revision: "eee", terminals: 2)))
        XCTAssertEqual(controller.state.installedServerRevision, "ccc")
    }

    /// The restart the user asked for ended: the server it started is taken before what waits is
    /// looked at again, so it is neither offered nor restarted once more.
    func testTheRestartTheUserAskedForLeavesNothingWaiting() {
        launch()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        update(server: "bbb", app: "100")
        controller.restartServerNow()
        XCTAssertEqual(controller.visibleNotices.first, .working(.restartingServer))
        controller.workEnded(server: info(revision: "bbb", terminals: 0))
        XCTAssertEqual(controller.state.server, .current)
        XCTAssertNil(controller.visibleNotices.first)
        XCTAssertEqual(silentRestarts, 0)
    }

    func testAForeignOrSilentServerIsLeftAlone() {
        launch()
        update()
        controller.serverStatusChanged(.running(info(revision: "zzz", terminals: 0, executable: "/Users/someone/dev/target/debug/fugue-server")))
        XCTAssertEqual(controller.state.server, .foreign(executable: "/Users/someone/dev/target/debug/fugue-server"))
        XCTAssertEqual(silentRestarts, 0)
        XCTAssertFalse(controller.offersServerUpdate)

        // An install that does not say what server it carries (a development build): nothing to compare.
        disk = .init(app: RunningBuild(running: "100", onDisk: "101"), server: ServerBuildIdentity(build: "101", executable: installPath))
        controller.checkDisk()
        clock += controller.settleTime + 1
        controller.checkDisk()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 0)))
        XCTAssertEqual(controller.state.server, .unknown)
        XCTAssertEqual(silentRestarts, 0)
        XCTAssertEqual(serverUpdates, [])
        XCTAssertFalse(controller.offersServerUpdate)
    }

    /// A server from before `build_identity.v1` says nothing of itself: any install that names
    /// its server is newer.
    func testAServerThatPredatesBuildIdentityIsStale() {
        launch()
        controller.serverStatusChanged(.running(info(revision: nil, terminals: 2, reports: false)))
        XCTAssertTrue(controller.state.server.isStale)
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))
    }

    func testAReplacedBundleCountsOnlyOnceItSettlesAndNeverWhileUnreadable() {
        launch()
        XCTAssertNil(controller.state.replacedApp)

        // Being written: unreadable, then half new.
        disk = .init(app: nil, server: nil)
        controller.checkDisk()
        XCTAssertNil(controller.state.replacedApp, "An unreadable bundle is not a replaced one")
        disk = .init(app: RunningBuild(running: "100", onDisk: "101"), server: installed("aaa", build: "100"))
        controller.checkDisk()
        XCTAssertNil(controller.state.replacedApp, "Seen once")
        clock += 3
        disk = .init(app: RunningBuild(running: "100", onDisk: "101"), server: installed("bbb", build: "101"))
        controller.checkDisk()
        XCTAssertNil(controller.state.replacedApp, "It changed again: the copy is still running")
        clock += controller.settleTime - 1
        controller.checkDisk()
        XCTAssertNil(controller.state.replacedApp)
        clock += 2
        controller.checkDisk()
        XCTAssertEqual(controller.state.replacedApp, RunningBuild(running: "100", onDisk: "101"))
        XCTAssertTrue(controller.offersRelaunch)
        XCTAssertEqual(controller.visibleNotices.first, .appReplaced(build: "101"))

        // Put back (a downgrade to the build that runs): nothing waits.
        disk = .init(app: RunningBuild(running: "100", onDisk: "100"), server: installed("aaa", build: "100"))
        controller.checkDisk()
        clock += controller.settleTime + 1
        controller.checkDisk()
        XCTAssertNil(controller.state.replacedApp)
        XCTAssertFalse(controller.offersRelaunch)
    }

    func testAStaleServerWithoutTerminalsIsRestartedOnceWithoutAWord() {
        launch()
        update(app: "100")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 0)))
        XCTAssertEqual(silentRestarts, 1)
        XCTAssertNil(controller.visibleNotices.first)
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 0)))
        controller.evaluate()
        XCTAssertEqual(silentRestarts, 1, "A restart that left it stale is not repeated")
        XCTAssertEqual(serverUpdates, [])
    }

    /// A stale server whose terminals survive the restart is restarted without a word, terminals
    /// and all, in every update setting, once no agent is mid-turn: while one is (or the server
    /// cannot say), no notice, no question, and the idle checks ask again.
    func testAStaleServerWhoseTerminalsSurviveWaitsSilentlyForAgentsMidTurn() {
        for setting in [AppUpdateAutomation.notify, .download, .install] {
            silentRestarts = 0
            automation = setting
            serverIdle = .deferInstall(reason: "inUse")
            var busy: [ServerBusyTerminalDTO]? = [ServerBusyTerminalDTO(block_id: "block:1", name: "codex web", reason: "working", agent: "codex")]
            controller.actions.serverBusyTerminals = { busy }
            launch()
            update(app: "100")
            var polled = info(revision: "aaa", terminals: 3)
            polled.features = (polled.features ?? []) + [ServerHolders.feature]
            polled.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: 3, direct_blocks: 0, terminals_survive_restart: true)
            controller.serverStatusChanged(.running(polled))
            XCTAssertTrue(controller.state.serverTerminalsSurviveRestart)
            XCTAssertEqual(silentRestarts, 0, "\(setting): an agent is mid-turn")
            XCTAssertNil(controller.visibleNotices.first, "silent")
            XCTAssertTrue(controller.waitsForIdle, "asked again at the idle checks")
            busy = nil
            controller.evaluate()
            XCTAssertEqual(silentRestarts, 0, "\(setting): the server cannot say")
            busy = [ServerBusyTerminalDTO(block_id: "block:1", name: "codex web", reason: "unseen", agent: "codex")]
            controller.evaluate()
            XCTAssertEqual(silentRestarts, 1, "\(setting): only an unseen reply")
            XCTAssertNil(controller.visibleNotices.first)
            XCTAssertEqual(serverUpdates, [])
            XCTAssertEqual(confirmations, 0)
            controller.serverStatusChanged(.running(polled))
            XCTAssertEqual(silentRestarts, 1, "A restart that left it stale is not repeated")
            setUpController()
        }
    }

    /// The menu's Update Fugue Server… is the user's: it goes at once, agents mid-turn or not.
    func testTheUsersRestartDoesNotWaitForAgents() {
        controller.actions.serverBusyTerminals = { [ServerBusyTerminalDTO(block_id: "block:1", name: "claude", reason: "working", agent: "claude")] }
        launch()
        update(app: "100")
        var polled = info(revision: "aaa", terminals: 2)
        polled.features = (polled.features ?? []) + [ServerHolders.feature]
        polled.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: 2, direct_blocks: 0, terminals_survive_restart: true)
        controller.serverStatusChanged(.running(polled))
        XCTAssertEqual(silentRestarts, 0)
        XCTAssertTrue(controller.offersServerUpdate)
        controller.restartServerNow()
        XCTAssertEqual(serverUpdates, [true])
    }

    private func runSurvivingServerWithAgentMidTurn(revision running: String = "aaa") -> Fugue.ServerInfoDTO {
        controller.actions.serverBusyTerminals = { [ServerBusyTerminalDTO(block_id: "block:1", name: "claude", reason: "working", agent: "claude")] }
        var polled = info(revision: running, terminals: 2)
        polled.features = (polled.features ?? []) + [ServerHolders.feature]
        polled.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: 2, direct_blocks: 0, terminals_survive_restart: true)
        controller.serverStatusChanged(.running(polled))
        return polled
    }

    /// The restart of a server whose terminals survive it waits for agents mid-turn without a
    /// word; after a minute the notice says so, once, and "Restart Now" goes at once.
    func testAServerUpdateWaitingForAgentsSaysSoOnceAfterAMinute() {
        var shown: String?
        controller.actions.waitNoticeShownRevision = { shown }
        controller.actions.setWaitNoticeShownRevision = { shown = $0 }
        launch()
        update(app: "100")
        _ = runSurvivingServerWithAgentMidTurn()
        XCTAssertNil(controller.visibleNotices.first, "silent at first")
        clock += InstallCatchUpController.serverWaitNoticeDelay - 1
        controller.evaluate()
        XCTAssertNil(controller.visibleNotices.first, "not before a minute")
        clock += 2
        controller.evaluate()
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdateWaiting(build: "100"))
        XCTAssertEqual(controller.visibleNotices.first?.actions, [.restartServerNow])
        XCTAssertEqual(controller.visibleNotices.first?.canBeDismissed, true)
        XCTAssertEqual(shown, "bbb", "remembered for this update")
        XCTAssertEqual(silentRestarts, 0)

        controller.run(.restartServerNow)
        XCTAssertEqual(serverUpdates, [true], "the user's restart does not wait for agents")
    }

    /// The app's own update and the server's are on screen together, and each is closed alone.
    func testTheAppsNoticeAndTheServersAreShownTogetherAndClosedAlone() {
        var shown: String?
        controller.actions.waitNoticeShownRevision = { shown }
        controller.actions.setWaitNoticeShownRevision = { shown = $0 }
        launch()
        update(server: "bbb", app: "101")
        _ = runSurvivingServerWithAgentMidTurn()
        clock += InstallCatchUpController.serverWaitNoticeDelay + 1
        controller.evaluate()
        XCTAssertEqual(controller.visibleNotices.map(\.kind), [.appReplaced, .serverUpdateWaiting])
        XCTAssertEqual(shown, "bbb", "on screen, so seen")
        XCTAssertTrue(controller.dismissNotice(.serverUpdateWaiting))
        XCTAssertEqual(controller.visibleNotices.map(\.kind), [.appReplaced])
        XCTAssertFalse(controller.dismissNotice(.serverUpdateWaiting), "it is gone already")
        XCTAssertTrue(controller.dismissNotice(), "without a name: the one nearest the edge")
        XCTAssertTrue(controller.visibleNotices.isEmpty)
    }

    func testTheWaitingNoticeIsShownOncePerUpdateAlsoAfterARelaunch() {
        var shown: String?
        let remember = { [unowned self] in
            self.controller.actions.waitNoticeShownRevision = { shown }
            self.controller.actions.setWaitNoticeShownRevision = { shown = $0 }
        }
        remember()
        launch()
        update(app: "100")
        _ = runSurvivingServerWithAgentMidTurn()
        clock += InstallCatchUpController.serverWaitNoticeDelay + 1
        controller.evaluate()
        XCTAssertEqual(controller.visibleNotices.first?.kind, .serverUpdateWaiting)
        XCTAssertTrue(controller.dismissNotice())
        clock += 600
        controller.evaluate()
        XCTAssertNil(controller.visibleNotices.first, "dismissed: stays away; the menu still offers it")
        XCTAssertTrue(controller.offersServerUpdate)

        // The app relaunches; the same update still waits.
        setUpController()
        remember()
        launch(server: "bbb")
        _ = runSurvivingServerWithAgentMidTurn()
        clock += InstallCatchUpController.serverWaitNoticeDelay + 1
        controller.evaluate()
        XCTAssertNil(controller.visibleNotices.first, "one update says it once")

        // A newer update says it again.
        update(server: "ccc", app: "100")
        _ = runSurvivingServerWithAgentMidTurn()
        controller.evaluate()
        XCTAssertNil(controller.visibleNotices.first)
        clock += InstallCatchUpController.serverWaitNoticeDelay + 1
        controller.evaluate()
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdateWaiting(build: "100"))
        XCTAssertEqual(shown, "ccc")
    }

    /// Once the stale server is the install's, what ran from the replaced bundle is going: the
    /// app is told (it removes the bundle copies nothing runs from any more).
    func testAServerThatCaughtUpIsReported() {
        var caughtUp = 0
        controller.actions.serverCaughtUp = { caughtUp += 1 }
        launch()
        update(app: "100")
        let polled = runSurvivingServerWithAgentMidTurn()
        XCTAssertEqual(caughtUp, 0)
        controller.serverStatusChanged(.running(polled))
        XCTAssertEqual(caughtUp, 0, "still stale")
        controller.serverStatusChanged(.running(info(revision: "bbb", terminals: 2)))
        XCTAssertEqual(controller.state.server, .current)
        XCTAssertEqual(caughtUp, 1)
    }

    /// A terminal opened just then, or the server would not stop: asked again at the next
    /// `server.info`, a few times only.
    func testASilentRestartThatDidNotComeAboutIsTriedAgainAFewTimes() {
        silentRestartSucceeds = false
        launch()
        update(app: "100")
        for uptime in 1...6 {
            var polled = info(revision: "aaa", terminals: 0)
            polled.uptime_seconds = Int64(uptime)
            controller.serverStatusChanged(.running(polled))
        }
        XCTAssertEqual(silentRestarts, InstallCatchUpController.silentRestartAttempts)
    }

    func testInstallWhenIdleRestartsTheServerOnceNothingWouldBeInterrupted() {
        automation = .install
        serverIdle = .deferInstall(reason: "agentWorking")
        launch()
        update(app: "100")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        XCTAssertEqual(serverUpdates, [], "An agent is working")
        XCTAssertTrue(controller.waitsForIdle)
        XCTAssertNil(controller.visibleNotices.first, "No notice: it happens by itself")
        XCTAssertTrue(controller.offersServerUpdate, "The menu offers it meanwhile")

        serverIdle = .installNow
        controller.evaluate()
        XCTAssertEqual(serverUpdates, [false])
        XCTAssertEqual(controller.visibleNotices.first, .working(.restartingServer))
        XCTAssertFalse(controller.offersServerUpdate)
        controller.evaluate()
        XCTAssertEqual(serverUpdates, [false], "Once")
        XCTAssertEqual(confirmations, 0, "Idle: nothing to ask")
    }

    func testAnUnaskedUpdateThatDoesNotStartIsNotRepeatedAndTheNoticeAsks() {
        automation = .install
        applies = false
        launch()
        update(app: "100")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        XCTAssertEqual(serverUpdates, [false])
        controller.evaluate()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 3)))
        XCTAssertEqual(serverUpdates, [false], "Not every few seconds")
        XCTAssertFalse(controller.waitsForIdle)
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))

        // Another update: tried again.
        applies = true
        update(server: "ccc", app: "100")
        XCTAssertEqual(serverUpdates, [false, false])
    }

    func testTheNoticesChoices() {
        serverIdle = .deferInstall(reason: "windowVisible")
        launch()
        update(app: "100")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))

        // Dismissed: gone, and the menu still offers it.
        XCTAssertTrue(controller.dismissNotice())
        XCTAssertNil(controller.visibleNotices.first)
        XCTAssertTrue(controller.offersServerUpdate)
        XCTAssertFalse(controller.dismissNotice())

        // Restart when Idle: waits for the idle moment.
        controller.run(.restartServerWhenIdle)
        XCTAssertTrue(controller.waitsForIdle)
        XCTAssertEqual(serverUpdates, [])
        serverIdle = .installNow
        controller.evaluate()
        XCTAssertEqual(serverUpdates, [false])
    }

    func testRestartNowAsksFirstAndGoesOnOnlyWithAYes() {
        launch()
        update(app: "100")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        confirm = false
        controller.run(.restartServerNow)
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(serverUpdates, [], "Cancelled")
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))

        confirm = true
        controller.restartServerNow()
        XCTAssertEqual(serverUpdates, [true])
        XCTAssertEqual(controller.visibleNotices.first, .working(.restartingServer))

        // The server would not stop: offered again.
        controller.workEnded()
        XCTAssertEqual(controller.visibleNotices.first, .serverUpdate(build: "100"))
    }

    func testAReplacedAppRelaunchesWhenIdleWithInstallWhenIdle() {
        automation = .install
        appIdle = .deferInstall(reason: "inUse")
        launch()
        update(server: "aaa")
        XCTAssertEqual(relaunches, [], "The user is typing")
        XCTAssertTrue(controller.waitsForIdle)
        appIdle = .installNow
        controller.evaluate()
        XCTAssertEqual(relaunches, [.appReplaced])
        XCTAssertEqual(controller.visibleNotices.first, .working(.relaunching))
    }

    func testTheReplacedAppsNoticeRelaunchesOnlyWhenAsked() {
        appIdle = .deferInstall(reason: "inUse")
        launch()
        update(server: "aaa")
        XCTAssertEqual(controller.visibleNotices.first, .appReplaced(build: "101"))
        XCTAssertFalse(controller.waitsForIdle)
        controller.dismissNotice()
        XCTAssertNil(controller.visibleNotices.first)
        XCTAssertEqual(relaunches, [])
        controller.run(.relaunchNow)
        XCTAssertEqual(relaunches, [.appReplaced], "The menu's Relaunch does it now")
    }

    func testTheAppsRelaunchGoesBeforeTheServersUpdate() {
        automation = .install
        launch()
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 2)))
        update()
        XCTAssertEqual(relaunches, [.appReplaced])
        XCTAssertEqual(serverUpdates, [], "The launch that follows finishes the server's update when it can")
    }

    func testSessionsOfAServerThatCameBackWaitForARelaunchThatWasHeldBack() {
        launch()
        sessionsWait = true
        controller.serverStatusChanged(.stopped)
        XCTAssertEqual(Set(statusCalls), [false], "Stopped: its sessions are saved, and nothing reopens yet")
        controller.serverStatusChanged(.running(info(revision: "aaa", terminals: 0)))
        XCTAssertEqual(statusCalls.last, true)
        XCTAssertTrue(controller.state.sessionsAwaitRelaunch)
        XCTAssertEqual(controller.visibleNotices.first, .sessionsAwaitRelaunch)
        XCTAssertTrue(controller.offersRelaunch)
        XCTAssertTrue(controller.waitsForIdle, "Asked again when the dialog is gone")

        controller.run(.relaunchNow)
        XCTAssertEqual(relaunches, [.serverRestarted])
    }
}
