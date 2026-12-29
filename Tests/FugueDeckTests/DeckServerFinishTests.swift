import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Deck depends on nothing but fugue-servers: its remote hosts are the list this Mac's server
/// keeps (`remote_hosts.v1`), it connects to every host's server itself, and it starts agents
/// with `agent.launch` (`agent_launch.v1`). Real scratch servers from `server/target/debug`, no
/// Terminal app socket anywhere.
@MainActor
final class DeckServerFinishTests: XCTestCase {
    private let local = DeckHostConfig.localMac.id

    // MARK: Scratch servers

    final class Scratch {
        let process: Process
        let dir: String
        let port: Int
        var socket: String { dir + "/server.sock" }
        init(process: Process, dir: String, port: Int) {
            self.process = process
            self.dir = dir
            self.port = port
        }
        func stop() {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    /// A fugue-server with its own state directory (never the user's `remotes.json`), listening on
    /// a socket in it and on `127.0.0.1:<port>` with token `tok`. `environment` replaces HOME/PATH.
    private func startServer(environment: [String: String] = [:]) async throws -> Scratch {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        // A port another process holds makes the server exit: try again on another one.
        for _ in 0..<3 {
            if let scratch = try await launchServer(bin: bin, environment: environment) { return scratch }
        }
        XCTFail("no scratch fugue-server came up")
        throw XCTSkip("no server")
    }

    private func launchServer(bin: String, environment: [String: String]) async throws -> Scratch? {
        let dir = "/tmp/fg-dfin-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let port = 40_000 + Int.random(in: 0..<20_000)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "tok", "--relay", "none"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "FUGUE_REMOTES_FILE")
        env.removeValue(forKey: "FUGUE_SERVER_SOCKET")
        env.removeValue(forKey: "FUGUE_CODEX_APP_SERVER")
        env.removeValue(forKey: "FUGUE_CODEX_HOSTED_APP_SERVER")
        env["SHELL"] = "/bin/sh"
        for (key, value) in environment { env[key] = value }
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let scratch = Scratch(process: proc, dir: dir, port: port)
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: scratch.socket) {
            if !proc.isRunning || Date() > deadline {
                scratch.stop()
                return nil
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return scratch
    }

    private func socketClient(_ server: Scratch) async throws -> DeckServerClient {
        let client = DeckServerClient(host: .localMac, localSocketPath: server.socket)
        for _ in 0..<50 {
            do { try await client.connect(); return client } catch { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        throw XCTSkip("the server did not come up")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func legacyDefaults(_ hosts: [DeckHostConfig]) throws -> (UserDefaults, String) {
        let suite = TestDefaults.name("fugue-deck-legacy-hosts-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set(try JSONEncoder().encode(hosts), forKey: DeckStore.legacySavedHostsKey)
        return (defaults, suite)
    }

    private func remoteHosts(_ store: DeckStore) -> [DeckHostRuntime] {
        store.hosts.filter { !$0.config.isLocal }
    }

    // MARK: C2: the remote host list

    /// Deck's own saved hosts go to this Mac's server once (with their peer setting), Deck then
    /// shows the server's list, follows other clients' changes and edits it there; its old
    /// defaults are never written again, and remotes.json is not Deck's to write any more.
    func testDecksHostsMoveToTheServersListAndAreEditedThere() async throws {
        let mac = try await startServer()
        defer { mac.stop() }
        let devbox = try await startServer()
        defer { devbox.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let saved = [
            DeckHostConfig(id: "remote-http://127.0.0.1:\(devbox.port)", name: "Devbox", isLocal: false,
                           url: "http://127.0.0.1:\(devbox.port)", token: "tok", allowPeerControl: true),
            DeckHostConfig(id: "remote-http://127.0.0.1:1", name: "Gone Box", isLocal: false, url: "http://127.0.0.1:1", token: ""),
        ]
        let (defaults, suite) = try legacyDefaults(saved)
        defer { defaults.removePersistentDomain(forName: suite) }
        let before = defaults.data(forKey: DeckStore.legacySavedHostsKey)

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        store.legacyHostsDefaults = defaults
        store.pinnedThreadKeys = ["remote-http://127.0.0.1:\(devbox.port)::session:x::window:y"]
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)

        XCTAssertTrue(store.remoteHostsFromRegistry)
        XCTAssertTrue(store.remoteHostsEditable)
        let listed = try await raw.listRemoteHosts()
        XCTAssertEqual(listed.map(\.name), ["Devbox", "Gone Box"])
        XCTAssertEqual(listed.map(\.allow_peer_control), [true, false], "the peer setting went with the host")
        XCTAssertEqual(listed.first?.token, "tok", "tokens on the local socket")
        XCTAssertEqual(remoteHosts(store).map(\.config.name), ["Devbox", "Gone Box"])
        XCTAssertEqual(remoteHosts(store).map(\.id), listed.map(\.id), "Deck uses the server's ids")
        XCTAssertNotNil(UUID(uuidString: listed[0].id))
        XCTAssertTrue(store.pinnedThreadKeys.contains("\(listed[0].id)::session:x::window:y"), "pins follow the host")
        try await waitUntil("Devbox connected directly") { self.remoteHosts(store).first?.isConnected == true }

        // Handed over once: a second connection does not import again.
        await store.connectHost(id: local)
        let again = try await raw.listRemoteHosts()
        XCTAssertEqual(again.count, 2)

        // Another client (the Terminal app, the CLI) changes the list: Deck follows the event.
        _ = try await raw.removeRemoteHost(id: listed[1].id)
        try await waitUntil("the removed host leaves") { self.remoteHosts(store).count == 1 }
        let added = try await raw.addRemoteHost(name: "Lab", address: "http://127.0.0.1:2", token: nil)
        try await waitUntil("the added host shows") { self.remoteHosts(store).contains { $0.id == added.id } }

        // Deck's own edits go to the server.
        let failure = await store.addRemoteHost(name: "Build", rawURL: "http://127.0.0.1:3?token=abc", token: "")
        XCTAssertNotNil(failure, "nothing listens there: saved, not connected")
        var server = try await raw.listRemoteHosts()
        let build = try XCTUnwrap(server.first { $0.name == "Build" })
        XCTAssertEqual(build.address, "http://127.0.0.1:3")
        XCTAssertEqual(build.token, "abc", "the pairing link's token")
        let updateFailure = await store.updateRemoteHost(id: build.id, name: "Build 2", rawURL: "http://127.0.0.1:4", token: "xyz")
        XCTAssertNil(updateFailure)
        server = try await raw.listRemoteHosts()
        XCTAssertEqual(server.first { $0.id == build.id }?.name, "Build 2")
        XCTAssertEqual(server.first { $0.id == build.id }?.address, "http://127.0.0.1:4")
        XCTAssertEqual(remoteHosts(store).first { $0.id == build.id }?.config.url, "http://127.0.0.1:4")
        store.setPeerControl(hostID: added.id, allowed: true)
        try await waitUntil("the peer setting saved") {
            try await raw.listRemoteHosts().first { $0.id == added.id }?.allow_peer_control == true
        }
        store.removeRemoteHost(id: build.id)
        try await waitUntil("removed on the server") { try await !raw.listRemoteHosts().contains { $0.id == build.id } }
        try await waitUntil("and in Deck") { !self.remoteHosts(store).contains { $0.id == build.id } }

        XCTAssertEqual(defaults.data(forKey: DeckStore.legacySavedHostsKey), before, "Deck's old list is never written")
    }

    /// An older server without `remote_hosts.v1` (the mock): Deck shows its own old list, read
    /// only, and its host menus cannot edit it.
    func testAnOlderServerLeavesDecksOldListReadOnly() async throws {
        let mock = try MockLocalControlServer()
        defer { mock.stop() }
        let (defaults, suite) = try legacyDefaults([
            DeckHostConfig(id: "remote-http://127.0.0.1:1", name: "Old Box", isLocal: false, url: "http://127.0.0.1:1", token: ""),
        ])
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DeckStore(autoStart: false, localControlDirectory: mock.dir)
        store.legacyHostsDefaults = defaults
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)

        XCTAssertFalse(store.remoteHostsFromRegistry)
        XCTAssertFalse(store.remoteHostsEditable)
        XCTAssertEqual(remoteHosts(store).map(\.config.name), ["Old Box"])
        let failure = await store.addRemoteHost(name: "New", rawURL: "http://127.0.0.1:2", token: "")
        XCTAssertNotNil(failure)
        XCTAssertEqual(remoteHosts(store).count, 1)
        XCTAssertFalse(mock.serverCalls().contains { $0.method.hasPrefix("remote_hosts.") }, "never asked an old server")
    }

    // MARK: Every host directly

    /// Two hosts on this Mac's server's list, both reached by Deck itself: one over WebSocket with
    /// a token (as Deck's own hosts were), one the Terminal app saved, here a socket path standing
    /// in for an SSH host's forwarded socket. Their sessions are listed under each host, typing
    /// and screens go to that host's server, and no Terminal app socket exists anywhere.
    func testDeckConnectsToEveryHostItself() async throws {
        let mac = try await startServer()
        defer { mac.stop() }
        let web = try await startServer()
        defer { web.stop() }
        let terminalHost = try await startServer()
        defer { terminalHost.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        // A session on each remote host.
        let webRaw = try await socketClient(web)
        defer { webRaw.disconnect() }
        let hostRaw = try await socketClient(terminalHost)
        defer { hostRaw.disconnect() }
        let webSession = try await webRaw.createSession(label: "web-work", cwd: web.dir, command: ["/bin/cat"])
        let hostSession = try await hostRaw.createSession(label: "terminal-work", cwd: terminalHost.dir, command: ["/bin/cat"])

        // The Terminal app's hosts reach the list through its own import; the WebSocket one as Deck adds it.
        _ = try await raw.rpcRaw(method: "remote_hosts.import", params: [
            "source": "terminal", "prefer_ids": true,
            "hosts": [["id": UUID().uuidString, "label": "Terminal Box", "address": terminalHost.socket]],
        ])
        _ = try await raw.addRemoteHost(name: "Web Box", address: "http://127.0.0.1:\(web.port)", token: "tok")

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        XCTAssertEqual(remoteHosts(store).map(\.config.name), ["Terminal Box", "Web Box"])
        XCTAssertEqual(remoteHosts(store).map(\.config.kind), ["unixSocket", "http"])

        for (name, sessionID) in [("Terminal Box", hostSession.sessionID), ("Web Box", webSession.sessionID)] {
            try await waitUntil("\(name) lists its session") {
                guard let host = store.hosts.first(where: { $0.config.name == name }) else { return false }
                if host.isConnected { await store.refreshHostState(id: host.id) }
                return host.isConnected && host.allSessions.contains { $0.session_id == sessionID }
            }
        }
        // This Mac lists neither host's sessions.
        let macSessions = store.hosts.first { $0.id == local }?.allSessions.map(\.session_id) ?? []
        XCTAssertFalse(macSessions.contains(hostSession.sessionID))
        XCTAssertFalse(macSessions.contains(webSession.sessionID))

        // Typing into the Terminal-saved host's terminal reaches that host's server.
        let hostID = try XCTUnwrap(store.hosts.first { $0.config.name == "Terminal Box" }?.id)
        let block = try XCTUnwrap(store.hosts.first { $0.id == hostID }?.allSessions
            .first { $0.session_id == hostSession.sessionID }?.windows.first?.blocks.first?.block_id)
        XCTAssertEqual(store.terminalTransport(block: block), .fugueServer(hostID: hostID))
        let route = try XCTUnwrap(store.terminalRoute(block: block))
        try await store.writeTerminal(route, blockID: block, text: "reached-the-host\r")
        try await waitUntil("echoed on the host") {
            try await hostRaw.captureBlockPlain(blockID: block).contains("reached-the-host")
        }

        // With FUGUE_DECK_RENDER_DIR: the sidebar as drawn, every host under its own header.
        if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] {
            _ = try await raw.addRemoteHost(name: "Offline Box", address: "http://127.0.0.1:1", token: nil)
            try await waitUntil("the offline host listed") { self.remoteHosts(store).count == 3 }
            try await Task.sleep(nanoseconds: 500_000_000)
            try renderSidebar(store, to: dir, name: "deck-hosts-sidebar")
        }

        // No Terminal app anywhere Deck looks: no app registration beside any server.
        for dir in [mac.dir, web.dir, terminalHost.dir] {
            let manifests = try FileManager.default.contentsOfDirectory(atPath: dir).filter { Int32($0.replacingOccurrences(of: ".json", with: "")) != nil }
            XCTAssertTrue(manifests.isEmpty, "\(dir): \(manifests)")
        }
    }

    private func renderSidebar(_ store: DeckStore, to dir: String, name: String) throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 300, height: 420)
            let hosting = NSHostingView(rootView: DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    /// `ssh://` addresses as this Mac's server keeps them, and the `ssh` command lines Deck runs.
    func testSSHHostsAreReachedThroughATunnelToTheirSocket() throws {
        let plain = try XCTUnwrap(DeckSSHTunnel.Target(address: "ssh://me@10.0.0.1"))
        XCTAssertEqual(plain.destination, "me@10.0.0.1")
        XCTAssertNil(plain.port)
        let port = try XCTUnwrap(DeckSSHTunnel.Target(address: "ssh://me@10.0.0.1:2222"))
        XCTAssertEqual(port.destination, "me@10.0.0.1")
        XCTAssertEqual(port.port, 2222)
        XCTAssertNil(DeckSSHTunnel.Target(address: "ssh://-oProxyCommand=x"), "never an ssh option")
        XCTAssertNil(DeckSSHTunnel.Target(address: "ssh://"))

        let tunnel = DeckSSHTunnel.tunnelArguments(port, localSocket: "/tmp/l.sock", remoteSocket: "/run/fugue/server.sock")
        XCTAssertEqual(Array(tunnel.suffix(4)), ["-L", "/tmp/l.sock:/run/fugue/server.sock", "--", "me@10.0.0.1"])
        XCTAssertTrue(tunnel.contains("BatchMode=yes"))
        XCTAssertEqual(tunnel[tunnel.firstIndex(of: "-p")! + 1], "2222")
        let probe = DeckSSHTunnel.probeArguments(plain)
        XCTAssertEqual(Array(probe.suffix(4).prefix(3)), ["me@10.0.0.1", "sh", "-c"])
        // The probe usually becomes the ControlMaster: it must notice a dead connection itself.
        XCTAssertTrue(probe.contains("ServerAliveInterval=15") && probe.contains("ServerAliveCountMax=3"), "\(probe)")
        XCTAssertTrue(probe.last!.hasPrefix("'") && probe.last!.hasSuffix("'"), "the script is one word for the remote shell")
        XCTAssertEqual(DeckSSHTunnel.remoteSocket(fromProbeOutput: "motd\nFUGUE_REMOTE_SOCK=/home/me/.local/state/fugue/server.sock\n"),
                       "/home/me/.local/state/fugue/server.sock")
        XCTAssertNil(DeckSSHTunnel.remoteSocket(fromProbeOutput: "nothing"))

        let ssh = DeckRegistryHost(id: "A", name: "Dev", address: "ssh://me@dev", kind: "ssh", token: nil, allow_peer_control: false).config
        XCTAssertEqual(ssh.kind, "ssh")
        XCTAssertEqual(ssh.url, "ssh://me@dev")
        XCTAssertFalse(ssh.isLocal)
    }

    // MARK: C3: agent launches

    /// A temp home whose `~/.local/bin` has stub `claude` and `codex` printing their arguments,
    /// and with `cursor` stub `cursor-agent` (listing two models) too.
    private func stubHome(cursor: Bool = false, cursorBody: String? = nil, claudeBody: String? = nil,
                          extraStubs: [String: String] = [:]) throws -> (home: String, path: String) {
        let home = "/tmp/fg-dfh-\(UUID().uuidString.prefix(6))"
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        var stubs = [
            "claude": #"printf 'FAKE-CLAUDE'; for a in "$@"; do printf '[%s]' "$a"; done; echo"#,
            "codex": #"if [ "$1" = debug ]; then echo '{"models":[{"slug":"stub-gpt","display_name":"Stub GPT","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]}]}'; else printf 'FAKE-CODEX'; for a in "$@"; do printf '[%s]' "$a"; done; echo; fi"#,
        ]
        if cursor {
            stubs["cursor-agent"] = #"if [ "$1" = models ]; then printf 'auto - Auto  (default)\nstub-composer - Stub Composer\n'; else printf 'FAKE-CURSOR'; for a in "$@"; do printf '[%s]' "$a"; done; echo; fi"#
        }
        if let cursorBody { stubs["cursor-agent"] = cursorBody }
        if let claudeBody { stubs["claude"] = claudeBody }
        for (name, body) in extraStubs { stubs[name] = body }
        for (name, body) in stubs {
            let path = bin + "/" + name
            try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        return (home, "\(bin):/usr/bin:/bin")
    }

    /// For the same picks, the server's `agent.launch` line is Deck's own command line (the
    /// fallback for servers without the feature): skip_update_check for Codex and TRAE, no effort
    /// for TRAE, Claude's picked mode, bypass for the others, Antigravity's
    /// orchestrator settings.
    func testTheServersLaunchLineIsDecksOwnCommandLine() async throws {
        // Only the hosted line has transport arguments: TRAE's by default (Codex runs directly in
        // the terminal unless `codex_hosted_app_server` is on). Check their form and
        // multiplicity rather than filtering away duplicate --remote pairs.
        func clientArguments(_ reply: [String: Any], agent: DeckAgentPreset) throws -> [String] {
            var argv = try XCTUnwrap(reply["argv"] as? [String])
            if agent == .trae {
                XCTAssertNotNil(reply["app_server"], "TRAE should remain hosted by default")
                XCTAssertEqual(argv.filter { $0 == "--remote" }.count, 1)
                XCTAssertEqual(argv.filter { $0 == "--remote-auth-token-env" }.count, 1)
                guard argv.count >= 5 else { return argv }
                XCTAssertEqual(argv[1], "--remote")
                let endpoint = try XCTUnwrap(URL(string: argv[2]))
                XCTAssertEqual(endpoint.scheme, "ws")
                XCTAssertEqual(endpoint.host, "127.0.0.1")
                XCTAssertGreaterThan(endpoint.port ?? 0, 0)
                XCTAssertEqual(Array(argv[3...4]), ["--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN"])
                argv.removeSubrange(1...4)
            } else {
                XCTAssertNil(reply["app_server"], "\(agent) should not attach to hosted app-server")
                XCTAssertFalse(argv.contains("--remote"), "\(argv)")
                XCTAssertFalse(argv.contains("--remote-auth-token-env"), "\(argv)")
            }
            return argv.map { $0 == "-m" && agent == .codex ? "--model" : $0 }
        }
        let mac = try await startServer()
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let orchestrator = DeckAntigravityOrchestratorConfig()
        let cases: [(DeckAgentPreset, String?, String?)] = [
            (.claude, nil, nil), (.claude, "default", "high"), (.claude, "claude-opus-5-5[1m]", "max"),
            (.codex, nil, nil), (.codex, "gpt-5.2-codex", "high"), (.codex, "gpt-5.2-codex", "turbo"),
            (.trae, nil, nil), (.trae, "doubao-seed", "high"),
            (.agy, nil, nil), (.agy, "gemini-3-pro", "high"), (.agy, "gemini-3-pro-high", "low"),
            (.agy, "orchestrator", nil),
            (.cursor, nil, nil), (.cursor, "gpt-5.3-codex-high", "high"),
        ]
        var checked = 0
        for mode in [DeckClaudePermissionMode.plan, .bypassPermissions, .acceptEdits] {
            for (agent, model, effort) in cases where agent == .claude || mode == .plan {
                let launch = DeckAgentLaunch.make(
                    agent: agent, modelID: model, effort: effort,
                    antigravityOrchestrator: DeckModelCatalog.isAntigravityOrchestratorModel(model) ? orchestrator : nil,
                    claudeMode: mode
                )
                var params = launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
                params["dry_run"] = true
                let data = try await raw.rpcRaw(method: "agent.launch", params: params)
                let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let argv = try clientArguments(reply, agent: agent)
                XCTAssertEqual(argv, launch.command, "\(agent) \(model ?? "-") \(effort ?? "-") \(mode)")
                XCTAssertEqual(reply["ignored"] as? [String] ?? [], [], "\(agent) \(model ?? "-")")
                checked += 1
            }
        }
        XCTAssertEqual(checked, cases.count + 2 * cases.filter { $0.0 == .claude }.count)

        // Codex's speed: `speed` (with `fast_mode` for Fast, for an older server) gives the same
        // `-c service_tier="…"` Deck puts on its own line; the standard speed adds nothing.
        for tier in ["priority", "flex", "default"] {
            let launch = DeckAgentLaunch.make(agent: .codex, modelID: "gpt-5.2-codex", effort: "high",
                                              claudeMode: .plan, serviceTier: tier)
            var params = launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
            params["dry_run"] = true
            let data = try await raw.rpcRaw(method: "agent.launch", params: params)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let argv = try clientArguments(reply, agent: .codex)
            XCTAssertEqual(argv, launch.command, tier)
            XCTAssertEqual(argv.contains("service_tier=\"\(tier)\""), tier != "default", tier)
            XCTAssertEqual(reply["ignored"] as? [String] ?? [], [], tier)
        }

        // Cursor's first prompt on its command line: after `--`, a lone word with a space.
        let features = try await raw.rpcRaw(method: "server.version", params: [:])
        let version = try XCTUnwrap(JSONSerialization.jsonObject(with: features) as? [String: Any])
        XCTAssertTrue((version["features"] as? [String] ?? []).contains(DeckServerFeatureName.agentLaunchCursorPrompt))
        for prompt in ["test msg", "status", "-x 'q' \"r\"\n@src/a.swift 你好"] {
            let launch = DeckAgentLaunch.make(agent: .cursor, modelID: "gpt-5.3-codex-high", effort: nil, claudeMode: .plan)
                .withFirstPrompt(prompt)
            var params = launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
            params["dry_run"] = true
            params["prompt_delivery"] = "inline"
            let data = try await raw.rpcRaw(method: "agent.launch", params: params)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(reply["argv"] as? [String] ?? [], launch.command, prompt)
            XCTAssertEqual(Array(launch.command.suffix(2)), ["--", prompt == "status" ? "status " : prompt])
        }
        // Claude Code's the same way: after `--`, a lone word with a space.
        XCTAssertTrue((version["features"] as? [String] ?? []).contains(DeckServerFeatureName.agentLaunchClaudePrompt))
        for prompt in ["test msg", "update", "-p 'q' \"r\"\n@/Users/me/ink/ 看看"] {
            let launch = DeckAgentLaunch.make(agent: .claude, modelID: "claude-opus-5-5", effort: "high", claudeMode: .plan)
                .withFirstPrompt(prompt)
            var params = launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
            params["dry_run"] = true
            params["prompt_delivery"] = "inline"
            let data = try await raw.rpcRaw(method: "agent.launch", params: params)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(reply["argv"] as? [String] ?? [], launch.command, prompt)
            XCTAssertEqual(Array(launch.command.suffix(2)), ["--", prompt == "update" ? "update " : prompt])
        }
        // And every other agent: the server's argv is Deck's own line, prompt words included.
        for agent in [DeckAgentPreset.codex, .trae, .agy] {
            XCTAssertTrue((version["features"] as? [String] ?? []).contains(try XCTUnwrap(DeckAgentLaunch.commandLinePromptFeature(for: agent))))
            for prompt in ["test msg", "exec", "update", "-p 'q' \"r\"\n@/Users/me/ink/ 看看", "@/tmp/a 看看"] {
                let launch = DeckAgentLaunch.make(agent: agent, modelID: agent == .codex ? "gpt-5.2-codex" : nil, effort: nil, claudeMode: .plan)
                    .withFirstPrompt(prompt)
                var params = launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
                params["dry_run"] = true
                params["prompt_delivery"] = "inline"
                let data = try await raw.rpcRaw(method: "agent.launch", params: params)
                let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let argv = try clientArguments(reply, agent: agent)
                XCTAssertEqual(argv, launch.command, "\(agent) \(prompt)")
            }
        }
    }

    /// New Tab on this Mac with the feature: Deck asks `agent.launch` (on the server hosting the
    /// tab) for the agent the picker shows; the server types the line at the new shell's prompt.
    /// The pickers list the server's `agent.catalog`: only installed agents, the server's models.
    func testNewTabsStartTheirAgentWithAgentLaunchAndPickersReadTheCatalog() async throws {
        let stub = try stubHome()
        defer { try? FileManager.default.removeItem(atPath: stub.home) }
        let mac = try await startServer(environment: ["HOME": stub.home, "PATH": stub.path])
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        XCTAssertTrue(store.directServerFeatures[local]?.contains(DeckServerFeatureName.agentLaunch) == true)

        // The catalog: what the server's machine has, and its models.
        await store.refreshAgentCatalog(hostID: local, refresh: false)
        let catalog = try XCTUnwrap(store.agentCatalogByHost[local])
        XCTAssertEqual(catalog.installedAgents, [.claude, .codex])
        XCTAssertEqual(store.listedAgents, [.claude, .codex], "only what the server's machine has")
        XCTAssertTrue(store.catalogModels(for: .codex, isLocal: true).contains { $0.model == "stub-gpt" && $0.displayName == "Stub GPT" })
        let codexModel = try XCTUnwrap(store.catalogModels(for: .codex, isLocal: true).first { $0.model == "stub-gpt" })
        XCTAssertEqual(codexModel.supportedEfforts.map(\.effort), ["low", "high"])
        let claudeModels = store.catalogModels(for: .claude, isLocal: true)
        XCTAssertEqual(claudeModels.first?.model, "", "Claude's default first, as Deck's own list")
        XCTAssertTrue(claudeModels.first?.displayName.hasPrefix("Default (") == true)
        XCTAssertEqual(store.claudeLaunchPermissionModes, DeckClaudePermissionMode.allCases)

        // Codex in a new tab, with the model and effort picked.
        let launch = DeckAgentLaunch.make(agent: .codex, modelID: "stub-gpt", effort: "high", claudeMode: .plan)
        let tab = await store.createThread(hostID: local, agent: .codex, sessionLabel: "", cwd: mac.dir, launch: launch)
        let launched = try XCTUnwrap(tab, "a tab was opened")
        XCTAssertTrue(mac.process.isRunning)
        let listed = try await raw.fetchState()
        let block = try XCTUnwrap(listed.sessions.flatMap(\.windows).first { $0.window_id == launched.windowID }?.blocks.first?.block_id)
        try await waitUntil("the stub codex ran with Deck's options", timeout: 20) {
            // The terminal is 80 columns: the line wraps.
            let screen = try await raw.captureBlockPlain(blockID: block).replacingOccurrences(of: "\n", with: "")
            // Default Codex launch runs directly in the interactive shell (no `--remote` /
            // hosted app-server flags), passing Deck's options as before.
            return !screen.contains("[--remote]")
                && !screen.contains("FUGUE_APP_SERVER_TOKEN")
                && screen.contains("FAKE-CODEX[-c][check_for_update_on_startup=false][-m][stub-gpt][-c][model_reasoning_effort=\"high\"][--dangerously-bypass-approvals-and-sandbox]")
        }

        // Opting Codex back into hosted mode via server.set_config re-enables `--remote`.
        _ = try await raw.rpcRaw(method: "server.set_config", params: ["codex_hosted_app_server": true])
        let hostedTab = await store.createThread(hostID: local, agent: .codex, sessionLabel: "", cwd: mac.dir, launch: launch)
        let hostedLaunched = try XCTUnwrap(hostedTab, "a hosted codex tab was opened")
        let hostedState = try await raw.fetchState()
        let hostedBlock = try XCTUnwrap(hostedState.sessions.flatMap(\.windows).first { $0.window_id == hostedLaunched.windowID }?.blocks.first?.block_id)
        try await waitUntil("the stub codex attached to the hosted app-server when opted in", timeout: 20) {
            let screen = try await raw.captureBlockPlain(blockID: hostedBlock).replacingOccurrences(of: "\n", with: "")
            return screen.contains("FAKE-CODEX[--remote][ws://127.0.0.1:")
                && screen.contains("[--remote-auth-token-env][FUGUE_APP_SERVER_TOKEN][-C]")
                && screen.contains("[-c][check_for_update_on_startup=false][-m][stub-gpt][-c][model_reasoning_effort=\"high\"][--dangerously-bypass-approvals-and-sandbox]")
        }
        _ = try await raw.rpcRaw(method: "server.set_config", params: ["codex_hosted_app_server": false])

        // Claude Code in plan mode, in a session of its own (the Deck session already exists).
        let claudeLaunch = DeckAgentLaunch.make(agent: .claude, modelID: "default", effort: "high", claudeMode: .plan)
        let claudeOpened = await store.createThread(hostID: local, agent: .claude, sessionLabel: "plan it", cwd: mac.dir, launch: claudeLaunch)
        let claudeTab = try XCTUnwrap(claudeOpened)
        let state = try await raw.fetchState()
        let claudeWindow = try XCTUnwrap(state.sessions.flatMap(\.windows).first { $0.window_id == claudeTab.windowID })
        XCTAssertEqual(claudeWindow.label, "plan it")
        let claudeBlock = try XCTUnwrap(claudeWindow.blocks.first?.block_id)
        try await waitUntil("the stub claude ran in plan mode", timeout: 20) {
            try await raw.captureBlockPlain(blockID: claudeBlock).replacingOccurrences(of: "\n", with: "")
                .contains("FAKE-CLAUDE[--effort][high][--allow-dangerously-skip-permissions][--permission-mode][plan]")
        }
    }

    /// Cursor from the server's `agent.catalog`, with the models its CLI lists: an idle agent on a
    /// new conversation's page is replaced by it in the same tab (wiki item 13), then by Codex,
    /// each started through `agent.launch` with Deck's options.
    func testCursorAndCodexFromTheCatalogReplaceAnIdleAgentInItsTab() async throws {
        let stub = try stubHome(cursor: true)
        defer { try? FileManager.default.removeItem(atPath: stub.home) }
        let mac = try await startServer(environment: ["HOME": stub.home, "PATH": stub.path])
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        await store.refreshAgentCatalog(hostID: local, refresh: false)
        XCTAssertEqual(store.listedAgents, [.claude, .codex, .cursor])
        XCTAssertEqual(store.catalogModels(for: .cursor, isLocal: true).map(\.model), ["auto", "stub-composer"])

        // An idle Claude Code, as its hook reports it, on the page of a new conversation.
        let script = "$| = 1; print \"\\e]7501;state=idle:app=claude-code\\a\"; sleep 600;"
        let created = try await raw.rpcRaw(method: "session.create", params: ["cwd": mac.dir, "command": DeckTestFugueServer.rawInput(["/usr/bin/perl", "-e", script])])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let sid = try XCTUnwrap(session["session_id"] as? String)
        let window = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first)
        let wid = try XCTUnwrap(window["window_id"] as? String)
        let claudeBlock = try XCTUnwrap((window["blocks"] as? [[String: Any]])?.first?["block_id"] as? String)
        try await waitUntil("Claude listed", timeout: 15) {
            await store.refreshHostState(id: self.local)
            return store.hosts.first { $0.id == self.local }?.allSessions.flatMap(\.windows).flatMap(\.blocks)
                .first { $0.block_id == claudeBlock }?.detectedAgentName != nil
        }
        store.selectThread(hostID: local, sessionID: sid, windowID: wid)
        let key = try XCTUnwrap(store.activeThreadKey)
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.currentThreadAgentPreset, .claude)
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)

        func onlyBlock() async throws -> String? {
            let windows = try await raw.fetchState().sessions.first { $0.session_id == sid }?.windows ?? []
            XCTAssertEqual(windows.map(\.window_id), [wid], "the same tab, no other")
            let blocks = windows.first?.blocks ?? []
            return blocks.count == 1 ? blocks.first?.block_id : nil
        }

        // Claude -> Cursor: its default model and its bypass flag.
        store.switchComposerAgent(to: .cursor)
        XCTAssertEqual(store.currentThreadAgentPreset, .cursor)
        try await waitUntil("restarted as Cursor", timeout: 15) { store.agentRestartingInTab.isEmpty }
        let afterCursor = try await onlyBlock()
        let cursorBlock = try XCTUnwrap(afterCursor)
        XCTAssertNotEqual(cursorBlock, claudeBlock)
        try await waitUntil("the stub cursor-agent ran", timeout: 20) {
            try await raw.captureBlockPlain(blockID: cursorBlock).replacingOccurrences(of: "\n", with: "")
                .contains("FAKE-CURSOR[--model][auto][--yolo]")
        }
        XCTAssertEqual(store.activeThreadKey, key)

        // Cursor -> Codex, still in the same tab.
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)
        store.switchComposerAgent(to: .codex)
        XCTAssertEqual(store.currentThreadAgentPreset, .codex)
        try await waitUntil("restarted as Codex", timeout: 15) { store.agentRestartingInTab.isEmpty }
        let afterCodex = try await onlyBlock()
        let codexBlock = try XCTUnwrap(afterCodex)
        XCTAssertNotEqual(codexBlock, cursorBlock)
        try await waitUntil("the stub codex ran", timeout: 20) {
            try await raw.captureBlockPlain(blockID: codexBlock).contains("FAKE-CODEX")
        }
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertNil(store.pendingAgentSwitch)
    }

    /// Cursor's CLI as far as its first prompt goes (cursor-agent 2026.12.14, Ink): a start screen
    /// that stays still while it is busy starting and reads no input, then raw input where a read
    /// that is Return alone submits the box and a Return inside a read of text is a new line in
    /// it (its text-input hook); an initial prompt after `--` is submitted once it is up.
    private static let inkLikeCursor = #"""
    import os, sys, termios, time
    args = sys.argv[1:]
    if args[:1] == ["models"]:
        print("auto - Auto  (default)"); sys.exit(0)
    prompt = " ".join(args[args.index("--") + 1:]).strip() if "--" in args else None
    def say(text):
        sys.stdout.write(text + "\r\n"); sys.stdout.flush()
    say("Cursor Agent v-stub")
    say(" \u2192 ")
    time.sleep(5)
    attrs = termios.tcgetattr(0)
    attrs[0] &= ~termios.ICRNL
    attrs[3] &= ~(termios.ICANON | termios.ECHO)
    termios.tcsetattr(0, termios.TCSANOW, attrs)
    if prompt:
        say("SUBMITTED[" + prompt + "]")
    box = ""
    while True:
        chunk = os.read(0, 4096).decode("utf-8", "replace")
        if not chunk:
            break
        if chunk == "\r":
            say("SUBMITTED[" + box + "]"); box = ""
        else:
            box += chunk.replace("\r", "\n")
            say("TYPED[" + box.replace("\n", "\\n") + "]")
    """#

    /// A new Cursor conversation from Deck's draft, first prompt "test msg" (user report, build
    /// 666): Deck typed the text and Enter once the screen had been still for a while, which for
    /// Cursor is a guess; both reached the busy CLI in one read, where Return is a new line, and
    /// the prompt stayed in its input box. Now the prompt goes on Cursor's command line through
    /// `agent.launch` and nothing is typed.
    func testANewCursorConversationsFirstPromptIsSubmittedFromItsCommandLine() async throws {
        let scriptDir = "/tmp/fg-dcur-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: scriptDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scriptDir) }
        let script = scriptDir + "/cursor.py"
        try Self.inkLikeCursor.write(toFile: script, atomically: true, encoding: .utf8)
        let stub = try stubHome(cursorBody: "exec /usr/bin/python3 -I -u \(script) \"$@\"")
        defer { try? FileManager.default.removeItem(atPath: stub.home) }
        let mac = try await startServer(environment: ["HOME": stub.home, "PATH": stub.path])
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        XCTAssertTrue(store.directServerFeatures[local]?.contains(DeckServerFeatureName.agentLaunchCursorPrompt) == true)
        await store.refreshAgentCatalog(hostID: local, refresh: false)

        store.beginDraft(hostID: local, cwd: mac.dir, agent: .cursor)
        store.setDraftText("test msg", for: store.activeComposerKey)
        store.sendComposerMessage()

        var block: String?
        try await waitUntil("the Cursor tab", timeout: 15) {
            let blocks = try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            block = blocks.first { $0.cwd == mac.dir || URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path == URL(fileURLWithPath: mac.dir).resolvingSymlinksInPath().path }?.block_id
            return block != nil
        }
        let cursorBlock = try XCTUnwrap(block)
        var screen = ""
        try await waitUntil("Cursor submitted the first prompt", timeout: 30) {
            screen = try await raw.captureBlockPlain(blockID: cursorBlock)
            return screen.contains("SUBMITTED[") || screen.contains("TYPED[")
        }
        // Well past the time Deck typed the prompt before: nothing reaches Cursor's input.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        screen = try await raw.captureBlockPlain(blockID: cursorBlock)
        XCTAssertTrue(screen.contains("SUBMITTED[test msg]"), screen)
        XCTAssertFalse(screen.contains("TYPED["), "the prompt is not typed as well:\n\(screen)")
    }

    /// Claude Code as far as its first prompt goes, starting as slowly as one with SessionStart
    /// hooks, plugins and a status line (Claude Code 2.1.348 in the user's report): from its start
    /// it takes the terminal (raw, no echo) and prints its banner and the hook's message, then is
    /// busy for `startSeconds` reading nothing; then it draws its input box and footer and reads
    /// input, Ink's way: a read that is Return alone submits the box, a Return inside a read of
    /// text is a new line in it (what it had captured early lands in the box, unsent). An initial
    /// prompt after `--` is submitted once it is up.
    private static func slowClaude(startSeconds: Double) -> String {
        #"""
        import os, sys, termios, time
        args = sys.argv[1:]
        prompt = " ".join(args[args.index("--") + 1:]).strip() if "--" in args else None
        attrs = termios.tcgetattr(0)
        attrs[0] &= ~termios.ICRNL
        attrs[3] &= ~(termios.ICANON | termios.ECHO)
        termios.tcsetattr(0, termios.TCSANOW, attrs)
        def say(text):
            sys.stdout.write(text.replace("\n", "\\n") + "\r\n"); sys.stdout.flush()
        say(" * Claude Code v-stub")
        say("SessionStart:startup says: hook output")
        time.sleep(START)
        say("-" * 40); say("> "); say("-" * 40); say("  ? for shortcuts")
        if prompt:
            say("SUBMITTED[" + prompt + "]")
        box = ""
        while True:
            chunk = os.read(0, 4096).decode("utf-8", "replace")
            if not chunk:
                break
            if chunk == "\r":
                say("SUBMITTED[" + box + "]"); box = ""
            else:
                box += chunk.replace("\r", "\n")
                say("TYPED[" + box + "]")
        """#.replacingOccurrences(of: "START", with: String(startSeconds))
    }

    /// The screen of a new Claude Code conversation Deck started on this Mac's scratch server
    /// from its draft with `prompt`, once the stub took input and a while after.
    private func newClaudeConversation(startSeconds: Double, prompt: String) async throws -> String {
        let scriptDir = "/tmp/fg-dcla-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: scriptDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scriptDir) }
        let script = scriptDir + "/claude.py"
        try Self.slowClaude(startSeconds: startSeconds).write(toFile: script, atomically: true, encoding: .utf8)
        let stub = try stubHome(claudeBody: "exec /usr/bin/python3 -I -u \(script) \"$@\"")
        defer { try? FileManager.default.removeItem(atPath: stub.home) }
        let mac = try await startServer(environment: ["HOME": stub.home, "PATH": stub.path])
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        await store.refreshAgentCatalog(hostID: local, refresh: false)

        store.beginDraft(hostID: local, cwd: mac.dir, agent: .claude)
        store.setDraftText(prompt, for: store.activeComposerKey)
        store.sendComposerMessage()

        var block: String?
        try await waitUntil("the Claude tab", timeout: 15) {
            let blocks = try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            block = blocks.first { $0.cwd == mac.dir || URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path == URL(fileURLWithPath: mac.dir).resolvingSymlinksInPath().path }?.block_id
            return block != nil
        }
        let claudeBlock = try XCTUnwrap(block)
        var screen = ""
        try await waitUntil("Claude took input", timeout: startSeconds + 30) {
            screen = try await raw.captureBlockPlain(blockID: claudeBlock)
            return screen.contains("? for shortcuts")
        }
        // Past the time Deck typed a first prompt, and the Enter after it.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        return try await raw.captureBlockPlain(blockID: claudeBlock)
    }

    /// A new Claude Code conversation whose Claude takes 8 s to start (user report, Claude Code
    /// 2.1.348 with a SessionStart hook): Deck typed the first prompt once the screen had been
    /// still for 4 s, while Claude was still starting; the text and its Enter reached Claude in
    /// one read and the prompt stayed in its input box, unsent (and Deck's next send emptied the
    /// box first). Now the prompt goes on Claude's command line, after `--`, and nothing is typed.
    func testANewClaudeConversationsFirstPromptIsSubmittedWhenClaudeStartsSlowly() async throws {
        let prompt = "@/tmp/ink/\n看看这个目录"
        let screen = try await newClaudeConversation(startSeconds: 8, prompt: prompt)
        XCTAssertTrue(screen.contains("SUBMITTED[@/tmp/ink/\\n看看这个目录]"), screen)
        XCTAssertFalse(screen.contains("TYPED["), "the prompt is not typed as well:\n\(screen)")
    }

    // MARK: Every other agent's first prompt

    /// A coding agent's terminal UI as far as its first prompt goes, starting slowly: from its
    /// start it takes the terminal (raw, no echo), prints its banner and is busy for `START`
    /// seconds reading nothing (a still screen); then it draws its input box and footer and
    /// reads input, the way Codex's paste-burst rule and Ink do: a read that is Return alone
    /// submits the box, a Return inside a read of text is a new line in it. An initial prompt on
    /// its command line (after `--`, `-i` or `--prompt`, as `RULE` says) is submitted once it is
    /// up. Its catalog probes (`debug models`, `models`) answer at once.
    private static func slowAgent(rule: String, startSeconds: Double) -> String {
        #"""
        import os, sys, termios, time
        args = sys.argv[1:]
        if args[:1] in (["debug"], ["models"], ["--list-models"], ["--version"]):
            sys.exit(0)
        rule = "RULE"
        prompt = None
        if rule in args:
            rest = args[args.index(rule) + 1:]
            prompt = (" ".join(rest) if rule == "--" else rest[0]).strip() if rest else None
        attrs = termios.tcgetattr(0)
        attrs[0] &= ~termios.ICRNL
        attrs[3] &= ~(termios.ICANON | termios.ECHO)
        termios.tcsetattr(0, termios.TCSANOW, attrs)
        def say(text):
            sys.stdout.write(text.replace("\n", "\\n") + "\r\n"); sys.stdout.flush()
        say(" >_ agent v-stub")
        say("    starting up")
        time.sleep(START)
        say("-" * 40); say("› "); say("-" * 40); say("  ? for shortcuts    100% context left")
        if prompt:
            say("SUBMITTED[" + prompt + "]")
        box = ""
        while True:
            chunk = os.read(0, 4096).decode("utf-8", "replace")
            if not chunk:
                break
            if chunk == "\r":
                say("SUBMITTED[" + box + "]"); box = ""
            else:
                box += chunk.replace("\r", "\n")
                say("TYPED[" + box + "]")
        """#.replacingOccurrences(of: "RULE", with: rule).replacingOccurrences(of: "START", with: String(startSeconds))
    }

    /// The screen of a new `agent` conversation Deck started on this Mac's scratch server from
    /// its draft with `prompt`, its CLI the slow stub (`slowAgent`), once the stub took input and
    /// a while after. `sendBeforeConnecting`: the draft is sent before Deck has connected to the
    /// server and read its features (Deck just launched), with Codex's runtime known to Deck.
    private func newConversation(agent: DeckAgentPreset, executable: String, rule: String, startSeconds: Double,
                                 prompt: String, sendBeforeConnecting: Bool = false) async throws -> String {
        let scriptDir = "/tmp/fg-dagt-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: scriptDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scriptDir) }
        let script = scriptDir + "/agent.py"
        try Self.slowAgent(rule: rule, startSeconds: startSeconds).write(toFile: script, atomically: true, encoding: .utf8)
        let stub = try stubHome(extraStubs: [executable: "exec /usr/bin/python3 -I -u \(script) \"$@\""])
        defer { try? FileManager.default.removeItem(atPath: stub.home) }
        let mac = try await startServer(environment: ["HOME": stub.home, "PATH": stub.path])
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        if sendBeforeConnecting {
            store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: stub.home + "/.local/bin/" + executable, isAvailable: true)]
            store.beginDraft(hostID: local, cwd: mac.dir, agent: agent)
            store.setDraftText(prompt, for: store.activeComposerKey)
            store.sendComposerMessage()
            await store.connectHost(id: local)
        } else {
            await store.connectHost(id: local)
            await store.refreshAgentCatalog(hostID: local, refresh: false)
            store.beginDraft(hostID: local, cwd: mac.dir, agent: agent)
            store.setDraftText(prompt, for: store.activeComposerKey)
            store.sendComposerMessage()
        }

        var block: String?
        let found: () async throws -> Bool = {
            let blocks = try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            block = blocks.first { $0.cwd == mac.dir || URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path == URL(fileURLWithPath: mac.dir).resolvingSymlinksInPath().path }?.block_id
            return block != nil
        }
        try await waitUntil("the \(agent.shortName) tab", timeout: 20, found)
        guard let agentBlock = block else {
            return "no tab; composer: \(store.draftText(for: store.activeComposerKey))"
        }
        var screen = ""
        try await waitUntil("\(agent.shortName) took input", timeout: startSeconds + 30) {
            screen = try await raw.captureBlockPlain(blockID: agentBlock)
            return screen.contains("? for shortcuts")
        }
        // Past the time Deck typed a first prompt, and the Enter after it.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        return try await raw.captureBlockPlain(blockID: agentBlock)
    }

    private func assertSubmittedOnce(_ screen: String, _ shown: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(screen.contains("SUBMITTED[\(shown)]"), screen, file: file, line: line)
        XCTAssertFalse(screen.contains("TYPED["), "the prompt is not typed as well:\n\(screen)", file: file, line: line)
    }

    /// A new Codex conversation on this Mac, whose server hosts the app-server (so Deck starts
    /// Codex in a tab like the other agents) and whose Codex takes 8 s to start (the hosted
    /// app-server starts with the first CLI that connects; MCP servers, plugins): Deck typed the
    /// first prompt once the screen had been still for 4 s, while Codex was still starting; the
    /// text and its Enter reached Codex in one read and the prompt stayed in its input box,
    /// unsent (and Deck's next send emptied the box first). The second prompt went through the
    /// server's app-server and worked. Now the first one goes on Codex's command line.
    func testANewCodexConversationsFirstPromptIsSubmittedWhenCodexStartsSlowly() async throws {
        let screen = try await newConversation(agent: .codex, executable: "codex", rule: "--", startSeconds: 8,
                                               prompt: "@/tmp/ink/\n看看这个目录")
        assertSubmittedOnce(screen, "@/tmp/ink/\\n看看这个目录")
    }

    /// TRAE (traex) the same way: its CLI is Codex's, attached to the same hosted app-server.
    func testANewTraeConversationsFirstPromptIsSubmittedWhenTraeStartsSlowly() async throws {
        let screen = try await newConversation(agent: .trae, executable: "traex", rule: "--", startSeconds: 8, prompt: "exec")
        assertSubmittedOnce(screen, "exec")
    }

    /// Antigravity: `agy -i <prompt>`.
    func testANewAntigravityConversationsFirstPromptIsSubmittedWhenItStartsSlowly() async throws {
        let screen = try await newConversation(agent: .agy, executable: "agy", rule: "-i", startSeconds: 8, prompt: "-p update")
        assertSubmittedOnce(screen, "-p update")
    }

    /// Deck has just launched and not yet read this Mac's server's features when a new Codex
    /// conversation is sent: it took the path of its own app-server (for an older server), which
    /// then declined to start once the features said the server hosts one, and the prompt was
    /// dropped with "Codex App-Server 未启动" (the composer already emptied). Now the send waits
    /// for the features and starts Codex in a tab with its prompt.
    func testACodexConversationSentBeforeDeckKnowsTheServersFeaturesStillStarts() async throws {
        let screen = try await newConversation(agent: .codex, executable: "codex", rule: "--", startSeconds: 1,
                                               prompt: "fix the build", sendBeforeConnecting: true)
        assertSubmittedOnce(screen, "fix the build")
    }
}
