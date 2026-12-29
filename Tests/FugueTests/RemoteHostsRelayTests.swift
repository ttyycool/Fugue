import AppKit
import XCTest
@testable import Fugue
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// Settings › Remote Hosts in the Terminal's own search. The page itself is the shared one
/// (FugueServerSettingsKit): its relay, machine list, dialog and QR code rules are tested there
/// (`RelayDirectoryTests`, `ServerSettingsAlignmentTests`, `ServerSettingsTerminalBehaviourTests`)
/// and drawn in the Settings window by `TerminalHostedSettingsParityTests`.
@MainActor
final class RemoteHostsRelayTests: XCTestCase {
    func testSettingsSearchFindsTheRelayOnRemoteHosts() {
        let navigation = SettingsNavigation()
        for query in ["relay", "转发", "relay token", "pairing", "二维码"] {
            navigation.query = query
            XCTAssertTrue(navigation.results.contains { $0.page == .remoteHosts }, query)
            XCTAssertFalse(navigation.results.contains { $0.id == "feishu-web-terminal-relay" }, query)
        }
        navigation.query = "relay"
        XCTAssertTrue(navigation.results.contains { $0.id == "remote-hosts-relay" && $0.target == "remote-hosts-relay" })
        navigation.query = "remote server"
        XCTAssertEqual(navigation.results.first?.id, "remote-hosts")
    }
}

/// A real `relay/fugue_relay.py` with a token on loopback and two scratch fugue-servers: one set
/// up on its command line (`--relay`, `--relay-auth-token`, `--node-name`), one ("this Mac")
/// through the shared settings' store, as Settings › Remote Hosts sets it. This Mac lists the
/// other one; the dialog's Add, as the Terminal hosts it (`TerminalServerSettingsHosting`), goes
/// through `RemoteHostManager`: the machine is connected through the relay with its token (and
/// not saved without it), listed by the server, renamed and removed again.
@MainActor
final class RemoteHostsRelayEndToEndTests: XCTestCase {
    private var processes: [Process] = []
    private var stateDirs: [URL] = []

