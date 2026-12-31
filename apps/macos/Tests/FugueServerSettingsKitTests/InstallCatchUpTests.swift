import Darwin
import XCTest
@testable import FugueServerSettingsKit

/// What the menu bar helper and Fugue Agents do about a stale server, a server of another install
/// and their own replaced bundle: the decisions and the words, with nothing started or asked.
final class InstallCatchUpTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-catchup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        ServerSettingsLocalization.language = .english
    }

    override func tearDown() {
        ServerSettingsLocalization.language = .english
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private let running = ServerBuildIdentity(build: "777", revision: "aaaa", executable: "/Applications/Fugue.app/x")
    private let installed = ServerBuildIdentity(build: "778", revision: "bbbb", executable: "/Applications/Fugue.app/x")
    private var stale: ServerFreshness { .stale(running: running, installed: installed) }

    private func makeApp(_ name: String = "Fugue.app", identifier: String?) throws -> URL {
        let app = scratch.appendingPathComponent(name)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleVersion": "1"]
        if let identifier { info["CFBundleIdentifier"] = identifier }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    // MARK: The Terminal app

    func testTheTerminalAppIsTheOneWithTheInstallsOwnIdentifier() throws {
        let app = try makeApp(identifier: "local.fugue.qa")
        XCTAssertEqual(FugueInstall.terminalBundleIdentifier(of: app), "local.fugue.qa")
        var asked: [String] = []
        let programs: (String) -> [RunningProgram] = { id in
            asked.append(id)
            return id == "local.fugue.qa" ? [RunningProgram(pid: 4242, bundlePath: app.path)] : []
        }
        XCTAssertTrue(FugueInstall.terminalAppIsRunning(of: app, programs: programs, ownPID: 1))
        XCTAssertEqual(asked, ["local.fugue.qa"], "the installed Fugue's identifier is not assumed")
        // This process is not "the Terminal app running": a Terminal opened from the disk image
        // asks about the copy in Applications.
        XCTAssertFalse(FugueInstall.terminalAppIsRunning(of: app, programs: programs, ownPID: 4242))
        // Only a copy running from a given place.
        let elsewhere = scratch.appendingPathComponent("Elsewhere/Fugue.app")
        XCTAssertFalse(FugueInstall.terminalAppIsRunning(of: app, onlyAt: elsewhere, programs: programs, ownPID: 1))
        XCTAssertTrue(FugueInstall.terminalAppIsRunning(of: app, onlyAt: app, programs: programs, ownPID: 1))
        // No install, or one whose Info.plist names no identifier: nothing runs.
        XCTAssertFalse(FugueInstall.terminalAppIsRunning(of: nil, programs: { _ in [RunningProgram(pid: 9)] }))
        let unnamed = try makeApp("Unnamed.app", identifier: nil)
        XCTAssertFalse(FugueInstall.terminalAppIsRunning(of: unnamed, programs: { _ in [RunningProgram(pid: 9)] }))
    }

    // MARK: A stale server

    func testAStaleServerWithoutTerminalsRestartsSilentlyOnlyWhenNoTerminalAppRuns() {
        for program in [InstallProgram.helper, .deck] {
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: 0, terminalAppRunning: false),
                           .restartSilently)
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: 3, terminalAppRunning: false),
                           .offer(running: running, installed: installed, terminalAppRunning: false))
            // A server that does not say how many terminals it runs is not restarted on a guess.
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: nil, terminalAppRunning: false),
                           .offer(running: running, installed: installed, terminalAppRunning: false))
        }
    }

    /// A server whose terminals run in PTY holders keeps them across the restart: they are no
    /// reason to ask, and the restart nobody was asked about goes ahead once no agent is in the
    /// middle of a turn. While one is (or that cannot be read) it waits: the helper's menu names
    /// the update, Fugue Agents says that it waits. While the Terminal app runs it still decides,
    /// and a restart already tried for this install is not repeated.
    func testAStaleServerWhoseTerminalsSurviveRestartsSilentlyOnceNoAgentIsMidTurn() {
        for program in [InstallProgram.helper, .deck] {
            for blocks in [3, nil] as [Int?] {
                XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: blocks, terminalAppRunning: false,
                                                    terminalsSurviveRestart: true, agentsMidTurn: 0), .restartSilently, "\(String(describing: blocks))")
                for midTurn in [1, nil] as [Int?] {
                    XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: blocks, terminalAppRunning: false,
                                                        terminalsSurviveRestart: true, agentsMidTurn: midTurn),
                                   program == .helper ? .offer(running: running, installed: installed, terminalAppRunning: false)
                                       : .waiting(running: running, installed: installed),
                                   "\(program) waits while an agent is mid-turn (\(String(describing: midTurn)))")
                }
            }
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: 0, terminalAppRunning: false,
                                                terminalsSurviveRestart: true, agentsMidTurn: nil), .restartSilently, "no terminal: nothing to wait for")
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: 3, terminalAppRunning: false,
                                                silentRestartTried: true, terminalsSurviveRestart: true, agentsMidTurn: 0),
                           .offer(running: running, installed: installed, terminalAppRunning: false))
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: .current, blockCount: 3, terminalAppRunning: false,
                                                terminalsSurviveRestart: true, agentsMidTurn: 0), .nothing)
        }
        XCTAssertEqual(ServerCatchUp.action(for: .helper, freshness: stale, blockCount: 3, terminalAppRunning: true,
                                            terminalsSurviveRestart: true, agentsMidTurn: 0),
                       .offer(running: running, installed: installed, terminalAppRunning: true))
        XCTAssertEqual(ServerCatchUp.action(for: .deck, freshness: stale, blockCount: 3, terminalAppRunning: true,
                                            terminalsSurviveRestart: true, agentsMidTurn: 0), .nothing, "the Terminal app restarts it now")
        for midTurn in [1, nil] as [Int?] {
            XCTAssertEqual(ServerCatchUp.action(for: .deck, freshness: stale, blockCount: 3, terminalAppRunning: true,
                                                terminalsSurviveRestart: true, agentsMidTurn: midTurn),
                           .waiting(running: running, installed: installed), "as the Terminal app's own notice")
        }
    }

    /// Agents mid-turn are the ones working or waiting on the user; a reply nobody has seen is
    /// not one, and an answer that could not be read is not known to be safe.
    func testWhichAgentsAreMidTurn() throws {
        let busy = try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"""
        [{"block_id": "b1", "name": "claude · api", "reason": "working"},
         {"block_id": "b2", "name": "codex · web", "reason": "blocked"},
         {"block_id": "b3", "name": "claude · docs", "reason": "unseen"}]
        """#.utf8))
        XCTAssertEqual(ServerHolders.agentsMidTurn(busy), 2)
        XCTAssertEqual(ServerHolders.agentsMidTurn(Array(busy.suffix(1))), 0, "only an unseen reply")
        XCTAssertEqual(ServerHolders.agentsMidTurn([]), 0)
        XCTAssertNil(ServerHolders.agentsMidTurn(nil))
        XCTAssertFalse(ServerRestart.Outcome.waitsForAgents(2).replacedServer)
        XCTAssertFalse(ServerRestart.Outcome.waitsForAgents(-1).keptTerminals)
    }

    func testWhileTheTerminalAppRunsTheHelperAndDeckOnlyShowTheUpdate() {
        for blocks in [0, 5] {
            XCTAssertEqual(ServerCatchUp.action(for: .helper, freshness: stale, blockCount: blocks, terminalAppRunning: true),
                           .offer(running: running, installed: installed, terminalAppRunning: true))
            XCTAssertEqual(ServerCatchUp.action(for: .deck, freshness: stale, blockCount: blocks, terminalAppRunning: true),
                           blocks == 0 ? .nothing : .offer(running: running, installed: installed, terminalAppRunning: true),
                           "without a terminal the Terminal app restarts it without a word")
        }
    }

    func testACurrentUnknownOrForeignServerIsNeverRestarted() {
        for program in [InstallProgram.helper, .deck] {
            for terminal in [true, false] {
                XCTAssertEqual(ServerCatchUp.action(for: program, freshness: .current, blockCount: 0, terminalAppRunning: terminal), .nothing)
                XCTAssertEqual(ServerCatchUp.action(for: program, freshness: .unknown, blockCount: 0, terminalAppRunning: terminal), .nothing)
            }
        }
        let foreign = ServerFreshness.foreign(executable: "/Users/me/FugueQA.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server")
        XCTAssertEqual(ServerCatchUp.action(for: .helper, freshness: foreign, blockCount: 0, terminalAppRunning: false),
                       .foreign(executable: "/Users/me/FugueQA.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"))
        XCTAssertEqual(ServerCatchUp.action(for: .deck, freshness: foreign, blockCount: 0, terminalAppRunning: false), .nothing)
    }

    func testTheMenuLinesNameTheBuildsAndWhereAForeignServerIsFrom() {
        XCTAssertEqual(ServerCatchUp.waitingLine(running: running, installed: installed), "Server update waiting: build 777 → 778")
        // A server from before it reported its build.
        XCTAssertEqual(ServerCatchUp.waitingLine(running: ServerBuildIdentity(), installed: installed), "Server update waiting: build 778")
        // The same build number with another server (a local rebuild): no arrow from 778 to 778.
        XCTAssertEqual(ServerCatchUp.waitingLine(running: ServerBuildIdentity(build: "778", revision: "aaaa"), installed: installed),
                       "A server update is waiting")
        XCTAssertEqual(ServerCatchUp.foreignLine(
            executable: "/Users/me/repos/.cache/qa/FugueQA.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server", home: "/Users/me"),
            "Server runs from another install: ~/repos/.cache/qa/FugueQA.app")
        XCTAssertEqual(ServerCatchUp.foreignLine(executable: "/opt/fugue/fugue-server", home: "/Users/me"),
                       "Server runs from another install: /opt/fugue/fugue-server")
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(ServerCatchUp.waitingLine(running: running, installed: installed), "Server 更新待生效：构建 777 → 778")
        XCTAssertEqual(SL("Update Server…"), "更新 Server…")
    }

    // MARK: The confirmation

    func testAnUpdateSaysWhatHappensToTheSessionsWithAndWithoutTheTerminalApp() throws {
        let busy = try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"""
        [{"block_id": "b1", "name": "claude · api", "reason": "working"},
         {"block_id": "b2", "name": "codex · web", "reason": "blocked"}]
        """#.utf8))
        XCTAssertEqual(ServerStopConfirmation.title(.update(terminalAppRunning: false)), "Update the Fugue Server?")
        XCTAssertEqual(ServerStopConfirmation.confirmButton(.update(terminalAppRunning: true)), "Update Server")
        let closed = ServerStopConfirmation.detail(.update(terminalAppRunning: false), busy: busy)
        XCTAssertTrue(closed.hasPrefix("The server restarts to finish the update. The terminal sessions hosted on it will be closed."), closed)
        XCTAssertTrue(closed.contains("claude · api is still working"), closed)
        XCTAssertTrue(closed.contains("codex · web is waiting on a response"), closed)
        let reopened = ServerStopConfirmation.detail(.update(terminalAppRunning: true), busy: [])
        XCTAssertEqual(reopened, "The server restarts to finish the update. Fugue reopens your terminal sessions afterwards.")
        // Restart and Stop read as before.
        XCTAssertEqual(ServerStopConfirmation.title(.restart), ServerStopConfirmation.title(restart: true))
        XCTAssertEqual(ServerStopConfirmation.detail(.stop, busy: busy), ServerStopConfirmation.detail(restart: false, busy: busy))
        XCTAssertEqual(ServerStopConfirmation.confirmButton(.restart), "Restart Server")
        XCTAssertEqual(ServerStopConfirmation.confirmButton(.stop), "Stop Server")
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(ServerStopConfirmation.title(.update(terminalAppRunning: false)), "确定要更新 Fugue Server 吗？")
        XCTAssertTrue(ServerStopConfirmation.detail(.update(terminalAppRunning: false), busy: busy).contains("将被关闭"))
        XCTAssertTrue(ServerStopConfirmation.detail(.update(terminalAppRunning: true), busy: busy).contains("重新打开"))
    }

    /// Restarting or updating a server whose terminals survive asks nothing; stopping it asks as
    /// before and says that a restart would keep them.
    func testOnlyAStopAsksAboutAServerWhoseTerminalsSurviveARestart() throws {
        let busy = try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"""
        [{"block_id": "b1", "name": "claude · api", "reason": "working"}]
        """#.utf8))
        let surviving = ServerStopContext(blockCount: 2, busy: busy, terminalsSurviveRestart: true)
        let ending = ServerStopContext(blockCount: 2, busy: busy, terminalsSurviveRestart: false)
        for purpose in [ServerStopConfirmation.Purpose.restart, .update(terminalAppRunning: true), .update(terminalAppRunning: false)] {
            XCTAssertFalse(ServerStopConfirmation.needed(purpose, context: surviving), "\(purpose)")
            XCTAssertTrue(ServerStopConfirmation.needed(purpose, context: ending), "\(purpose)")
        }
        XCTAssertTrue(ServerStopConfirmation.needed(.stop, context: surviving))
        XCTAssertTrue(ServerStopConfirmation.needed(.stop, context: ending))
        XCTAssertFalse(ServerStopConfirmation.needed(.stop, context: ServerStopContext(terminalsSurviveRestart: true)), "Nothing runs: nothing to ask")

        let stop = ServerStopConfirmation.detail(.stop, busy: busy, terminalsSurviveRestart: true)
        XCTAssertTrue(stop.hasPrefix("Stopping the server will terminate active terminal sessions and pause Feishu sync. Restarting the server instead keeps them running."), stop)
        XCTAssertTrue(stop.contains("claude · api is still working"), stop)
        XCTAssertFalse(ServerStopConfirmation.detail(.stop, busy: busy).contains("keeps them running"), "Without holders a restart ends them too")

        XCTAssertEqual(HolderRespawnConfirmation.menuTitle(count: 2), "Restart Outdated Terminals (2)…")
        XCTAssertEqual(HolderRespawnConfirmation.title, "Restart Outdated Terminals?")
        let respawn = HolderRespawnConfirmation.detail(count: 2)
        XCTAssertTrue(respawn.contains("2 terminals run in an older terminal holder"), respawn)
        XCTAssertTrue(respawn.contains("ends the programs running in them"), respawn)
        XCTAssertTrue(respawn.contains("Agent conversations reopen"), respawn)
        XCTAssertTrue(respawn.contains("scrollback is lost"), respawn)
        XCTAssertEqual(HolderRespawnConfirmation.confirmButton, "Restart Terminals")

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertTrue(ServerStopConfirmation.detail(.stop, busy: [], terminalsSurviveRestart: true).hasSuffix("改为重启 Server 则可让它们继续运行。"))
        XCTAssertEqual(HolderRespawnConfirmation.menuTitle(count: 2), "重启过时的终端（2 个）…")
        XCTAssertEqual(HolderRespawnConfirmation.title, "确定要重启过时的终端吗？")
        XCTAssertTrue(HolderRespawnConfirmation.detail(count: 2).contains("滚动记录将丢失"))
        XCTAssertEqual(HolderRespawnConfirmation.confirmButton, "重启终端")
        XCTAssertEqual(SL("Fugue Server could not restart without closing its terminals."), "Fugue Server 无法在保留终端的情况下重启。")
    }

    // MARK: A replaced bundle

    func testABundleCountsAsReplacedOnlyAfterTheSameNewBuildIsReadTwice() {
        var watch = ReplacedBundleWatch()
        let same = RunningBuild(running: "777", onDisk: "777")
        let newer = RunningBuild(running: "777", onDisk: "778")
        XCTAssertFalse(watch.note(same, executablePresent: true))
        XCTAssertFalse(watch.note(newer, executablePresent: true), "one reading is not enough")
        XCTAssertTrue(watch.note(newer, executablePresent: true))
        XCTAssertEqual(watch.replacedBy, "778")
        // It stays replaced while the bundle cannot be read (another update under way).
        XCTAssertTrue(watch.note(nil, executablePresent: false))
        // Put back as it was (a downgrade to the running build): no longer replaced.
        XCTAssertFalse(watch.note(same, executablePresent: true))
        XCTAssertNil(watch.replacedBy)
    }

    func testAnUnreadableOrHalfWrittenBundleIsNotReplaced() {
        var watch = ReplacedBundleWatch()
        let newer = RunningBuild(running: "777", onDisk: "778")
        // The Info.plist is the new one, the executable is not there yet.
        XCTAssertFalse(watch.note(newer, executablePresent: false))
        XCTAssertFalse(watch.note(newer, executablePresent: false))
        // Readings interrupted by an unreadable bundle start over.
        XCTAssertFalse(watch.note(newer, executablePresent: true))
        XCTAssertFalse(watch.note(nil, executablePresent: true))
        XCTAssertFalse(watch.note(newer, executablePresent: true))
        // Two different new builds in a row (two updates back to back): wait for it to settle.
        XCTAssertFalse(watch.note(RunningBuild(running: "777", onDisk: "779"), executablePresent: true))
        XCTAssertTrue(watch.note(RunningBuild(running: "777", onDisk: "779"), executablePresent: true))
        XCTAssertEqual(watch.replacedBy, "779")
        // A bundle that is gone for good (moved to the Trash) never reads as replaced.
        var gone = ReplacedBundleWatch()
        for _ in 0..<5 { XCTAssertFalse(gone.note(nil, executablePresent: false)) }
    }

    func testAReadingOfABundleOnDisk() throws {
        // The test bundle is no `.app`: nothing to compare.
        XCTAssertNil(ReplacedBundleWatch.reading(of: Bundle(for: InstallCatchUpTests.self)).build)
    }

    func testAServerStillBehindAfterASilentRestartIsShownNotRestartedAgain() {
        for program in [InstallProgram.helper, .deck] {
            XCTAssertEqual(ServerCatchUp.action(for: program, freshness: stale, blockCount: 0, terminalAppRunning: false,
                                                silentRestartTried: true),
                           .offer(running: running, installed: installed, terminalAppRunning: false))
        }
    }

    func testTheHelperReopensForTheSameServerWithoutWhatWasAskedOfItOnce() {
        let helper = "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/FugueServerHelper"
        XCTAssertEqual(FugueServerHelper.reopenArguments(from: [helper, "--state-dir", "/tmp/fugue-501", "--socket", "/tmp/fugue-501/server.sock",
                                                                "--show-settings", "--page", "feishu"]),
                       ["--state-dir", "/tmp/fugue-501", "--socket", "/tmp/fugue-501/server.sock", "--after-update"])
        XCTAssertEqual(FugueServerHelper.reopenArguments(from: [helper, "--request-permission", "screen_recording", "--open-settings"]),
                       ["--after-update"])
        // Opened at login or by hand, and reopened once already.
        XCTAssertEqual(FugueServerHelper.reopenArguments(from: [helper]), ["--after-update"])
        XCTAssertEqual(FugueServerHelper.reopenArguments(from: [helper, "--after-update"]), ["--after-update"])
    }

    func testTheHelperReopensItselfOnlyWithItsSettingsWindowClosedAndNothingUnderWay() {
        XCTAssertTrue(SelfReopenPolicy.helperReopensNow(replaced: true, settingsWindowOpen: false, working: false))
        XCTAssertFalse(SelfReopenPolicy.helperReopensNow(replaced: true, settingsWindowOpen: true, working: false))
        XCTAssertFalse(SelfReopenPolicy.helperReopensNow(replaced: true, settingsWindowOpen: false, working: true))
        XCTAssertFalse(SelfReopenPolicy.helperReopensNow(replaced: false, settingsWindowOpen: false, working: false))
    }
}
