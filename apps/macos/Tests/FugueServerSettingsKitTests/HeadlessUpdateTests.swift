import XCTest
import FugueUpdateKit

/// The pure parts of the headless updater (`apps/macos/Sources/FugueUpdater`) and of the menu bar helper's
/// use of it: the settings it shares with the Terminal app, its decisions, its arguments, and
/// the outcome line the helper reads.
final class HeadlessUpdateTests: XCTestCase {
    // MARK: Settings

    private func settings(defaults: [String: String] = [:], info: [String: Any]) -> AppUpdateSettings {
        AppUpdateSettings(defaultsValue: { defaults[$0] }, infoDictionary: info)
    }

    private let releaseInfo: [String: Any] = [
        "SUFeedURL": "https://cdn.example.com/obj/bucket/pid/sparkle/appcast.xml",
        "SUPublicEDKey": "i1KeMIokmBQhdy1CC1cIhtXhe4iTo/yX36UCRQjHSU0=",
    ]

    func testSettingsDefaultToDownloadOnTheStableFeedOfTheBundle() {
        let resolved = settings(info: releaseInfo)
        XCTAssertEqual(resolved.automation, .download)
        XCTAssertEqual(resolved.channel, .stable)
        XCTAssertEqual(resolved.feedURLString, "https://cdn.example.com/obj/bucket/pid/sparkle/appcast.xml")
        XCTAssertEqual(resolved.publicEDKey, "i1KeMIokmBQhdy1CC1cIhtXhe4iTo/yX36UCRQjHSU0=")
        XCTAssertTrue(resolved.isConfigured)
    }

    func testSettingsFollowTheTerminalsDefaults() {
        let resolved = settings(defaults: ["updateAutomation": "notify", "updateChannel": " Beta\n"], info: releaseInfo)
        XCTAssertEqual(resolved.automation, .notify)
        XCTAssertEqual(resolved.channel, .beta)
        XCTAssertEqual(resolved.feedURLString, "https://cdn.example.com/obj/bucket/pid/sparkle/appcast-beta.xml")

        // What the Terminal does not understand, it ignores: so does the headless updater.
        let unknown = settings(defaults: ["updateAutomation": "always", "updateChannel": "nightly"], info: releaseInfo)
        XCTAssertEqual(unknown.automation, .download)
        XCTAssertEqual(unknown.channel, .stable)
    }

    func testACustomFeedWinsAsItIsAndAnInvalidOneIsIgnored() {
        let custom = settings(defaults: ["updateFeedURL": " http://127.0.0.1:8123/appcast.xml ", "updateChannel": "beta"],
                              info: releaseInfo)
        XCTAssertEqual(custom.feedURLString, "http://127.0.0.1:8123/appcast.xml")

        for invalid in ["", "ftp://example.com/appcast.xml", "appcast.xml", "https://"] {
            XCTAssertEqual(settings(defaults: ["updateFeedURL": invalid], info: releaseInfo).feedURLString,
                           "https://cdn.example.com/obj/bucket/pid/sparkle/appcast.xml", invalid)
        }
    }

