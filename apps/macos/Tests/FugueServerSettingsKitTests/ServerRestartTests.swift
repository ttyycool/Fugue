import Darwin
import FugueTestDefaults
import XCTest
@testable import FugueServerSettingsKit

/// Restarting a stale server on the install's binary, with the real fugue-server of this
/// checkout (`server/target/debug`) copied into a scratch `Fugue.app` and run in a scratch
/// runtime directory. Every process is started and ended here; nothing of the user's Fugue is
/// reached (run with every `FUGUE_*` variable unset).
final class ServerRestartTests: XCTestCase {
    private var started: [pid_t] = []
    private var scratch: URL!
    private var runtime: URL!
    private var processScope: IsolatedProcessScope?

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-restart-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Unix socket paths must stay short.
        runtime = URL(fileURLWithPath: "/tmp/fgrs-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        for pid in started { kill(pid, SIGKILL) }
        // Holders a killed server left (they would wait a day for a server to take them over).
        for pid in Self.processes(matching: runtime.path) { kill(pid, SIGKILL) }
        processScope?.restore()
        processScope = nil
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.removeItem(at: runtime)
        super.tearDown()
    }

    /// What the servers this test starts inherit (`FugueServerSpawner` passes this process's
    /// environment): holders on or off, no hosted Codex app-server, a remote-hosts file of their
    /// own, and `/tmp`-scoped `cwd`/`HOME`/`PATH`/`SHELL` so disclaimed servers never touch TCC
    /// protected folders. Set once the check that nothing of the user's Fugue is inherited has passed.
    private func useScratchEnvironment(holders: Bool) {
        processScope?.restore()
        processScope = IsolatedProcessScope(
            directory: scratch,
            overrides: [
                "FUGUE_PTY_HOLDERS": holders ? "1" : "0",
                "FUGUE_CODEX_APP_SERVER": "0",
                "FUGUE_REMOTES_FILE": scratch.appendingPathComponent("remotes.json").path,
            ]
        )
    }

