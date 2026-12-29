import Darwin
import FugueServerSettingsKit
import FugueTestDefaults
import XCTest
@testable import FugueDeck

/// Deck while this Mac's server is restarted to update it. The real fugue-server of this
/// checkout (`server/target/debug`) is copied into a scratch `Fugue.app` and run in a scratch
/// runtime directory, which a test store uses as this Mac's server (`localControlDirectory`):
/// Deck starts nothing itself and the user's server is never reached. Run with every `FUGUE_*`
/// variable unset.
@MainActor
final class DeckLocalServerRestartTests: XCTestCase {
    private var started: [pid_t] = []
    private var scratch: URL!
    private var runtime: URL!
    private var stores: [DeckStore] = []
    private var processScope: IsolatedProcessScope?

    override func setUp() async throws {
        try await super.setUp()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-restart-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Unix socket paths must stay short.
        runtime = URL(fileURLWithPath: "/tmp/fgdr-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() async throws {
        for store in stores { store.dropClient(hostID: DeckHostConfig.localMac.id) }
        stores.removeAll()
        for pid in started { kill(pid, SIGKILL) }
        // Holders a killed server left (they would wait a day for a server to take them over).
        for pid in Self.processes(matching: runtime.path) { kill(pid, SIGKILL) }
        processScope?.restore()
        processScope = nil
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.removeItem(at: runtime)
        try await super.tearDown()
    }

    private func makeInstall(build: String, revision: String) throws -> (app: URL, deck: URL) {
        let binary = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("build server/ first (cargo build --bin fugue-server)") }
        guard ProcessInfo.processInfo.environment.keys.allSatisfy({ !$0.hasPrefix("FUGUE_") }) else {
            throw XCTSkip("run with every FUGUE_* variable unset, so the scratch server inherits nothing of the user's Fugue")
        }
        let app = scratch.appendingPathComponent("Fugue.app")
        let helper = app.appendingPathComponent(FugueInstall.helperRelativePath)
        try IsolatedTestServer.stage(
            from: binary,
            to: helper.appendingPathComponent("Contents/MacOS/fugue-server"),
            within: scratch
        )
        try writeInfo(["CFBundleIdentifier": "test.fugue.deckrestart", "CFBundleVersion": build], to: app)
        try stamp(app, build: build, revision: revision)
        let deck = app.appendingPathComponent("Contents/Applications/Fugue Agents.app")
        try writeInfo(["CFBundleIdentifier": "test.fugue.deckrestart.deck", "CFBundleVersion": build], to: deck)
        return (app, deck)
    }

    private func stamp(_ app: URL, build: String, revision: String) throws {
        try writeInfo(["CFBundleVersion": build, "FugueServerRevision": revision], to: app.appendingPathComponent(FugueInstall.helperRelativePath))
    }

