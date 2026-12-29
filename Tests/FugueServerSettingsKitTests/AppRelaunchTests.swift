import Darwin
import XCTest
@testable import FugueServerSettingsKit

/// Reopening a bundle of the install once the process that asks has quit, without that
/// process's `FUGUE_*` environment. The live test runs the real shell with a scratch script in
/// the place of `/usr/bin/open`: no app is opened.
final class AppRelaunchTests: XCTestCase {
    private var scratch: URL!
    private var started: [pid_t] = []

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-relaunch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for pid in started { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    func testTheCommandWaitsForTheProcessAndOpensTheBundleWithItsArguments() {
        let bundle = URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app")
        let quiet = AppRelaunch.command(bundle: bundle, arguments: ["--state-dir", "/tmp/fugue-501", "--after-update"],
                                        waitingFor: 4321, activate: false, environment: [:])
        XCTAssertEqual(quiet.executable, "/bin/sh")
        XCTAssertEqual(Array(quiet.arguments.prefix(2)), ["-c", AppRelaunch.script])
        XCTAssertEqual(Array(quiet.arguments.dropFirst(2)),
                       ["fugue-reopen", "4321", "60", "/usr/bin/open", "-g", bundle.path, "--args", "--state-dir", "/tmp/fugue-501", "--after-update"])
        // In front, with no arguments and nothing to wait for.
        let front = AppRelaunch.command(bundle: bundle, waitingFor: nil, activate: true, environment: [:])
        XCTAssertEqual(Array(front.arguments.dropFirst(2)), ["fugue-reopen", "", "60", "/usr/bin/open", bundle.path])
    }

    func testNoFugueVariableOfThisProcessReachesTheReopenedApp() {
        let environment = ["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "FUGUE_PANE": "p1", "FUGUE_SESSION": "s1",
                           "FUGUE_BLOCK": "b1", "FUGUE_STATE_DIR": "/tmp/other", "FUGUE_SERVER_SOCKET": "/tmp/other/server.sock",
                           "FUGUE_SOCKET": "/tmp/fugue-501/1.sock", "FUGUE_APP_SERVER_TOKEN": "secret", "LANG": "zh_CN.UTF-8"]
        XCTAssertEqual(AppRelaunch.cleanEnvironment(environment), ["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "LANG": "zh_CN.UTF-8"])
        let command = AppRelaunch.command(bundle: URL(fileURLWithPath: "/Applications/Fugue.app"), waitingFor: 1, activate: true,
                                          environment: environment)
        XCTAssertTrue(command.environment.keys.allSatisfy { !$0.hasPrefix("FUGUE_") })
        XCTAssertEqual(command.environment["HOME"], "/Users/me")
    }

    /// The real shell: nothing is opened while the old process runs, and once it is gone the
    /// "open" runs with the bundle, the arguments and an environment without `FUGUE_*`.
    func testTheShellOpensTheBundleOnlyAfterTheOldProcessQuit() throws {
        let record = scratch.appendingPathComponent("opened.txt")
        let tool = scratch.appendingPathComponent("fake-open")
        try Data("""
        #!/bin/sh
        { printf 'args:'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\\n'; /usr/bin/env; } > "\(record.path).tmp"
        /bin/mv "\(record.path).tmp" "\(record.path)"
        """.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        // The "old app": a sleep this test starts and ends.
        let old = try FugueServerSpawner.spawn(executable: "/bin/sleep", arguments: ["60"], logPath: "/dev/null",
                                               environment: [:], disclaimResponsibility: false)
        started.append(old)
        let bundle = scratch.appendingPathComponent("Fugue.app/Contents/Applications/Fugue Agents.app")
        let command = AppRelaunch.command(
            bundle: bundle, arguments: ["--reopened-after-update"], waitingFor: old, activate: false,
            environment: ["PATH": "/usr/bin:/bin", "FUGUE_PANE": "pane-of-the-tab", "FUGUE_STATE_DIR": "/tmp/elsewhere", "KEPT": "yes"],
            openTool: tool.path)
        XCTAssertTrue(command.spawn())

        usleep(700_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "nothing is opened while the old process runs")
        kill(old, SIGKILL)
        let deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: record.path), Date() < deadline { usleep(50_000) }
        let text = try String(contentsOf: record, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("args: [-g] [\(bundle.path)] [--args] [--reopened-after-update]\n"), text)
        XCTAssertTrue(text.contains("KEPT=yes"), text)
        XCTAssertFalse(text.contains("FUGUE_"), text)
    }
}
