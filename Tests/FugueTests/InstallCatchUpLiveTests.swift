import AppKit
import Foundation
import XCTest
@testable import Fugue
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// The Terminal catching up with its install against a real `fugue-server`
/// (`AppDelegate+InstallCatchUp.swift`): the server is replaced and the sessions come back.
///
/// Everything is scratch. The "install" is a `Fugue.app` laid out in a temporary folder with a
/// copy of `server/target/debug/fugue-server` in its helper bundle; the server runs from there in
/// its own state folder, with a scratch home, `sh` as its shell and a stand-in `claude` first on
/// its `PATH`. An update is that bundle's `Info.plist` naming another server revision, as
/// `scripts/build.sh` writes it. The app's relaunch is recorded, not made; the launch that
/// follows is a second `AppDelegate` on the same preferences.
///
/// The server runs with PTY holders off (`FUGUE_PTY_HOLDERS=0`, every terminal ends with the
/// server, as before holders) unless a test turns them on (`holders`): then a restart hands the
/// terminals to the next server and the windows reattach in place.
final class InstallCatchUpLiveTests: XCTestCase {
    /// Whether the servers this test starts run their terminals in PTY holders.
    private var holders = false
    private var root: URL!
    private var stateDir: URL!
    private var app: URL!
    private var home: String!
    private var standInFolder: String!
    private var claude: String!
    private var servers: [Process] = []
    private var clients: [FugueServerClient] = []
    private var delegates: [AppDelegate] = []
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?
    private var relaunches: [AppRelaunchCommand] = []
    private var comebacks: [ServerComeback] = []
    private let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Short: the server's socket path has to fit `sockaddr_un`.
        root = URL(fileURLWithPath: "/tmp/fg-cu-\(UUID().uuidString.prefix(8))", isDirectory: true)
        stateDir = root.appendingPathComponent("s", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let homeURL = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        home = try Self.real(homeURL.path)

        app = root.appendingPathComponent("Fugue.app")
        let macOS = app.appendingPathComponent(FugueInstall.helperRelativePath + "/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        // A staged copy, its library in the helper's own Frameworks: nothing it loads is in the
        // checkout (its holders answer for themselves from inside an app bundle).
        guard try TestServerBinary.stage(.debug, to: macOS.appendingPathComponent("fugue-server"), within: root) != nil else {
            try? FileManager.default.removeItem(at: root)
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        try writeInstall(build: "100", revision: "aaaa")

        // A stand-in for Claude Code: `tail` copied as `claude`, so the kernel and Fugue name it
        // `claude`. A moved platform binary only runs signed again.
        let standIn = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: standIn, withIntermediateDirectories: true)
        standInFolder = standIn.path
        claude = standIn.appendingPathComponent("claude").path
        try FileManager.default.copyItem(atPath: "/usr/bin/tail", toPath: claude)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", claude]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw XCTSkip("codesign could not sign the stand-in agent") }

        suiteName = TestDefaults.name("fugue-catch-up-live-\(UUID().uuidString)")
        defaults = try XCTUnwrap(TestDefaults.suite(suiteName))
        _ = NSApplication.shared
        previousRuntime = FugueServerRuntime.shared
        FugueServerRuntime.shared = nil
    }

    override func tearDown() {
        for delegate in delegates {
            delegate.sessionAutosave.stop()
            delegate.closeOrDetachAllLiveModels()
            for window in Array(delegate.windows) { window.close() }
        }
        delegates = []
        comebacks = []
        for client in clients { client.disconnect() }
        clients = []
        for server in servers where server.isRunning {
            server.terminate()
            server.waitUntilExit()
        }
        servers = []
        // Anything a killed server left (holders wait a day for a server to take them over), and
        // a server started by something other than `startServer`.
        if let root { for pid in Self.processes(matching: root.path) { kill(pid, SIGKILL) } }
        FugueServerRuntime.shared = previousRuntime
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    // MARK: - The scratch install and its server

    private static func real(_ path: String) throws -> String {
        let resolved = try XCTUnwrap(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The install's `Info.plist`s, as `scripts/build.sh` writes what the lookups read.
    private func writeInstall(build: String, revision: String) throws {
        func write(_ info: [String: Any], to bundle: URL) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: bundle.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        }
        try write(["CFBundleVersion": build], to: app)
        try write(["CFBundleVersion": build, "FugueServerRevision": revision], to: app.appendingPathComponent(FugueInstall.helperRelativePath))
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

    /// Starts the install's server in the scratch state folder and connects to it. Usable off
    /// the main thread: the Terminal starts its server from wherever it stopped the old one.
    private func startServer() -> FugueServerClient? {
        guard let binary = FugueInstall.serverBinary(in: app) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                             "--control-socket", stateDir.appendingPathComponent("control.sock").path,
                             "--http-bind", "none", "--relay", "none"]
        // Nothing of this Mac's Fugue, agents or shell setup reaches it.
        process.environment = [
            "PATH": standInFolder + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": home, "SHELL": "/bin/sh", "USER": NSUserName(), "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory(),
            "FUGUE_REMOTES_FILE": stateDir.appendingPathComponent("remotes.json").path,
            "FUGUE_PTY_HOLDERS": holders ? "1" : "0", "FUGUE_CODEX_APP_SERVER": "0",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let client = FugueServerClient(stateDirectory: stateDir)
        let deadline = Date().addingTimeInterval(10)
        while !client.tryConnect() {
            if Date() > deadline || !process.isRunning { process.terminate(); return nil }
            Thread.sleep(forTimeInterval: 0.05)
        }
        lock.lock()
        servers.append(process)
        clients.append(client)
        lock.unlock()
        return client
    }

    /// The server as the launch's bootstrap leaves it: started and `FugueServerRuntime.shared`.
    @discardableResult
    private func bootServer(file: StaticString = #filePath, line: UInt = #line) throws -> FugueServerClient {
        let client = try XCTUnwrap(startServer(), "fugue-server did not start", file: file, line: line)
        waitUntil("the server says what it supports", file: file, line: line) { client.features != nil }
        FugueServerRuntime.shared = client
        return client
    }

    private var runningServer: Process? { servers.last { $0.isRunning } }

    private func info(_ client: FugueServerClient, file: StaticString = #filePath, line: UInt = #line) throws -> Fugue.ServerInfoDTO {
        try XCTUnwrap(try? client.fetchServerInfo(timeout: 3), "server.info", file: file, line: line)
    }

    /// One run of the Terminal on the scratch preferences. Its windows stay off screen, its
    /// relaunch is recorded, and it starts its server from the scratch install.
    private func makeTerminal() -> AppDelegate {
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.debugExecutionMode = .background
        delegate.catchUp.installedAppOverride = app
        delegate.catchUp.relaunchOverride = { [unowned self] command in
            self.relaunches.append(command)
            return true
        }
        delegate.catchUp.serverStarterOverride = { [unowned self] in
            let client = self.startServer()
            FugueServerRuntime.shared = client
            return client
        }
        delegates.append(delegate)
        return delegate
    }

    /// A window of `delegate` on a new session of the server, its shell a plain `sh`.
    @discardableResult
    private func openWindow(_ name: String, in delegate: AppDelegate, client: FugueServerClient) throws -> TerminalPane {
        let dto = try client.createSession(label: name, cwd: home, command: ["/bin/sh"])
        let model = delegate.makeServerModel(dto, client: client, store: WorkspaceSessionStore(), cwd: home)
        delegate.register(WorkspaceWindow(model: model))
        let pane = try XCTUnwrap(model.focusedPane)
        waitUntil("the server's shell is up") { pane.hostsProcessesOnThisMac && pane.isForegroundInteractiveShell(live: true) }
        return pane
    }

    /// Runs the stand-in agent as the pane's foreground job, as typing `claude --resume` does.
    @discardableResult
    private func startAgent(in pane: TerminalPane, conversation: String) -> Int32 {
        let line = "set -m; '\(claude!)' -f /dev/null --dangerously-skip-permissions --resume \(conversation)\n"
        XCTAssertTrue(pane.send(Data(line.utf8), userInitiated: false))
        waitUntil("the agent runs") { SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == conversation }
        return pane.liveForegroundProcessAndDirectoryForCapture().foregroundGroup
    }

    /// Quits `delegate` as far as a test can: the quit's save, then its windows let go.
    private func quit(_ delegate: AppDelegate) {
        delegate.saveSessionsForRestore()
        delegate.sessionAutosave.stop()
        delegate.closeOrDetachAllLiveModels()
        for window in Array(delegate.windows) { window.close() }
        delegates.removeAll { $0 === delegate }
    }

    /// The conversations the saved snapshot resumes, by session name.
    private func savedAgents() -> [String: String] {
        guard let snapshot = SessionRestore.saved(in: defaults) else { return [:] }
        var agents: [String: String] = [:]
        for window in snapshot.windows {
            for session in window.sessions {
                _ = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [session], activeSession: 0)]).mappingPanes { pane in
                    if let id = pane.agent?.sessionID { agents[session.name] = id }
                    return pane
                }
            }
        }
        return agents
    }

    private func sessionNames(of delegate: AppDelegate) -> [String] {
        delegate.allLiveModels.filter { !$0.isClosed }.map(\.workspaceName).sorted()
    }

    private func restoredAgents(of delegate: AppDelegate) -> [String: String] {
        var agents: [String: String] = [:]
        for model in delegate.allLiveModels where !model.isClosed {
            for pane in model.panes.values {
                if let id = pane.restoredAgent?.sessionID { agents[model.workspaceName] = id }
            }
        }
        return agents
    }

    private func serverSessionNames(_ client: FugueServerClient) throws -> [String] {
        try client.fetchState().sessions.map(\.label).sorted()
    }

    // MARK: - Applying a server update

    /// The whole of an update the user asked for, with "Restore sessions on launch" off: the
    /// sessions are saved while the agent runs, the stale server stops, the app reopens itself,
    /// and the launch that follows starts the install's server and brings the sessions back.
    func testUpdatingAStaleServerBringsTheSessionsBackOnTheInstallsServer() throws {
        XCTAssertFalse(SessionRestore.isEnabled(defaults))
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        XCTAssertEqual(try info(old).freshness(against: app), .current)

        let terminal = makeTerminal()
        let conversation = "0f6f3a62-5d0c-4a5e-9a52-0d8a5c1f7a11"
        let agentPane = try openWindow("agents", in: terminal, client: old)
        try openWindow("shells", in: terminal, client: old)
        let group = startAgent(in: agentPane, conversation: conversation)
        XCTAssertNil(SessionRestore.saved(in: defaults), "Nothing is saved while the setting is off")

        // The update: the bundle on disk now carries another server.
        try writeInstall(build: "101", revision: "bbbb")
        XCTAssertTrue(try info(old).freshness(against: app).isStale)
        XCTAssertEqual(try info(old).block_count, 2)
        XCTAssertFalse(terminal.serverRestartRisk().needsConfirmation, "An agent that is not busy and a shell: nothing to ask")

        XCTAssertTrue(terminal.applyServerUpdate(userInitiated: true))
        XCTAssertEqual(savedAgents(), ["agents": conversation], "Saved before the server ends the agent")
        XCTAssertTrue(SessionRestore.hasOneShotUpdateRestore(defaults), "The restore is armed though the setting is off")
        XCTAssertNotNil(SessionRestore.pendingServerRestart(defaults))
        waitUntil("the app reopens itself", timeout: 15) { !self.relaunches.isEmpty }
        XCTAssertEqual(relaunches.count, 1)
        XCTAssertNotEqual(kill(pid_t(oldPID), 0), 0, "The stale server is gone before the app reopens")
        XCTAssertNotEqual(kill(-group, 0), 0, "and its agent with it")
        let command = try XCTUnwrap(relaunches.first)
        XCTAssertEqual(command.arguments.prefix(4), ["-c", AppRelaunchCommand.script, "fugue-relaunch", String(getpid())])
        XCTAssertTrue(command.arguments.contains(Bundle.main.bundleURL.path))
        XCTAssertFalse(command.environment.keys.contains { $0.hasPrefix("FUGUE_") || $0 == "NO_COLOR" })
        XCTAssertNil(runningServer, "Nothing started a server meanwhile")

        // The quit that follows saves again, its agents' processes gone: it keeps them.
        quit(terminal)
        XCTAssertEqual(savedAgents(), ["agents": conversation], "The quit's save does not replace the agent with a shell")

        // The launch that follows.
        let relaunched = makeTerminal()
        relaunched.catchUp.launchStamp = AppRelaunchStamp.take(from: defaults)
        XCTAssertEqual(relaunched.catchUp.launchStamp?.reason, .serverUpdate)
        XCTAssertEqual(relaunched.catchUp.launchStamp?.reopensWindows, true)
        let fresh = try XCTUnwrap(relaunched.startLocalServer())
        waitUntil("the server says what it supports") { fresh.features != nil }
        XCTAssertEqual(try info(fresh).freshness(against: app), .current, "The install's server runs now")
        XCTAssertNotEqual(try info(fresh).server_pid, oldPID)

        XCTAssertTrue(relaunched.reopenSessionsAtLaunch())
        XCTAssertEqual(relaunched.windows.count, 2, "A window each, as they were")
        XCTAssertEqual(sessionNames(of: relaunched), ["agents", "shells"])
        XCTAssertEqual(restoredAgents(of: relaunched), ["agents": conversation], "The agent's conversation is resumed")
        XCTAssertEqual(try serverSessionNames(fresh), ["agents", "shells"])
        XCTAssertEqual(try info(fresh).block_count, 2)
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults), "The one-shot restore is spent")
        XCTAssertNil(SessionRestore.saved(in: defaults), "and with the setting off nothing stays saved")
    }

    /// What a restart would cost is asked first, naming the program that cannot be resumed.
    func testARestartThatWouldEndAProgramForGoodSaysSoFirst() throws {
        let old = try bootServer()
        let terminal = makeTerminal()
        let pane = try openWindow("work", in: terminal, client: old)
        try openWindow("idle", in: terminal, client: old)
        try writeInstall(build: "101", revision: "bbbb")
        XCTAssertTrue(MainActor.assumeIsolated { terminal.confirmServerUpdate() }, "Shells at their prompt: no question")

        XCTAssertTrue(pane.send(Data("cat\n".utf8), userInitiated: false))
        waitUntil("cat holds the terminal") { !pane.isForegroundInteractiveShell(live: true) }
        var asked: [String] = []
        terminal.confirmServerStopOverride = { restart, detail in
            XCTAssertTrue(restart)
            asked.append(detail)
            return false
        }
        XCTAssertFalse(MainActor.assumeIsolated { terminal.confirmServerUpdate() })
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(terminal.serverRestartRisk().unresumable.count, 1)
        XCTAssertFalse(terminal.serverRestartRisk().losesNothingForGood)

        // "Install when Idle" waits for it too, and an app update's relaunch does not.
        let server = terminal.updateIdleContext(for: .serverRestart, automation: .install, userRequestedIdleInstall: false, hasReadyUpdate: true)
        XCTAssertTrue(server.anyForegroundProgramRunning)
        XCTAssertEqual(terminal.serverRestartIdleDecision(automation: .install, userRequested: false), .deferInstall(reason: "programRunning"))
        let relaunch = terminal.updateIdleContext(automation: .install, userRequestedIdleInstall: false, hasReadyUpdate: true)
        XCTAssertFalse(relaunch.anyForegroundProgramRunning, "The server keeps its terminals when the app relaunches")
        XCTAssertEqual(AppUpdateIdlePolicy.evaluate(relaunch), .installNow)

        // A terminal no window of the Terminal shows would not come back.
        XCTAssertTrue(pane.send(Data([4]), userInitiated: false))
        waitUntil("the shell is back") { pane.isForegroundInteractiveShell(live: true) }
        XCTAssertEqual(terminal.serverRestartIdleDecision(automation: .install, userRequested: false), .installNow)
        _ = try old.createSession(label: "elsewhere", cwd: home, command: ["/bin/sh"])
        XCTAssertEqual(terminal.serverRestartRisk().unsaved, 1)
        XCTAssertEqual(terminal.serverRestartIdleDecision(automation: .install, userRequested: false), .deferInstall(reason: "programRunning"))
        XCTAssertTrue(relaunches.isEmpty)
        XCTAssertNotNil(runningServer, "Nothing was restarted")
    }

    // MARK: - A server restarted by something else

    /// The menu bar helper's Restart Server while the Terminal runs: the Terminal hears
    /// `server.stopping`, saves with the restore armed (the setting is off), and once a server
    /// runs again reopens itself; the launch restores what the new server does not run, and
    /// attaches what another client opened on it meanwhile.
    func testSessionsComeBackAfterSomethingElseRestartsTheServer() throws {
        let old = try bootServer()
        let terminal = makeTerminal()
        let conversation = "7b0b8d0e-2f1c-4f6a-8c55-6f2f5b0a9d21"
        let pane = try openWindow("agents", in: terminal, client: old)
        try openWindow("shells", in: terminal, client: old)
        let group = startAgent(in: pane, conversation: conversation)
        MainActor.assumeIsolated { ServerStopNotice.shared.start(delegate: terminal) }
        XCTAssertFalse(terminal.serverStatusChanged(running: true), "A server that runs: nothing to do")
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))

        // The helper: `server.shutdown` from another client.
        let helper = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(helper.tryConnect())
        try helper.requestServerShutdown()
        helper.disconnect()
        waitUntil("the Terminal saves while the agent runs") { self.savedAgents() == ["agents": conversation] }
        XCTAssertTrue(SessionRestore.hasOneShotUpdateRestore(defaults))
        XCTAssertNotNil(SessionRestore.pendingServerRestart(defaults))
        waitUntil("the server stops") { self.runningServer == nil }
        waitUntil("the agent ended with the server") { kill(-group, 0) != 0 }
        waitUntil("the Terminal sees the server gone") { !old.isConnected }
        FugueServerRuntime.shared = nil
        XCTAssertFalse(terminal.serverStatusChanged(running: false), "Stopped: nothing reopens")
        XCTAssertTrue(relaunches.isEmpty)
        XCTAssertTrue(terminal.hasSessionsOfALostServer)

        // The helper starts the server again, and another client opens a session on it.
        let fresh = try bootServer()
        _ = try fresh.createSession(label: "from-deck", cwd: home, command: ["/bin/sh"])
        XCTAssertFalse(terminal.serverStatusChanged(running: true), "The app reopens itself: nothing is left waiting")
        XCTAssertEqual(relaunches.count, 1)
        XCTAssertEqual(AppRelaunchStamp.take(from: defaults)?.reason, .serverRestarted)
        quit(terminal)
        XCTAssertEqual(savedAgents(), ["agents": conversation])

        let relaunched = makeTerminal()
        XCTAssertTrue(relaunched.reopenSessionsAtLaunch())
        XCTAssertEqual(sessionNames(of: relaunched), ["agents", "from-deck", "shells"])
        XCTAssertEqual(relaunched.windows.count, 2, "The two windows it had; the other client's session is listed in the first")
        XCTAssertEqual(restoredAgents(of: relaunched), ["agents": conversation])
        XCTAssertEqual(try serverSessionNames(fresh), ["agents", "from-deck", "shells"], "Nothing is made twice")
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))
    }

    /// A server that stops and stays stopped changes nothing on screen; the sessions are restored
    /// when a server next starts, here by the next launch, also with the setting off.
    func testAServerThatStaysStoppedRestoresAtTheNextStart() throws {
        let old = try bootServer()
        let terminal = makeTerminal()
        try openWindow("kept", in: terminal, client: old)
        MainActor.assumeIsolated { ServerStopNotice.shared.start(delegate: terminal) }
        let helper = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(helper.tryConnect())
        try helper.requestServerShutdown()
        helper.disconnect()
        waitUntil("the Terminal saves on server.stopping") { SessionRestore.pendingServerRestart(self.defaults) != nil }
        waitUntil("the server stops") { self.runningServer == nil }
        waitUntil("the Terminal sees the server gone") { !old.isConnected }
        FugueServerRuntime.shared = nil
        XCTAssertFalse(terminal.serverStatusChanged(running: false))
        XCTAssertTrue(relaunches.isEmpty, "Nothing reopens while no server runs")
        XCTAssertEqual(terminal.windows.count, 1, "The window stays as it is")
        quit(terminal)

        // Later: the user opens Fugue, whose launch starts the server.
        let next = makeTerminal()
        let fresh = try XCTUnwrap(next.startLocalServer())
        XCTAssertTrue(next.reopenSessionsAtLaunch())
        XCTAssertEqual(sessionNames(of: next), ["kept"])
        XCTAssertEqual(try serverSessionNames(fresh), ["kept"])
    }

    /// A server that was killed says nothing first: the Terminal saves when it sees it gone, and
    /// reopens itself when one runs again.
    func testAKilledServerIsSavedForWhenItIsSeenGone() throws {
        SessionRestore.setEnabled(true, defaults: defaults)
        let old = try bootServer()
        let terminal = makeTerminal()
        let conversation = "c2a1c7b4-93f0-4f1e-b0a8-1f4f6f0c3e55"
        let pane = try openWindow("agents", in: terminal, client: old)
        startAgent(in: pane, conversation: conversation)
        terminal.autosaveSessions()
        waitUntil("the autosave records the running agent") { self.savedAgents() == ["agents": conversation] }

        let process = try XCTUnwrap(runningServer)
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        waitUntil("the Terminal sees the server gone") { !old.isConnected }
        FugueServerRuntime.shared = nil
        XCTAssertFalse(terminal.serverStatusChanged(running: false))
        XCTAssertNotNil(SessionRestore.pendingServerRestart(defaults), "Saved for the server that comes next")
        XCTAssertEqual(savedAgents(), ["agents": conversation], "with the agent the last save found")

        let fresh = try bootServer()
        XCTAssertFalse(terminal.serverStatusChanged(running: true))
        XCTAssertEqual(relaunches.count, 1)
        quit(terminal)
        let relaunched = makeTerminal()
        XCTAssertTrue(relaunched.reopenSessionsAtLaunch())
        XCTAssertEqual(restoredAgents(of: relaunched), ["agents": conversation])
        XCTAssertEqual(try serverSessionNames(fresh), ["agents"])
        XCTAssertNotNil(SessionRestore.saved(in: defaults), "Restore on Launch keeps its snapshot")
    }

    /// A relaunch that would stop to ask, or one too many in a row, is left to the user.
    func testAnUnaskedRelaunchIsHeldBackAfterTooManyInARow() throws {
        let old = try bootServer()
        let terminal = makeTerminal()
        try openWindow("kept", in: terminal, client: old)
        let process = try XCTUnwrap(runningServer)
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        waitUntil("the Terminal sees the server gone") { !old.isConnected }
        try bootServer()
        for _ in 0..<AutoRelaunchBudget.limit { AutoRelaunchBudget.note(defaults) }
        XCTAssertTrue(terminal.serverStatusChanged(running: true), "The sessions wait: the notice offers the relaunch")
        XCTAssertTrue(relaunches.isEmpty)
        XCTAssertTrue(terminal.relaunchApp(reason: .serverRestarted, userInitiated: true), "The user's own relaunch goes ahead")
        XCTAssertEqual(relaunches.count, 1)
    }

    // MARK: - At launch

    /// Sparkle replaced the bundle and reopened the app; the server is the old one. Nothing would
    /// be lost for good (an idle agent, a shell), so the launch finishes the update itself and
    /// the sessions come back once, on the install's server.
    func testALaunchAfterAnUpdateRelaunchFinishesTheServersUpdate() throws {
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        let before = makeTerminal()
        let conversation = "5e1d2c3b-4a59-4687-9a7b-8c9d0e1f2a3b"
        let pane = try openWindow("agents", in: before, client: old)
        try openWindow("shells", in: before, client: old)
        startAgent(in: pane, conversation: conversation)

        // "Relaunch to Update": what `FugueAppUpdater.onBeforeInstallRelaunch` leaves, then the quit.
        SessionRestore.markOneShotUpdateRestore(defaults)
        AppRelaunchStamp(at: Date(), reason: .appUpdate, activate: true, reopensWindows: false).write(to: defaults)
        quit(before)
        XCTAssertEqual(savedAgents(), ["agents": conversation])
        try writeInstall(build: "101", revision: "bbbb")
        XCTAssertEqual(try info(old).block_count, 2, "The server kept the terminals when the app quit")

        let after = makeTerminal()
        after.catchUp.launchStamp = AppRelaunchStamp.take(from: defaults)
        XCTAssertTrue(after.reopenSessionsAtLaunch())
        let fresh = try XCTUnwrap(FugueServerRuntime.shared)
        XCTAssertNotEqual(try info(fresh).server_pid, oldPID, "The stale server was replaced")
        XCTAssertNotEqual(kill(pid_t(oldPID), 0), 0)
        XCTAssertEqual(try info(fresh).freshness(against: app), .current)
        XCTAssertEqual(after.windows.count, 2)
        XCTAssertEqual(sessionNames(of: after), ["agents", "shells"])
        XCTAssertEqual(restoredAgents(of: after), ["agents": conversation])
        XCTAssertEqual(try serverSessionNames(fresh), ["agents", "shells"], "Once")
        XCTAssertTrue(relaunches.isEmpty, "In the same pass: the app does not reopen itself again")
    }

    /// The same launch with a program that cannot be resumed in a terminal: "Relaunch to Update"
    /// never ends it. The launch attaches as usual and the stale server is left for the notice.
    func testALaunchAfterAnUpdateRelaunchLeavesAServerWhoseProgramsWouldBeLost() throws {
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        let before = makeTerminal()
        let pane = try openWindow("remote", in: before, client: old)
        XCTAssertTrue(pane.send(Data("cat\n".utf8), userInitiated: false))
        waitUntil("cat holds the terminal") { !pane.isForegroundInteractiveShell(live: true) }
        SessionRestore.markOneShotUpdateRestore(defaults)
        AppRelaunchStamp(at: Date(), reason: .appUpdate, activate: true, reopensWindows: false).write(to: defaults)
        quit(before)
        try writeInstall(build: "101", revision: "bbbb")

        let risk = makeTerminal().serverRestartRisk(of: old, savedIn: SessionRestore.saved(in: defaults))
        XCTAssertEqual(risk.unresumable.count, 1)
        XCTAssertEqual(risk.unsaved, 0)

        let after = makeTerminal()
        after.catchUp.launchStamp = AppRelaunchStamp.take(from: defaults)
        XCTAssertTrue(after.reopenSessionsAtLaunch())
        XCTAssertEqual(try info(old).server_pid, oldPID)
        XCTAssertEqual(kill(pid_t(oldPID), 0), 0, "The server and its program go on")
        XCTAssertTrue(try info(old).freshness(against: app).isStale, "Left for the notice to ask")
        XCTAssertEqual(sessionNames(of: after), ["remote"])
        XCTAssertEqual(try info(old).block_count, 1, "Attached, not made again")
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults), "The update's one-shot restore was for this launch")
    }

    /// A launch by hand never restarts a server that runs terminals, however idle: what was
    /// saved at the last quit may be hours old.
    func testALaunchByHandLeavesAStaleServerWithTerminals() throws {
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        SessionRestore.setEnabled(true, defaults: defaults)
        let before = makeTerminal()
        try openWindow("kept", in: before, client: old)
        quit(before)
        try writeInstall(build: "101", revision: "bbbb")
        let after = makeTerminal()
        XCTAssertNil(after.catchUp.launchStamp)
        XCTAssertTrue(after.reopenSessionsAtLaunch())
        XCTAssertEqual(try info(old).server_pid, oldPID)
        XCTAssertEqual(sessionNames(of: after), ["kept"])
    }

    // MARK: - No terminals

    /// A stale server that runs no terminal is replaced at once, wherever it is noticed.
    func testAStaleServerWithoutTerminalsIsReplacedWithoutAWord() throws {
        // At launch.
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        try writeInstall(build: "101", revision: "bbbb")
        let terminal = makeTerminal()
        XCTAssertFalse(terminal.reopenSessionsAtLaunch(), "Nothing to reopen")
        let second = try XCTUnwrap(FugueServerRuntime.shared)
        let secondPID = try info(second).server_pid
        XCTAssertNotEqual(secondPID, oldPID)
        XCTAssertEqual(try info(second).freshness(against: app), .current)
        XCTAssertTrue(relaunches.isEmpty)

        // While running.
        try writeInstall(build: "102", revision: "cccc")
        XCTAssertTrue(try info(second).freshness(against: app).isStale)
        var restarted: Bool?
        terminal.restartStaleServerSilently { restarted = $0 }
        waitUntil("the server is replaced", timeout: 20) { restarted != nil }
        XCTAssertEqual(restarted, true)
        let third = try XCTUnwrap(FugueServerRuntime.shared)
        XCTAssertNotEqual(try info(third).server_pid, secondPID)
        XCTAssertEqual(try info(third).freshness(against: app), .current)

        // With a terminal it is not.
        try openWindow("kept", in: terminal, client: third)
        try writeInstall(build: "103", revision: "dddd")
        restarted = nil
        terminal.restartStaleServerSilently { restarted = $0 }
        waitUntil("it answers", timeout: 20) { restarted != nil }
        XCTAssertEqual(restarted, false)
        XCTAssertEqual(try info(third).block_count, 1)
        XCTAssertTrue(relaunches.isEmpty)
    }

    // MARK: - Terminals that survive the server (PTY holders)

    /// A window on a server with holders whose shell printed `before-42`: the pane, its block
    /// and the shell's pid.
    private func holderWindow(in terminal: AppDelegate, client: FugueServerClient,
                              file: StaticString = #filePath, line: UInt = #line) throws -> (pane: TerminalPane, block: String, shell: Int) {
        let pane = try openWindow("kept", in: terminal, client: client)
        let block = try XCTUnwrap(pane.serverBlockID, file: file, line: line)
        let before = try info(client, file: file, line: line)
        XCTAssertTrue(before.terminalsSurviveRestart, "holders are on", file: file, line: line)
        let shell = try XCTUnwrap(before.pty_holders?.blocks?.first { $0.block_id == block }?.child_pid, file: file, line: line)
        XCTAssertTrue(pane.send(Data("echo before-$((40+2))\n".utf8), userInitiated: false), file: file, line: line)
        waitUntil("the shell printed", file: file, line: line) { pane.viewportText().contains("before-42") }
        return (pane, block, shell)
    }

    /// The Terminal's own watch on this Mac's server, starting servers from the scratch install.
    private func makeComeback(for terminal: AppDelegate) -> ServerComeback {
        let comeback = MainActor.assumeIsolated { () -> ServerComeback in
            let comeback = ServerComeback()
            comeback.starter = { [unowned self] _ in self.startServer() }
            comeback.probeInterval = 0.05
            comeback.start(delegate: terminal)
            return comeback
        }
        comebacks.append(comeback)
        return comeback
    }

    /// The pane went on with `client` in place: the same window, pane, block and shell, what it
    /// printed still on screen, input still running, nothing saved, armed or relaunched.
    private func assertReattached(_ pane: TerminalPane, block: String, shell: Int, to client: FugueServerClient, in terminal: AppDelegate,
                                  startedFrom sources: Set<String>, file: StaticString = #filePath, line: UInt = #line) throws {
        waitUntil("the pane goes on with the new server", file: file, line: line) { pane.serverClient === client }
        XCTAssertFalse(pane.isClosed, file: file, line: line)
        XCTAssertEqual(pane.serverBlockID, block, file: file, line: line)
        let after = try info(client, file: file, line: line)
        XCTAssertTrue(sources.contains(after.pty_holders?.last_start?.source ?? "none"),
                      "started from \(after.pty_holders?.last_start?.source ?? "none")", file: file, line: line)
        XCTAssertEqual(after.pty_holders?.blocks?.first { $0.block_id == block }?.child_pid, shell, "the same shell", file: file, line: line)
        XCTAssertEqual(kill(pid_t(shell), 0), 0, "the shell kept running", file: file, line: line)
        let blocks = try client.fetchState().sessions.flatMap { $0.windows.flatMap { $0.blocks.map(\.block_id) } }
        XCTAssertEqual(blocks, [block], "the same block, nothing made twice", file: file, line: line)
        waitUntil("what it printed before is on screen", file: file, line: line) { pane.viewportText().contains("before-42") }
        XCTAssertTrue(pane.send(Data("echo after-$((40+3))\n".utf8), userInitiated: false), file: file, line: line)
        waitUntil("output goes on", file: file, line: line) { pane.viewportText().contains("after-43") }
        XCTAssertEqual(terminal.windows.count, 1, "the same window", file: file, line: line)
        XCTAssertEqual(terminal.allLiveModels.filter { !$0.isClosed }.count, 1, file: file, line: line)
        XCTAssertFalse(terminal.hasSessionsOfALostServer, file: file, line: line)
        XCTAssertFalse(terminal.serverStatusChanged(running: true), file: file, line: line)
        XCTAssertTrue(relaunches.isEmpty, "the app did not reopen itself", file: file, line: line)
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults), "nothing armed for a restore", file: file, line: line)
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults), file: file, line: line)
    }

    /// The menu bar helper's (or Fugue Agents') Restart Server on a server with holders: it hands
    /// the terminals to the next server, which it starts. The Terminal saves nothing, arms no
    /// restore and does not relaunch: its window reattaches in place, and what the shell printed
    /// while no server ran is on screen.
    func testARestartByAnotherProgramThatKeepsTheTerminalsReattachesInPlace() throws {
        holders = true
        let old = try bootServer()
        let terminal = makeTerminal()
        let (pane, block, shell) = try holderWindow(in: terminal, client: old)
        MainActor.assumeIsolated { ServerStopNotice.shared.start(delegate: terminal) }
        _ = makeComeback(for: terminal)
        XCTAssertTrue(pane.send(Data("sleep 1; echo during-$((40+5))\n".utf8), userInitiated: false))

        let helper = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(helper.tryConnect())
        try helper.requestServerRestartKeepingTerminals()
        helper.disconnect()
        waitUntil("the server goes") { self.runningServer == nil }
        waitUntil("the Terminal sees it gone") { !old.isConnected }
        XCTAssertTrue(old.serverRestartKeepsTerminals, "it said the terminals are kept")
        XCTAssertFalse(old.isServerStopping)
        XCTAssertTrue(old.terminalsOutliveConnection)
        XCTAssertTrue(terminal.panesWhoseServerWentAway().isEmpty, "a save finds the panes as they are")
        XCTAssertFalse(terminal.serverStatusChanged(running: false))
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults), "nothing saved for a restore")
        XCTAssertFalse(pane.isClosed)
        // The shell prints while no server runs; its holder keeps the output.
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        // The helper starts the next server. The Terminal's own watch may connect to it first:
        // the pane goes on with whichever connection to it came first.
        let fresh = try bootServer()
        waitUntil("the pane goes on with the new server") { pane.serverClient !== old && pane.serverClient?.isConnected == true }
        let current = try XCTUnwrap(pane.serverClient)
        XCTAssertEqual(try info(current).server_pid, try info(fresh).server_pid, "the server the helper started")
        try assertReattached(pane, block: block, shell: shell, to: current, in: terminal, startedFrom: ["handoff"])
        waitUntil("what it printed meanwhile is on screen") { pane.viewportText().contains("during-45") }
    }

    /// A server with holders that crashes says nothing first. The Terminal saves nothing, starts
    /// the next server itself (nobody else will), and the window reattaches to the terminals that
    /// server found.
    func testACrashedServersTerminalsAreTakenOverAndTheWindowReattaches() throws {
        holders = true
        let old = try bootServer()
        let terminal = makeTerminal()
        let (pane, block, shell) = try holderWindow(in: terminal, client: old)
        let comeback = makeComeback(for: terminal)
        XCTAssertTrue(pane.send(Data("sleep 0.5; echo during-$((40+5))\n".utf8), userInitiated: false))

        let process = try XCTUnwrap(runningServer)
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        waitUntil("the Terminal sees the server gone") { !old.isConnected }
        XCTAssertFalse(old.serverRestartKeepsTerminals)
        XCTAssertTrue(old.terminalsOutliveConnection, "its last server.info said they outlive it")
        XCTAssertFalse(terminal.serverStatusChanged(running: false))
        XCTAssertNil(SessionRestore.pendingServerRestart(defaults))
        waitUntil("the Terminal starts the next server and reattaches", timeout: 20) {
            pane.serverClient !== old && pane.serverClient?.isConnected == true
        }
        let fresh = try XCTUnwrap(pane.serverClient)
        XCTAssertTrue(FugueServerRuntime.shared === fresh)
        XCTAssertFalse(MainActor.assumeIsolated { comeback.looking })
        try assertReattached(pane, block: block, shell: shell, to: fresh, in: terminal, startedFrom: ["checkpoint", "holders"])
        waitUntil("what it printed meanwhile is on screen") { pane.viewportText().contains("during-45") }
    }

    /// Diagnostics › Restart Server on a server with holders: no question, nothing saved, and the
    /// window reattaches to the server the Terminal started.
    func testTheTerminalsOwnRestartKeepsTheTerminalsAndAsksNothing() throws {
        holders = true
        let old = try bootServer()
        let terminal = makeTerminal()
        let (pane, block, shell) = try holderWindow(in: terminal, client: old)
        terminal.confirmServerStopOverride = { _, _ in XCTFail("a restart that keeps the terminals asks nothing"); return false }
        MainActor.assumeIsolated {
            XCTAssertTrue(terminal.localServerTerminalsSurviveRestart())
            terminal.restartFugueServer(nil)
        }
        waitUntil("the window goes on with the new server", timeout: 20) {
            pane.serverClient !== old && pane.serverClient?.isConnected == true
        }
        XCTAssertFalse(terminal.localServerRestarting)
        XCTAssertFalse(terminal.localServerStopping)
        let fresh = try XCTUnwrap(pane.serverClient)
        try assertReattached(pane, block: block, shell: shell, to: fresh, in: terminal, startedFrom: ["handoff"])
    }

    /// An update while the Terminal runs: a stale server whose terminals survive is restarted at
    /// once, with its terminal open, and the window reattaches in place.
    func testAStaleServerWhoseTerminalsSurviveIsUpdatedWithTheTerminalsRunning() throws {
        holders = true
        let old = try bootServer()
        let terminal = makeTerminal()
        let (pane, block, shell) = try holderWindow(in: terminal, client: old)
        try writeInstall(build: "101", revision: "bbbb")
        XCTAssertTrue(try info(old).freshness(against: app).isStale)
        terminal.confirmServerStopOverride = { _, _ in XCTFail("nothing to ask"); return false }
        XCTAssertTrue(MainActor.assumeIsolated { terminal.confirmServerUpdate() }, "its terminals keep running: nothing to ask")

        var restarted: Bool?
        terminal.restartStaleServerSilently { restarted = $0 }
        waitUntil("the server is replaced", timeout: 20) { restarted != nil }
        XCTAssertEqual(restarted, true)
        let fresh = try XCTUnwrap(FugueServerRuntime.shared)
        XCTAssertEqual(try info(fresh).freshness(against: app), .current)
        try assertReattached(pane, block: block, shell: shell, to: fresh, in: terminal, startedFrom: ["handoff"])
    }

    /// A real stop of a server with holders (`server.shutdown`) still ends every terminal: the
    /// Terminal saves and arms the restore as before, and does not start a server itself.
    func testARealStopOfAServerWithHoldersEndsTheTerminalsAsBefore() throws {
        holders = true
        let old = try bootServer()
        let terminal = makeTerminal()
        let (_, _, shell) = try holderWindow(in: terminal, client: old)
        MainActor.assumeIsolated { ServerStopNotice.shared.start(delegate: terminal) }
        let comeback = makeComeback(for: terminal)
        let helper = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(helper.tryConnect())
        try helper.requestServerShutdown()
        helper.disconnect()
        waitUntil("the Terminal saves on server.stopping") { SessionRestore.pendingServerRestart(self.defaults) != nil }
        waitUntil("the server stops") { self.runningServer == nil }
        waitUntil("the Terminal sees it gone") { !old.isConnected }
        XCTAssertTrue(old.isServerStopping)
        XCTAssertFalse(old.terminalsOutliveConnection)
        waitUntil("the shell ended with the server") { kill(pid_t(shell), 0) != 0 }
        XCTAssertFalse(MainActor.assumeIsolated { comeback.looking })
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        XCTAssertNil(runningServer, "the Terminal starts no server after a stop")
        XCTAssertTrue(terminal.hasSessionsOfALostServer)
        XCTAssertEqual(Self.processes(matching: root.path), [], "no holder is left")
    }

    /// An update nobody asked for waits while an agent is in the middle of a turn, though the
    /// server's terminals would survive the restart (a Codex or TRAE turn in flight may not
    /// survive its client reconnecting). The agent here is a status the shell prints, as an
    /// agent's integration does. Once its turn ends (its reply not seen yet), the update goes.
    func testAnUnattendedUpdateWaitsWhileAnAgentIsMidTurn() throws {
        holders = true
        let old = try bootServer()
        let oldPID = try info(old).server_pid
        let before = makeTerminal()
        let (pane, block, _) = try holderWindow(in: before, client: old)
        XCTAssertTrue(pane.send(Data("printf '\\033]7501;state=working:app=claude-code\\007'\n".utf8), userInitiated: false))
        waitUntil("the server counts an agent mid-turn") { ServerRestartRisk(busy: old.busyTerminals()).agentsMidTurn.count == 1 }
        try writeInstall(build: "101", revision: "bbbb")
        let stale = try info(old)
        XCTAssertTrue(stale.freshness(against: app).isStale)
        func whileRunning() throws -> ServerUpdateDecision {
            ServerUpdatePolicy.whileRunning(freshness: stale.freshness(against: app), terminals: stale.block_count,
                                            terminalsSurviveRestart: stale.terminalsSurviveRestart, busyTerminals: { old.busyTerminals() },
                                            automation: .install, userRequestedWhenIdle: false, idle: { .installNow })
        }
        XCTAssertEqual(try whileRunning(), .wait(reason: "agentWorking"))

        // The launch after an update relaunch leaves the stale server too, and attaches.
        SessionRestore.markOneShotUpdateRestore(defaults)
        AppRelaunchStamp(at: Date(), reason: .appUpdate, activate: true, reopensWindows: false).write(to: defaults)
        quit(before)
        let after = makeTerminal()
        after.catchUp.launchStamp = AppRelaunchStamp.take(from: defaults)
        XCTAssertTrue(after.reopenSessionsAtLaunch())
        XCTAssertEqual(try info(old).server_pid, oldPID, "an agent mid-turn: the stale server stays")
        XCTAssertEqual(sessionNames(of: after), ["kept"], "attached, not made again")
        XCTAssertTrue(relaunches.isEmpty)

        // The turn ends; its reply is not seen yet.
        _ = try old.callRaw(method: "block.write", params: ["block_id": block, "data": "printf '\\033]7501;state=done:app=claude-code\\007'\n"])
        waitUntil("no agent is mid-turn") {
            let busy = old.busyTerminals()
            return busy != nil && ServerRestartRisk(busy: busy).agentsMidTurn.isEmpty
        }
        XCTAssertEqual(old.busyTerminals()?.map(\.reason), ["unseen"])
        XCTAssertEqual(try whileRunning(), .restartSilently)
        let risk = after.serverRestartRisk(of: old, savedIn: SessionRestore.saved(in: defaults))
        XCTAssertEqual(ServerUpdatePolicy.atLaunch(freshness: stale.freshness(against: app), terminals: stale.block_count,
                                                   terminalsSurviveRestart: true, followsUpdateRelaunch: false,
                                                   hasSavedSessions: false, risk: { risk }), .restartSilently)
    }
}
