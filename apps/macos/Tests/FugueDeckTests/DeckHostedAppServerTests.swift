import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// This Mac's fugue-server hosts the Codex/TRAE app-server (`codex_app_server.v1`): Deck then
/// starts no app-server of its own, starts Codex as its CLI in a tab, and sends prompts,
/// approval answers and Stop for such a tab to the server (`app_server.*`); a tab whose Codex
/// does not run there is typed into as before. A real scratch server from `server/target/debug`.
@MainActor
final class DeckHostedAppServerTests: XCTestCase {
    private let local = DeckHostConfig.localMac.id

    private struct Scratch {
        let process: Process
        let dir: String
        var socket: String { dir + "/server.sock" }
        func stop() {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    private func startServer() async throws -> Scratch {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let dir = "/tmp/fg-dhas-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir, "--http-bind", "none", "--relay", "none"]
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("FUGUE_") { env.removeValue(forKey: key) }
        env["SHELL"] = "/bin/sh"
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let scratch = Scratch(process: proc, dir: dir)
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: scratch.socket) {
            if !proc.isRunning || Date() > deadline {
                scratch.stop()
                throw XCTSkip("the scratch server did not come up")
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

    func testApprovalChoicesOfTheServersTranscriptCarryTheirDecision() {
        XCTAssertEqual(DeckServerClient.appServerDecision(fromSequence: "app_server:accept"), "accept")
        XCTAssertEqual(DeckServerClient.appServerDecision(fromSequence: "app_server:decline"), "decline")
        XCTAssertNil(DeckServerClient.appServerDecision(fromSequence: "y\r"))
        XCTAssertNil(DeckServerClient.appServerDecision(fromSequence: "app_server:"))
    }

    /// With the feature Deck starts no app-server process of its own (the CLI it would run is a
    /// stub that records being started), and a Codex conversation goes to a terminal tab.
    func testDeckRunsNoAppServerOfItsOwnWhenThisMacsServerHostsOne() async throws {
        let mac = try await startServer()
        defer { mac.stop() }
        let marker = mac.dir + "/own-app-server-started"
        let stub = mac.dir + "/codex"
        try "#!/bin/sh\ntouch '\(marker)'\nsleep 5\n".write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        defer { store.shutdownAllTransports() }
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: stub, isAvailable: true)]
        XCTAssertTrue(store.deckRunsOwnAppServer(.codex), "before Deck knows the server's features")
        await store.connectHost(id: local)
        XCTAssertTrue(store.directServerFeatures[local]?.contains(DeckServerFeatureName.codexAppServer) == true)
        XCTAssertTrue(store.thisMacHostsAppServer)
        XCTAssertFalse(store.deckRunsOwnAppServer(.codex))
        XCTAssertEqual(store.hostedAppServerProviderEnabled[.codex], false, "Codex defaults to terminal mode")
        XCTAssertEqual(store.hostedAppServerProviderEnabled[.traex], true, "TRAE stays hosted by default")

        await store.connectAppServer(provider: .codex)
        XCTAssertNil(store.appServerClients[.codex], "no client of its own")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "no app-server process of its own")

        // Opting Codex into hosted mode updates app_server.status for ADE.
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }
        _ = try await raw.rpcRaw(method: "server.set_config", params: ["codex_hosted_app_server": true])
        await store.refreshHostedAppServerStatus()
        XCTAssertEqual(store.hostedAppServerProviderEnabled[.codex], true)
    }

