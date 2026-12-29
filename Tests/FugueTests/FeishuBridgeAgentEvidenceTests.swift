import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// A pane gets a Feishu topic, is mirrored and is typed into only on evidence that an agent runs in
/// it: its foreground process, an active agent status hook, or Fugue's own launch still starting.
final class FeishuBridgeAgentEvidenceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-evidence-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        super.tearDown()
    }

    private struct Harness {
        let model: WorkspaceModel
        let messaging: MockFeishuMessaging
        let coordinator: FeishuBridgeCoordinator
        let delivered: () -> [(paneID: UUID, text: String)]
    }

    @MainActor
    private func makeHarness() -> Harness {
        let messaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        var delivered: [(paneID: UUID, text: String)] = []
        coordinator.terminalCaptureProvider = { _ in "⏺ Ready for instructions." }
        coordinator.textDeliveryObserver = { paneID, text, _ in delivered.append((paneID, text)) }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_evidence",
            appSecret: "sec_evidence",
            targetID: "ou_owner_evidence",
            receiveIDType: .openID,
            autoBindAgentPanes: true,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_evidence"
        ))
        return Harness(model: model, messaging: messaging, coordinator: coordinator, delivered: { delivered })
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

    private func ownerReply(_ text: String, to binding: FeishuTopicBinding, id: String) -> FeishuInboundEvent {
        .message(FeishuInboundMessage(
            eventID: "evt_\(id)",
            messageID: "om_\(id)",
            rootID: binding.rootMessageID,
            parentID: binding.streamingMessageID,
            chatID: "oc_p2p_evidence",
            chatType: "p2p",
            senderOpenID: "ou_owner_evidence",
            text: text
        ))
    }

    // MARK: - What does not count

    @MainActor
    func testLabelAndTitlesNamingAnAgentDoNotMakeAPaneAnAgentPane() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }

        // `tail` stands for `ssh` or any other program: what it prints sets the pane's title.
        let pane = try XCTUnwrap(h.model.newTab(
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

        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentCandidatePane(pane))

        await h.coordinator.tickStreamingLoop()
        XCTAssertNil(h.coordinator.boundTopics[pane.id], "Auto-sync must not bind a pane on its label or title")
        let manual = try await h.coordinator.syncPaneInternal(pane: pane, in: h.model, force: true, allowCreateTopic: true)
        XCTAssertNil(manual)
        XCTAssertTrue(h.messaging.postedCards.isEmpty, "Nothing from the pane may reach Feishu")
        XCTAssertTrue(h.messaging.repliedCards.isEmpty)

        // An idle record left by an agent's hook is no evidence either; an active one is.
        pane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 0, kind: 0, progress: -1, app: "claude", message: "", title: "Claude Code", since: Date()
        )
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentCandidatePane(pane))
        pane.statuses["agent"]?.state = 1
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentCandidatePane(pane))
    }

    @MainActor
    func testAgentCommandLinesAreRecognisedByExecutableAndScriptNameOnly() {
        func isAgent(_ arguments: [String], executable: String = "") -> Bool {
            FeishuBridgeSyncEngine.isAgentCommandLine(executablePath: executable, arguments: arguments)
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

    // MARK: - What counts

    @MainActor
    func testAgentStartedByHandInAShellIsBoundAndItsTopicEndsWithIt() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        let pane = try await shellPane(in: h.model)
        // A tab named after an agent while it is only a shell: nothing binds.
        _ = try pane.setLabel("Claude Code")
        await h.coordinator.tickStreamingLoop()
        XCTAssertNil(h.coordinator.boundTopics[pane.id])
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentCandidatePane(pane))

        // The user types the agent's command at the prompt.
        let agent = TerminalLaunchCommand.testAgent()
        pane.send(Data((agent.arguments.joined(separator: " ") + "\r").utf8))
        try await waitForForeground("the agent in the foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "claude"
        }
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        await h.coordinator.tickStreamingLoop()
        let binding = try XCTUnwrap(h.coordinator.boundTopics[pane.id], "An agent started by hand auto-binds")
        XCTAssertFalse(FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding))

        _ = await h.coordinator.handleInboundEvent(ownerReply("run the tests", to: binding, id: "running"))
        XCTAssertEqual(h.delivered().map(\.text), ["run the tests"])

        // The agent exits (Ctrl-C) and the shell is back.
        pane.send(Data([0x03]))
        try await waitForForeground("the shell after the agent", in: pane) { pane.isForegroundInteractiveShell(live: true) }
        XCTAssertTrue(FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding))
        await h.coordinator.tickStreamingLoop()
        XCTAssertNil(h.coordinator.boundTopics[pane.id], "The topic ends with the agent")
        XCTAssertTrue(h.coordinator.exitedRootMessageIDs.contains(binding.rootMessageID))

        // The label still names the agent; the bare shell is neither bound again nor typed into.
        let rootsBefore = h.messaging.postedCards.count
        await h.coordinator.tickStreamingLoop()
        await h.coordinator.tickStreamingLoop()
        XCTAssertNil(h.coordinator.boundTopics[pane.id])
        XCTAssertEqual(h.messaging.postedCards.count, rootsBefore)
        _ = await h.coordinator.handleInboundEvent(ownerReply("rm -rf build", to: binding, id: "exited"))
        XCTAssertEqual(h.delivered().map(\.text), ["run the tests"], "A reply to an ended topic must not reach the shell")
    }

    @MainActor
    func testBoundTopicEndsWhenAnotherProgramTakesTheForeground() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        let pane = try await shellPane(in: h.model)
        let agent = TerminalLaunchCommand.testAgent("codex")
        pane.send(Data((agent.arguments.joined(separator: " ") + "\r").utf8))
        try await waitForForeground("the agent in the foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "codex"
        }
        await h.coordinator.tickStreamingLoop()
        let binding = try XCTUnwrap(h.coordinator.boundTopics[pane.id])

        // The agent exits and the user starts something else; the tab keeps the agent's title.
        pane.send(Data([0x03]))
        try await waitForForeground("the shell after the agent", in: pane) { pane.isForegroundInteractiveShell(live: true) }
        pane.send(Data("/usr/bin/tail -f /dev/null\r".utf8))
        try await waitForForeground("tail in the foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "tail"
        }
        pane.title = "Codex"
        XCTAssertTrue(
            FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding),
            "A program that is not a shell is not the agent either"
        )
        _ = await h.coordinator.handleInboundEvent(ownerReply("y", to: binding, id: "other_program"))
        XCTAssertTrue(h.delivered().isEmpty, "Text for the agent must not reach the program that replaced it")
        XCTAssertNil(h.coordinator.boundTopics[pane.id])
    }

    @MainActor
    func testAgentBehindAWrapperScriptIsFoundInTheForegroundGroup() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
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

        let pane = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: [wrapper.path])))
        try await waitForForeground("the wrapper script", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "bash" && !pane.isForegroundInteractiveShell(live: true)
        }
        XCTAssertFalse(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane), "The wrapper alone is not an agent")

        FileManager.default.createFile(atPath: gate.path, contents: nil)
        try await waitForForeground("the agent under the wrapper", in: pane) {
            FeishuBridgeSyncEngine.foregroundGroupRunsAgent(pane)
        }
        XCTAssertEqual(ProgramIconCatalog.normalized(pane.programName), "bash", "The script still leads the foreground group")
        XCTAssertTrue(FeishuBridgeSyncEngine.isAgentRunningInForeground(pane))
        await h.coordinator.tickStreamingLoop()
        XCTAssertNotNil(h.coordinator.boundTopics[pane.id])
    }

    /// Breakpoint 1: When an agent (e.g. `agy`) is actually running in the PTY's foreground,
    /// a stale cached `pane.programName` (`zsh`) / stale process snapshot — such as right after
    /// startup or `/clear` when OSC status drops to idle before the background process poll refreshes —
    /// must NOT cause `hasAgentProcessExited` to falsely declare the topic exited.
    @MainActor
    func testHasAgentProcessExitedChecksLiveForegroundBeforeDeclaringStaleShellExit() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }

        let pane = try XCTUnwrap(h.model.newTab(cwd: "/tmp", command: TerminalLaunchCommand.testAgent("agy")))
        try await waitForForeground("agy running in foreground", in: pane) {
            ProgramIconCatalog.normalized(pane.programName) == "agy"
        }

        // Seed stale cached foreground metadata (`zsh` interactive shell) while the real kernel
        // foreground process of the PTY is still `agy`.
        pane.seedStaleForegroundForTesting(
            programName: "zsh",
            foregroundGroup: pane.controlMetrics.pid,
            interactiveShell: true
        )
        XCTAssertEqual(ProgramIconCatalog.normalized(pane.programName), "zsh")
        XCTAssertTrue(pane.isForegroundInteractiveShell(live: false))

        let binding = FeishuTopicBinding(
            paneID: pane.id,
            blockID: "block:" + pane.id.uuidString.lowercased(),
            rootMessageID: "om_root_agy_live",
            streamingMessageID: "om_root_agy_live",
            workspaceName: "Fugue",
            tabTitle: "agy-setup-guide",
            agentName: "Antigravity",
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "",
            lastUpdatedAt: Date(),
            hasObservedForegroundAgent: true
        )
        XCTAssertFalse(
            FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding),
            "Live `agy` process in the PTY must not be falsely declared exited due to stale cached programName"
        )
        XCTAssertEqual(
            ProgramIconCatalog.normalized(pane.programName),
            "agy",
            "Live foreground verification should also refresh stale cached programName"
        )
    }

    // MARK: - Fugue's own launch

    @MainActor
    func testLaunchGraceCoversOnlyAnAgentFugueStartedAndHasNotSeenYet() async throws {
        let h = makeHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        let pane = try await shellPane(in: h.model)
        let now = Date()
        func binding(launchedAt: Date?, observed: Bool?) -> FeishuTopicBinding {
            FeishuTopicBinding(
                paneID: pane.id,
                blockID: "block:" + pane.id.uuidString.lowercased(),
                rootMessageID: "om_root_grace",
                streamingMessageID: "om_root_grace",
                workspaceName: "Fugue",
                tabTitle: "shell",
                agentName: "Codex",
                displayPath: "/tmp",
                activityState: .working,
                lastSignature: "",
                lastUpdatedAt: now,
                hasObservedForegroundAgent: observed,
                launchedFromShellAt: launchedAt
            )
        }
        let grace = FeishuBridgeSyncEngine.shellLaunchGraceWindow

        // Fugue typed the launch a moment ago: the shell still in the foreground is the agent starting.
        let launching = binding(launchedAt: now, observed: nil)
        XCTAssertFalse(FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: launching, now: now.addingTimeInterval(1)))
        // The agent never came up.
        XCTAssertTrue(FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: launching, now: now.addingTimeInterval(grace + 1)))
        // The agent was seen and the shell is back: it exited, however recent the launch.
        XCTAssertTrue(FeishuBridgeSyncEngine.hasAgentProcessExited(
            pane: pane, binding: binding(launchedAt: now, observed: true), now: now.addingTimeInterval(1)
        ))
        // A binding Fugue did not launch has no grace: a shell is a shell.
        XCTAssertTrue(FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding(launchedAt: nil, observed: nil), now: now))

        // The tick leaves the starting agent's topic alone, and a reply sent meanwhile does not end it.
        h.coordinator.topicStore.setBinding(binding(launchedAt: Date(), observed: nil), for: pane.id)
        await h.coordinator.tickStreamingLoop()
        let kept = try XCTUnwrap(h.coordinator.boundTopics[pane.id], "A launch in its grace window is not an exit")
        _ = await h.coordinator.handleInboundEvent(ownerReply("also update the docs", to: kept, id: "starting"))
        XCTAssertNotNil(h.coordinator.boundTopics[pane.id])
        XCTAssertFalse(h.coordinator.exitedRootMessageIDs.contains("om_root_grace"))
    }
}