    private func writeInfo(_ info: [String: Any], to bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    private var server: LocalFugueServer { LocalFugueServer(stateDirectory: runtime.path) }

    /// What the servers this test starts inherit (`FugueServerSpawner` passes this process's
    /// environment): PTY holders on or off, `sh` as the shell, no hosted Codex app-server, a
    /// remote-hosts file of their own, and scratch-scoped `cwd`/`HOME`/`PATH` so disclaimed
    /// servers never touch TCC-protected folders. Set once the check that nothing of the user's
    /// Fugue is inherited has passed.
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

    private func startServer(from app: URL) async throws {
        let binary = try XCTUnwrap(FugueInstall.serverBinary(in: app))
        let server = server
        let up = await Task.detached { server.start(binary: binary, shellIntegrationDirectory: nil, timeout: 15) }.value
        XCTAssertTrue(up, "the scratch server came up")
        _ = try await info()
    }

    @discardableResult
    private func info() async throws -> ServerInfoDTO {
        let fetched = await server.fetchInfo(timeout: 5)
        let info = try XCTUnwrap(fetched, "the scratch server answers")
        if let pid = info.server_pid.map(pid_t.init), !started.contains(pid) { started.append(pid) }
        return info
    }

    private func makeStore() -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: runtime.path)
        stores.append(store)
        return store
    }

    private var localHost: (DeckStore) -> DeckHostRuntime? { { $0.hosts.first { $0.id == DeckHostConfig.localMac.id } } }

    private func waitUntil(_ what: String, _ timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func createSession(_ label: String) async {
        let made = await server.callOnce("session.create", params: ["label": label, "cwd": runtime.path, "command": ["/bin/cat"]], timeout: 10)
        XCTAssertNotNil(made, "session \(label) created")
    }

    /// The server Deck is connected to restarts on the install's binary: Deck notices the
    /// connection went, connects to the new server, lists what it runs (the old terminals are
    /// gone) and leaves the closed tab's selection, without anything started by Deck.
    func testDeckComesBackOnTheRestartedServerWithItsListing() async throws {
        let install = try makeInstall(build: "777", revision: "aaaa")
        useScratchEnvironment(holders: false)
        try await startServer(from: install.app)
        let before = try await info()
        let store = makeStore()
        await store.connectHost(id: DeckHostConfig.localMac.id)
        XCTAssertTrue(localHost(store)?.isConnected == true, "\(String(describing: localHost(store)?.errorMessage))")

        await createSession("Before")
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        let old = try XCTUnwrap(localHost(store)?.allSessions.first { $0.label == "Before" })
        let oldWindow = try XCTUnwrap(old.windows.first)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: old.session_id, windowID: oldWindow.window_id)
        XCTAssertEqual(store.selectedSessionID, old.session_id)

        // The update, asked for (the server runs a terminal).
        try stamp(install.app, build: "778", revision: "bbbb")
        let outcome = await ServerRestart.update(server, toInstall: install.app, onlyWithoutTerminals: false)
        XCTAssertEqual(outcome, .restarted)
        let after = try await info()
        XCTAssertNotEqual(after.server_pid, before.server_pid)
        XCTAssertEqual(after.revision, "bbbb")

        // Deck saw its connection end, and says so on the host's row.
        try await waitUntil("the old connection ended") { self.localHost(store)?.isConnected == false }
        XCTAssertNil(store.localServer)

        await store.reconnectLocalServerNow()
        XCTAssertTrue(localHost(store)?.isConnected == true, "\(String(describing: localHost(store)?.errorMessage))")
        XCTAssertNil(localHost(store)?.errorMessage)
        XCTAssertNotNil(store.localServer)
        XCTAssertFalse(localHost(store)?.allSessions.contains { $0.session_id == old.session_id } ?? true, "the old server's terminals are gone")
        XCTAssertNotEqual(store.selectedSessionID, old.session_id, "the closed tab is not left selected")

        // The new server's terminals show, and its events reach Deck.
        await createSession("After")
        try await waitUntil("the new server's session is listed") {
            self.localHost(store)?.allSessions.contains { $0.label == "After" } == true
        }
    }

    /// The whole of Deck's silent path with nothing faked but the world around it: a stale
    /// server without terminals, no Terminal app. One look restarts it and reconnects Deck.
    func testTheWatchRestartsAStaleServerWithoutTerminalsAndReconnectsDeck() async throws {
        let install = try makeInstall(build: "777", revision: "aaaa")
        useScratchEnvironment(holders: false)
        try await startServer(from: install.app)
        let before = try await info()
        let store = makeStore()
        await store.connectHost(id: DeckHostConfig.localMac.id)
        XCTAssertTrue(localHost(store)?.isConnected == true)

        var confirmations = 0
        let server = server
        let environment = DeckInstallWatch.Environment(
            install: install.app, deckBundle: install.deck, server: server,
            readBundle: { (RunningBuild(running: "777", onDisk: "777"), true) },
            fetchInfo: { await $0.fetchInfo(timeout: 5) },
            terminalAppRunning: { _ in false },
            deckIsActive: { true }, dialogOpen: { false },
            stopContext: { await $0.stopContext() },
            confirm: { _, _ in confirmations += 1; return false },
            updateServer: { await ServerRestart.update($0, toInstall: $1, onlyWithoutTerminals: $2) },
            reopen: { _ in XCTFail("Deck's bundle was not replaced"); return false },
            quit: { XCTFail("Deck does not quit") })
        let watch = DeckInstallWatch(store: store, environment: environment)

        // Current: one look changes nothing.
        await watch.check()
        let same = try await info()
        XCTAssertEqual(same.server_pid, before.server_pid)

        try stamp(install.app, build: "778", revision: "bbbb")
        await watch.check()
        let after = try await info()
        XCTAssertNotEqual(after.server_pid, before.server_pid, "restarted on the install's binary")
        XCTAssertEqual(after.revision, "bbbb")
        XCTAssertEqual(after.freshness(against: install.app), .current)
        XCTAssertEqual(confirmations, 0, "nobody is asked when there is nothing to close")
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertTrue(localHost(store)?.isConnected == true, "Deck is connected to the new server")

        // With a terminal open the next update waits for the user: the banner, no restart.
        await createSession("Open")
        try stamp(install.app, build: "779", revision: "cccc")
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)
        let kept = try await info()
        XCTAssertEqual(kept.server_pid, after.server_pid)
        // "立即重启" answered with Cancel keeps it running.
        await watch.updateServerNow()
        XCTAssertEqual(confirmations, 1)
        let stillKept = try await info()
        XCTAssertEqual(stillKept.server_pid, after.server_pid)
        XCTAssertEqual(stillKept.block_count, 1)
    }

    /// A server with PTY holders, restarted without asking while Deck lists one of its tabs: the
    /// tab stays listed while no server answers, and once Deck connects to the next server it is
    /// the same tab, with the same terminal. A holder restarted under the server's control (a
    /// respawn) shows in the listing without Deck asking for it. (The tab runs `cat`, which Deck
    /// lists but does not keep selected: selection is not what this test is about.)
    func testDecksTabsStayAcrossARestartThatKeepsTheTerminals() async throws {
        let install = try makeInstall(build: "777", revision: "aaaa")
        useScratchEnvironment(holders: true)
        try await startServer(from: install.app)
        let before = try await info()
        XCTAssertTrue(before.terminalsSurviveRestart)
        let store = makeStore()
        await store.connectHost(id: DeckHostConfig.localMac.id)
        XCTAssertTrue(localHost(store)?.isConnected == true, "\(String(describing: localHost(store)?.errorMessage))")

        await createSession("Kept")
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        let tab = try XCTUnwrap(localHost(store)?.allSessions.first { $0.label == "Kept" })
        let window = try XCTUnwrap(tab.windows.first)
        let block = try XCTUnwrap(window.blocks.first)

        // The update nobody is asked about: the terminal is no reason to hold it back.
        try stamp(install.app, build: "778", revision: "bbbb")
        // Deck's notice of it is up (as if an agent had been mid-turn for a minute).
        var clock = Date()
        let watch = DeckInstallWatch(store: store, environment: DeckInstallWatch.Environment(
            install: install.app, deckBundle: install.deck, server: server,
            readBundle: { (RunningBuild(running: "777", onDisk: "777"), true) },
            fetchInfo: { await $0.fetchInfo(timeout: 5) },
            terminalAppRunning: { _ in true }, deckIsActive: { true }, dialogOpen: { false },
            stopContext: { await $0.stopContext() }, confirm: { _, _ in false },
            updateServer: { _, _, _ in XCTFail("another program restarts it"); return .notNeeded },
            reopen: { _ in false }, quit: {}, now: { clock }))
        watch.followLocalServer()
        await watch.check()
        clock += DeckInstallWatch.serverWaitNoticeDelay
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)
        let outcome = await ServerRestart.update(server, toInstall: install.app, onlyWithoutTerminals: true)
        XCTAssertEqual(outcome, .restartedKeepingTerminals(kept: 1))
        let after = try await info()
        XCTAssertNotEqual(after.server_pid, before.server_pid)
        XCTAssertEqual(after.pty_holders?.last_start?.source, "handoff")

        // Deck heard the server say it keeps the terminals, and its connection end.
        try await waitUntil("the old connection ended") { self.localHost(store)?.isConnected == false }
        XCTAssertTrue(store.localServerRestartKeepsTabs)
        XCTAssertNil(localHost(store)?.errorMessage, "a restart that keeps the terminals is no error")
        // A refresh meanwhile keeps the tab (the next server is up, but Deck has not connected yet).
        await store.refreshHostState(id: DeckHostConfig.localMac.id)
        XCTAssertTrue(localHost(store)?.allSessions.contains { $0.session_id == tab.session_id } == true, "the tab stays listed")

        await store.reconnectLocalServerNow()
        XCTAssertTrue(localHost(store)?.isConnected == true, "\(String(describing: localHost(store)?.errorMessage))")
        XCTAssertFalse(store.localServerRestartKeepsTabs, "the next server answers: its listing is the truth again")
        try await waitUntil("the notice of the update went with the old server") { !watch.showsServerBanner }
        let kept = try XCTUnwrap(localHost(store)?.allSessions.first { $0.session_id == tab.session_id }, "the same tab")
        XCTAssertEqual(kept.windows.first?.window_id, window.window_id)
        XCTAssertEqual(kept.windows.first?.blocks.first?.block_id, block.block_id, "the same terminal")
        XCTAssertEqual(kept.windows.first?.blocks.first?.pid, block.pid, "its program kept running")

        // The helper's respawn of that terminal: Deck lists the new shell by itself.
        let respawned = await ServerRestart.respawnHolders(server, blocks: [block.block_id])
        XCTAssertEqual(respawned?.done, [block.block_id])
        try await waitUntil("Deck lists the respawned terminal") {
            let listed = self.localHost(store)?.allSessions.first { $0.session_id == tab.session_id }?.windows.first?.blocks.first
            return listed?.block_id == block.block_id && listed?.pid != block.pid
        }

        _ = await server.callOnce("server.shutdown", timeout: 4)
        XCTAssertTrue(server.waitUntilStopped(timeout: 8))
        try await waitUntil("nothing of the scratch server is left") { Self.processes(matching: self.runtime.path).isEmpty }
    }
}