    func testABundleWithoutFeedOrKeyIsNotConfigured() {
        XCTAssertFalse(settings(info: [:]).isConfigured)
        XCTAssertFalse(settings(info: ["SUFeedURL": "", "SUPublicEDKey": "key"]).isConfigured)
        XCTAssertFalse(settings(info: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "  "]).isConfigured)
        XCTAssertFalse(settings(info: ["SUFeedURL": "https://example.com/appcast.xml"]).isConfigured)
        // A custom feed alone does not make up for a missing key.
        XCTAssertFalse(settings(defaults: ["updateFeedURL": "https://example.com/appcast.xml"], info: [:]).isConfigured)
    }

    func testTheSharedKeysAndIntervalAreTheTerminals() {
        XCTAssertEqual(AppUpdateSettings.automationDefaultsKey, "updateAutomation")
        XCTAssertEqual(AppUpdateSettings.channelDefaultsKey, "updateChannel")
        XCTAssertEqual(AppUpdateSettings.feedURLDefaultsKey, "updateFeedURL")
        XCTAssertEqual(AppUpdateSettings.checkIntervalSeconds, 6 * 60 * 60)
    }

    // MARK: Decisions

    func testNotifyOnlyLooksAndTheOtherSettingsInstall() {
        XCTAssertEqual(HeadlessUpdatePolicy.action(mode: .auto, automation: .notify), .check)
        XCTAssertEqual(HeadlessUpdatePolicy.action(mode: .auto, automation: .download), .install)
        XCTAssertEqual(HeadlessUpdatePolicy.action(mode: .auto, automation: .install), .install)
        for automation in AppUpdateAutomation.allCases {
            XCTAssertEqual(HeadlessUpdatePolicy.action(mode: .check, automation: automation), .check)
            XCTAssertEqual(HeadlessUpdatePolicy.action(mode: .install, automation: automation), .install)
        }
        XCTAssertTrue(HeadlessUpdatePolicy.isUserInitiated(mode: .install))
        XCTAssertFalse(HeadlessUpdatePolicy.isUserInitiated(mode: .auto))
        XCTAssertFalse(HeadlessUpdatePolicy.isUserInitiated(mode: .check))
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func start(action: HeadlessUpdateAction = .install, terminalRunning: Bool = false, lockAcquired: Bool = true,
                       lastCheckAgo: TimeInterval? = nil, ignoresLastCheck: Bool = false,
                       needsAuthorization: Bool = false) -> HeadlessUpdatePolicy.Refusal? {
        HeadlessUpdatePolicy.refusalToStart(.init(
            action: action, terminalRunning: terminalRunning, lockAcquired: lockAcquired,
            lastCheck: lastCheckAgo.map { now.addingTimeInterval(-$0) }, now: now,
            ignoresLastCheck: ignoresLastCheck, needsAuthorization: needsAuthorization))
    }

    func testACycleStartsOnlyWhenNothingStandsInItsWay() {
        XCTAssertNil(start())
        XCTAssertNil(start(lastCheckAgo: 6 * 60 * 60))
        XCTAssertNil(start(lastCheckAgo: 3 * 24 * 60 * 60))
        XCTAssertNil(start(action: .check))
    }

    func testTheTerminalRunningStopsACycleBeforeAnythingElse() {
        XCTAssertEqual(start(terminalRunning: true)?.reason, .terminalRunning)
        // Even one the user asked for, with everything else against it too.
        XCTAssertEqual(start(terminalRunning: true, lockAcquired: false, lastCheckAgo: 60, ignoresLastCheck: true,
                             needsAuthorization: true)?.reason, .terminalRunning)
    }

    func testOnlyOneCycleRunsForAnInstall() {
        XCTAssertEqual(start(lockAcquired: false)?.reason, .busy)
        XCTAssertEqual(start(lockAcquired: false, ignoresLastCheck: true)?.reason, .busy)
    }

    func testTheFeedIsNotAskedMoreOftenThanTheTerminalWould() {
        let recent = start(lastCheckAgo: 60 * 60)
        XCTAssertEqual(recent?.reason, .checkedRecently)
        XCTAssertEqual(recent?.retryAfter, 5 * 60 * 60)
        XCTAssertEqual(start(action: .check, lastCheckAgo: 6 * 60 * 60 - 1)?.reason, .checkedRecently)
        // `--force`, and a run the user asked for, ask anyway.
        XCTAssertNil(start(lastCheckAgo: 60, ignoresLastCheck: true))
        // A last check in the future is a moved clock, not a reason to wait.
        XCTAssertNil(start(lastCheckAgo: -3600))
    }

    func testAnInstallThatWouldAskForAPasswordIsNotStarted() {
        XCTAssertEqual(start(needsAuthorization: true)?.reason, .needsAuthorization)
        // Looking needs no write access.
        XCTAssertNil(start(action: .check, needsAuthorization: true))
        // The feed is not asked at all when it was asked recently.
        XCTAssertEqual(start(lastCheckAgo: 60, needsAuthorization: true)?.reason, .checkedRecently)
    }

    func testADownloadWaitsForTheTerminalToCloseAndForAnUnmeteredNetwork() {
        func download(terminal: Bool = false, expensive: Bool = false, constrained: Bool = false,
                      user: Bool = false) -> HeadlessUpdateDeferral? {
            HeadlessUpdatePolicy.refusalToDownload(terminalRunning: terminal, isExpensive: expensive,
                                                   isConstrained: constrained, userInitiated: user)
        }
        XCTAssertNil(download())
        XCTAssertEqual(download(terminal: true), .terminalRunning)
        XCTAssertEqual(download(expensive: true), .networkMetered)
        XCTAssertEqual(download(constrained: true), .networkLowData)
        XCTAssertEqual(download(expensive: true, constrained: true), .networkLowData)
        // "Install Update" downloads on any network, like a check from the Terminal's menu,
        // but never under a running Terminal.
        XCTAssertNil(download(expensive: true, constrained: true, user: true))
        XCTAssertEqual(download(terminal: true, user: true), .terminalRunning)
    }

    func testAnInstallBacksOutWhenTheTerminalStartedMeanwhile() {
        XCTAssertNil(HeadlessUpdatePolicy.refusalToInstall(terminalRunning: false))
        XCTAssertEqual(HeadlessUpdatePolicy.refusalToInstall(terminalRunning: true), .terminalRunning)
    }

    func testEveryRunHasATimeLimit() {
        XCTAssertEqual(HeadlessUpdatePolicy.timeout(for: .check, requested: nil), 120)
        XCTAssertEqual(HeadlessUpdatePolicy.timeout(for: .install, requested: nil), 1800)
        XCTAssertEqual(HeadlessUpdatePolicy.timeout(for: .install, requested: 45), 45)
    }

    // MARK: Arguments

    func testArguments() throws {
        let plain = try HeadlessUpdateArguments(["FugueUpdater", "--app", "/Applications/Fugue.app"])
        XCTAssertEqual(plain, HeadlessUpdateArguments(appPath: "/Applications/Fugue.app"))
        XCTAssertEqual(plain.mode, .auto)
        XCTAssertFalse(plain.force)
        XCTAssertNil(plain.timeout)

        let full = try HeadlessUpdateArguments(["x", "--mode", "install", "--force", "--timeout", "90", "--app", "/a b/Fugue.app"])
        XCTAssertEqual(full, HeadlessUpdateArguments(appPath: "/a b/Fugue.app", mode: .install, force: true, timeout: 90))
        XCTAssertEqual(try HeadlessUpdateArguments(["x"] + full.commandLine), full)
        XCTAssertEqual(try HeadlessUpdateArguments(["x", "--app", "/F.app", "--mode", "check"]).mode, .check)
    }

    func testBadArgumentsAreRefused() {
        for argv in [["x"], ["x", "--app"], ["x", "--app", ""], ["x", "--app", "/F.app", "--mode", "later"],
                     ["x", "--app", "/F.app", "--timeout", "0"], ["x", "--app", "/F.app", "--timeout", "soon"],
                     ["x", "--app", "/F.app", "--relaunch"], ["x", "/F.app"]] {
            XCTAssertThrowsError(try HeadlessUpdateArguments(argv), argv.joined(separator: " ")) { error in
                XCTAssertTrue(error is HeadlessUpdateArguments.UsageError)
            }
        }
    }

    // MARK: The outcome line

    func testEveryOutcomeSurvivesItsLineAndHasItsOwnExitStatus() {
        let outcomes = [
            HeadlessUpdateOutcome(.upToDate, currentVersion: "0.4.0", currentBuild: "598"),
            HeadlessUpdateOutcome(.available, currentVersion: "0.4.0", currentBuild: "598", version: "0.4.1", build: "612"),
            HeadlessUpdateOutcome(.installed, currentVersion: "0.4.0", currentBuild: "598", version: "0.4.1", build: "612"),
            HeadlessUpdateOutcome(.deferred, currentVersion: "0.4.0", currentBuild: "598", reason: .checkedRecently, retryAfter: 1200),
            HeadlessUpdateOutcome(.deferred, reason: .terminalRunning),
            HeadlessUpdateOutcome(.deferred, version: "0.4.1", build: "612", reason: .networkMetered),
            HeadlessUpdateOutcome(.failed, currentVersion: "0.4.0", currentBuild: "598",
                                  error: "The update is improperly signed and could not be validated. \"quoted\" / slashed"),
            HeadlessUpdateOutcome(.notConfigured, currentVersion: "0.4.0", currentBuild: "598"),
        ]
        for outcome in outcomes {
            XCTAssertFalse(outcome.line.contains("\n"), outcome.line)
            XCTAssertEqual(HeadlessUpdateOutcome(line: outcome.line), outcome, outcome.line)
        }
        XCTAssertEqual(outcomes.map(\.exitCode), [0, 10, 11, 20, 20, 20, 1, 3])
        XCTAssertEqual(HeadlessUpdateOutcome.usageExitCode, 2)
        XCTAssertEqual(
            outcomes[2].line,
            #"{"build":"612","current_build":"598","current_version":"0.4.0","fugue_updater":1,"outcome":"installed","version":"0.4.1"}"#)
        XCTAssertEqual(outcomes[4].line, #"{"fugue_updater":1,"outcome":"deferred","reason":"terminal_running"}"#)
    }

    func testTheHelperReadsTheLastOutcomeLineAmongOtherOutput() {
        let output = """
        2026-12-19 10:00:00.000 FugueUpdater[123:456] some framework chatter
        {"unrelated":true}
        {"fugue_updater":1,"outcome":"up_to_date"}
        {"build":"612","fugue_updater":1,"outcome":"available","version":"0.4.1"}

        """
        let outcome = HeadlessUpdateOutcome.read(output: output, terminationStatus: 10)
        XCTAssertEqual(outcome.kind, .available)
        XCTAssertEqual(outcome.offeredUpdate, .init(version: "0.4.1", build: "612"))
    }

    func testARunThatSaysNothingUsableCountsAsFailed() {
        for (output, status) in [("", Int32(1)), ("dyld: Library not loaded: Sparkle.framework\n", 6),
                                 ("{\"outcome\":\"installed\"}\n", 11), ("{\"fugue_updater\":2,\"outcome\":\"installed\"}", 11),
                                 ("{\"fugue_updater\":1,\"outcome\":\"reticulated\"}", 0), ("{\"fugue_updater\":1,", 0)] {
            let outcome = HeadlessUpdateOutcome.read(output: output, terminationStatus: status)
            XCTAssertEqual(outcome.kind, .failed, output)
            XCTAssertNil(outcome.offeredUpdate, output)
            XCTAssertEqual(outcome.error, "no outcome line (exit status \(status))")
        }
    }

    func testOnlyAnUpdateARunCouldInstallIsOffered() {
        XCTAssertEqual(HeadlessUpdateOutcome(.available, version: "0.4.1", build: "612").offeredUpdate,
                       .init(version: "0.4.1", build: "612"))
        XCTAssertEqual(HeadlessUpdateOutcome(.deferred, version: "0.4.1", build: "612", reason: .networkLowData).offeredUpdate,
                       .init(version: "0.4.1", build: "612"))
        XCTAssertNil(HeadlessUpdateOutcome(.available).offeredUpdate)
        XCTAssertNil(HeadlessUpdateOutcome(.installed, version: "0.4.1", build: "612").offeredUpdate)
        XCTAssertNil(HeadlessUpdateOutcome(.upToDate, currentVersion: "0.4.1").offeredUpdate)
        XCTAssertNil(HeadlessUpdateOutcome(.deferred, version: "0.4.1", build: "612", reason: .terminalRunning).offeredUpdate)
        XCTAssertNil(HeadlessUpdateOutcome(.deferred, version: "0.4.1", build: "612", reason: .needsAuthorization).offeredUpdate)
        XCTAssertNil(HeadlessUpdateOutcome.failed("boom").offeredUpdate)
    }

    // MARK: The helper's timer

    func testTheHelperComesBackWhenTheFeedMayBeAskedAgain() {
        XCTAssertEqual(HeadlessUpdateSchedule.firstDelay, 300)
        XCTAssertEqual(HeadlessUpdateSchedule.delay(after: nil), 3 * 60 * 60)
        XCTAssertEqual(HeadlessUpdateSchedule.delay(after: HeadlessUpdateOutcome(.upToDate)), 3 * 60 * 60)
        XCTAssertEqual(HeadlessUpdateSchedule.delay(after: .failed("offline")), 3 * 60 * 60)
        func recently(_ retryAfter: Int?) -> TimeInterval {
            HeadlessUpdateSchedule.delay(after: HeadlessUpdateOutcome(.deferred, reason: .checkedRecently, retryAfter: retryAfter))
        }
        XCTAssertEqual(recently(3600), 3660)
        XCTAssertEqual(recently(10), 300)
        XCTAssertEqual(recently(5 * 60 * 60), 3 * 60 * 60)
        XCTAssertEqual(recently(nil), 3 * 60 * 60)
        XCTAssertEqual(HeadlessUpdateSchedule.delay(after: HeadlessUpdateOutcome(.deferred, reason: .terminalRunning)), 3 * 60 * 60)
    }
}

final class HeadlessUpdateLockTests: XCTestCase {
    private var directory = ""

    override func setUp() {
        directory = (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-updater-lock-tests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
    }

    func testOneHolderPerInstallAndTheLockComesBackWhenItLetsGo() throws {
        guard case .acquired(let first) = HeadlessUpdateLock.acquire(identifier: "dev.fugue.updater-test.a", directory: directory) else {
            return XCTFail("the first run gets the lock")
        }
        XCTAssertEqual(first.path, directory + "/dev.fugue.updater-test.a.lock")
        guard case .busy = HeadlessUpdateLock.acquire(identifier: "dev.fugue.updater-test.a", directory: directory) else {
            return XCTFail("a second run for the same install is told it is busy")
        }
        // Another install is not held up.
        guard case .acquired(let other) = HeadlessUpdateLock.acquire(identifier: "dev.fugue.updater-test.b", directory: directory) else {
            return XCTFail("another install has its own lock")
        }
        other.release()
        first.release()
        guard case .acquired = HeadlessUpdateLock.acquire(identifier: "dev.fugue.updater-test.a", directory: directory) else {
            return XCTFail("the lock is free again once its holder let go")
        }
    }

    func testAnIdentifierCannotLeaveTheLockDirectory() throws {
        guard case .acquired(let lock) = HeadlessUpdateLock.acquire(identifier: "../../evil id", directory: directory) else {
            return XCTFail("acquired")
        }
        XCTAssertEqual(lock.path, directory + "/.._.._evil_id.lock")
    }

    func testADirectoryThatCannotBeMadeIsReportedNotTakenForBusy() throws {
        let file = (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-updater-lock-file-\(UUID().uuidString)")
        XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil))
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard case .unavailable = HeadlessUpdateLock.acquire(identifier: "x", directory: file + "/sub") else {
            return XCTFail("no lock under a regular file")
        }
    }

    func testTheDefaultDirectoryIsTheUsersOwnTemporaryFolder() {
        let directory = HeadlessUpdateLock.defaultDirectory
        XCTAssertTrue(directory.hasSuffix("/fugue-updater"), directory)
        XCTAssertTrue(directory.hasPrefix("/var/folders/") || directory.hasPrefix("/private/var/folders/"), directory)
    }
}

/// The helper's side of a run, with shell scripts standing in for the updater.
final class HeadlessUpdateProcessTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fugue-updater-process-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func standIn(_ script: String) throws -> URL {
        let url = directory.appendingPathComponent("FugueUpdater-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func outcome(of updater: URL, mode: HeadlessUpdateMode = .auto, killAfter: TimeInterval = 30) -> HeadlessUpdateOutcome? {
        let done = expectation(description: "the run ended")
        let result = Result()
        HeadlessUpdateProcess.run(updater: updater, arguments: HeadlessUpdateArguments(appPath: "/Applications/Some Fugue.app", mode: mode),
                                  killAfter: killAfter) { outcome in
            result.set(outcome)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return result.value
    }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: HeadlessUpdateOutcome?
        var value: HeadlessUpdateOutcome? { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ outcome: HeadlessUpdateOutcome) { lock.lock(); stored = outcome; lock.unlock() }
    }

    func testTheOutcomeLineIsReadWhateverElseIsPrinted() throws {
        let line = HeadlessUpdateOutcome(.available, currentVersion: "0.4.0", currentBuild: "598", version: "0.4.1", build: "612").line
        let updater = try standIn("echo 'noise on stderr' >&2\necho 'noise on stdout'\necho '\(line)'\nexit 10")
        let outcome = outcome(of: updater)
        XCTAssertEqual(outcome?.kind, .available)
        XCTAssertEqual(outcome?.offeredUpdate, .init(version: "0.4.1", build: "612"))
    }

    func testTheUpdaterIsGivenTheInstallAndTheMode() throws {
        // The stand-in reports its own arguments as the error text.
        let updater = try standIn(#"printf '{"fugue_updater":1,"outcome":"failed","error":"%s"}\n' "$*""#)
        XCTAssertEqual(outcome(of: updater, mode: .install)?.error, "--app /Applications/Some Fugue.app --mode install")
        XCTAssertEqual(outcome(of: updater)?.error, "--app /Applications/Some Fugue.app --mode auto")
    }

    func testAMissingOrBrokenUpdaterIsOnlyAFailedOutcome() throws {
        let missing = outcome(of: directory.appendingPathComponent("nothing-here"))
        XCTAssertEqual(missing?.kind, .failed)
        XCTAssertNil(missing?.offeredUpdate)

        let notExecutable = directory.appendingPathComponent("plain-file")
        try Data("not a program".utf8).write(to: notExecutable)
        XCTAssertEqual(outcome(of: notExecutable)?.kind, .failed)

        let crashed = outcome(of: try standIn("kill -SEGV $$"))
        XCTAssertEqual(crashed?.kind, .failed)

        let silent = outcome(of: try standIn("exit 11"))
        XCTAssertEqual(silent?.kind, .failed)
        XCTAssertEqual(silent?.error, "no outcome line (exit status 11)")
    }

    func testAnUpdaterThatNeverEndsIsEnded() throws {
        let started = Date()
        let hung = outcome(of: try standIn("exec sleep 600"), killAfter: 0.5)
        XCTAssertEqual(hung?.kind, .failed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }
}
