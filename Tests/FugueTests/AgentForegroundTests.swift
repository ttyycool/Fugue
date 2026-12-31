import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Fugue takes a pane for an agent's only on evidence that one runs in it: its foreground process
/// or an active agent status hook, never the tab's label or title.
final class AgentForegroundTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-agent-foreground-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        super.tearDown()
    }

    /// Polls the pane's foreground process until `condition` holds.
    @MainActor
    private func waitForForeground(
        _ what: String,
        in pane: TerminalPane,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            if pane.controlMetrics.pid > 0, condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what) (program \(pane.programName))", file: file, line: line)
    }

    /// An interactive shell with no startup files, where a test starts and stops programs by hand.
    @MainActor
    private func shellPane(in model: WorkspaceModel) async throws -> TerminalPane {
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: TerminalLaunchCommand(arguments: ["/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "/bin/zsh", "-f"])
        ))
        try await waitForForeground("the shell prompt", in: pane) { pane.isForegroundInteractiveShell(live: true) }
        return pane
    }

    @MainActor
    func testLabelAndTitlesNamingAnAgentDoNotMakeAPaneAnAgentPane() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        // `tail` stands for `ssh` or any other program: what it prints sets the pane's title.
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: TerminalLaunchCommand(arguments: [
                "/bin/sh", "-c", #"printf '\033]0;✳ Claude Code\007'; exec /usr/bin/tail -f /dev/null"#
            ])
        ))
        try await waitForForeground("tail with its title reported", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "tail" && pane.reportedTitle.hasPrefix("✳")
        }
        _ = try pane.setLabel("Codex")
        pane.title = "Claude Code"

        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane))

        // An idle record left by an agent's hook is no evidence either; an active one is.
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 0, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane))
        pane.statuses["agent"]?.state = 1
        XCTAssertTrue(AgentForeground.isAgentRunningInForeground(pane))
    }

    @MainActor
    func testAgentCommandLinesAreRecognisedByExecutableAndScriptNameOnly() {
        func isAgent(_ arguments: [String], executable: String = "") -> Bool {
            AgentForeground.isAgentCommandLine(executablePath: executable, arguments: arguments)
        }
        XCTAssertTrue(isAgent(["claude", "--resume", "abc"]))
        XCTAssertTrue(isAgent(["/opt/homebrew/bin/codex", "resume"]))
        XCTAssertTrue(isAgent(["2.1.325"], executable: "/Users/me/.local/share/claude/versions/2.1.325"))
        XCTAssertTrue(isAgent(["node", "--no-warnings", "/opt/homebrew/bin/gemini"]))
        XCTAssertTrue(isAgent(["python3.12", "/Users/me/.local/bin/aider", "--model", "x"]))

        // Command lines as `ps` showed them for agents installed on a developer machine (2026-11).
        XCTAssertTrue(isAgent(["claude", "--dangerously-skip-permissions"], executable: "/Users/me/.local/share/claude/versions/2.1.332"))
        XCTAssertTrue(isAgent(["/Users/me/.local/share/claude/versions/2.1.332", "--resume", "abc"],
                              executable: "/Users/me/.local/share/claude/versions/2.1.332"))
        XCTAssertTrue(isAgent(["agy", "--dangerously-skip-permissions", "--conversation", "abc"], executable: "/Users/me/.local/bin/agy"))
        XCTAssertTrue(isAgent(["codex"], executable: "/Users/me/.codex/packages/standalone/current/bin/codex"))
        XCTAssertTrue(isAgent(["node", "/Users/me/.nvm/versions/node/v22.17.0/bin/codex"]))
        // Cursor's launcher runs `exec -a "$0" node … index.js`: only argv[0] names the agent.
        XCTAssertTrue(isAgent(["/Users/me/.local/bin/cursor-agent", "--use-system-ca",
                               "/Users/me/.local/share/cursor-agent/versions/2026.11.22-e9042b2/index.js"],
                              executable: "/Users/me/.local/share/cursor-agent/versions/2026.11.22-e9042b2/node"))
        XCTAssertFalse(isAgent(["opencode"], executable: "/Users/me/.nvm/versions/node/v22.17.0/lib/node_modules/@opencode/cli/bin/opencode.exe"))
        XCTAssertTrue(isAgent(["traex"], executable: "/Users/me/.local/share/traex/current/traex"))
        XCTAssertFalse(isAgent(["pi"], executable: "/Users/me/.pi/agent/bin/pi"))
        // An npm-installed Claude Code sets its process title, which is what argv[0] then reads.
        XCTAssertTrue(isAgent(["claude"], executable: "/usr/local/bin/node"))
        XCTAssertFalse(isAgent(["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"]),
                       "Without its process title a generic script name is not evidence")

        XCTAssertFalse(isAgent([]))
        XCTAssertFalse(isAgent(["node", "server.js"]))
        XCTAssertFalse(isAgent(["ssh", "claude@build-host"]))
        XCTAssertFalse(isAgent(["tail", "-f", "/var/log/claude.log"]))
        XCTAssertFalse(isAgent(["bash", "/Users/me/repos/claude/run.sh"]))
        XCTAssertFalse(isAgent(["node", "/Users/me/repos/codex/server.js"]), "A folder named after an agent is not the agent")
        XCTAssertFalse(isAgent(["vim", "codex"]), "Only an interpreter's script counts, not any program's argument")
    }

    @MainActor
    func testAnAgentStartedByHandInAShellCountsUntilAnotherProgramTakesTheForeground() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try await shellPane(in: model)
        // A tab named after an agent while it is only a shell.
        _ = try pane.setLabel("Claude Code")
        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane))

        // The user types the agent's command at the prompt.
        let agent = TerminalLaunchCommand.testAgent()
        pane.send(Data((agent.arguments.joined(separator: " ") + "\r").utf8))
        try await waitForForeground("the agent in the foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "claude"
        }
        XCTAssertTrue(AgentForeground.isAgentRunningInForeground(pane))

        // The agent exits (Ctrl-C) and the shell is back; the label still names the agent.
        pane.send(Data([0x03]))
        try await waitForForeground("the shell after the agent", in: pane) { pane.isForegroundInteractiveShell(live: true) }
        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane))

        // A program that is not a shell is not the agent either.
        pane.send(Data("/usr/bin/tail -f /dev/null\r".utf8))
        try await waitForForeground("tail in the foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "tail"
        }
        pane.title = "Codex"
        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane))
    }

    @MainActor
    func testAgentBehindAWrapperScriptIsFoundInTheForegroundGroup() async throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-wrapper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TerminalLaunchCommand.testAgent()
        let gate = directory.appendingPathComponent("go")

        // Like `claude-vps`: a script that waits for something, then runs the agent as its child.
        let wrapper = directory.appendingPathComponent("agent-wrapper")
        try """
        #!/bin/bash
        while [ ! -e '\(gate.path)' ]; do sleep 0.05; done
        \(agent.arguments.joined(separator: " "))
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)

        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: [wrapper.path])))
        try await waitForForeground("the wrapper script", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "bash" && !pane.isForegroundInteractiveShell(live: true)
        }
        XCTAssertFalse(AgentForeground.isAgentRunningInForeground(pane), "The wrapper alone is not an agent")

        FileManager.default.createFile(atPath: gate.path, contents: nil)
        try await waitForForeground("the agent under the wrapper", in: pane) {
            AgentForeground.foregroundGroupRunsAgent(pane)
        }
        XCTAssertEqual(ProgramIconCatalog.normalized(pane.programName), "bash", "The script still leads the foreground group")
        XCTAssertTrue(AgentForeground.isAgentRunningInForeground(pane))
    }
}
