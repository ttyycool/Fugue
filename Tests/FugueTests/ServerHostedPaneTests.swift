import CTerminal
import Darwin
import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Panes `fugue-server` hosts: how their foreground program resolves, that detaching leaves the
/// server's shell running, and how a saved session comes back onto the server.
final class ServerHostedPaneTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func block(pid: Int32, group: Int32, program: String) -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "", label: nil, program_name: program,
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: pid,
            foreground_group: group, starting: false, exited: nil, output_seq: 0, statuses: [:]
        )
    }

    private func processName(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        _ = proc_name(pid, &buffer, UInt32(buffer.count))
        return String(cString: buffer)
    }

    /// Claude Code's native install runs as `…/claude/versions/<version>`, so the kernel (and so
    /// `fugue-server`) names it by its version. A pane the server hosts on this Mac must still show
    /// and save it as `claude`, as a local pane does.
    func testLocalServerPaneResolvesForegroundProgramLikeALocalPTY() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fugue-srv-\(UUID().uuidString.prefix(8))")
        let versions = root.appendingPathComponent("claude/versions", isDirectory: true)
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeClaude = versions.appendingPathComponent("2.1.337")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: fakeClaude.path)
        // A moved platform binary only runs signed again.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", fakeClaude.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw XCTSkip("codesign could not sign the stand-in agent") }

        // A shell on its own PTY, as fugue-server runs one, with the "agent" as its foreground job.
        // The shell hangs up on SIGHUP even when the test runner ignores it, as fugue-server's shells do.
        var shellPID: Int32 = 0
        let inherited = signal(SIGHUP, SIG_DFL)
        let fd = tc_spawn("/bin/sh", root.path, "server-hosted-test", 80, 24, &shellPID)
        signal(SIGHUP, inherited)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertGreaterThan(shellPID, 0)
        var agentGroup: Int32 = 0
        defer {
            if agentGroup > 0 { kill(-agentGroup, SIGKILL) }
            tc_close_pty(fd, shellPID)
            var status: Int32 = 0
            _ = waitpid(shellPID, &status, 0)
        }
        // Keep reading what the shell writes, as the server does, so it never blocks on output.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var scratch = [UInt8](repeating: 0, count: 4096)
        func drain() { while Darwin.read(fd, &scratch, scratch.count) > 0 {} }
        let line = "set -m; '\(fakeClaude.path)' 30\n"
        _ = line.withCString { Darwin.write(fd, $0, strlen($0)) }
        XCTAssertTrue(runLoop(until: 5) {
            drain()
            agentGroup = tcgetpgrp(fd)
            return agentGroup > 0 && agentGroup != shellPID && self.processName(agentGroup) == "2.1.337"
        }, "the fake agent never became the PTY's foreground job")

        // The server reports the kernel's name and, between its polls, a stale foreground group.
        let local = FugueServerClient(stateDirectory: root)
        let pane = try TerminalPane(serverClient: local, block: block(pid: shellPID, group: shellPID, program: "2.1.337"))
        XCTAssertTrue(pane.hostsProcessesOnThisMac)
        XCTAssertEqual(pane.programName, "claude")
        XCTAssertEqual(ProgramIconCatalog.definition(for: pane.programName)?.id,
                       ProgramIconCatalog.definition(for: "claude")?.id)
        XCTAssertNotNil(ProgramIconCatalog.definition(for: "claude"))
        XCTAssertEqual(CodingAgent.detect(programName: pane.programName), .claude)

        // Later metadata keeps the resolved name, and restore capture sees the live job.
        pane.applyServerMeta(ServerBlockMetaDTO(block_id: "b", title: "", label: nil, program_name: "2.1.337", cwd: "/tmp",
                                                pid: shellPID, foreground_group: shellPID, exited: nil, statuses: [:]))
        XCTAssertEqual(pane.programName, "claude")
        let live = pane.liveForegroundProcessAndDirectoryForCapture()
        XCTAssertEqual(live.program, "claude")
        XCTAssertEqual(live.pid, shellPID)
        XCTAssertEqual(live.foregroundGroup, agentGroup)

        // A remote host's pids name nothing here: its pane keeps what its server reports.
        let remote = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        let remotePane = try TerminalPane(serverClient: remote, block: block(pid: shellPID, group: agentGroup, program: "2.1.337"))
        XCTAssertFalse(remotePane.hostsProcessesOnThisMac)
        XCTAssertEqual(remotePane.programName, "2.1.337")
        remotePane.detach()

        // Detaching (as quitting Fugue does) must leave the server's shell and its job running.
        pane.detach()
        _ = runLoop(until: 1) { drain(); return false }
        var status: Int32 = 0
        XCTAssertEqual(waitpid(shellPID, &status, WNOHANG), 0, "detaching a server-hosted pane ended its shell")
        XCTAssertEqual(kill(agentGroup, 0), 0, "detaching a server-hosted pane ended its foreground job")
    }

    // MARK: - Cursor's CLI on fugue-server

    /// Screens read from a live cursor-agent 2026.12.04 (141 columns) mid-turn, running a subagent
    /// while a shell command runs, and once the turn is over.
    private static let cursorWorkingScreen = [
        "  Use a subagent (the Task tool) to inspect m.py and report its contents.",
        "    Running 1 agent…",
        "    Inspect m.py contents",
        "    Responding…",
        " ⠠⠛ Running subagent  1.73k tokens",
        "    Tip: Use /mcp to connect Cursor to your tools and data sources.",
        "  → Add a follow-up" + String(repeating: " ", count: 106) + "ctrl+c to stop",
        "  2 tasks",
        "  Auto Balance · MAX · 6.9%" + String(repeating: " ", count: 99) + "Run Everything",
        "  /private/tmp/cs-scratch2",
    ]
    private static let cursorIdleScreen = [
        "    1 agent completed",
        "    Inspect m.py contents",
        "    ✓ Done",
        "  SUB-OK",
        "  → Add a follow-up",
        "  Auto Balance · MAX · 7%" + String(repeating: " ", count: 101) + "Run Everything",
        "  /private/tmp/cs-scratch2",
    ]

    private func cursorFrame(_ lines: [String]) -> Data {
        Data(("\u{1b}[2J\u{1b}[H" + lines.joined(separator: "\r\n")).utf8)
    }

    private func meta(_ program: String, statuses: [String: ServerProgramStatusDTO] = [:], title: String = "",
                      exited: Int? = nil) -> ServerBlockMetaDTO {
        ServerBlockMetaDTO(block_id: "b", title: title, label: nil, program_name: program, cwd: "/tmp",
                           pid: 0, foreground_group: 0, exited: exited, statuses: statuses)
    }

    /// Cursor's CLI reports no status: Fugue reads it from the screen. A pane fugue-server hosts got
    /// its screen only through `receiveServerOutput`, which never read it, and every metadata
    /// update from the server (titles, foreground, other reports) replaced the pane's statuses
    /// with the server's, which has no Cursor record. A turn showed no working dots, no Activity
    /// entry and no done.
    func testCursorStatusOnAServerHostedPaneFollowsItsScreen() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        var dto = block(pid: 0, group: 0, program: "cursor-agent")
        dto.cols = 141
        dto.rows = 52
        let pane = try TerminalPane(serverClient: client, block: dto)
        defer { pane.detach() }
        XCTAssertEqual(pane.programName, "cursor-agent")

        pane.receiveServerOutput(cursorFrame(Self.cursorWorkingScreen))
        XCTAssertTrue(runLoop(until: 2) { pane.isWorking }, "the working screen never made a working record")
        XCTAssertEqual(pane.statuses[""]?.state, 1)
        XCTAssertEqual(pane.statuses[""]?.app, "cursor-agent")

        // The server's updates carry none of Fugue's Cursor record: it stays.
        pane.applyServerMeta(meta("cursor-agent", title: "Inspect m.py"))
        XCTAssertTrue(pane.isWorking, "a title update from the server dropped Cursor's working record")
        pane.applyServerMeta(meta("cursor-agent", statuses: ["job": .init(id: "job", state: 2, kind: 0, progress: -1,
            app: "make", message: "", title: "", updated_at_ms: 1, seen: false)]))
        XCTAssertEqual(pane.statuses[""]?.state, 1)
        XCTAssertEqual(pane.statuses["job"]?.state, 2)

        // The turn ends: done once the idle screen has settled, unseen until the tab is looked at.
        pane.receiveServerOutput(cursorFrame(Self.cursorIdleScreen))
        XCTAssertTrue(runLoop(until: 3) { pane.statuses[""]?.state == 2 }, "the finished turn never became done")
        XCTAssertFalse(pane.isWorking)
        pane.applyServerMeta(meta("cursor-agent", title: "Inspect m.py"))
        XCTAssertEqual(pane.statuses[""]?.state, 2, "a server update dropped Cursor's done record")
        XCTAssertEqual(pane.reportSeen(""), false)
        pane.markStatusesSeen(reportingToServer: false)
        XCTAssertEqual(pane.reportSeen(""), true)
        XCTAssertNil(pane.reportSeen("missing"))

        // A new turn, then Cursor leaves the foreground: its record goes with it.
        pane.receiveServerOutput(cursorFrame(Self.cursorWorkingScreen))
        XCTAssertTrue(runLoop(until: 2) { pane.isWorking })
        pane.applyServerMeta(meta("zsh"))
        XCTAssertNil(pane.statuses[""])
        XCTAssertFalse(pane.isWorking)
    }

    /// A Cursor that reports its own status through fugue-server owns its record: Fugue stops
    /// synthesizing one over it. An exited Cursor leaves no working record.
    func testCursorStatusOnAServerHostedPaneYieldsToNativeReportsAndExit() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        var dto = block(pid: 0, group: 0, program: "cursor-agent")
        dto.cols = 141
        dto.rows = 52
        let pane = try TerminalPane(serverClient: client, block: dto)
        defer { pane.detach() }

        pane.receiveServerOutput(cursorFrame(Self.cursorWorkingScreen))
        XCTAssertTrue(runLoop(until: 2) { pane.isWorking })
        let native = ServerProgramStatusDTO(id: "", state: 3, kind: 1, progress: -1, app: "cursor", message: "Approve",
                                            title: "", updated_at_ms: 5, seen: false)
        pane.applyServerMeta(meta("cursor-agent", statuses: ["": native]))
        XCTAssertEqual(pane.statuses[""]?.state, 3)
        XCTAssertEqual(pane.statuses[""]?.app, "cursor")
        pane.receiveServerOutput(cursorFrame(Self.cursorIdleScreen))
        _ = runLoop(until: 1) { false }
        XCTAssertEqual(pane.statuses[""]?.state, 3, "Fugue synthesized over Cursor's own report")

        var otherBlock = block(pid: 0, group: 0, program: "cursor-agent")
        otherBlock.cols = 141
        otherBlock.rows = 52
        let other = try TerminalPane(serverClient: client, block: otherBlock)
        defer { other.detach() }
        other.receiveServerOutput(cursorFrame(Self.cursorWorkingScreen))
        XCTAssertTrue(runLoop(until: 2) { other.isWorking })
        other.applyServerMeta(meta("cursor-agent", exited: 0))
        XCTAssertNil(other.statuses[""])
        XCTAssertFalse(other.isWorking)
    }

    // MARK: - Restoring onto fugue-server

    private func resolveServerBinary() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    func testRestoreOnServerKeepsSplitsLabelsAndAgentConversations() throws {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-rs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5) { client.tryConnect() })
        defer { client.disconnect() }

        let suite = TestDefaults.name("fugue-server-restore-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        typealias S = SessionRestoreSnapshot
        func pane(_ cwd: String, _ agent: String? = nil, _ id: String = "", label: String? = nil) -> S.Layout {
            .pane(S.Pane(cwd: cwd, label: label, agent: agent.map { S.Agent(agent: $0, sessionID: id) }, previousPaneID: UUID()))
        }
        let record = S.Session(name: "restored", cwd: "/tmp", tabs: [
            S.Tab(label: "first",
                  layout: .split(axis: .columns, ratio: 0.3,
                                 first: pane("/tmp", "claude", "11111111-1111-4111-8111-111111111111", label: "lead"),
                                 second: .split(axis: .rows, ratio: 0.5,
                                                first: pane("/usr"),
                                                second: pane("/tmp", "codex", "22222222-2222-4222-8222-222222222222"))),
                  floating: [], focusedPane: 2),
            S.Tab(label: "second", layout: pane("/tmp"),
                  floating: [S.Floating(layout: pane("/tmp", "claude", "33333333-3333-4333-8333-333333333333"),
                                        frame: .init(NSRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)), minimized: false)],
                  focusedPane: 0),
        ], selectedTab: 1)

        let dto = try client.createSession(label: record.name, cwd: "/tmp", command: ["/bin/sh"])
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: dto.uuid, serverClient: client)
        // Plain sh: no shell integration types the resume commands while the test runs.
        model.terminalSession.startupCommand = "/bin/sh"
        model.attachToServerSession(dto, client: client)
        defer { model.closeAll() }

        XCTAssertEqual(model.restoreOnServer(record), 3)
        XCTAssertEqual(model.tabs.map(\.label), ["first", "second", "second"])
        let first = model.tabs[0]
        let ordered = first.layout.panes.compactMap { model.panes[$0] }
        XCTAssertEqual(ordered.count, 3)
        XCTAssertTrue(ordered.allSatisfy(\.isServerBacked))
        XCTAssertEqual(ordered.map { $0.restoredAgent?.sessionID },
                       ["11111111-1111-4111-8111-111111111111", nil, "22222222-2222-4222-8222-222222222222"])
        XCTAssertEqual(ordered.map { $0.restoredAgentSessionKey }, ordered.map { $0.restoredAgent?.sessionIdentityKey })
        XCTAssertEqual(ordered.map(\.hasPendingFirstPromptInput), [true, false, true])
        // Codex defaults to direct terminal mode (no `--remote`, keeping skip_update_check and
        // resume id); Claude's line is also the plain terminal command.
        let codexLine = try XCTUnwrap(ordered[2].pendingFirstPromptLine)
        XCTAssertFalse(codexLine.contains("--remote"), codexLine)
        XCTAssertFalse(codexLine.contains("FUGUE_APP_SERVER_TOKEN"), codexLine)
        XCTAssertEqual(codexLine, "codex -c check_for_update_on_startup=false resume 22222222-2222-4222-8222-222222222222")
        XCTAssertFalse(try XCTUnwrap(ordered[0].pendingFirstPromptLine).contains("--remote"))
        XCTAssertEqual(ordered[0].label, "lead")
        XCTAssertEqual(first.focused, ordered[2].id)
        XCTAssertEqual(model.selectedTab, model.tabs[1].id)
        let floatingPane = try XCTUnwrap(model.tabs[2].layout.panes.first.flatMap { model.panes[$0] })
        XCTAssertEqual(floatingPane.restoredAgent?.sessionID, "33333333-3333-4333-8333-333333333333")

        // The server holds the same layout, so the next reconcile keeps it.
        let state = try client.fetchState()
        let session = try XCTUnwrap(state.sessions.first { $0.uuid == dto.uuid })
        XCTAssertEqual(session.windows.count, 3)
        XCTAssertEqual(session.windows.map(\.label), ["first", "second", "second"])
        guard case let .split(_, axis, ratio, _, second) = session.windows[0].layout,
              case let .split(_, innerAxis, _, _, _) = second else { return XCTFail("server layout is not the saved split") }
        XCTAssertEqual(axis, "columns")
        XCTAssertEqual(ratio, 0.3, accuracy: 0.001)
        XCTAssertEqual(innerAxis, "rows")
        XCTAssertEqual(session.windows[0].focused_block_id, ordered[2].serverBlockID)
        _ = runLoop(until: 1) { false }
        XCTAssertEqual(model.tabs.count, 3)
        XCTAssertEqual(model.tabs[0].focused, ordered[2].id)
        XCTAssertEqual(model.tabs[0].layout.panes, ordered.map(\.id))
    }
}
