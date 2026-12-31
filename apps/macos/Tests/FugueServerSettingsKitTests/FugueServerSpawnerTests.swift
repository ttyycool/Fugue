import Darwin
import FugueTestDefaults
import XCTest
@testable import FugueServerSettingsKit

/// fugue-server started by an app is its own responsible process, so the privacy permissions of
/// programs in its terminals are the server's ("Fugue Server"), not the starting app's. Checked
/// with macOS' own record of responsibility (read only: no TCC check or prompt), in scratch
/// directories, with processes these tests start and stop themselves.
///
/// Convention: every process that disclaims TCC responsibility is staged under `/tmp` with
/// build-time `LC_RPATH` entries removed and launched with `/tmp` `cwd` and `/usr/bin:/bin`
/// environment so macOS never prompts for protected folders (e.g. `~/Documents`).
final class FugueServerSpawnerTests: XCTestCase {
    private var started: [pid_t] = []
    private var scratch: URL!

    override func setUpWithError() throws {
        // Unix socket paths must stay short.
        scratch = URL(fileURLWithPath: "/tmp/fgsp-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        for pid in started { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private var scratchEnvironment: [String: String] {
        IsolatedTestServer.environment(directory: scratch)
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 8, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            usleep(50_000)
        }
    }

    func testASpawnedProcessIsItsOwnResponsibleProcessInItsOwnSession() throws {
        try XCTSkipUnless(FugueServerSpawner.canDisclaimResponsibility, "this macOS has no responsibility disclaim")
        let scope = IsolatedProcessScope(directory: scratch)
        defer { scope.restore() }
        let log = scratch.appendingPathComponent("server.log").path
        // Through a link, as `Contents/Helpers/fugue-server` links to the server in the bundle:
        // the real binary runs and answers for itself.
        let link = scratch.appendingPathComponent("sleeper").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/bin/sleep")
        let pid = try FugueServerSpawner.spawn(executable: link, arguments: ["30"], logPath: log, environment: scratchEnvironment)
        started.append(pid)
        waitFor("the process runs") { FugueServerSpawner.responsibleExecutable(of: pid) != nil }
        XCTAssertEqual(FugueServerSpawner.responsibleExecutable(of: pid), "/bin/sleep")
        XCTAssertEqual(getsid(pid), pid, "its own session: no controlling terminal, out of the app's process group")
        XCTAssertNotEqual(getpgid(pid), getpgrp())
        XCTAssertTrue(FileManager.default.fileExists(atPath: log), "output goes to the log")

        // Without the disclaim it would answer to whatever this test runner answers to.
        let inherited = try FugueServerSpawner.spawn(executable: "/bin/sleep", arguments: ["30"], logPath: log,
                                                    environment: scratchEnvironment, disclaimResponsibility: false)
        started.append(inherited)
        waitFor("the second process runs") { FugueServerSpawner.responsibleExecutable(of: inherited) != nil }
        XCTAssertNotEqual(FugueServerSpawner.responsibleExecutable(of: inherited), "/bin/sleep")
        XCTAssertEqual(FugueServerSpawner.responsibleExecutable(of: inherited), FugueServerSpawner.responsibleExecutable(of: getpid()))
    }

    func testAMissingExecutableSaysSo() {
        XCTAssertThrowsError(try FugueServerSpawner.spawn(executable: scratch.appendingPathComponent("nope").path, arguments: [],
                                                          logPath: scratch.appendingPathComponent("log").path)) { error in
            XCTAssertEqual((error as? FugueServerSpawner.SpawnError)?.code, ENOENT)
        }
    }

    /// The real server of this checkout, started as the apps start it (`LocalFugueServer.start`):
    /// it answers for itself, and so does a program in one of its terminals. Then it stops.
    func testTheServerAndItsTerminalsAnswerForThemselves() async throws {
        try XCTSkipUnless(FugueServerSpawner.canDisclaimResponsibility, "this macOS has no responsibility disclaim")
        let sourceBinary = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: sourceBinary.path) else { throw XCTSkip("build server/ first (cargo build --bin fugue-server)") }
        guard ProcessInfo.processInfo.environment.keys.allSatisfy({ !$0.hasPrefix("FUGUE_") }) else {
            throw XCTSkip("run with every FUGUE_* variable unset, so the scratch server inherits nothing of the user's Fugue")
        }
        let stagedURL = try IsolatedTestServer.stage(
            from: sourceBinary,
            to: scratch.appendingPathComponent("bin/fugue-server"),
            within: scratch
        )
        let binary = try XCTUnwrap(FugueServerSpawner.realPath(stagedURL.path))
        let scope = IsolatedProcessScope(directory: scratch, overrides: ["FUGUE_CODEX_APP_SERVER": "0"])
        defer { scope.restore() }
        let server = LocalFugueServer(stateDirectory: scratch.path)
        XCTAssertTrue(server.start(binary: binary, shellIntegrationDirectory: nil, timeout: 10), "the scratch server came up")

        let client = ServerSettingsSocketClient(endpoint: .unixSocket(server.socketPath))
        try await client.connect()
        defer { client.close() }
        let info = try JSONSerialization.jsonObject(with: try await client.call("server.info", params: [:], timeout: 5)) as? [String: Any]
        let serverPID = try XCTUnwrap((info?["server_pid"] as? NSNumber)?.int32Value)
        started.append(serverPID)
        XCTAssertEqual(FugueServerSpawner.responsibleExecutable(of: serverPID), binary)
        XCTAssertEqual(getsid(serverPID), serverPID)

        _ = try await client.call("session.create", params: ["label": "tcc", "cwd": scratch.path, "command": ["/bin/sleep", "60"]], timeout: 10)
        var sleeper: pid_t?
        waitFor("the terminal's program runs") {
            sleeper = Self.descendants(of: serverPID).first { Self.path(of: $0) == "/bin/sleep" }
            return sleeper != nil
        }
        let program = try XCTUnwrap(sleeper)
        XCTAssertEqual(FugueServerSpawner.responsibleExecutable(of: program), binary,
                       "a program in a server-hosted terminal answers to the server, not to the app that started it")

        _ = try? await client.call("server.shutdown", params: [:], timeout: 4)
        XCTAssertTrue(server.waitUntilStopped(timeout: 8))
    }

    static func descendants(of pid: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue = [pid]
        while let next = queue.popLast() {
            var children = [pid_t](repeating: 0, count: 256)
            let count = proc_listchildpids(next, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            let found = Array(children.prefix(Int(max(0, count)))).filter { $0 > 0 }
            result += found
            queue += found
        }
        return result
    }

    static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }
}