    /// A terminal-mode Codex tab is not misreported as hosted (speed switching stays disabled
    /// mid-thread, though new drafts still allow choosing a launch speed).
    func testTerminalModeCodexDisablesMidThreadSpeedWhileAllowingDraftLaunchSpeed() async throws {
        let mac = try await startServer()
        defer { mac.stop() }
        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        XCTAssertEqual(store.hostedAppServerProviderEnabled[.codex], false)

        let model = DeckAppServerModel(
            id: "gpt-6.2-sol", model: "gpt-6.2-sol", displayName: "GPT-6.2-Sol", description: "",
            supportedEfforts: [DeckReasoningEffortOption(effort: "high", description: "")],
            defaultEffort: "high", isDefault: true,
            serviceTiers: [DeckServiceTier(id: "priority", name: "Fast", description: "")]
        )
        store.discoveredModelsByAgent[.codex] = [model]

        // Draft (new conversation): speed picker is enabled so `-c service_tier="priority"` can be passed at launch.
        store.beginDraft(hostID: local, cwd: mac.dir, agent: .codex)
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-sol")
        XCTAssertEqual(store.composerSpeedControl, .enabled)

        // Running Codex tab in terminal mode: not hosted, so mid-thread speed switching is disabled.
        let block = DeckBlockSnapshot(
            block_id: "block:term-codex", window_id: "window:term-codex", session_id: "session:term-codex",
            title: "Codex", label: nil, program_name: "codex", cwd: mac.dir, cols: 80, rows: 24,
            pid: 1, foreground_group: 1, starting: false, exited: nil, output_seq: 1, statuses: [:],
            agent: "codex"
        )
        let window = DeckWindowSnapshot(
            window_id: block.window_id, session_id: block.session_id, label: "codex",
            focused_block_id: block.block_id, blocks: [block]
        )
        let session = DeckSessionSnapshot(
            session_id: block.session_id, label: "work", cwd: mac.dir,
            active_window_id: window.window_id, revision: 1, windows: [window]
        )
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true, sessions: [session], allSessions: [session])]
        store.blockTransportByID[block.block_id] = .fugueServer(hostID: local)
        store.selectThread(hostID: local, sessionID: session.session_id, windowID: window.window_id)
        store.selectedModelByThread[DeckStore.hostedThreadKey(block)] = "gpt-6.2-sol"

        XCTAssertFalse(store.isActiveThreadHostedCodex)
        XCTAssertEqual(store.composerSpeedControl, .disabled(DeckStore.speedUnavailableReason))
        XCTAssertNil(store.hostedAppServerBlock(block))

        // If a block is explicitly attached (e.g. opted into hosted mode), speed control turns back on.
        store.hostedAppServerAttachedByBlockID[block.block_id] = true
        XCTAssertTrue(store.isActiveThreadHostedCodex)
        XCTAssertEqual(store.composerSpeedControl, .enabled)
    }

    /// A tab whose Codex does not run on the server's app-server: the server says so, and Deck
    /// types the prompt as before (the hosted path declines); the RPCs answer as documented.
    func testATabNotOnTheHostedAppServerIsTypedIntoAsBefore() async throws {
        let mac = try await startServer()
        defer { mac.stop() }
        let raw = try await socketClient(mac)
        defer { raw.disconnect() }
        let session = try await raw.createSession(label: "work", cwd: mac.dir, command: ["/bin/cat"])
        let state = try await raw.fetchState()
        let block = try XCTUnwrap(state.sessions.first { $0.session_id == session.sessionID }?.windows.first?.blocks.first)

        let thread = try await raw.appServerThread(blockID: block.block_id)
        XCTAssertNil(thread, "not attached")
        do {
            try await raw.appServerPrompt(blockID: block.block_id, text: "hello")
            XCTFail("a prompt for a tab not on the hosted app-server is refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("app-server"), error.localizedDescription)
        }
        do {
            try await raw.appServerRespond(blockID: block.block_id, decision: "accept")
            XCTFail("nothing to answer")
        } catch {}

        let store = DeckStore(autoStart: false, localControlDirectory: mac.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        var codexTab = block
        codexTab.agent = "codex"
        let sent = await store.sendHostedAppServerPrompt(block: codexTab, text: "hello")
        XCTAssertFalse(sent, "the caller types it instead")
        var shellTab = block
        shellTab.agent = nil
        let skipped = await store.sendHostedAppServerPrompt(block: shellTab, text: "hello")
        XCTAssertFalse(skipped)
    }
}
