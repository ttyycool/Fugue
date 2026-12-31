import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Terminal on contract C3 (`agent_launch.v1`): with a fugue-server that has it, the lines it
/// types to start or resume an agent and the integrations it installs come from the server, and
/// they are the ones the Swift rules give, so nothing the user sees changes. Without the server
/// the Swift rules still apply.
final class AgentLaunchServerTests: XCTestCase {
    private var server: Process?
    private var client: FugueServerClient?
    private var stateDir: URL?

    override func tearDown() {
        client?.disconnect()
        if let server, server.isRunning { server.terminate(); server.waitUntilExit() }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        super.tearDown()
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// A scratch fugue-server built from this checkout, with its own state folder.
    /// - `hosting`: when false, sets `FUGUE_CODEX_APP_SERVER=0` (disables all hosted app-servers).
    /// - `codexHosted`: when true, sets `FUGUE_CODEX_HOSTED_APP_SERVER=1` (opts Codex into hosting);
    ///   when nil, uses the server's default (Codex in terminal mode, TRAE hosted).
    private func startServer(hosting: Bool = false, codexHosted: Bool? = nil) throws -> FugueServerClient {
        let serverBin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: serverBin) else {
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        let dir = URL(fileURLWithPath: "/tmp/fg-c3-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stateDir = dir
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = [
            "--state-dir", dir.path,
            "--socket", dir.appendingPathComponent("server.sock").path,
            "--control-socket", dir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") }
        if !hosting { env["FUGUE_CODEX_APP_SERVER"] = "0" }
        if let codexHosted { env["FUGUE_CODEX_HOSTED_APP_SERVER"] = codexHosted ? "1" : "0" }
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        server = proc
        let client = FugueServerClient(stateDirectory: dir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        self.client = client
        XCTAssertTrue(client.refreshFeatures()?.contains(serverAgentLaunchFeature) == true)
        XCTAssertTrue(client.supportsAgentLaunch)
        return client
    }

    func testServerLaunchLinesAreTheSwiftOnesForEveryAgent() throws {
        let client = try startServer()
        // A lone word naming a command (`codex exec`), a prompt starting with `-`
        // or with `@`: each agent's own safe form, the same on both sides.
        let prompts: [String?] = [nil, "fix it, don't stop", "line one\nline two\t'quoted' \"double\" $HOME `tick`", "修复这个 bug",
                                  "exec", "-p hi", "@/tmp/a 看看"]
        let choices: [(String?, String?, Bool)] = [
            (nil, nil, false), ("gpt-6.1-sol", "xhigh", true), ("claude-opus-5-5[1m]", "high", false),
            ("gemini-4-carbon-high", "low", false), ("vendor/gpt-6-luna", "max", false),
            ("default", "default", false), ("--bad", "a b", true),
        ]
        var compared = 0
        for agent in CodingAgent.allCases {
            for (model, effort, fast) in choices {
                for prompt in prompts {
                    let swift = agent.buildLaunchCommandLine(model: model, effort: effort, fastMode: fast, initialPrompt: prompt)
                    let server = try client.agentCommandLine(agent, model: model, effort: effort, fastMode: fast, prompt: prompt)
                    XCTAssertEqual(server, swift, "\(agent) model=\(model ?? "-") effort=\(effort ?? "-") fast=\(fast) prompt=\(prompt ?? "-")")
                    compared += 1
                }
            }
        }
        XCTAssertEqual(compared, CodingAgent.allCases.count * choices.count * prompts.count)

        // The relay's line, through the workspace, is the same with and without the server.
        let model = WorkspaceModel(cwd: "/tmp", defaults: .app, startShell: false, sessionStore: WorkspaceSessionStore(), serverClient: client)
        XCTAssertNotNil(model.agentLaunchServer)
        let kickoff = "[Fugue Agent Relay from Claude Code (block:1) · Review] Read `.fugue/relay/latest.md` first."
        XCTAssertEqual(model.agentLaunchCommandLine(.codex, prompt: kickoff), CodingAgent.codex.buildLaunchCommandLine(initialPrompt: kickoff))
        let local = WorkspaceModel(cwd: "/tmp", defaults: .app, startShell: false, sessionStore: WorkspaceSessionStore())
        XCTAssertNil(local.agentLaunchServer)
        XCTAssertEqual(local.agentLaunchCommandLine(.claude, prompt: kickoff), CodingAgent.claude.buildLaunchCommandLine(initialPrompt: kickoff))
    }

    func testRestoredConversationsResumeWithTheSameLineThroughTheServer() throws {
        let client = try startServer()
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let records: [SessionRestoreSnapshot.Agent] = [
            .init(agent: "claude", sessionID: id),
            .init(agent: "claude", sessionID: id, skipPermissions: true, arguments: ["--model", "claude-opus-5-5[1m]", "--add-dir", "/tmp/a b"]),
            .init(agent: "claude", sessionID: id, skipPermissions: true, arguments: ["--dangerously-skip-permissions"]),
            .init(agent: "codex", sessionID: id, skipPermissions: true, arguments: ["-c", "model_reasoning_effort=\"high\"", "-m", "gpt-5.4"]),
            .init(agent: "traex", sessionID: id, skipPermissions: true),
            .init(agent: "agy", sessionID: id, arguments: ["--model", "gemini-4-carbon"]),
            .init(agent: "cursor", sessionID: id, skipPermissions: true, arguments: ["--model", "gpt-5.3-codex-high"]),
        ]
        for record in records {
            let swift = try XCTUnwrap(record.resumeCommand)
            let agent = try XCTUnwrap(CodingAgent(rawValue: record.agent))
            let direct = try client.agentCommandLine(
                agent, skipPermissions: record.skipPermissions == true, resumeID: record.sessionID,
                resumeArguments: CodingAgent.sanitizeResumeArguments(record.arguments ?? [], for: agent))
            XCTAssertEqual(direct, swift, "\(record)")
            let resumed = try XCTUnwrap(record.resumeCommand(via: client))
            if agent == .codex || agent == .traex {
                let program = try XCTUnwrap(swift.split(separator: " ").first.map(String.init))
                XCTAssertEqual(resumed, "\(program) -c check_for_update_on_startup=false\(swift.dropFirst(program.count))", "\(record)")
            } else {
                XCTAssertEqual(resumed, swift, "\(record)")
            }
        }
        // Agents Fugue does not support (any more), and ids no shell gets, stay without a command.
        XCTAssertNil(SessionRestoreSnapshot.Agent(agent: "opencode", sessionID: id).resumeCommand(via: client))
        XCTAssertNil(SessionRestoreSnapshot.Agent(agent: "claude", sessionID: "--last").resumeCommand(via: client))
        // No server: the Swift line.
        XCTAssertEqual(records[1].resumeCommand(via: nil), records[1].resumeCommand)
        // Even with app-server hosting off, a fresh Codex still skips startup update checks
        // without adding `--remote`.
        let fresh = SessionRestoreSnapshot.FreshAgent(agent: "codex", skipPermissions: true)
        let freshLine = try XCTUnwrap(fresh.launchCommand(via: client, cwd: "/tmp"))
        XCTAssertEqual(freshLine, "codex -c check_for_update_on_startup=false --dangerously-bypass-approvals-and-sandbox")
        XCTAssertFalse(freshLine.contains("--remote"), freshLine)
    }

    /// Default server configuration: Codex resumes and launches directly in the terminal (no
    /// `--remote`, keeping `-c check_for_update_on_startup=false` and stripping any legacy
    /// `--remote` flags from saved snapshots), while TRAE stays on the hosted app-server.
    func testRestoredCodexDefaultsToTerminalModeWhileTraeStaysHosted() throws {
        let client = try startServer(hosting: true)
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let folder = "/tmp/fg restore \(UUID().uuidString.prefix(4))"

        let codex = SessionRestoreSnapshot.Agent(
            agent: "codex",
            sessionID: id,
            skipPermissions: true,
            arguments: ["--remote", "ws://127.0.0.1:51626", "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-m", "gpt-5.4"]
        )
        let codexLine = try XCTUnwrap(codex.resumeCommand(via: client, cwd: folder))
        XCTAssertFalse(codexLine.contains("--remote"), codexLine)
        XCTAssertFalse(codexLine.contains("FUGUE_APP_SERVER_TOKEN"), codexLine)
        XCTAssertEqual(
            codexLine,
            "codex -c check_for_update_on_startup=false resume -m gpt-5.4 --dangerously-bypass-approvals-and-sandbox \(id)"
        )

        let freshCodex = SessionRestoreSnapshot.FreshAgent(
            agent: "codex",
            skipPermissions: true,
            arguments: ["--remote", "ws://127.0.0.1:51626", "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-m", "gpt-5.4"]
        )
        let freshCodexLine = try XCTUnwrap(freshCodex.launchCommand(via: client, cwd: folder))
        XCTAssertFalse(freshCodexLine.contains("--remote"), freshCodexLine)
        XCTAssertEqual(
            freshCodexLine,
            "codex -c check_for_update_on_startup=false -m gpt-5.4 --dangerously-bypass-approvals-and-sandbox"
        )

        let model = WorkspaceModel(cwd: "/tmp", defaults: .app, startShell: false, sessionStore: WorkspaceSessionStore(), serverClient: client)
        let launchLine = model.agentLaunchCommandLine(.codex, prompt: "hi")
        XCTAssertFalse(launchLine.contains("--remote"), launchLine)
        XCTAssertEqual(launchLine, "codex -- 'hi '")

        // TRAE stays hosted by default.
        let trae = SessionRestoreSnapshot.Agent(agent: "traex", sessionID: id, skipPermissions: true)
        let traeSwift = try XCTUnwrap(trae.resumeCommand)
        let traeLine = try XCTUnwrap(trae.resumeCommand(via: client, cwd: folder))
        let traePattern = "^traex --remote ws://127\\.0\\.0\\.1:[0-9]+ --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C '\\Q\(folder)\\E' -c check_for_update_on_startup=false "
        XCTAssertNotNil(traeLine.range(of: traePattern, options: .regularExpression), traeLine)
        XCTAssertTrue(traeLine.hasSuffix(String(traeSwift.dropFirst("traex".count))), "\(traeLine) vs \(traeSwift)")
    }

    /// With `FUGUE_CODEX_HOSTED_APP_SERVER=1` (opt-in switch), Codex resumes and launches attach
    /// to the hosted app-server again, matching TRAE.
    func testRestoredCodexAndTraeResumeOnTheHostedAppServer() throws {
        let client = try startServer(hosting: true, codexHosted: true)
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let folder = "/tmp/fg restore \(UUID().uuidString.prefix(4))"
        for record in [SessionRestoreSnapshot.Agent(agent: "codex", sessionID: id, skipPermissions: true),
                       SessionRestoreSnapshot.Agent(agent: "traex", sessionID: id, skipPermissions: true)] {
            let swift = try XCTUnwrap(record.resumeCommand)
            let line = try XCTUnwrap(record.resumeCommand(via: client, cwd: folder))
            let program = try XCTUnwrap(swift.split(separator: " ").first.map(String.init))
            let pattern = "^\\Q\(program)\\E --remote ws://127\\.0\\.0\\.1:[0-9]+ --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C '\\Q\(folder)\\E' -c check_for_update_on_startup=false "
            XCTAssertNotNil(line.range(of: pattern, options: .regularExpression), line)
            XCTAssertTrue(line.hasSuffix(String(swift.dropFirst(program.count))), "\(line) vs \(swift)")
            // Without a folder the server leaves `-C` out: the proxy gives the thread the folder of
            // the terminal the line runs in.
            let bare = try XCTUnwrap(record.resumeCommand(via: client))
            XCTAssertTrue(bare.contains(" --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -c check_for_update_on_startup=false ") && !bare.contains(" -C "), bare)
        }
        let claude = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true)
        XCTAssertEqual(claude.resumeCommand(via: client, cwd: folder), claude.resumeCommand)
        // A Codex that had no conversation yet starts again on it too, its saved flags kept.
        let fresh = SessionRestoreSnapshot.FreshAgent(agent: "codex", skipPermissions: true, arguments: ["-m", "gpt-5.4"])
        let freshLine = try XCTUnwrap(fresh.launchCommand(via: client, cwd: folder))
        XCTAssertNotNil(freshLine.range(of: "^codex --remote ws://127\\.0\\.0\\.1:[0-9]+ --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C '\\Q\(folder)\\E' -c check_for_update_on_startup=false ", options: .regularExpression), freshLine)
        XCTAssertTrue(freshLine.hasSuffix(String(try XCTUnwrap(fresh.launchCommand).dropFirst("codex".count))), freshLine)
        let freshClaude = SessionRestoreSnapshot.FreshAgent(agent: "claude", skipPermissions: true)
        XCTAssertEqual(freshClaude.launchCommand(via: client, cwd: folder), freshClaude.launchCommand)
        // An agent's launch line from the workspace (a relay's, the launcher's) is attached too.
        let model = WorkspaceModel(cwd: "/tmp", defaults: .app, startShell: false, sessionStore: WorkspaceSessionStore(), serverClient: client)
        XCTAssertTrue(model.agentLaunchCommandLine(.codex, prompt: "hi").contains(" --remote ws://127.0.0.1:"))
    }

    /// Runs without a built `fugue-server` binary: verifies SessionRestore passes
    /// `skip_update_check: true` for Codex/TRAE (both resumed and fresh) so restored commands carry
    /// `-c check_for_update_on_startup=false` and do not self-update and exit back to zsh.
    func testRestoredCodexAndTraePassSkipUpdateCheck() throws {
        final class StubLaunchClient: AgentLaunchCommandClient {
            var supportsAgentLaunch = true
            var calls: [(agent: CodingAgent, skipUpdateCheck: Bool, resumeID: String?, cwd: String?)] = []

            func agentCommandLine(
                _ agent: CodingAgent,
                model: String?,
                effort: String?,
                fastMode: Bool,
                skipPermissions: Bool,
                skipUpdateCheck: Bool,
                resumeID: String?,
                resumeArguments: [String],
                prompt: String?,
                promptInline: Bool,
                cwd: String?,
                timeout: TimeInterval
            ) throws -> String {
                calls.append((agent, skipUpdateCheck, resumeID, cwd))
                let params = FugueServerClient.agentCommandLineParams(
                    agent, model: model, effort: effort, fastMode: fastMode,
                    skipPermissions: skipPermissions, skipUpdateCheck: skipUpdateCheck,
                    resumeID: resumeID, resumeArguments: resumeArguments,
                    prompt: prompt, promptInline: promptInline, cwd: cwd
                )
                XCTAssertEqual(params["skip_update_check"] as? Bool, skipUpdateCheck ? true : nil)
                var parts = [agent.rawValue]
                if agent == .traex {
                    parts += ["--remote", "ws://127.0.0.1:51626", "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN"]
                    if let cwd, !cwd.isEmpty { parts += ["-C", cwd] }
                }
                if skipUpdateCheck {
                    parts += ["-c", "check_for_update_on_startup=false"]
                }
                if let resumeID {
                    parts += ["resume"] + resumeArguments + [resumeID]
                }
                return parts.joined(separator: " ")
            }
        }

        let stub = StubLaunchClient()
        let id = "123e4567-e89b-42d3-a456-426614174000"

        for raw in ["codex", "traex"] {
            let resumed = try XCTUnwrap(
                SessionRestoreSnapshot.Agent(agent: raw, sessionID: id, skipPermissions: true)
                    .resumeCommand(viaClient: stub, cwd: "/tmp/work")
            )
            XCTAssertTrue(resumed.contains("-c check_for_update_on_startup=false"), resumed)
            XCTAssertEqual(stub.calls.last?.skipUpdateCheck, true)

            let freshRecord = SessionRestoreSnapshot.FreshAgent(agent: raw, skipPermissions: true, arguments: ["-m", "gpt-5.4"])
            let fresh = try XCTUnwrap(freshRecord.launchCommand(viaClient: stub, cwd: "/tmp/work"))
            let localFresh = try XCTUnwrap(freshRecord.launchCommand)
            XCTAssertTrue(fresh.contains("-c check_for_update_on_startup=false"), fresh)
            XCTAssertTrue(fresh.hasSuffix(String(localFresh.dropFirst(raw.count))), fresh)
            XCTAssertEqual(stub.calls.last?.skipUpdateCheck, true)
        }

        // Already carrying the flag in preserved arguments: do not ask the server to add a duplicate.
        let alreadySkipped = try XCTUnwrap(
            SessionRestoreSnapshot.FreshAgent(
                agent: "codex",
                arguments: ["-c", "check_for_update_on_startup=false", "-m", "gpt-5.4"]
            ).launchCommand(viaClient: stub, cwd: "/tmp/work")
        )
        XCTAssertEqual(stub.calls.last?.skipUpdateCheck, false)
        XCTAssertEqual(alreadySkipped.components(separatedBy: "check_for_update_on_startup=false").count - 1, 1, alreadySkipped)

        // Claude does not request skip_update_check.
        _ = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id).resumeCommand(viaClient: stub, cwd: "/tmp/work")
        XCTAssertEqual(stub.calls.last?.skipUpdateCheck, false)

        // Params builder sets skip_update_check only when requested.
        let on = FugueServerClient.agentCommandLineParams(.codex, skipUpdateCheck: true)
        XCTAssertEqual(on["skip_update_check"] as? Bool, true)
        let off = FugueServerClient.agentCommandLineParams(.codex, skipUpdateCheck: false)
        XCTAssertNil(off["skip_update_check"])
    }

    /// With Codex hosting opted in, a snapshot already attached to an older endpoint is restored
    /// on the current one only (restores also ask the server to skip the update check).
    func testRestoringAlreadyAttachedCodexAndTraeUsesOnlyTheCurrentEndpoint() throws {
        let client = try startServer(hosting: true, codexHosted: true)
        let folder = "/tmp/my project"
        let id = "123e4567-e89b-42d3-a456-426614174000"
        for agent in [CodingAgent.codex, .traex] {
            let saved = ["--remote", "ws://127.0.0.1:50186", "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN",
                         "-C", folder, "-m", "gpt-5.4"]
            let fresh = SessionRestoreSnapshot.FreshAgent(agent: agent.rawValue, arguments: saved)
            let resume = SessionRestoreSnapshot.Agent(agent: agent.rawValue, sessionID: id, arguments: saved)
            // The saved `-C` names the folder, so the server's line leaves it out and the saved
            // flags (less the old endpoint) follow it.
            let bare = try client.agentCommandLine(agent, skipUpdateCheck: true)
            XCTAssertEqual(fresh.launchCommand(via: client, cwd: folder), bare + " -C '\(folder)' -m gpt-5.4")
            let expected = try client.agentCommandLine(
                agent, skipUpdateCheck: true, resumeID: id, resumeArguments: ["-C", folder, "-m", "gpt-5.4"], cwd: folder)
            XCTAssertEqual(resume.resumeCommand(via: client, cwd: folder), expected)
        }
    }

    func testRestoringAnExplicitRemoteDoesNotAttachToFugue() throws {
        let client = try startServer(hosting: true, codexHosted: true)
        for agent in ["codex", "traex"] {
            for args in [["--remote", "ws://localhost:9999"], ["--remote=wss://example.org", "--remote-auth-token-env=MY_TOKEN"]] {
                let fresh = SessionRestoreSnapshot.FreshAgent(agent: agent, arguments: args)
                let resume = SessionRestoreSnapshot.Agent(agent: agent, sessionID: "thread-1", arguments: args)
                XCTAssertEqual(fresh.launchCommand(via: client, cwd: "/tmp"), fresh.launchCommand)
                XCTAssertEqual(resume.resumeCommand(via: client, cwd: "/tmp"), resume.resumeCommand)
            }
        }
    }

    /// The server's install is the Terminal's: either one reads the other's as current, and the
    /// settings switch goes through the server when it can.
    func testIntegrationsInstalledByTheServerAreTheTerminals() throws {
        let client = try startServer()
        let root = URL(fileURLWithPath: "/tmp/fugue-c3-agents-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let settings = root.appendingPathComponent(".claude/settings.json")
        try #"{"model":"opus","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"printf existing"}]}]}}"#
            .write(to: settings, atomically: true, encoding: .utf8)
        let context = AgentIntegrationContext(
            root: root, project: false,
            cli: URL(fileURLWithPath: "/Applications/Fugue App's.app/Contents/Resources/bin/fugue"))
        let swift = AgentIntegrationInstaller(context)
        // The status line is the server's alone to install here, and `fugue hooks setup`'s in Swift.
        func states(_ agent: AgentIntegrationStatus?) -> [String]? {
            agent?.items.filter { $0.kind != "status_line" }.map(\.state)
        }

        // Straight to the server (these throw when it does not answer; `run` would fall back).
        XCTAssertEqual(states(try client.agentIntegrationsStatus(context).harnesses.first { $0.id == .claude }), ["missing", "missing"])
        let change = try client.changeAgentIntegrations(context, install: true, sessionNaming: true)
        XCTAssertEqual(change.action, "install")
        XCTAssertFalse(change.hasConflicts)
        let (installed, problem) = AgentIntegrationController.run(install: true, naming: true, context: context, server: client)
        XCTAssertEqual(problem, "")
        XCTAssertTrue(installed.harnesses.allSatisfy { $0.items.allSatisfy { $0.path?.hasPrefix("/private/tmp/") != false } },
                      "the server reports the paths it wrote")
        for agent in [CodingAgent.claude, .cursor] {
            let fromServer = try XCTUnwrap(installed.harnesses.first { $0.id == agent })
            XCTAssertEqual(states(fromServer), ["current", "current"], "\(agent)")
            XCTAssertTrue(fromServer.session_naming)
            let fromSwift = try XCTUnwrap(swift.status().harnesses.first { $0.id == agent })
            XCTAssertEqual(fromSwift.items.map(\.state), ["current", "current"], "Swift reads the server's install of \(agent) as current")
        }
        XCTAssertTrue(installed.enabled)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        XCTAssertEqual(written["model"] as? String, "opus")
        XCTAssertEqual(((written["hooks"] as? [String: Any])?["SessionStart"] as? [Any])?.count, 2)

        // Swift writing again changes nothing; the server reads Swift's removal.
        let again = try swift.change(install: true, agents: [.claude, .cursor], sessionNaming: true)
        XCTAssertTrue(again.steps.allSatisfy { $0.change == "unchanged" }, "\(again.steps)")
        _ = try swift.change(install: false)
        let (removed, _) = AgentIntegrationController.run(install: nil, naming: nil, context: context, server: client)
        XCTAssertFalse(removed.enabled)
        XCTAssertEqual(states(removed.harnesses.first { $0.id == .claude }), ["missing", "missing"])

        // The settings switch, through the server.
        let controller = AgentIntegrationController(context, server: { client })
        XCTAssertTrue(runLoop(until: 5.0) { !controller.busy })
        controller.setEnabled(true)
        XCTAssertTrue(runLoop(until: 10.0) { !controller.busy && controller.enabled })
        XCTAssertNil(controller.error)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".claude/skills/fugue/SKILL.md").path))
        controller.setEnabled(false)
        XCTAssertTrue(runLoop(until: 10.0) { !controller.busy && !controller.enabled })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".claude/skills/fugue").path))
    }

    /// With skills the user linked, to one another and elsewhere, both installers do and read the same.
    func testLinkedSkillsAreTheSameToTheServerAndTheTerminal() throws {
        let client = try startServer()
        let root = URL(fileURLWithPath: "/tmp/fugue-c3-links-" + UUID().uuidString), files = FileManager.default
        let at = { (path: String) in root.appendingPathComponent(path).path }
        addTeardownBlock { try? files.removeItem(at: root) }
        for folder in [".claude/skills", ".codex", ".gemini/config/skills", "dotfiles/fugue"] {
            try files.createDirectory(atPath: at(folder), withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(atPath: at(".claude/skills/fugue"), withDestinationPath: at(".agents/skills/fugue"))
        try files.createSymbolicLink(atPath: at(".gemini/config/skills/fugue"), withDestinationPath: at("dotfiles/fugue"))
        let context = AgentIntegrationContext(root: root, project: false, cli: URL(fileURLWithPath: "/tmp/fugue"), environment: ["PATH": ""])
        let swift = AgentIntegrationInstaller(context)
        func steps(_ report: AgentIntegrationReport) -> [String] {
            report.steps.filter { $0.kind != "status_line" }.map { "\($0.harnesses.map(\.rawValue)) \($0.kind) \($0.change) \($0.reason ?? "")" }
        }
        func states(_ report: AgentIntegrationReport) -> [[String]] {
            report.harnesses.map { $0.items.filter { $0.kind != "status_line" }.map(\.state) }
        }
        let agents = [CodingAgent.claude, .codex, .agy]
        for (install, chosen) in [(true, agents), (false, [.claude]), (true, agents), (false, nil)] as [(Bool, [CodingAgent]?)] {
            let planned = try swift.change(install: install, agents: chosen, dryRun: true, sessionNaming: install ? true : nil)
            let done = try client.changeAgentIntegrations(context, install: install, agents: chosen, sessionNaming: install ? true : nil)
            XCTAssertEqual(steps(done), steps(planned))
            XCTAssertFalse(done.hasConflicts)
            XCTAssertEqual(states(try client.agentIntegrationsStatus(context)), states(swift.status()))
            XCTAssertTrue(try swift.change(install: install, agents: chosen).steps.allSatisfy { ["unchanged", "absent", "skipped"].contains($0.change) })
        }
        XCTAssertEqual(states(swift.status()).map(\.first), ["missing", "missing", "missing", "linked", "missing"])
    }

    /// A hook the server installs runs the server's own CLI inside one of its terminals, which
    /// finds the server through `FUGUE_SERVER_SOCKET` and names the terminal to the agent.
    func testServerCLIHooksReachTheServerFromItsTerminals() throws {
        let client = try startServer()
        let dir = try XCTUnwrap(stateDir)
        let bin = try XCTUnwrap(server?.executableURL?.path)
        let out = dir.appendingPathComponent("hook-out.txt")
        // As cmd.exe runs a hook: the marker reaches the CLI as arguments (`'#'` here).
        let script = "'\(bin)' ctl __internal session-start --agent cursor --feature-session-naming=true '#' fugue-managed-session-start-v1 < /dev/null > '\(out.path)'; "
            + "'\(bin)' ctl __internal agent-hook --agent agy --event Stop < /dev/null >> '\(out.path)'"
        let session = try client.createSession(label: "hooks", cwd: "/tmp", command: ["/bin/sh", "-c", script + "; sleep 5"])
        let block = try XCTUnwrap(session.windows.first?.blocks.first?.block_id)
        XCTAssertTrue(runLoop(until: 10) { ((try? String(contentsOf: out, encoding: .utf8)) ?? "").contains("decision") })
        let lines = try String(contentsOf: out, encoding: .utf8).split(separator: "\n").map(String.init)
        let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let text = try XCTUnwrap(context["additional_context"] as? String)
        XCTAssertTrue(text.contains("block_id: \(block)"), text)
        XCTAssertTrue(text.contains("fugue window rename"), text)
        XCTAssertEqual(lines.last, #"{"decision":"stop"}"#)
    }

    func testWithoutAServerTheSwiftInstallerRuns() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-c3-local-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let context = AgentIntegrationContext(root: root, project: false, cli: URL(fileURLWithPath: "/tmp/fugue"), environment: [:])
        let (report, problem) = AgentIntegrationController.run(install: true, naming: false, context: context, server: nil)
        XCTAssertEqual(problem, "")
        XCTAssertEqual(report.harnesses.first { $0.id == .claude }?.items.map(\.state), ["current", "current"])
        // An unconnected client is not used.
        let offline = FugueServerClient(stateDirectory: root)
        XCTAssertFalse(offline.supportsAgentLaunch)
    }
}