    override func tearDown() {
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        for dir in stateDirs { try? FileManager.default.removeItem(at: dir) }
        super.tearDown()
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func startRelay(token: String) throws -> UInt16 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-u", repoRoot.appendingPathComponent("relay/fugue_relay.py").path,
                          "--host", "127.0.0.1", "--port", "0"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_RELAY_AUTH_TOKEN"] = token
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        processes.append(proc)
        var collected = ""
        let fd = pipe.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, 100) > 0 {
                var buf = [UInt8](repeating: 0, count: 1024)
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 { collected += String(decoding: buf.prefix(n), as: UTF8.self) }
                if let range = collected.range(of: #"listening on http://127\.0\.0\.1:(\d+)"#, options: .regularExpression),
                   let colon = collected[range].lastIndex(of: ":"),
                   let port = UInt16(collected[range][collected.index(after: colon)...]) {
                    return port
                }
            }
        }
        throw XCTSkip("relay did not start: \(collected)")
    }

    private func startServer(_ name: String, extraArgs: [String] = []) throws -> FugueServerClient {
        guard let bin = TestServerBinary.firstBuilt()?.path else {
            throw XCTSkip("fugue-server binary not built yet")
        }
        // Short paths: Unix socket paths are limited to 104 bytes.
        let root = ProcessInfo.processInfo.environment["FUGUE_E2E_STATE_ROOT"] ?? "/tmp"
        let dir = URL(fileURLWithPath: root).appendingPathComponent("fg-rh-\(name)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stateDirs.append(dir)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir.path, "--socket", dir.appendingPathComponent("server.sock").path,
                          "--control-socket", dir.appendingPathComponent("control.sock").path,
                          "--http-bind", "127.0.0.1:0"] + extraArgs
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        processes.append(proc)
        let client = FugueServerClient(stateDirectory: dir)
        guard pollUntil(timeout: 8, pollInterval: 0.05, { client.tryConnect() }) else {
            throw XCTSkip("fugue-server did not start")
        }
        addTeardownBlock { client.disconnect() }
        return client
    }

    /// Waits for `condition`, letting the main run loop (the manager's completions) and the main
    /// actor's tasks (the store) run.
    private func eventually(_ what: String, timeout: TimeInterval = 10, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out: " + what); return }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testAMachineOnTheRelayIsListedAddedRenamedAndRemovedThroughTheSharedSettings() async throws {
        let relayToken = "relay-e2e-\(UUID().uuidString.prefix(8))"
        let relayPort = try startRelay(token: relayToken)
        let relayURL = "http://127.0.0.1:\(relayPort)"

        // The other machine: a headless server configured on its command line.
        let remote = try startServer("remote", extraArgs: [
            "--relay", relayURL, "--relay-auth-token", relayToken, "--node-name", "e2e-devbox",
        ])
        waitUntil("remote server registered with the relay", timeout: 15) {
            (try? remote.serverGetConfig())?.relay?.state == "connected"
        }
        let remoteConfig = try remote.serverGetConfig()
        XCTAssertTrue(Set(remoteConfig.overridden ?? []).isSuperset(of: ["relay_url", "relay_auth_token", "node_name"]))
        let remoteToken = try XCTUnwrap(remoteConfig.effective?.auth_token)
        let remoteTunnel = try XCTUnwrap(remoteConfig.relay?.tunnel_id)

        // This Mac: configured through the shared settings' store, as Remote Hosts does.
        let local = try startServer("local")
        let store = ServerSettingsStore(localServer: LocalFugueServer(stateDirectory: try XCTUnwrap(stateDirs.last).path),
                                        options: .init(pollInterval: 60))
        defer { store.stop() }
        await store.start()
        XCTAssertEqual(store.connection, .connected)
        XCTAssertNil(store.activeRelayBaseURL)
        let patch = try RelayPatch.make(enabled: true, url: relayURL, token: relayToken, nodeName: "e2e-this-mac", overridden: { _ in false }).get()
        let applied = await store.setServerConfig(patch, area: .relay)
        XCTAssertTrue(applied, store.errors[.relay] ?? "")
        await eventually("this Mac registered with the relay", timeout: 15) {
            await store.reload(.server)
            return store.config?.relay?.state == "connected"
        }
        XCTAssertEqual(store.config?.config.node_name, "e2e-this-mac")
        XCTAssertNotNil(store.config?.mobile_pairing?.url, "a connected relay gives this Mac a pairing link")
        XCTAssertEqual(store.activeRelayBaseURL, relayURL)

        // Both are on the relay; Remote Hosts lists only the other one.
        let all = try await ServerSettingsStore.fetchRelayNodesOverHTTP(base: relayURL, token: relayToken)
        XCTAssertEqual(Set(all.map(\.name)), ["e2e-devbox", "e2e-this-mac"])
        XCTAssertTrue(all.allSatisfy { $0.capabilities?.contains("server") == true && $0.authRequired })
        do {
            _ = try await ServerSettingsStore.fetchRelayNodesOverHTTP(base: relayURL, token: "wrong")
            XCTFail("the relay lists its machines only with its token")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("refused the access token"), error.localizedDescription)
        }
        store.refreshRelayNodes()
        await eventually("the store lists the relay's machines", timeout: 5) { store.relayNodes.count == 2 && !store.loadingRelayNodes }
        XCTAssertEqual(store.relayServers.map(\.name), ["e2e-devbox"])
        let devbox = try XCTUnwrap(store.relayServers.first)
        XCTAssertEqual(devbox.tunnelId, remoteTunnel)

        // The dialog's Add, as the Terminal hosts it: through the app's host manager, which
        // keeps its hosts in this Mac's server.
        let suite = TestDefaults.name("fugue-rh-e2e-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let manager = RemoteHostManager(defaults: defaults)
        var attached: Bool?
        manager.attachRegistry(local) { attached = $0 }
        await eventually("the manager took this Mac's server as its registry") { attached != nil }
        let hosting = TerminalServerSettingsHosting.hosting(feishu: nil, hosts: manager)
        let save = try XCTUnwrap(hosting.saveHost)
        let remove = try XCTUnwrap(hosting.removeHost)
        let address = devbox.relayConnectURL(relayBaseURL: relayURL)

        // Refused without the token, and nothing is saved.
        let refused = await save(ServerSettingsHostSubmission(hostID: nil, name: devbox.name, address: address, token: ""))
        XCTAssertNotNil(refused, "the relayed server refuses a connection without its token")
        XCTAssertTrue(manager.hosts.isEmpty)
        await store.reload(.remoteHosts)
        XCTAssertTrue(store.remoteHosts.isEmpty, "a host that did not answer is not saved")

        // With it: connected first, then saved in the server, where the page finds it.
        let failure = await save(ServerSettingsHostSubmission(hostID: nil, name: devbox.name, address: address, token: remoteToken))
        XCTAssertNil(failure)
        let record = try XCTUnwrap(manager.hosts.first)
        XCTAssertTrue(manager.state(for: record.id).isConnected)
        await eventually("the page lists the host the manager saved") { store.remoteHosts.map(\.id) == [record.id.uuidString] }
        XCTAssertEqual(store.remoteHosts.first?.name, "e2e-devbox")
        XCTAssertEqual(devbox.savedHost(relayBaseURL: relayURL, among: store.remoteHosts)?.id, record.id.uuidString, "the machine's row knows it is added")

        // Edited in the dialog: renamed in the manager and in the server.
        let renameFailure = await save(ServerSettingsHostSubmission(hostID: record.id.uuidString, name: "renamed-devbox", address: address, token: remoteToken))
        XCTAssertNil(renameFailure)
        XCTAssertEqual(manager.host(withID: record.id)?.displayName, "renamed-devbox")
        await eventually("the page shows the new name") { store.remoteHosts.first?.name == "renamed-devbox" }
        XCTAssertTrue(manager.state(for: record.id).isConnected, "a rename keeps the connection")

        // Removed from its row: disconnected and gone from the manager and the server.
        await remove(try XCTUnwrap(store.remoteHosts.first))
        XCTAssertNil(manager.host(withID: record.id))
        XCTAssertFalse(manager.state(for: record.id).isConnected)
        await eventually("the page lists no host") { store.remoteHosts.isEmpty }
        let remaining = try local.remoteHostsList().hosts
        XCTAssertTrue(remaining.isEmpty, "the server kept \(remaining)")
        manager.detachRegistry()
    }
}