    /// The pids whose command line names `text` (`pgrep -f`).
    private static func processes(matching text: String) -> [pid_t] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", text]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return [] }
        pgrep.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return out.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// A `Fugue.app` whose helper bundle carries this checkout's server, as `scripts/build.sh`
    /// lays it out as far as the server and these lookups read it.
    private func makeInstall(build: String, revision: String) throws -> URL {
        let binary = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("build server/ first (cargo build --bin fugue-server)") }
        guard ProcessInfo.processInfo.environment.keys.allSatisfy({ !$0.hasPrefix("FUGUE_") }) else {
            throw XCTSkip("run with every FUGUE_* variable unset, so the scratch server inherits nothing of the user's Fugue")
        }
        let app = scratch.appendingPathComponent("Fugue.app")
        let helper = app.appendingPathComponent(FugueInstall.helperRelativePath)
        // A staged self-contained copy (not a link, build-time rpaths stripped, dylib in
        // Contents/Frameworks): the server names the bundle its real executable sits in and never
        // touches the repository checkout when disclaiming responsibility.
        try IsolatedTestServer.stage(
            from: binary,
            to: helper.appendingPathComponent("Contents/MacOS/fugue-server"),
            within: scratch
        )
        try writeInfo(["CFBundleIdentifier": "test.fugue.restart", "CFBundleVersion": build], to: app)
        try stamp(app, build: build, revision: revision)
        return app
    }

    /// What an update does to the helper bundle's `Info.plist` (XML, as the build script writes it).
    private func stamp(_ app: URL, build: String, revision: String) throws {
        try writeInfo(["CFBundleIdentifier": "test.fugue.restart.server-helper", "CFBundleVersion": build, "FugueServerRevision": revision],
                      to: app.appendingPathComponent(FugueInstall.helperRelativePath))
    }

    private func writeInfo(_ info: [String: Any], to bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// `server.info`, remembering the server's pid so the test ends it whatever happens.
    private func info(_ server: LocalFugueServer) async throws -> ServerInfoDTO {
        let fetched = await server.fetchInfo(timeout: 5)
        let info = try XCTUnwrap(fetched, "the scratch server answers")
        if let pid = info.server_pid.map(pid_t.init), !started.contains(pid) { started.append(pid) }
        return info
    }

    /// A server without PTY holders (`FUGUE_PTY_HOLDERS=0`): everything as before holders.
    func testAStaleServerRestartsOnTheInstallsBinaryAndIsCurrentAfterwards() async throws {
        let app = try makeInstall(build: "777", revision: "aaaa")
        useScratchEnvironment(holders: false)
        let binary = try XCTUnwrap(FugueInstall.serverBinary(in: app))
        let server = LocalFugueServer(stateDirectory: runtime.path)
        let up = await Task.detached { server.start(binary: binary, shellIntegrationDirectory: nil, timeout: 15) }.value
        XCTAssertTrue(up, "the scratch server came up from the scratch install")

        let first = try await info(server)
        XCTAssertEqual(first.revision, "aaaa")
        XCTAssertEqual(first.build, "777")
        XCTAssertEqual(first.freshness(against: app), .current)
        XCTAssertEqual(first.block_count, 0)
        XCTAssertEqual(first.pty_holders?.enabled, false, "holders are off in this server")
        XCTAssertFalse(first.terminalsSurviveRestart)
        // Current: nothing to restart.
        let untouched = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
        XCTAssertEqual(untouched, .notNeeded)

        // An update replaces the bundle: the running server is behind it.
        try stamp(app, build: "778", revision: "bbbb")
        let behind = try await info(server)
        XCTAssertTrue(behind.freshness(against: app).isStale)
        XCTAssertEqual(ServerCatchUp.action(for: .helper, freshness: behind.freshness(against: app), blockCount: behind.block_count,
                                            terminalAppRunning: false), .restartSilently)

        // A terminal opened meanwhile: the restart nobody was asked about stops nothing.
        let created = await server.callOnce("session.create", params: ["label": "busy", "cwd": runtime.path, "command": ["/bin/sleep", "120"]], timeout: 10)
        XCTAssertNotNil(created)
        // A connection made just after the terminal started can go unanswered: wait until the
        // server answers with it.
        let answered = Date().addingTimeInterval(8)
        while Date() < answered, await server.fetchInfo()?.block_count != 1 { try await Task.sleep(nanoseconds: 200_000_000) }
        let context = await server.stopContext()
        XCTAssertEqual(context.blockCount, 1)
        XCTAssertFalse(context.terminalsSurviveRestart)
        XCTAssertTrue(ServerStopConfirmation.needed(.restart, context: context))
        let refused = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
        XCTAssertEqual(refused, .hasTerminals(1))
        let stillThere = try await info(server)
        XCTAssertEqual(stillThere.server_pid, first.server_pid, "the same server still runs")
        XCTAssertEqual(ServerCatchUp.action(for: .deck, freshness: stillThere.freshness(against: app), blockCount: stillThere.block_count,
                                            terminalAppRunning: false),
                       .offer(running: stillThere.buildIdentity, installed: try XCTUnwrap(FugueInstall.installedServer(in: app)),
                              terminalAppRunning: false))

        // Asked for: it restarts on the install's binary and reports the install's revision.
        let outcome = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: false)
        XCTAssertEqual(outcome, .restarted)
        let second = try await info(server)
        XCTAssertNotEqual(second.server_pid, first.server_pid, "another process")
        XCTAssertEqual(second.revision, "bbbb")
        XCTAssertEqual(second.build, "778")
        XCTAssertEqual(second.executable, FugueInstall.installedServer(in: app)?.executable)
        XCTAssertEqual(second.freshness(against: app), .current)
        XCTAssertEqual(second.block_count, 0, "its terminals ended with the old server")
        if let old = first.server_pid { XCTAssertNotEqual(kill(pid_t(old), 0), 0, "the old server is gone") }

        // Asking again changes nothing.
        let again = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: false)
        XCTAssertEqual(again, .notNeeded)
        let third = try await info(server)
        XCTAssertEqual(third.server_pid, second.server_pid)

        _ = await server.callOnce("server.shutdown", timeout: 4)
        XCTAssertTrue(server.waitUntilStopped(timeout: 8))
    }

    /// A server whose terminals run in PTY holders: the restart nobody was asked about goes
    /// ahead with a terminal open, and the terminal keeps running in the new server (same block,
    /// same shell, what was on its screen still there, output going on). Stopping it still ends it.
    func testAStaleServerWhoseTerminalsSurviveRestartsKeepingThem() async throws {
        let app = try makeInstall(build: "777", revision: "aaaa")
        useScratchEnvironment(holders: true)
        let binary = try XCTUnwrap(FugueInstall.serverBinary(in: app))
        let server = LocalFugueServer(stateDirectory: runtime.path)
        let up = await Task.detached { server.start(binary: binary, shellIntegrationDirectory: nil, timeout: 15) }.value
        XCTAssertTrue(up, "the scratch server came up from the scratch install")
        let first = try await info(server)
        XCTAssertEqual(first.pty_holders?.enabled, true)
        XCTAssertEqual(first.pty_holders?.last_start?.source, "fresh")

        let home = scratch.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let created = await server.callOnce("session.create", params: ["label": "kept", "cwd": home.path, "command": ["/bin/sh"]], timeout: 10)
        XCTAssertNotNil(created)
        let block = try await onlyBlock(server)
        let before = try await info(server)
        XCTAssertTrue(before.terminalsSurviveRestart)
        let shell = try XCTUnwrap(before.pty_holders?.blocks?.first { $0.block_id == block }?.child_pid, "the shell runs in a holder")
        let holder = try XCTUnwrap(before.pty_holders?.blocks?.first { $0.block_id == block }?.holder_pid)
        try await type("echo before-$((40+2))\n", into: block, of: server)
        try await waitForScreen(of: block, on: server, toContain: "before-42")

        let context = await server.stopContext()
        XCTAssertTrue(context.terminalsSurviveRestart)
        XCTAssertFalse(ServerStopConfirmation.needed(.restart, context: context), "a restart ends nothing: nothing to ask")
        XCTAssertFalse(ServerStopConfirmation.needed(.update(terminalAppRunning: false), context: context))
        XCTAssertTrue(ServerStopConfirmation.needed(.stop, context: context), "a stop still asks")

        // An update replaces the bundle. While an agent is in the middle of a turn (a status the
        // shell prints, as an agent's integration does) the restart nobody was asked about waits.
        try stamp(app, build: "778", revision: "bbbb")
        try await type("printf '\\033]7501;state=working:app=claude-code\\007'\n", into: block, of: server)
        try await waitForAgentsMidTurn(on: server, toBe: 1)
        let heldBack = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
        XCTAssertEqual(heldBack, .waitsForAgents(1))
        let stillFirst = try await info(server)
        XCTAssertEqual(stillFirst.server_pid, first.server_pid, "nothing stopped")
        // The turn ends; its reply, not seen yet, is no reason to wait.
        try await type("printf '\\033]7501;state=done:app=claude-code\\007'\n", into: block, of: server)
        try await waitForAgentsMidTurn(on: server, toBe: 0)
        let behind = try await info(server)
        let midTurn = ServerHolders.agentsMidTurn(await server.busyTerminals())
        XCTAssertEqual(midTurn, 0, "a shell: no agent mid-turn")
        XCTAssertEqual(ServerCatchUp.action(for: .helper, freshness: behind.freshness(against: app), blockCount: behind.block_count,
                                            terminalAppRunning: false, terminalsSurviveRestart: behind.terminalsSurviveRestart,
                                            agentsMidTurn: midTurn),
                       .restartSilently)
        let outcome = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
        XCTAssertEqual(outcome, .restartedKeepingTerminals(kept: 1))

        let after = try await info(server)
        XCTAssertNotEqual(after.server_pid, first.server_pid, "another server process")
        if let old = first.server_pid { XCTAssertNotEqual(kill(pid_t(old), 0), 0, "the old server is gone") }
        XCTAssertEqual(after.revision, "bbbb")
        XCTAssertEqual(after.freshness(against: app), .current)
        XCTAssertEqual(after.pty_holders?.last_start?.source, "handoff")
        XCTAssertTrue(ServerHolders.keepsTerminals(ofServerStartedAt: first.started_at_ms, features: after.features,
                                                   holders: after.pty_holders, startedAt: after.started_at_ms))
        let kept = try await onlyBlock(server)
        XCTAssertEqual(kept, block, "the same block id")
        XCTAssertEqual(after.pty_holders?.blocks?.first { $0.block_id == block }?.child_pid, shell, "the same shell")
        XCTAssertEqual(kill(pid_t(shell), 0), 0, "the shell kept running")
        try await waitForScreen(of: block, on: server, toContain: "before-42")
        try await type("echo after-$((40+3))\n", into: block, of: server)
        try await waitForScreen(of: block, on: server, toContain: "after-43")
        let noOutdated = await ServerRestart.handOverOutdatedHolders(server)
        XCTAssertNil(noOutdated, "no holder is outdated: nothing to hand over")

        // The helper's respawn (after the user agreed): the same block, a new shell in a new holder.
        let respawned = await ServerRestart.respawnHolders(server, blocks: [block])
        XCTAssertEqual(respawned?.done, [block])
        let renewed = try await info(server)
        let respawnedBlock = try await onlyBlock(server)
        XCTAssertEqual(respawnedBlock, block, "the same block id")
        let newShell = try XCTUnwrap(renewed.pty_holders?.blocks?.first { $0.block_id == block }?.child_pid)
        let newHolder = try XCTUnwrap(renewed.pty_holders?.blocks?.first { $0.block_id == block }?.holder_pid)
        XCTAssertNotEqual(newShell, shell, "a new shell")
        var waited = Date().addingTimeInterval(5)
        while Date() < waited, kill(pid_t(shell), 0) == 0 { usleep(100_000) }
        XCTAssertNotEqual(kill(pid_t(shell), 0), 0, "the old shell ended")
        try await type("echo respawned-$((40+4))\n", into: block, of: server)
        try await waitForScreen(of: block, on: server, toContain: "respawned-44")

        // A real stop still ends the terminal and its holder.
        _ = await server.callOnce("server.shutdown", timeout: 4)
        XCTAssertTrue(server.waitUntilStopped(timeout: 8))
        waited = Date().addingTimeInterval(8)
        while Date() < waited, kill(pid_t(newShell), 0) == 0 || kill(pid_t(newHolder), 0) == 0 || kill(pid_t(holder), 0) == 0 {
            usleep(100_000)
        }
        XCTAssertNotEqual(kill(pid_t(newShell), 0), 0, "the shell ended with the stop")
        XCTAssertNotEqual(kill(pid_t(newHolder), 0), 0, "and its holder")
        XCTAssertNotEqual(kill(pid_t(holder), 0), 0, "and the first holder")
        XCTAssertEqual(Self.processes(matching: runtime.path), [], "nothing of the scratch server is left")
    }

    /// The only terminal the scratch server runs.
    private func onlyBlock(_ server: LocalFugueServer) async throws -> String {
        struct State: Decodable {
            struct Session: Decodable { var windows: [Window] }
            struct Window: Decodable { var blocks: [Block] }
            struct Block: Decodable { var block_id: String }
            var sessions: [Session]
        }
        // A connection made while the scratch server is busy starting a holder can go unanswered:
        // asked again for a few seconds.
        var fetched: Data?
        let deadline = Date().addingTimeInterval(8)
        while fetched == nil, Date() < deadline {
            fetched = await server.callOnce("server.state", timeout: 5)
            if fetched == nil { try await Task.sleep(nanoseconds: 200_000_000) }
        }
        let data = try XCTUnwrap(fetched)
        let blocks = try JSONDecoder().decode(State.self, from: data).sessions.flatMap(\.windows).flatMap(\.blocks).map(\.block_id)
        XCTAssertEqual(blocks.count, 1)
        return try XCTUnwrap(blocks.first)
    }

    private func waitForAgentsMidTurn(on server: LocalFugueServer, toBe count: Int,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        var last: Int?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            last = ServerHolders.agentsMidTurn(await server.busyTerminals())
            if last == count { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("agents mid-turn: \(String(describing: last)), not \(count)", file: file, line: line)
    }

    private func type(_ text: String, into block: String, of server: LocalFugueServer) async throws {
        let written = await server.callOnce("block.write", params: ["block_id": block, "data": text], timeout: 5)
        XCTAssertNotNil(written, "typed into \(block)")
    }

    private func waitForScreen(of block: String, on server: LocalFugueServer, toContain text: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        struct Capture: Decodable { var output: String }
        var last = ""
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let data = await server.callOnce("block.capture", params: ["block_id": block], timeout: 5),
               let capture = try? JSONDecoder().decode(Capture.self, from: data) {
                last = capture.output
                if last.contains(text) { return }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("\(text) never showed; the screen: \(last)", file: file, line: line)
    }

    func testNoServerOrNoInstallRestartsNothing() async throws {
        let app = try makeInstall(build: "777", revision: "aaaa")
        let server = LocalFugueServer(stateDirectory: runtime.path)
        // Nothing answers on the socket: not this function's to start.
        let silent = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
        XCTAssertEqual(silent, .notNeeded)
        XCTAssertFalse(server.isRunning())
        let noInfo = await server.fetchInfo()
        XCTAssertNil(noInfo)
        let empty = await server.stopContext()
        XCTAssertEqual(empty, ServerStopContext())
        // An install without a server.
        let bare = scratch.appendingPathComponent("Bare.app")
        try writeInfo(["CFBundleVersion": "1"], to: bare)
        let none = await ServerRestart.update(server, toInstall: bare, onlyWithoutTerminals: true)
        if case .failed = none {} else { XCTFail("\(none)") }
    }
}
