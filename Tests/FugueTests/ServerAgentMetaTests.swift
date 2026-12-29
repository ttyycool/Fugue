import AppKit
import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Contract C1 (`agent_meta.v1`) in the Terminal app: a pane fugue-server hosts shows the server's
/// agent (its icon and product name) and conversation title, and a tab's mute lives in the server.
/// The Swift resolvers are not consulted for such panes.
final class ServerAgentMetaTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private final class MockTitleHost: TerminalAgentTitleHost {
        var isClosed = false
        var foregroundGroup: Int32 = 500
        var programName = "codex"
        var preferGeneratedTitles = true
        var applied: [(display: String, isReported: Bool)] = []
        func applyResolvedTitle(display: String, isReported: Bool) { applied.append((display, isReported)) }
    }

    private func serverModeCoordinator(_ host: MockTitleHost) -> TerminalAgentTitleCoordinator {
        let coordinator = TerminalAgentTitleCoordinator(
            resolveAntigravityTitle: { _ in XCTFail("no Antigravity lookup for a server pane"); return nil },
            resolveCodexDisplayTitle: { _, _, _, _, _, fallback in XCTFail("no Codex lookup for a server pane"); return fallback }
        )
        coordinator.host = host
        return coordinator
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    // MARK: - Title coordinator

    /// Fugue 22cc2a6's case through the server: a new Codex tab whose title shows only its own
    /// (cut) thread id shows "Codex" until the server names the thread, never a borrowed name.
    func testCodexTabShowsTheServersThreadNameAndNeverLooksItUp() {
        let host = MockTitleHost()
        let coordinator = serverModeCoordinator(host)
        coordinator.applyServerAgentMeta(agent: "codex", title: nil, foregroundGroup: 500)
        XCTAssertTrue(coordinator.usesServerAgentMeta)
        coordinator.receiveOSCTitle("build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...", programName: "codex",
                                    foregroundGroup: 500, targetProcess: 500, cwd: "/tmp/build-tools-platform",
                                    interactiveShell: false)
        XCTAssertEqual(host.applied.last?.display, "Codex")
        XCTAssertFalse(coordinator.needsSynthesizedTitleCheck(programName: "codex", process: 500, group: 500, outputGeneration: 9))
        coordinator.refreshSynthesizedProgramTitle(programName: "codex", group: 500, process: 500, cwd: "/tmp",
                                                   outputGeneration: 9, processPollCount: 4, hidden: false)
        coordinator.applyServerAgentMeta(agent: "codex", title: "Fix the parser", foregroundGroup: 500)
        XCTAssertEqual(host.applied.last?.display, "Fix the parser")
        XCTAssertEqual(host.applied.last?.isReported, true)
        // TRAE's product name while unnamed.
        coordinator.applyServerAgentMeta(agent: "traex", title: nil, foregroundGroup: 500)
        XCTAssertEqual(host.applied.last?.display, "TRAE")
        settle()
    }

    func testClaudeAndOtherAgentsAndShellsShowWhatTheServerSays() {
        let host = MockTitleHost()
        host.programName = "claude"
        let coordinator = serverModeCoordinator(host)
        coordinator.applyServerAgentMeta(agent: "claude", title: "移动端首页加载优化", foregroundGroup: 500)
        coordinator.receiveOSCTitle("✳ 移动端首页加载优化", programName: "claude", foregroundGroup: 500,
                                    targetProcess: 500, cwd: "/tmp", interactiveShell: false)
        XCTAssertEqual(host.applied.last?.display, "移动端首页加载优化")
        coordinator.applyServerAgentMeta(agent: "claude", title: nil, foregroundGroup: 500)
        XCTAssertEqual(host.applied.last?.display, "Claude Code", "only the product name, as before")

        // An agent the server names no conversation for (grok): its own terminal title.
        host.programName = "grok"
        coordinator.applyServerAgentMeta(agent: "grok", title: nil, foregroundGroup: 500)
        coordinator.receiveOSCTitle("grok · refactor", programName: "grok", foregroundGroup: 500,
                                    targetProcess: 500, cwd: "/tmp", interactiveShell: false)
        XCTAssertEqual(host.applied.last?.display, "grok · refactor")

        // Back at the shell: the shell's title, or the program name when preferring generated titles.
        host.programName = "zsh"
        coordinator.applyServerAgentMeta(agent: nil, title: nil, foregroundGroup: 500)
        coordinator.receiveOSCTitle("~/repos/x", programName: "zsh", foregroundGroup: 500,
                                    targetProcess: 500, cwd: "/tmp", interactiveShell: true)
        XCTAssertEqual(host.applied.last?.display, "zsh")
        host.preferGeneratedTitles = false
        coordinator.updateDisplayedTitle()
        XCTAssertEqual(host.applied.last?.display, "~/repos/x")
        settle()
    }

    func testARestoredTitleStaysUntilTheServerNamesTheConversation() {
        let host = MockTitleHost()
        host.programName = "codex"
        let coordinator = serverModeCoordinator(host)
        coordinator.seedRestoredAgentTitle("Saved conversation", agent: .codex)
        coordinator.applyServerAgentMeta(agent: "codex", title: nil, foregroundGroup: 500)
        XCTAssertEqual(host.applied.last?.display, "Saved conversation")
        coordinator.applyServerAgentMeta(agent: "codex", title: "Live name", foregroundGroup: 500)
        XCTAssertEqual(host.applied.last?.display, "Live name")
        XCTAssertFalse(coordinator.hasActiveRestoredTitleSeed)
    }

    // MARK: - Panes

    private func block(program: String, agent: String?, title: String?, oscTitle: String = "") -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: oscTitle, label: nil, program_name: program,
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 4242,
            foreground_group: 4243, starting: false, exited: nil, output_seq: 0, statuses: [:],
            agent: agent, agent_title: title
        )
    }

    /// Claude Code runs as its version and Cursor as `node`: the pane takes the server's agent for
    /// its program (icon, product name) and the server's title, on a remote host too.
    func testPaneTakesTheServersAgentAndTitle() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        client.setFeaturesForTesting(["activity.v1", serverAgentMetaFeature])
        let pane = try TerminalPane(serverClient: client, block: block(program: "2.1.340", agent: "claude",
                                                                        title: "Port the resolver", oscTitle: "✳ Port the resolver"))
        defer { pane.detach() }
        XCTAssertTrue(pane.usesServerAgentMeta)
        XCTAssertEqual(pane.programName, "claude")
        XCTAssertEqual(ProgramIconCatalog.definition(for: pane.programName)?.id, ProgramIconCatalog.definition(for: "claude")?.id)
        XCTAssertEqual(pane.title, "Port the resolver")

        pane.applyServerMeta(ServerBlockMetaDTO(block_id: "b", title: "Cursor Agent", label: nil, program_name: "node", cwd: "/tmp",
                                                pid: 4242, foreground_group: 4300, exited: nil, statuses: [:],
                                                agent: "cursor", agent_title: "Refactor parser"))
        XCTAssertEqual(pane.programName, "cursor-agent")
        XCTAssertEqual(pane.title, "Refactor parser")

        // The agent quit: the shell, by its own name.
        pane.applyServerMeta(ServerBlockMetaDTO(block_id: "b", title: "zsh", label: nil, program_name: "zsh", cwd: "/tmp",
                                                pid: 4242, foreground_group: 4242, exited: nil, statuses: [:]))
        XCTAssertEqual(pane.programName, "zsh")
        XCTAssertEqual(pane.title, "zsh")
    }

    /// An older server (no `agent_meta.v1`): the pane resolves as before.
    func testOlderServerKeepsTheLocalBehaviour() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        client.setFeaturesForTesting(["activity.v1"])
        let pane = try TerminalPane(serverClient: client, block: block(program: "2.1.340", agent: "claude", title: "ignored"))
        defer { pane.detach() }
        XCTAssertFalse(pane.usesServerAgentMeta)
        XCTAssertEqual(pane.programName, "2.1.340", "a remote host's pane keeps what its server reports")
        XCTAssertNotEqual(pane.title, "ignored")
    }

    func testServerAgentsMapToTheirProgramNames() {
        XCTAssertEqual(TerminalPane.programName(forServerAgent: "claude"), "claude")
        XCTAssertEqual(TerminalPane.programName(forServerAgent: "cursor"), "cursor-agent")
        XCTAssertEqual(TerminalPane.programName(forServerAgent: "traex"), "traex")
        XCTAssertEqual(TerminalPane.programName(forServerAgent: "agy"), "agy")
        XCTAssertNil(TerminalPane.programName(forServerAgent: "gemini"))
        XCTAssertNil(TerminalPane.programName(forServerAgent: "grok"))
    }

    // MARK: - Against a real fugue-server

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private struct Server {
        let process: Process
        let stateDir: URL
        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }
    }

    private func startServer() throws -> Server {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-meta-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "NO_COLOR")
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return Server(process: proc, stateDir: stateDir)
    }

    /// End to end: a block that reports as Claude Code and titles itself shows the server's agent and
    /// title in its tab; muting the tab mutes the server's window, and another client's unmute
    /// reaches the tab.
    func testLiveServerAgentTitleAndMute() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        defer { client.disconnect() }
        XCTAssertTrue(runLoop(until: 3.0) { client.features != nil })
        XCTAssertTrue(client.supportsAgentMeta)

        let suite = TestDefaults.name("fugue-agent-meta-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = try client.createSession(label: "meta", cwd: "/tmp", command: rawInputCommand(["/bin/cat"]), cols: 80, rows: 24)
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        defer { model.detachAll() }
        let pane = try XCTUnwrap(model.focusedPane)
        let tab = try XCTUnwrap(model.currentTab)
        XCTAssertTrue(pane.usesServerAgentMeta)

        // `cat` writes back what it reads: an OSC 7501 report as Claude Code, then Claude's title.
        pane.send(Data("\u{1b}]7501;state=working:app=claude-code\u{7}\n".utf8))
        XCTAssertTrue(runLoop(until: 6) { pane.programName == "claude" }, "program \(pane.programName)")
        pane.send(Data("\u{1b}]0;\u{2733} Port the title resolver\u{7}\n".utf8))
        XCTAssertTrue(runLoop(until: 6) { pane.title == "Port the title resolver" }, "title \(pane.title)")

        // Mute here: the server keeps it.
        model.setTabMuted(tab.id, muted: true)
        XCTAssertTrue(runLoop(until: 5) {
            (try? client.fetchState())?.sessions.first?.windows.first?.muted == true
        }, "the server keeps the mute")
        // Another client unmutes: the tab follows.
        _ = try client.callRaw(method: "window.set_muted", params: ["window_id": "window:" + tab.id.uuidString, "muted": false])
        XCTAssertTrue(runLoop(until: 5) { !model.isTabMuted(tab.id) }, "the server's unmute reaches the tab")
    }
}
