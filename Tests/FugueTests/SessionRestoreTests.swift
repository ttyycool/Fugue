import AppKit
import CTerminal
import FugueCodingAgents
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class SessionRestoreTests: XCTestCase {
    private var originalShell: String?
    private var defaults: UserDefaults!
    private var suite: String!
    private var folders: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("FugueSessionRestore-" + UUID().uuidString)
        defaults = TestDefaults.suite(suite)!
    }

    override func tearDown() {
        if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
        defaults.removeTestSuite(named: suite)
        defaults = nil
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        super.tearDown()
    }

    private func makeFolder(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-restore-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        // `resolvingSymlinksInPath` drops `/private`; shells report the real path.
        let resolved = try XCTUnwrap(realpath(url.path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func roundTrip(_ record: SessionRestoreSnapshot.Session) throws -> SessionRestoreSnapshot.Session {
        try JSONDecoder().decode(SessionRestoreSnapshot.Session.self, from: JSONEncoder().encode(record))
    }

    func testRestoreRebuildsTabsSplitsFloatingLayersFoldersAndNames() throws {
        let home = try makeFolder("home"), left = try makeFolder("left"), right = try makeFolder("right")
        let model = WorkspaceModel(cwd: home, defaults: defaults)
        defer { model.closeAll() }
        _ = try model.setWorkspaceName("Backend")
        let first = try XCTUnwrap(model.focusedPane)
        _ = try first.setLabel("server")
        let leftPane = try XCTUnwrap(model.newTab(cwd: left, label: "Split work"))
        let rightPane = try XCTUnwrap(model.split(.right, cwd: right, ratio: 0.3, applyAutobalance: false))
        let tabIndex = try XCTUnwrap(model.tabs.firstIndex { $0.id == model.selectedTab })
        let floating = try XCTUnwrap(model.createPane(cwd: home))
        model.tabs[tabIndex].floating = [FloatingPaneGroup(layout: .terminal(floating.id), frame: NSRect(x: 10, y: 10, width: 40, height: 20),
                                                           bounds: NSRect(x: 0, y: 0, width: 100, height: 100))]
        model.focus(rightPane.id)

        let record = try roundTrip(try XCTUnwrap(model.sessionRestoreRecord()))
        XCTAssertEqual(record.name, "Backend")
        XCTAssertEqual(record.tabs.count, 2)
        XCTAssertEqual(record.selectedTab, 1)
        XCTAssertEqual(record.tabs[1].focusedPane, 1)

        let restored = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { restored.closeAll() }
        XCTAssertTrue(restored.tabs.isEmpty)
        XCTAssertEqual(restored.restore(record), 2)
        XCTAssertEqual(restored.workspaceName, "Backend")
        XCTAssertEqual(restored.tabs.map(\.label), [nil, "Split work"])
        XCTAssertEqual(restored.selectedTab, restored.tabs[1].id)
        guard case .terminal(let firstID) = restored.tabs[0].layout,
              case .split(_, .columns, let ratio, .terminal(let leftID), .terminal(let rightID)) = restored.tabs[1].layout else {
            return XCTFail("Layout was not rebuilt: \(restored.tabs.map(\.layout))")
        }
        XCTAssertEqual(ratio, try XCTUnwrap(model.tabs[1].layout.dividerRatio(model.tabs[1].layout.dividerIDs[0])), accuracy: 1e-9)
        XCTAssertEqual(restored.panes[firstID]?.label, "server")
        XCTAssertEqual(restored.panes[leftID]?.cwd, left)
        XCTAssertEqual(restored.panes[rightID]?.cwd, right)
        XCTAssertEqual(restored.tabs[1].focused, rightID)
        XCTAssertEqual(restored.tabs[1].floating.count, 1)
        XCTAssertEqual(restored.tabs[1].floating[0].unitFrame, model.tabs[1].floating[0].unitFrame)
        XCTAssertFalse(leftPane === restored.panes[leftID])
        // Panes without an agent open a plain shell: nothing is typed.
        XCTAssertFalse(try XCTUnwrap(restored.panes[leftID]).hasPendingFirstPromptInput)
    }

    func testRemovedFolderFallsBackToTheSessionFolder() throws {
        let home = try makeFolder("home")
        let record = SessionRestoreSnapshot.Session(name: "", cwd: home, tabs: [
            .init(label: nil, layout: .pane(.init(cwd: home + "/missing", label: nil, agent: nil)), floating: [], focusedPane: 0)
        ], selectedTab: 0)
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.restore(record), 1)
        XCTAssertEqual(model.focusedPane?.cwd, home)
    }

    func testAgentConversationIsTypedIntoTheShellAtItsFirstPrompt() throws {
        let home = try makeFolder("home")
        // A "shell" that draws one OSC 133 prompt, then prints the line it reads.
        let shell = #"/bin/sh -c 'sleep 0.3; printf "\033]133;A\007$ "; read line; printf "\ngot:%s\n" "$line"; sleep 30'"#
        var session = TerminalSessionPreferences.standard
        session.startupCommand = shell
        defaults.set(try JSONEncoder().encode(session), forKey: "terminalSession")
        let record = SessionRestoreSnapshot.Session(name: "", cwd: home, tabs: [
            .init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: .init(agent: "claude", sessionID: "0b5e6a1c-1d2e-4f00-9abc-def012345678"))),
                  floating: [], focusedPane: 0)
        ], selectedTab: 0)
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.restore(record)
        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(pane.hasPendingFirstPromptInput)
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("got:") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        // Typed when the prompt appeared, well before the 5 s fallback.
        XCTAssertTrue(pane.captureTail(maxRows: 24).contains("got:claude --resume 0b5e6a1c-1d2e-4f00-9abc-def012345678"),
                      pane.captureTail(maxRows: 24))
        XCTAssertFalse(pane.hasPendingFirstPromptInput)
    }

    func testFallbackNeverTypesIntoAStartupProgramThatIsNotAShell() throws {
        let home = try makeFolder("home")
        // A program that prints whatever it reads and never draws a shell prompt.
        let program = #"/bin/sh -c 'printf "ready\n"; exec cat'"#
        var session = TerminalSessionPreferences.standard
        session.startupCommand = program
        defaults.set(try JSONEncoder().encode(session), forKey: "terminalSession")
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(cwd: home))
        pane.typeAtFirstPrompt("claude --resume 123e4567-e89b-42d3-a456-426614174000", fallback: 0.3)
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(pane.captureTail(maxRows: 24).contains("ready"))
        XCTAssertFalse(pane.captureTail(maxRows: 24).contains("claude"), pane.captureTail(maxRows: 24))
        XCTAssertFalse(pane.hasPendingFirstPromptInput)
    }

    func testResumeCommandsNameTheExactConversation() {
        let id = "123e4567-e89b-42d3-a456-426614174000"
        XCTAssertEqual(CodingAgent.claude.resumeCommand(sessionID: id), "claude --resume \(id)")
        XCTAssertEqual(CodingAgent.codex.resumeCommand(sessionID: id), "codex resume \(id)")
        XCTAssertEqual(CodingAgent.traex.resumeCommand(sessionID: id), "traex resume \(id)")
        XCTAssertEqual(CodingAgent.agy.resumeCommand(sessionID: id), "agy --conversation \(id)")
        XCTAssertEqual(CodingAgent.cursor.resumeCommand(sessionID: id), "cursor-agent --resume \(id)")
        for unsafe in ["", "--last", "a b", "x;rm -rf ~", "$(id)", "ä", String(repeating: "a", count: 129)] {
            XCTAssertNil(CodingAgent.claude.resumeCommand(sessionID: unsafe), unsafe)
        }
        XCTAssertNil(SessionRestoreSnapshot.Agent(agent: "unknown", sessionID: id).resumeCommand)
    }

    /// A Claude Code started by a launcher of its own, or one the server says a new terminal would
    /// start with another account, backend or config folder, is saved to be reopened only by hand.
    /// Its terminal is only shown the session and how to reopen it, by the local line, the
    /// server's and a Feishu message alike. Account variables the user's profile sets (a new
    /// terminal has them too) reopen as usual: only the server's answer, from its comparison with
    /// the login shell, decides; nothing of an environment is read or kept here.
    func testClaudeStartedWithItsOwnLauncherOrSettingsIsReopenedOnlyByHand() throws {
        typealias Entry = SessionRestoreSnapshot.Pane.ProcessArgvEntry
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let binary = "/Users/u/.local/share/claude/versions/2.1.339"
        func manual(_ entries: [Entry], server: Bool? = nil) -> Bool? {
            SessionRestoreSnapshot.Pane.manualResume(of: .claude, in: entries, serverSaysByHand: { server })
        }
        // A launcher of its own (a link or wrapper such as `claude-work`).
        XCTAssertEqual(manual([Entry(pid: 7, execPath: binary, argv: ["claude-work", "--model", "opus"])]), true)
        // Started the usual way: `claude`, Node running its cli.js, the versioned binary by its path.
        let plain = [Entry(pid: 7, execPath: binary, argv: ["claude", "--model", "opus"])]
        XCTAssertNil(manual(plain))
        XCTAssertNil(manual([Entry(pid: 7, execPath: "/opt/homebrew/bin/node",
                                   argv: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"])]))
        XCTAssertNil(manual([Entry(pid: 7, execPath: binary, argv: [binary, "--resume", id])]))
        // The server: setup equal to the login shell's (an `ANTHROPIC_API_KEY` from the profile),
        // no answer (an older server, an error, a timeout), or one that differs.
        XCTAssertNil(manual(plain, server: false), "the profile's variables")
        XCTAssertNil(manual(plain, server: nil), "no answer counts as no")
        XCTAssertEqual(manual(plain, server: true), true, "a wrapper's own account, backend or config folder")
        // A wrapper that does not exec is looked through to the Claude Code it starts.
        let wrapper = Entry(pid: 6, execPath: "/bin/bash", argv: ["/bin/bash", "/Users/u/bin/claude-relay"])
        XCTAssertNil(manual([wrapper, plain[0]]))
        // Antigravity in a folder of its own, by the server's word alone; Cursor never.
        for (agent, server, byHand) in [
            (.agy, true, true), (.agy, false, nil), (.agy, nil, nil), (.cursor, true, nil)
        ] as [(CodingAgent, Bool?, Bool?)] {
            let entries = [Entry(pid: 7, execPath: "/opt/homebrew/bin/\(agent.rawValue)", argv: [agent.rawValue])]
            let about = "\(agent.rawValue): server \(String(describing: server))"
            XCTAssertEqual(SessionRestoreSnapshot.Pane.manualResume(of: agent, in: entries, serverSaysByHand: { server }), byHand, about)
        }
        var asked = 0
        _ = SessionRestoreSnapshot.Pane.manualResume(of: .claude, in: [Entry(pid: 7, execPath: binary, argv: ["claude-work"])],
                                                     serverSaysByHand: { asked += 1; return false })
        XCTAssertEqual(asked, 0, "a launcher of its own needs no question")

        let server = StubClaudeLaunchClient()
        let saved = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true, manualResume: manual(plain, server: true))
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        XCTAssertFalse(json.contains("ANTHROPIC"), json)
        XCTAssertEqual(try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: Data(json.utf8)), saved)
        let line = try XCTUnwrap(saved.resumeCommand)
        let printed = try runTyped(line)
        XCTAssertTrue(printed.contains("--resume \(id)"), printed)
        XCTAssertEqual(saved.resumeCommand(viaClient: server, cwd: "/tmp"), line)
        XCTAssertEqual(saved.resumeCommand(initialPrompt: "go on"), line, "a Feishu message")
        // One that had no conversation yet is not started either.
        let fresh = SessionRestoreSnapshot.FreshAgent(agent: "claude", manualResume: true)
        let freshLine = try XCTUnwrap(fresh.launchCommand)
        XCTAssertFalse(try runTyped(freshLine).isEmpty, freshLine)
        XCTAssertEqual(fresh.launchCommand(viaClient: server, cwd: "/tmp"), freshLine)

        // Started the usual way: reopened exactly as before, and the snapshot reads as before.
        let usual = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true, manualResume: manual(plain, server: false))
        XCTAssertEqual(usual.resumeCommand, CodingAgent.claude.resumeCommand(sessionID: id, skipPermissions: true))
        XCTAssertEqual(usual.resumeCommand(viaClient: server, cwd: "/tmp"), "claude --dangerously-skip-permissions --resume \(id)")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(usual), as: UTF8.self).contains("manualResume"))
        XCTAssertEqual(SessionRestoreSnapshot.FreshAgent(agent: "claude").launchCommand, "claude")
    }

    /// Codex and TRAE keep their account and conversations in one folder. One that ran in another
    /// folder than a new terminal's (a company's `CODEX_HOME`) is reopened only by hand, with a
    /// conversation or without; so is one whose folder cannot be told, unless its conversation is in
    /// the usual one. In the usual folder it is reopened exactly as before.
    func testCodexInAFolderOfItsOwnIsReopenedOnlyByHand() throws {
        typealias Entry = SessionRestoreSnapshot.Pane.ProcessArgvEntry
        let id = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        let entries = [Entry(pid: 7, execPath: "/opt/homebrew/bin/codex", argv: ["codex"])]
        let server = StubClaudeLaunchClient()
        for (agent, name) in [(CodingAgent.codex, "codex"), (.traex, "traex")] {
            // The server's answer, what this Mac reads itself, and whether the conversation is in the
            // usual folder.
            for (answer, own, inUsualFolder, byHand) in [
                (true, nil, true, true), (false, true, false, false),
                (nil, true, true, true), (nil, false, false, false),
                (nil, nil, true, false), (nil, nil, false, true)
            ] as [(Bool?, Bool?, Bool, Bool)] {
                let about = "\(name): server \(String(describing: answer)) own \(String(describing: own)) usual \(inUsualFolder)"
                func manual(_ sessionID: String?) -> Bool? {
                    SessionRestoreSnapshot.Pane.manualResume(of: agent, in: entries, sessionID: sessionID, serverSaysByHand: { answer },
                                                             ownFolder: { _, _ in own }, usualFolderHas: { _, _ in inUsualFolder })
                }
                XCTAssertEqual(manual(id), byHand, about)
                XCTAssertEqual(manual(nil), answer ?? own ?? true, about)
                let saved = SessionRestoreSnapshot.Agent(agent: agent.rawValue, sessionID: id, manualResume: manual(id))
                let reread = try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: JSONEncoder().encode(saved))
                XCTAssertEqual(reread, saved, about)
                let line = try XCTUnwrap(reread.resumeCommand)
                guard byHand else {
                    XCTAssertEqual(line, "\(name) resume \(id)", about)
                    continue
                }
                XCTAssertTrue(try runTyped(line, agent: name).contains("resume \(id)"), about)
                XCTAssertEqual(reread.resumeCommand(viaClient: server, cwd: "/tmp"), line, about)
                XCTAssertEqual(reread.resumeCommand(initialPrompt: "the secret plan"), line, "a Feishu message goes nowhere")
            }
            let fresh = SessionRestoreSnapshot.FreshAgent(agent: agent.rawValue, manualResume: true)
            let line = try XCTUnwrap(fresh.launchCommand)
            XCTAssertFalse(try runTyped(line, agent: name).isEmpty)
            XCTAssertEqual(fresh.launchCommand(viaClient: server, cwd: "/tmp"), line)
            XCTAssertEqual(SessionRestoreSnapshot.FreshAgent(agent: agent.rawValue, manualResume: false).launchCommand, name)
        }
    }

    /// The folder is the process's own: its variable, else the one in its home. A wrapper that waits
    /// for the agent has the usual one, the agent it started its own.
    func testAnAgentOnARegisteredCommandIsReopenedWithItAndNoOther() throws {
        typealias Pane = SessionRestoreSnapshot.Pane
        let id = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        func probe(_ command: String?) -> Pane.Probe {
            Pane.Probe(paneID: UUID(), program: "zsh", pid: 0, foregroundGroup: 0, directory: "/tmp", label: nil,
                       agentStillBeingRestored: .init(agent: "codex", sessionID: id, skipPermissions: true), restorableTitle: nil,
                       commandStillBeingRestored: command)
        }
        // Saved again before its agent was up: the command stays with it.
        let saved = try JSONDecoder().decode(Pane.self, from: JSONEncoder().encode(Pane.resolve(probe("cmd_lab"))))
        XCTAssertEqual(saved.agentCommandID, "cmd_lab")
        let launch = try XCTUnwrap(saved.registeredCommandLaunch(blockID: "block:B"))
        XCTAssertEqual(launch as NSDictionary, [
            "command_id": "cmd_lab", "wait": false, "resume_id": id, "permission_mode": "bypass",
            "target": ["kind": "block", "block_id": "block:B"]
        ])
        // A server that cannot do that, or no longer has the command: only shown how to.
        let line = try XCTUnwrap(saved.agent?.resumeCommand)
        XCTAssertTrue(try runTyped(line, agent: "codex").contains("resume \(id)"), line)

        // One that had no conversation yet.
        let fresh = Pane(cwd: "/tmp", label: nil, agent: nil, freshAgent: .init(agent: "claude", manualResume: true), agentCommandID: "cmd_work")
        XCTAssertEqual(try XCTUnwrap(fresh.registeredCommandLaunch(blockID: "block:B")) as NSDictionary, [
            "command_id": "cmd_work", "wait": false, "target": ["kind": "block", "block_id": "block:B"]
        ])

        // On no registered command: saved and reopened as before.
        let usual = Pane.resolve(probe(nil))
        XCTAssertNil(usual.registeredCommandLaunch(blockID: "block:B"))
        XCTAssertNil(usual.agent?.manualResume)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(usual), as: UTF8.self).contains("agentCommandID"))
    }

    func testAnAgentsFolderIsReadFromItsProcesses() {
        let usual = URL(fileURLWithPath: "/Users/u/.codex")
        func own(_ environments: [[String: String]?], of agent: CodingAgent = .codex, usual: URL) -> Bool? {
            AgentConfigFolder.isOwn(of: agent, pids: environments.indices.map(Int32.init), usual: usual) { environments[Int($0)] }
        }
        let home = ["HOME": "/Users/u"]
        XCTAssertEqual(own([home], usual: usual), false)
        XCTAssertEqual(own([home.merging(["CODEX_HOME": "/Users/u/.codex/"]) { $1 }], usual: usual), false, "the usual folder by its name")
        XCTAssertEqual(own([home, home.merging(["CODEX_HOME": "/Users/u/.codex-work"]) { $1 }], usual: usual), true)
        XCTAssertEqual(own([["HOME": "/Users/u/work"]], usual: usual), true)
        XCTAssertNil(own([nil], usual: usual), "not readable")
        let trae = URL(fileURLWithPath: "/Users/u/.trae/cli")
        XCTAssertEqual(own([home.merging(["TRAE_HOME": "/Users/u/.trae"]) { $1 }], of: .traex, usual: trae), false)
        XCTAssertEqual(own([home.merging(["TRAECLI_HOME": "/work"]) { $1 }], of: .traex, usual: trae), true)
    }

    /// A snapshot of a version that did not look at Codex's folder says nothing of it. A
    /// conversation in the usual folder is reopened; one that is not there, and a Codex that had
    /// none yet, are left to reopen by hand, once: the next snapshot says what it was. Other agents,
    /// and what a newer version noted, stay as they are.
    func testAnOlderSnapshotsCodexIsReopenedOnlyFromTheUsualFolder() throws {
        typealias Pane = SessionRestoreSnapshot.Pane
        func agent(_ name: String, _ id: String, manual: Bool? = nil) -> Pane {
            Pane(cwd: "/tmp", label: nil, agent: .init(agent: name, sessionID: id, manualResume: manual))
        }
        func fresh(_ name: String, manual: Bool? = nil) -> Pane {
            Pane(cwd: "/tmp", label: nil, agent: nil, freshAgent: .init(agent: name, manualResume: manual))
        }
        func decided(_ pane: Pane) throws -> Pane {
            let tab = SessionRestoreSnapshot.Tab(label: nil, layout: .pane(pane), floating: [], focusedPane: 0)
            let session = SessionRestoreSnapshot.Session(name: "s", cwd: "/tmp", tabs: [tab], selectedTab: 0)
            let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [session], activeSession: 0)])
            let reread = try JSONDecoder().decode(SessionRestoreSnapshot.self, from: JSONEncoder().encode(snapshot))
            guard case .pane(let result) = reread.decidingUncheckedAgents(usualFolderHas: { $1 == "usual" }).windows[0].sessions[0].tabs[0].layout else {
                throw XCTSkip("one pane")
            }
            return result
        }
        XCTAssertEqual(try decided(agent("codex", "usual")).agent?.resumeCommand, "codex resume usual")
        let elsewhere = try XCTUnwrap(try decided(agent("codex", "elsewhere")).agent)
        let line = try XCTUnwrap(elsewhere.resumeCommand)
        XCTAssertTrue(try runTyped(line, agent: "codex").contains("resume elsewhere"), line)
        XCTAssertEqual(elsewhere.setupUnknown, true)
        let started = try XCTUnwrap(try decided(fresh("codex")).freshAgent?.launchCommand)
        XCTAssertFalse(try runTyped(started, agent: "codex").isEmpty, started)

        XCTAssertEqual(try decided(agent("codex", "elsewhere", manual: false)).agent?.resumeCommand, "codex resume elsewhere", "looked at")
        XCTAssertEqual(try decided(fresh("codex", manual: false)).freshAgent?.launchCommand, "codex")
        for pane in [agent("claude", "elsewhere"), agent("agy", "elsewhere"), fresh("claude"), fresh("cursor")] {
            XCTAssertEqual(try decided(pane), pane)
        }
    }

    /// An ordinary user with `ANTHROPIC_API_KEY` exported in the shell profile, across an upgrade:
    /// the first restart reads a snapshot saved before (no new fields) and reopens; the snapshot
    /// the new version saves (the server: equal to the login shell) reopens at the second restart.
    func testAProfileWideAccountVariableReopensAtTheFirstAndSecondRestartAfterAnUpgrade() throws {
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let before = try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self,
                                              from: Data(#"{"agent":"claude","sessionID":"\#(id)","skipPermissions":true}"#.utf8))
        XCTAssertEqual(before.resumeCommand, CodingAgent.claude.resumeCommand(sessionID: id, skipPermissions: true), "first restart")
        let entries = [SessionRestoreSnapshot.Pane.ProcessArgvEntry(pid: 7, execPath: "/Users/u/.local/bin/claude", argv: ["claude"])]
        let saved = SessionRestoreSnapshot.Agent(
            agent: "claude", sessionID: id, skipPermissions: true,
            manualResume: SessionRestoreSnapshot.Pane.manualResume(of: .claude, in: entries, serverSaysByHand: { false })
        )
        let reread = try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(reread.resumeCommand, CodingAgent.claude.resumeCommand(sessionID: id, skipPermissions: true), "second restart")
    }

    /// A snapshot saved while Fugue reopened Claude Code by its launcher or its config folder
    /// (`program`, `configDirectory`) names a conversation started its own way: it is now reopened
    /// only by hand, by the local line, the server's (`agent.launch`) and a Feishu message alike,
    /// and the old fields are not written again. A snapshot with neither reopens as before.
    func testAnOldSnapshotThatNamedItsLauncherOrConfigDirIsReopenedOnlyByHand() throws {
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let server = StubClaudeLaunchClient()
        for legacy in [#""configDirectory":"/Users/u/claude work""#, #""program":"claude-work""#] {
            let json = #"{"agent":"claude","sessionID":"\#(id)","skipPermissions":true,\#(legacy)}"#
            let saved = try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: Data(json.utf8))
            let line = try XCTUnwrap(saved.resumeCommand, legacy)
            XCTAssertTrue(try runTyped(line).contains("--resume \(id)"), line)
            XCTAssertEqual(saved.resumeCommand(viaClient: server, cwd: "/tmp"), line, legacy)
            XCTAssertEqual(saved.resumeCommand(initialPrompt: "go on"), line, legacy)
            let written = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
            XCTAssertFalse(written.contains("configDirectory") || written.contains("program"), written)
            XCTAssertEqual(try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: Data(written.utf8)).resumeCommand, line)

            let fresh = try JSONDecoder().decode(SessionRestoreSnapshot.FreshAgent.self, from: Data(#"{"agent":"claude",\#(legacy)}"#.utf8))
            let freshLine = try XCTUnwrap(fresh.launchCommand, legacy)
            XCTAssertFalse(try runTyped(freshLine).isEmpty, freshLine)
            XCTAssertEqual(fresh.launchCommand(viaClient: server, cwd: "/tmp"), freshLine, legacy)
        }
        let plain = try JSONDecoder().decode(SessionRestoreSnapshot.Agent.self, from: Data(#"{"agent":"claude","sessionID":"\#(id)"}"#.utf8))
        XCTAssertEqual(plain.resumeCommand, "claude --resume \(id)")
        XCTAssertEqual(plain.resumeCommand(viaClient: server, cwd: "/tmp"), "claude --resume \(id)")
        let plainFresh = try JSONDecoder().decode(SessionRestoreSnapshot.FreshAgent.self, from: Data(#"{"agent":"claude"}"#.utf8))
        XCTAssertEqual(plainFresh.launchCommand, "claude")
    }

    /// Runs `line` as the restored terminal's shell would once it is typed, with a `claude` on
    /// `PATH` that records being run. Returns what the line printed; fails when `claude` ran.
    private func runTyped(_ line: String, agent: String = "claude", file: StaticString = #filePath, lineNumber: UInt = #line) throws -> String {
        let bin = URL(fileURLWithPath: try makeFolder("typed-bin"), isDirectory: true)
        let marker = bin.appendingPathComponent("claude-ran")
        let claude = bin.appendingPathComponent(agent)
        try "#!/bin/sh\n: > \"$CLAUDE_RAN_MARKER\"\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        var printed = ""
        for shell in ["/bin/zsh", "/bin/sh"] {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = shell == "/bin/zsh" ? ["-f", "-c", line] : ["-c", line]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": bin.path, "CLAUDE_RAN_MARKER": marker.path]
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            printed = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, "\(shell): \(printed)", file: file, line: lineNumber)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "\(shell) started claude: \(line)", file: file, line: lineNumber)
        }
        return printed
    }

    /// A Feishu group message that reopens a restored conversation becomes its next turn, passed the
    /// way each agent takes a new conversation's task.
    func testResumeCommandsCarryAnInitialPromptAsTheNextTurn() {
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let prompt = "fix it, don't stop"
        let quoted = CodingAgent.shellQuoted(prompt)
        XCTAssertEqual(CodingAgent.claude.resumeCommand(sessionID: id, initialPrompt: prompt), "claude --resume \(id) -- \(quoted)")
        XCTAssertEqual(CodingAgent.codex.resumeCommand(sessionID: id, initialPrompt: prompt), "codex resume \(id) -- \(quoted)")
        XCTAssertEqual(CodingAgent.traex.resumeCommand(sessionID: id, initialPrompt: prompt), "traex resume \(id) -- \(quoted)")
        XCTAssertEqual(CodingAgent.agy.resumeCommand(sessionID: id, initialPrompt: prompt), "agy --conversation \(id) -i \(quoted)")
        XCTAssertEqual(CodingAgent.cursor.resumeCommand(sessionID: id, initialPrompt: prompt), "cursor-agent --resume \(id) -- \(quoted)")
        XCTAssertEqual(CodingAgent.claude.resumeCommand(sessionID: id, initialPrompt: "  \n"), "claude --resume \(id)")
        let saved = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true)
        XCTAssertEqual(
            saved.resumeCommand(initialPrompt: prompt),
            CodingAgent.claude.resumeCommand(sessionID: id, skipPermissions: true, initialPrompt: prompt)
        )
        XCTAssertEqual(saved.resumeCommand(initialPrompt: nil), saved.resumeCommand)
    }

    func testSavedSnapshotIsReadOnceAndDisablingForgetsIt() throws {
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "a", cwd: "/tmp", tabs: [.init(label: nil, layout: .pane(.init(cwd: "/tmp", label: nil, agent: nil)), floating: [], focusedPane: 0)], selectedTab: 0)
        ], activeSession: 0)])
        XCTAssertFalse(SessionRestore.isEnabled(defaults))
        SessionRestore.setEnabled(true, defaults: defaults)
        SessionRestore.save(snapshot, to: defaults)
        XCTAssertEqual(SessionRestore.take(from: defaults), snapshot)
        XCTAssertNil(SessionRestore.take(from: defaults))

        SessionRestore.save(snapshot, to: defaults)
        SessionRestore.save(SessionRestoreSnapshot(windows: []), to: defaults)
        XCTAssertNil(SessionRestore.take(from: defaults), "A quit with no windows leaves nothing to restore")

        SessionRestore.save(snapshot, to: defaults)
        SessionRestore.setEnabled(false, defaults: defaults)
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))

        var future = snapshot
        future.format = "fugue-session-restore-v2"
        defaults.set(try JSONEncoder().encode(future), forKey: SessionRestore.snapshotKey)
        XCTAssertNil(SessionRestore.take(from: defaults))
    }

    func testSettingsToggleWritesTheSharedPreference() {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertFalse(model.restoresSessionsOnLaunch)
        model.restoresSessionsOnLaunch = true
        XCTAssertTrue(SessionRestore.isEnabled(defaults))
        model.restoresSessionsOnLaunch = false
        XCTAssertFalse(SessionRestore.isEnabled(defaults))
    }

    func testAppSavesEveryWindowAndSessionOnceAndReopensThem() throws {
        let home = try makeFolder("home"), other = try makeFolder("other")
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer { for window in Array(delegate.windows) { window.close() } }
        delegate.createWorkspaceWindow(directory: home)
        let window = try XCTUnwrap(delegate.windows.first)
        _ = window.model.createSession(name: "Docs", cwd: other, startShell: true, select: false)
        let moved = try XCTUnwrap(window.model.newTab(cwd: other))
        pollUntil(pollInterval: 0.02) { moved.view?.window === window }

        let snapshot = delegate.sessionRestoreSnapshot()
        XCTAssertEqual(snapshot.windows.count, 1)
        let saved = try XCTUnwrap(snapshot.windows.first)
        XCTAssertEqual(saved.sessions.map(\.tabs.count), [2, 1])
        XCTAssertEqual(saved.sessions[1].name, "Docs")
        XCTAssertEqual(saved.activeSession, 0)

        for window in Array(delegate.windows) { window.close() }
        var reordered = snapshot
        reordered.windows[0].activeSession = 1
        XCTAssertEqual(delegate.restoreSessions(reordered), 1)
        let restored = try XCTUnwrap(delegate.windows.last)
        let sessions = restored.model.sessionStore.sessions
        XCTAssertEqual(sessions.map(\.tabs.count), [2, 1])
        XCTAssertEqual(sessions[1].workspaceName, "Docs")
        XCTAssertTrue(restored.model === sessions[1], "The saved active session is the one shown")
        XCTAssertEqual(sessions[1].focusedPane?.cwd, other)
    }

    /// Closing the only window quits Fugue too, and its panes close before the app is asked to
    /// terminate: saving at quit alone found nothing left to keep.
    func testClosingTheLastWindowKeepsItsSessionsForTheNextLaunch() throws {
        let first = try makeFolder("first"), last = try makeFolder("last"), other = try makeFolder("other")
        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer { for window in Array(delegate.windows) { window.close() } }
        delegate.createWorkspaceWindow(directory: first)
        delegate.createWorkspaceWindow(directory: last)
        let closedFirst = try XCTUnwrap(delegate.windows.first), closedLast = try XCTUnwrap(delegate.windows.last)
        XCTAssertNotNil(closedLast.model.newTab(cwd: other))

        closedFirst.close()
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey), "A window closed while another stays open is not kept")

        closedLast.close()
        XCTAssertTrue(delegate.windows.isEmpty)
        // What quitting does next, with no window left.
        delegate.saveSessionsForRestore()

        let saved = try XCTUnwrap(SessionRestore.take(from: defaults))
        XCTAssertEqual(saved.windows.count, 1)
        let folders = try XCTUnwrap(saved.windows.first?.sessions.first).tabs.map { tab -> String? in
            if case .pane(let pane) = tab.layout { return pane.cwd }
            return nil
        }
        XCTAssertEqual(folders, [last, other])
    }

    func testQuittingWithAWindowOpenReplacesWhatAnEarlierLastWindowSaved() throws {
        let earlier = try makeFolder("earlier"), later = try makeFolder("later")
        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer { for window in Array(delegate.windows) { window.close() } }
        delegate.createWorkspaceWindow(directory: earlier)?.close()
        XCTAssertNotNil(defaults.data(forKey: SessionRestore.snapshotKey))

        delegate.createWorkspaceWindow(directory: later)
        delegate.saveSessionsForRestore()
        let saved = try XCTUnwrap(SessionRestore.take(from: defaults))
        XCTAssertEqual(saved.windows.map { $0.sessions.first?.cwd }, [later])
    }

    private func savedFolders(_ defaults: UserDefaults) -> [String] {
        guard let data = defaults.data(forKey: SessionRestore.snapshotKey),
              let snapshot = try? JSONDecoder().decode(SessionRestoreSnapshot.self, from: data) else { return [] }
        return snapshot.windows.flatMap(\.sessions).flatMap(\.tabs).compactMap { tab -> String? in
            if case .pane(let pane) = tab.layout { return pane.cwd }
            return nil
        }
    }

    /// A crash, Force Quit or power loss ends Fugue without the save that quitting makes, so the
    /// snapshot is kept current while it runs: soon after tabs change, and on a slow timer.
    func testAutosaveKeepsTheSnapshotCurrentWhileFugueRuns() throws {
        let first = try makeFolder("first"), second = try makeFolder("second"), third = try makeFolder("third")
        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let autosave = delegate.sessionAutosave
        autosave.debounce = 0.05
        autosave.interval = 0.25
        autosave.save = { [weak delegate] in delegate?.autosaveSessions() }
        defer { autosave.stop(); for window in Array(delegate.windows) { window.close() } }

        delegate.createWorkspaceWindow(directory: first)
        XCTAssertFalse(autosave.hasPendingSave, "Nothing is scheduled before the app has finished launching")
        autosave.start()
        let model = try XCTUnwrap(delegate.windows.first).model
        let pane = try XCTUnwrap(model.focusedPane)
        waitUntil("the slow timer saves what is open") { self.savedFolders(self.defaults) == [first] }

        XCTAssertNotNil(model.newTab(cwd: second))
        XCTAssertTrue(autosave.hasPendingSave, "A new tab schedules a save")
        waitUntil("a structural change is saved after the debounce") { self.savedFolders(self.defaults) == [first, second] }

        // A folder change moves no tab: the slow timer picks it up.
        waitUntil { pane.isForegroundInteractiveShell(live: true) }
        pane.send(Data("cd \(third)\n".utf8))
        waitUntil("the slow timer saves a changed folder") { self.savedFolders(self.defaults) == [third, second] }
        waitUntil("saving does not schedule another save") { !autosave.hasPendingSave }

        // A session added to the window is watched too.
        let added = model.createSession(name: "Added", cwd: first, startShell: true, select: false)
        waitUntil("a new session is saved") { self.savedFolders(self.defaults) == [third, second, first] }
        XCTAssertNotNil(added.newTab(cwd: second))
        waitUntil("its tabs are watched") { self.savedFolders(self.defaults) == [third, second, first, second] }

        // Off: what was saved is forgotten and nothing is saved again.
        model.restoresSessionsOnLaunch = false
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))
        XCTAssertNotNil(model.newTab(cwd: third))
        pollUntil(timeout: 0.6) { false }
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))
    }

    func testAutosaveLeavesTheSnapshotAloneWithNoWindowOrDuringAQuit() throws {
        let home = try makeFolder("home")
        SessionRestore.setEnabled(true, defaults: defaults)
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "kept", cwd: home, tabs: [.init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: nil)), floating: [], focusedPane: 0)], selectedTab: 0)
        ], activeSession: 0)])
        SessionRestore.save(snapshot, to: defaults)
        let saved = defaults.data(forKey: SessionRestore.snapshotKey)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.autosaveSessions()
        XCTAssertEqual(defaults.data(forKey: SessionRestore.snapshotKey), saved, "No window: the last window's save stays")

        // The update flag alone saves at quit, not while running.
        SessionRestore.setEnabled(false, defaults: defaults)
        SessionRestore.markOneShotUpdateRestore(defaults)
        defer { for window in Array(delegate.windows) { window.close() } }
        delegate.createWorkspaceWindow(directory: home)
        delegate.autosaveSessions()
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))
        XCTAssertNotNil(delegate.saveSessionsForRestore())
    }

    /// Finding each pane's agent reads session files and asks the kernel about processes; on a busy
    /// machine that took the main thread seconds. An autosave only reads the panes there and saves
    /// once the lookup, made elsewhere, is back.
    func testAutosaveLooksUpAgentsOffTheMainThreadAndSavesAfterwards() throws {
        let home = try makeFolder("home")
        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer { for window in Array(delegate.windows) { window.close() } }
        delegate.createWorkspaceWindow(directory: home)

        delegate.autosaveSessions()
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey), "The call returns before the lookup is made")
        waitUntil("the autosave is saved once the lookup is back") { self.savedFolders(self.defaults) == [home] }

        // Turned off while a lookup is under way: its result is dropped, not saved over the setting.
        delegate.autosaveSessions()
        SessionRestore.setEnabled(false, defaults: defaults)
        pollUntil(timeout: 0.5) { false }
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))

        // A save made meanwhile (quitting, closing the last window) is newer than the lookup's result.
        SessionRestore.setEnabled(true, defaults: defaults)
        let model = try XCTUnwrap(delegate.windows.first).model
        delegate.autosaveSessions()
        let second = try makeFolder("second")
        XCTAssertNotNil(model.newTab(cwd: second))
        XCTAssertNotNil(delegate.saveSessionsForRestore())
        pollUntil(timeout: 0.5) { false }
        XCTAssertEqual(savedFolders(defaults), [home, second], "The older autosave did not replace the newer save")
    }

    func testMappingPanesReachesTiledSplitAndFloatingPanes() {
        func pane(_ cwd: String) -> SessionRestoreSnapshot.Pane { .init(cwd: cwd, label: nil, agent: nil) }
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "s", cwd: "/", tabs: [
                .init(label: nil,
                      layout: .split(axis: .columns, ratio: 0.5, first: .pane(pane("/a")), second: .pane(pane("/b"))),
                      floating: [.init(layout: .pane(pane("/c")), frame: .init(CGRect(x: 0, y: 0, width: 1, height: 1)), minimized: false)],
                      focusedPane: 0)
            ], selectedTab: 0)
        ], activeSession: 0)])
        var seen: [String] = []
        let mapped = snapshot.mappingPanes { pane in
            seen.append(pane.cwd)
            var copy = pane
            copy.label = "seen " + pane.cwd
            return copy
        }
        XCTAssertEqual(seen, ["/a", "/b", "/c"])
        let tab = mapped.windows[0].sessions[0].tabs[0]
        XCTAssertEqual(tab.layout, .split(axis: .columns, ratio: 0.5,
                                          first: .pane(.init(cwd: "/a", label: "seen /a", agent: nil)),
                                          second: .pane(.init(cwd: "/b", label: "seen /b", agent: nil))))
        XCTAssertEqual(tab.floating.first?.layout, .pane(.init(cwd: "/c", label: "seen /c", agent: nil)))
    }

    /// After a restore the snapshot is saved again, so a crash right after a launch restores once
    /// more; a snapshot whose restores keep ending without a quit is given up instead of retried forever.
    func testRestoredSnapshotSurvivesACrashButIsGivenUpAfterTwoRestoresWithoutAQuit() throws {
        let home = try makeFolder("home")
        SessionRestore.setEnabled(true, defaults: defaults)
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "work", cwd: home, tabs: [.init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: nil)), floating: [], focusedPane: 0)], selectedTab: 0)
        ], activeSession: 0)])
        SessionRestore.save(snapshot, to: defaults)
        var delegates: [AppDelegate] = []
        defer { for delegate in delegates { for window in Array(delegate.windows) { window.close() } } }
        func launch() -> AppDelegate {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            delegates.append(delegate)
            return delegate
        }

        let firstRun = launch()
        XCTAssertTrue(firstRun.restoreSavedSessions())
        XCTAssertEqual(firstRun.windows.count, 1)
        XCTAssertEqual(savedFolders(defaults), [home], "Kept for a crash before the first autosave")
        XCTAssertFalse(firstRun.restoreSavedSessions(), "With a window open the snapshot is this run's own")
        XCTAssertEqual(firstRun.windows.count, 1)
        XCTAssertEqual(savedFolders(defaults), [home])

        // The first run ended without quitting: the next launch restores again.
        let secondRun = launch()
        XCTAssertTrue(secondRun.restoreSavedSessions())
        XCTAssertEqual(savedFolders(defaults), [home])

        // So did the second: the snapshot is given up.
        let thirdRun = launch()
        XCTAssertFalse(thirdRun.restoreSavedSessions())
        XCTAssertTrue(thirdRun.windows.isEmpty)
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey))

        // A run that quit normally (or lasted a minute) starts the count again.
        SessionRestore.save(snapshot, to: defaults)
        XCTAssertNotNil(SessionRestore.take(from: defaults))
        SessionRestore.confirmRestore(defaults)
        for _ in 0..<3 {
            SessionRestore.save(snapshot, to: defaults)
            XCTAssertNotNil(SessionRestore.take(from: defaults))
            SessionRestore.confirmRestore(defaults)
        }
    }

    /// With the setting on, the flag an update relaunch sets was never spent; turning the setting off
    /// later made the next launch restore once more.
    func testUpdateRestoreFlagIsSpentByTheLaunchItWasSetForEvenWithRestoreOn() throws {
        let home = try makeFolder("home")
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "a", cwd: home, tabs: [.init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: nil)), floating: [], focusedPane: 0)], selectedTab: 0)
        ], activeSession: 0)])
        SessionRestore.setEnabled(true, defaults: defaults)
        SessionRestore.markOneShotUpdateRestore(defaults)
        SessionRestore.save(snapshot, to: defaults)
        XCTAssertEqual(SessionRestore.takeForLaunch(from: defaults), snapshot)
        XCTAssertFalse(SessionRestore.hasOneShotUpdateRestore(defaults))
        SessionRestore.confirmRestore(defaults)

        SessionRestore.setEnabled(false, defaults: defaults)
        defaults.set(try JSONEncoder().encode(snapshot), forKey: SessionRestore.snapshotKey)
        XCTAssertNil(SessionRestore.takeForLaunch(from: defaults), "Off, and no update relaunch: nothing is reopened")

        // Off, after an update relaunch: once.
        SessionRestore.markOneShotUpdateRestore(defaults)
        XCTAssertEqual(SessionRestore.takeForLaunch(from: defaults), snapshot)
        XCTAssertNil(SessionRestore.takeForLaunch(from: defaults))
    }

    /// A save made right after a restore, before the shell has typed the resume command, finds no
    /// agent running in the pane. It must not drop the conversation the pane was reopened for.
    func testSaveBeforeARestoredAgentIsBackKeepsItsConversation() throws {
        let home = try makeFolder("home")
        let agent = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: "0b5e6a1c-1d2e-4f00-9abc-def012345678")
        let record = SessionRestoreSnapshot.Session(name: "", cwd: home, tabs: [
            .init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: agent)), floating: [], focusedPane: 0)
        ], selectedTab: 0)
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.restore(record)
        let pane = try XCTUnwrap(model.focusedPane)
        waitUntil { pane.isForegroundInteractiveShell(live: true) }
        XCTAssertTrue(pane.hasPendingFirstPromptInput, "/bin/sh draws no first-prompt mark: the command waits for the fallback")
        XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(pane).agent, agent)

        // Once the pane is used it is an ordinary pane again: no agent runs in it, so none is saved.
        pane.send(Data("true\n".utf8))
        XCTAssertNil(SessionRestoreSnapshot.Pane.capture(pane).agent)
    }

    func testResumeCommandsPreservePermissionBypassAndDecodeLegacySnapshots() throws {
        let id = "123e4567-e89b-42d3-a456-426614174000"
        XCTAssertEqual(
            CodingAgent.claude.resumeCommand(sessionID: id, skipPermissions: true),
            "claude --dangerously-skip-permissions --resume \(id)"
        )
        XCTAssertEqual(
            CodingAgent.codex.resumeCommand(sessionID: id, skipPermissions: true),
            "codex resume --dangerously-bypass-approvals-and-sandbox \(id)"
        )
        XCTAssertEqual(
            CodingAgent.traex.resumeCommand(sessionID: id, skipPermissions: true),
            "traex resume --permission-mode bypass_permissions \(id)"
        )
        XCTAssertEqual(
            CodingAgent.agy.resumeCommand(sessionID: id, skipPermissions: true),
            "agy --dangerously-skip-permissions --conversation \(id)"
        )
        XCTAssertEqual(
            CodingAgent.cursor.resumeCommand(sessionID: id, skipPermissions: true),
            "cursor-agent --yolo --resume \(id)"
        )

        // Legacy snapshots without `skipPermissions` / `previousPaneID` decode cleanly.
        let legacyJSON = """
        {
          "cwd": "/tmp",
          "agent": { "agent": "claude", "sessionID": "\(id)" }
        }
        """
        let legacyPane = try JSONDecoder().decode(SessionRestoreSnapshot.Pane.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyPane.previousPaneID)
        XCTAssertNil(legacyPane.agent?.skipPermissions)
        XCTAssertEqual(legacyPane.agent?.resumeCommand, "claude --resume \(id)")

        // Restoring a pane with `skipPermissions: true` carries Feishu restore hints and types the bypass flag.
        let home = try makeFolder("bypass")
        let previousID = UUID()
        let shell = #"/bin/sh -c 'sleep 0.2; printf "\033]133;A\007$ "; read line; printf "\ngot:%s\n" "$line"; sleep 30'"#
        var session = TerminalSessionPreferences.standard
        session.startupCommand = shell
        defaults.set(try JSONEncoder().encode(session), forKey: "terminalSession")

        let record = SessionRestoreSnapshot.Session(
            name: "",
            cwd: home,
            tabs: [
                .init(
                    label: nil,
                    layout: .pane(
                        .init(
                            cwd: home,
                            label: nil,
                            agent: .init(agent: "claude", sessionID: id, skipPermissions: true),
                            previousPaneID: previousID
                        )
                    ),
                    floating: [],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )
        let roundTripped = try roundTrip(record)
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.restore(roundTripped), 1)
        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(pane.restoredFromPaneID, previousID)
        XCTAssertEqual(pane.restoredAgentSessionKey, "claude:\(id)")
        XCTAssertEqual(pane.restoredAgent, .init(agent: "claude", sessionID: id, skipPermissions: true))

        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("got:") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            pane.captureTail(maxRows: 24).contains("got:claude --dangerously-skip-permissions --resume \(id)"),
            pane.captureTail(maxRows: 24)
        )
    }

    func testProcessGroupArgDetectionFindsPermissionBypassFlagsInLiveChild() throws {
        let bypassProc = Process()
        bypassProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        bypassProc.arguments = [
            "-c",
            "sleep 30",
            "claude",
            "--dangerously-skip-permissions",
            "--permission-mode",
            "bypass_permissions"
        ]
        try bypassProc.run()
        defer {
            bypassProc.terminate()
            bypassProc.waitUntilExit()
        }

        let plainProc = Process()
        plainProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        plainProc.arguments = ["-c", "sleep 30", "claude", "--resume", "abc123"]
        try plainProc.run()
        defer {
            plainProc.terminate()
            plainProc.waitUntilExit()
        }

        let bypassPID = bypassProc.processIdentifier
        let plainPID = plainProc.processIdentifier

        XCTAssertTrue(CodingAgent.claude.hasPermissionBypassArgument(pid: bypassPID, foregroundGroup: 0))
        XCTAssertTrue(CodingAgent.agy.hasPermissionBypassArgument(pid: bypassPID, foregroundGroup: 0))
        XCTAssertTrue(CodingAgent.traex.hasPermissionBypassArgument(pid: bypassPID, foregroundGroup: 0))
        XCTAssertFalse(CodingAgent.codex.hasPermissionBypassArgument(pid: bypassPID, foregroundGroup: 0))
        XCTAssertFalse(CodingAgent.claude.hasPermissionBypassArgument(pid: plainPID, foregroundGroup: 0))
        XCTAssertFalse(CodingAgent.traex.hasPermissionBypassArgument(pid: plainPID, foregroundGroup: 0))

        // Verify `flag=value` syntax is matched as well.
        let eqProc = Process()
        eqProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        eqProc.arguments = ["-c", "sleep 30", "claude", "--permission-mode=bypassPermissions"]
        try eqProc.run()
        defer {
            eqProc.terminate()
            eqProc.waitUntilExit()
        }
        XCTAssertTrue(CodingAgent.claude.hasPermissionBypassArgument(pid: eqProc.processIdentifier, foregroundGroup: 0))
    }

    func testSanitizeAndBuildResumeCommandsPreservesAllReusableFlagsPerAgent() {
        let id = "123e4567-e89b-42d3-a456-426614174000"

        // Claude: keeps model, effort, permission-mode, variadic add-dir/allowedTools, chrome, debug,
        // verbose, agent, mcp-config; strips session-selection, print, worktree, and positional prompts.
        let claudeRaw = [
            "--dangerously-skip-permissions",
            "--model", "opus",
            "--effort", "high",
            "--permission-mode", "plan",
            "--add-dir", "/Users/me/My Project", "/tmp/shared",
            "--allowedTools", "Bash(git *)", "Edit",
            "--mcp-config", "mcp.json",
            "--chrome",
            "--agent", "reviewer",
            "--debug=!hooks,!mcp",
            "--verbose",
            "--resume", "old-session-id",
            "-r", "another-old-id",
            "-c",
            "--continue",
            "--fork-session",
            "--session-id", "deadbeef",
            "-p",
            "--worktree", "feat-x",
            "--output-format", "stream-json",
            "--",
            "fix the bug"
        ]
        XCTAssertEqual(
            CodingAgent.claude.resumeCommand(sessionID: id, arguments: claudeRaw, skipPermissions: true),
            "claude --dangerously-skip-permissions --model opus --effort high --permission-mode plan " +
            "--add-dir '/Users/me/My Project' /tmp/shared --allowedTools 'Bash(git *)' Edit " +
            "--mcp-config mcp.json --chrome --agent reviewer --debug='!hooks,!mcp' --verbose --resume \(id)"
        )

        // Codex: keeps -m, repeatable -c (TOML values), -p (profile!), -s, -a, --yolo, --add-dir,
        // --search, --no-alt-screen; strips `resume`, old session ID, --last, --all, -i images, --worktree, prompt.
        let codexRaw = [
            "resume",
            "old-thread-id",
            "--last",
            "--all",
            "-m", "gpt-6.1-sol",
            "-c", #"model_reasoning_effort="xhigh""#,
            "-c", "service_tier=priority",
            "-p", "work",
            "-s", "danger-full-access",
            "-a", "never",
            "--yolo",
            "--add-dir", "/extra dir",
            "--search",
            "--no-alt-screen",
            "-i", "img1.png", "img2.png",
            "--worktree",
            "continue working on it"
        ]
        XCTAssertEqual(
            CodingAgent.codex.resumeCommand(sessionID: id, arguments: codexRaw, skipPermissions: true),
            #"codex resume -m gpt-6.1-sol -c 'model_reasoning_effort="xhigh"' -c service_tier=priority "# +
            #"-p work -s danger-full-access -a never --yolo --add-dir '/extra dir' --search --no-alt-screen \#(id)"#
        )

        // TRAE CLI: keeps --permission-mode, -m, -c, -p, -y, --allowed-tool, --add-dir;
        // drops root-only --shell-tool-timeout (incompatible with `traex resume`), --last, -w, -i, prompt.
        let traexRaw = [
            "resume",
            "old-id",
            "--permission-mode", "bypass_permissions",
            "-m", "doubao-code",
            "-c", "foo=bar",
            "-p", "fast",
            "--allowed-tool", "Bash(swift test*)",
            "--add-dir", "/tmp/a",
            "--shell-tool-timeout", "120s",
            "--last",
            "-w", "wt1",
            "-i", "shot.png",
            "initial prompt"
        ]
        XCTAssertEqual(
            CodingAgent.traex.resumeCommand(sessionID: id, arguments: traexRaw, skipPermissions: true),
            "traex resume --permission-mode bypass_permissions -m doubao-code -c foo=bar -p fast " +
            "--allowed-tool 'Bash(swift test*)' --add-dir /tmp/a \(id)"
        )

        // agy: supports both `--flag` and Go single-dash `-flag`, keeps model/effort/mode/add-dir/project/remote-agent;
        // strips --conversation, -c, --continue, -i, -p, --new-project, print-mode flags.
        let agyRaw = [
            "-dangerously-skip-permissions",
            "-model", "gemini-4-carbon",
            "--effort=high",
            "--mode", "auto",
            "--add-dir", "/workspace/extra",
            "--project", "proj-1",
            "--remote-agent",
            "--conversation", "old-conv-id",
            "-c",
            "-i", "do this now",
            "-p", "one-shot",
            "--new-project",
            "leftover prompt"
        ]
        XCTAssertEqual(
            CodingAgent.agy.resumeCommand(sessionID: id, arguments: agyRaw, skipPermissions: true),
            "agy --dangerously-skip-permissions --model gemini-4-carbon --effort=high --mode auto " +
            "--add-dir /workspace/extra --project proj-1 --remote-agent --conversation \(id)"
        )

        // Cursor: keeps --yolo, parameterized bracket model (single-quoted for zsh!), --mode, --approve-mcps,
        // --trust, --add-dir; strips --api-key and -H/--header secrets, --resume, --continue, -p, -w, prompt.
        let cursorRaw = [
            "--yolo",
            "--model", "claude-opus-4-8[context=1m,effort=high]",
            "--mode", "plan",
            "--approve-mcps",
            "--trust",
            "--add-dir", "/tmp/lib",
            "--api-key", "sk-super-secret",
            "-H", "Authorization: Bearer secret",
            "--resume", "old-chat-id",
            "--continue",
            "-p",
            "-w", "feat",
            "fix bugs"
        ]
        XCTAssertEqual(
            CodingAgent.cursor.resumeCommand(sessionID: id, arguments: cursorRaw, skipPermissions: true),
            "cursor-agent --yolo --model 'claude-opus-4-8[context=1m,effort=high]' --mode plan " +
            "--approve-mcps --trust --add-dir /tmp/lib --resume \(id)"
        )
    }

    func testResumeArgumentsShellQuotingAndSecurityFiltering() {
        let id = "123e4567-e89b-42d3-a456-426614174000"

        // Single quotes and shell metacharacters are safely quoted, never executed.
        let tricky = [
            "--model", "it's; $(whoami)",
            "--system-prompt", "be `helpful` & direct",
            "--tools", "",
            "--future-flag=ok",
            "--future-bool",
            "--secret-token=should-drop",
            "--model", "bad\nrm -rf /"
        ]
        let cmd = CodingAgent.claude.resumeCommand(sessionID: id, arguments: tricky)
        XCTAssertEqual(
            cmd,
            "claude --model 'it'\\''s; $(whoami)' --system-prompt 'be `helpful` & direct' " +
            "--tools '' --future-flag=ok --future-bool --resume \(id)"
        )

        // Leading '=' in a value must be quoted (zsh `=cmd` expansion).
        XCTAssertEqual(CodingAgent.shellQuoteArgument("=ls"), "'=ls'")
        XCTAssertEqual(CodingAgent.shellQuoteArgument("--model=opus"), "--model=opus")
        XCTAssertEqual(CodingAgent.shellQuoteArgument("--model=a b"), "--model='a b'")

        // Wrapper runtime extraction (`cursor-agent` exec -a node prelude & npm `node cli.js`).
        XCTAssertEqual(
            CodingAgent.cursor.extractCLIArguments(
                execPath: "/Users/me/.local/share/cursor-agent/versions/2026/node",
                argv: [
                    "cursor-agent",
                    "--use-system-ca",
                    "/Users/me/.local/share/cursor-agent/versions/2026/index.js",
                    "--yolo",
                    "--model", "gpt-5"
                ]
            ),
            ["--yolo", "--model", "gpt-5"]
        )
        XCTAssertEqual(
            CodingAgent.claude.extractCLIArguments(
                execPath: "/opt/homebrew/bin/node",
                argv: [
                    "node",
                    "--no-warnings",
                    "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js",
                    "--model", "opus",
                    "--effort", "max"
                ]
            ),
            ["--model", "opus", "--effort", "max"]
        )
        // Unrelated `sh -c` or unrelated node process returns nil.
        XCTAssertNil(
            CodingAgent.claude.extractCLIArguments(
                execPath: "/bin/sh",
                argv: ["/bin/sh", "-c", "sleep 30", "claude", "--model", "opus"]
            )
        )
        XCTAssertNil(
            CodingAgent.claude.extractCLIArguments(
                execPath: "/opt/homebrew/bin/node",
                argv: ["node", "/tmp/my-dev-server.js", "--model", "opus"]
            )
        )
    }

    /// Cursor's launcher runs `exec -a "$0" "$DIR/node" --disable-sigusr1 --use-system-ca "$DIR/index.js" "$@"`,
    /// so the agent's own process carries Node's flags before the user's (argv read from a live
    /// `cursor-agent` 2026.12.04). Only the user's flags may come back in the resume command: cursor-agent
    /// exits with "unknown option '--disable-sigusr1'".
    func testCursorResumeKeepsOnlyTheUsersFlagsFromTheNodePrelude() {
        let id = "782f645b-d364-4f02-b531-34f099d7ab64"
        let version = "/Users/me/.local/share/cursor-agent/versions/2026.12.04-3564be9"
        let wrapper = [
            "/Users/me/.local/bin/cursor-agent",
            "--disable-sigusr1", "--use-system-ca",
            "\(version)/index.js",
            "--yolo", "--resume", id
        ]
        let cliArgs = CodingAgent.cursor.extractCLIArguments(execPath: "\(version)/node", argv: wrapper)
        XCTAssertEqual(cliArgs, ["--yolo", "--resume", id])
        XCTAssertEqual(CodingAgent.extractSessionID(fromCLIArguments: cliArgs ?? [], for: .cursor), id)
        let captured = CodingAgent.sanitizeResumeArguments(cliArgs ?? [], for: .cursor)
        XCTAssertEqual(captured, ["--yolo"])
        XCTAssertEqual(
            CodingAgent.cursor.resumeCommand(sessionID: id, arguments: captured, skipPermissions: true),
            "cursor-agent --yolo --resume \(id)"
        )

        // A Node flag Fugue does not know yet still stops at the launcher's script.
        XCTAssertEqual(
            CodingAgent.cursor.extractCLIArguments(
                execPath: "\(version)/node",
                argv: ["agent", "--some-future-node-flag", "--use-system-ca", "\(version)/index.js",
                       "--model", "gpt-5", "--plan"]
            ),
            ["--model", "gpt-5", "--plan"]
        )

        // The worker child Cursor starts in the same process group holds no user flags.
        let worker = CodingAgent.cursor.extractCLIArguments(
            execPath: "\(version)/node",
            argv: ["\(version)/node", "\(version)/index.js", "worker-server"]
        )
        XCTAssertEqual(worker, ["worker-server"])
        XCTAssertEqual(CodingAgent.sanitizeResumeArguments(worker ?? [], for: .cursor), [])

        // Snapshots saved before the fix hold the bad flag; the resume command drops it.
        XCTAssertEqual(
            CodingAgent.cursor.resumeCommand(
                sessionID: id, arguments: ["--disable-sigusr1", "--yolo"], skipPermissions: true
            ),
            "cursor-agent --yolo --resume \(id)"
        )
        XCTAssertEqual(
            SessionRestoreSnapshot.Agent(
                agent: "cursor", sessionID: id, skipPermissions: true, arguments: ["--disable-sigusr1", "--yolo"]
            ).resumeCommand,
            "cursor-agent --yolo --resume \(id)"
        )
        // cursor-agent rejects any option its `--help` does not list, so unknown flags are dropped.
        XCTAssertEqual(
            CodingAgent.sanitizeResumeArguments(
                ["--future-bool", "--future=1", "--model", "sonnet-4", "--sandbox", "disabled", "--trust"],
                for: .cursor
            ),
            ["--model", "sonnet-4", "--sandbox", "disabled", "--trust"]
        )
    }

    /// Claude and agy forward unknown long flags, but never a Node runtime flag.
    func testUnknownFlagForwardingSkipsNodeRuntimeFlags() {
        XCTAssertEqual(
            CodingAgent.sanitizeResumeArguments(
                ["--disable-sigusr1", "--use-system-ca", "--no-warnings", "--future-bool", "--model", "opus"],
                for: .claude
            ),
            ["--future-bool", "--model", "opus"]
        )
        XCTAssertEqual(
            CodingAgent.sanitizeResumeArguments(["--disable-sigusr1", "--model", "gemini-4"], for: .agy),
            ["--model", "gemini-4"]
        )
        // agy's `-r` and `--resume` are aliases of `--conversation`: the old ID never comes back.
        let id = "123e4567-e89b-42d3-a456-426614174000"
        XCTAssertEqual(CodingAgent.sanitizeResumeArguments(["--resume=old", "-r", "old", "--sandbox"], for: .agy), ["--sandbox"])
        XCTAssertEqual(CodingAgent.extractSessionID(fromCLIArguments: ["-r", id], for: .agy), id)
        XCTAssertEqual(CodingAgent.extractSessionID(fromCLIArguments: ["--resume=\(id)"], for: .agy), id)
    }

    func testCodexSanitizeResumeArgumentsDropsHostedRemoteFlags() {
        let raw = [
            "--remote", "ws://127.0.0.1:51626",
            "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN",
            "-C", "/tmp/work",
            "-c", "check_for_update_on_startup=false",
            "-m", "gpt-5.4",
            "-c", "model_reasoning_effort=\"high\"",
            "--dangerously-bypass-approvals-and-sandbox",
            "--remote=ws://127.0.0.1:9999",
            "--remote-auth-token-env=FUGUE_APP_SERVER_TOKEN",
        ]
        let sanitized = CodingAgent.sanitizeResumeArguments(raw, for: .codex)
        XCTAssertEqual(
            sanitized,
            [
                "-C", "/tmp/work",
                "-c", "check_for_update_on_startup=false",
                "-m", "gpt-5.4",
                "-c", "model_reasoning_effort=\"high\"",
                "--dangerously-bypass-approvals-and-sandbox",
            ]
        )
        XCTAssertFalse(sanitized.contains(where: { $0.hasPrefix("--remote") }))
    }

    func testCaptureResumeArgumentsFromLiveProcessAndRestoreTyping() throws {
        let dir = try makeFolder("live-args")
        let fakeClaude = URL(fileURLWithPath: dir).appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let proc = Process()
        proc.executableURL = fakeClaude
        proc.arguments = [
            "--dangerously-skip-permissions",
            "--model", "opus",
            "--effort", "high",
            "--add-dir", "/tmp/dir with spaces",
            "--resume", "stale-id",
            "ignore initial prompt"
        ]
        try proc.run()
        defer {
            proc.terminate()
            proc.waitUntilExit()
        }

        let captured = CodingAgent.claude.captureResumeArguments(pid: proc.processIdentifier, foregroundGroup: 0)
        XCTAssertEqual(
            captured,
            ["--dangerously-skip-permissions", "--model", "opus", "--effort", "high", "--add-dir", "/tmp/dir with spaces"]
        )

        // End-to-end snapshot round-trip + WorkspaceModel.restore typing the full reconstructed command.
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let shell = #"/bin/sh -c 'sleep 0.2; printf "\033]133;A\007$ "; read line; printf "\ngot:%s\n" "$line"; sleep 30'"#
        var session = TerminalSessionPreferences.standard
        session.startupCommand = shell
        defaults.set(try JSONEncoder().encode(session), forKey: "terminalSession")

        let record = SessionRestoreSnapshot.Session(
            name: "",
            cwd: dir,
            tabs: [
                .init(
                    label: nil,
                    layout: .pane(
                        .init(
                            cwd: dir,
                            label: nil,
                            agent: .init(
                                agent: "claude",
                                sessionID: id,
                                skipPermissions: true,
                                arguments: captured
                            )
                        )
                    ),
                    floating: [],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )
        let roundTripped = try roundTrip(record)
        let model = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.restore(roundTripped), 1)
        let pane = try XCTUnwrap(model.focusedPane)
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("got:") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let expected = "got:claude --dangerously-skip-permissions --model opus --effort high --add-dir '/tmp/dir with spaces' --resume \(id)"
        XCTAssertTrue(pane.captureTail(maxRows: 24).contains(expected), pane.captureTail(maxRows: 24))
    }

    func testArgvSessionIDFallbackAndClaudeProjectDirectoryEncoding() throws {
        let id = "35c709c7-8cba-48a2-90c4-b709b283a586"

        // 1. Pure `extractSessionID` across all 5 resumable CLIs (including negative cases).
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["--dangerously-skip-permissions", "--model", "opus", "--resume", id], for: .claude),
            id
        )
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["-r=\(id)", "--verbose"], for: .claude),
            id
        )
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["--session-id", id], for: .claude),
            id
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["--continue", "--model", "opus"], for: .claude)
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["--resume", "--model", "opus"], for: .claude)
        )

        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["resume", "-m", "gpt-6.1-sol", "-c", "foo=bar", id], for: .codex),
            id
        )
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["-m", "o3", "resume", id], for: .codex),
            id
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["resume", "--last"], for: .codex)
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["fork", id], for: .codex)
        )

        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["resume", "--permission-mode", "bypass_permissions", id], for: .traex),
            id
        )
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["--resume=\(id)"], for: .traex),
            id
        )

        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["-model", "gemini-4-carbon", "-conversation", id], for: .agy),
            id
        )
        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["--conversation=\(id)", "--dangerously-skip-permissions"], for: .agy),
            id
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["--continue"], for: .agy)
        )

        XCTAssertEqual(
            CodingAgent.extractSessionID(fromCLIArguments: ["--yolo", "--resume", id], for: .cursor),
            id
        )
        XCTAssertNil(
            CodingAgent.extractSessionID(fromCLIArguments: ["--continue"], for: .cursor)
        )

        // 2. Live process `argv` fallback recovers session ID even when no `~/.claude/sessions/<pid>.json` exists.
        let dir = try makeFolder("argv-fallback")
        let fakeClaude = URL(fileURLWithPath: dir).appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let proc = Process()
        proc.executableURL = fakeClaude
        proc.arguments = ["--dangerously-skip-permissions", "--model", "opus", "--resume", id]
        try proc.run()
        defer {
            proc.terminate()
            proc.waitUntilExit()
        }

        let fallback = CodingAgent.locateSessionFromProcessArguments(
            programName: "claude",
            pid: proc.processIdentifier,
            foregroundGroup: 0
        )
        XCTAssertEqual(fallback?.agent, .claude)
        XCTAssertEqual(fallback?.sessionID, id)

        // Unrelated shell process never produces a false fallback.
        let shellProc = Process()
        shellProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        shellProc.arguments = ["-c", "sleep 30", "claude", "--resume", id]
        try shellProc.run()
        defer {
            shellProc.terminate()
            shellProc.waitUntilExit()
        }
        XCTAssertNil(
            CodingAgent.locateSessionFromProcessArguments(
                programName: "zsh",
                pid: shellProc.processIdentifier,
                foregroundGroup: 0
            )
        )

        // 3. Claude project directory encoding handles spaces, underscores, and dots identically to Claude Code.
        let configDir = URL(fileURLWithPath: dir).appendingPathComponent(".claude", isDirectory: true)
        let spacedAndUnderscored = "/Users/developer/Library/Application Support/atlas_service/v1.0"
        let projectDirs = ClaudeAgentAdapter.projectDirectories(cwd: spacedAndUnderscored, configDirectory: configDir)
        XCTAssertEqual(
            projectDirs.first?.lastPathComponent,
            "-Users-developer-Library-Application-Support-atlas-service-v1-0"
        )
        let mirrorPath = "/Users/developer/repos/auto/.mirrors/org__AtlasSDK"
        let mirrorDirs = ClaudeAgentAdapter.projectDirectories(cwd: mirrorPath, configDirectory: configDir)
        XCTAssertEqual(
            mirrorDirs.first?.lastPathComponent,
            "-Users-developer-repos-auto--mirrors-org--AtlasSDK"
        )
    }

    func testPaneCaptureReadsLiveAgentSessionArgsAndCwdFromSingleSnapshot() throws {
        let dir = try makeFolder("pane-capture-single-snapshot")
        let fakeClaude = URL(fileURLWithPath: dir).appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let id = "88a1c9d0-1234-4b56-89ab-cdef01234567"
        let launch = TerminalLaunchCommand(arguments: [
            fakeClaude.path,
            "--dangerously-skip-permissions",
            "--model", "opus",
            "--resume", id
        ])
        let pane = try TerminalPane(cwd: dir, launchCommand: launch)
        defer { pane.close() }

        pollUntil(timeout: 4, pollInterval: 0.02) {
            pane.liveForegroundProcessAndDirectoryForCapture() != nil
        }

        let captured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertEqual(
            URL(fileURLWithPath: captured.cwd).resolvingSymlinksInPath().path,
            URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
        )
        XCTAssertEqual(captured.agent?.agent, CodingAgent.claude.rawValue)
        XCTAssertEqual(captured.agent?.sessionID, id)
        XCTAssertEqual(captured.agent?.skipPermissions, true)
        XCTAssertEqual(captured.agent?.arguments, ["--dangerously-skip-permissions", "--model", "opus"])
    }

    func testSessionRestorePersistsAndSeedsRestoredTitleForInactiveAgentTabs() throws {
        let home = try makeFolder("restore-title-home")
        let idA = "0b5e6a1c-1d2e-4f00-9abc-def012345678"
        let idB = "1c6f7b2d-2e3f-4a11-8bcd-ef0123456789"

        // 1. Legacy snapshot without `restoredTitle` still decodes cleanly.
        let legacyJSON = """
        {
          "cwd": "\(home)",
          "agent": { "agent": "codex", "sessionID": "\(idA)" }
        }
        """
        let legacyPane = try JSONDecoder().decode(SessionRestoreSnapshot.Pane.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyPane.restoredTitle)

        // 2. Restorable title filter accepts meaningful session titles and rejects shells/generic names.
        XCTAssertEqual(
            TerminalAgentTitleCoordinator.restorableAgentTitle("  Fix Background Tab Restore  ", for: .codex),
            "Fix Background Tab Restore"
        )
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("Codex", for: .codex))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("TRAE", for: .traex))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("Claude Code", for: .claude))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("✳ Claude Code", for: .claude))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("Antigravity", for: .agy))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("Cursor", for: .cursor))
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("Grok Build", for: .cursor), "Cursor's CLI calls itself Grok Build")
        XCTAssertNil(TerminalAgentTitleCoordinator.restorableAgentTitle("zsh", for: .codex))

        // 3. Restoring a session with an inactive background agent tab seeds its title immediately
        //    (before the tab is ever activated) and preserves `<title> <gray path>` via `titlePath`.
        let record = SessionRestoreSnapshot.Session(
            name: "Work",
            cwd: home,
            tabs: [
                .init(
                    label: nil,
                    layout: .pane(.init(
                        cwd: home,
                        label: nil,
                        agent: .init(agent: "codex", sessionID: idA),
                        restoredTitle: "Background Codex Thread"
                    )),
                    floating: [],
                    focusedPane: 0
                ),
                .init(
                    label: nil,
                    layout: .pane(.init(
                        cwd: home,
                        label: nil,
                        agent: .init(agent: "claude", sessionID: idB),
                        restoredTitle: "Active Claude Thread"
                    )),
                    floating: [],
                    focusedPane: 0
                ),
                .init(
                    label: nil,
                    layout: .pane(.init(
                        cwd: home,
                        label: nil,
                        agent: nil,
                        restoredTitle: "Should Ignore Without Agent"
                    )),
                    floating: [],
                    focusedPane: 0
                ),
            ],
            selectedTab: 1
        )
        let roundTripped = try roundTrip(record)
        let model = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.restore(roundTripped), 3)

        guard case .terminal(let bgID) = model.tabs[0].layout,
              case .terminal(let activeID) = model.tabs[1].layout,
              case .terminal(let plainID) = model.tabs[2].layout else {
            return XCTFail("Expected single-pane restored tabs")
        }
        let bgPane = try XCTUnwrap(model.panes[bgID])
        let activePane = try XCTUnwrap(model.panes[activeID])
        let plainPane = try XCTUnwrap(model.panes[plainID])

        // Tab 0 is NOT selected (background), yet its title and directory path are already restored!
        XCTAssertEqual(model.selectedTab, model.tabs[1].id)
        XCTAssertEqual(bgPane.title, "Background Codex Thread")
        XCTAssertEqual(bgPane.displayTitle, "Background Codex Thread")
        XCTAssertEqual(bgPane.titlePath, bgPane.displayPath)
        XCTAssertTrue(bgPane.hasRestoredTitleSeed)

        XCTAssertEqual(activePane.title, "Active Claude Thread")
        XCTAssertEqual(activePane.titlePath, activePane.displayPath)

        // Plain shell tab without an agent must never seed a stale title.
        XCTAssertFalse(plainPane.hasRestoredTitleSeed)
        XCTAssertNotEqual(plainPane.title, "Should Ignore Without Agent")

        // 4. Capturing a live agent pane with a reported title persists `restoredTitle`.
        let fakeClaude = URL(fileURLWithPath: home).appendingPathComponent("claude")
        try "#!/bin/sh\nprintf '\\033]0;✳ Restore Title Persistence\\007'\nsleep 30\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)
        let livePane = try TerminalPane(cwd: home, launchCommand: TerminalLaunchCommand(arguments: [fakeClaude.path, "--resume", idB]))
        defer { livePane.close() }
        pollUntil(timeout: 4, pollInterval: 0.02) {
            livePane.title == "Restore Title Persistence" && livePane.titleIsReported
        }
        let captured = SessionRestoreSnapshot.Pane.capture(livePane)
        XCTAssertEqual(captured.agent?.agent, CodingAgent.claude.rawValue)
        XCTAssertEqual(captured.agent?.sessionID, idB)
        XCTAssertEqual(captured.restoredTitle, "Restore Title Persistence")
    }

    func testTypeAtFirstPromptSurvivesSlowShellStartupBeyondFallback() throws {
        setenv("SHELL", "/bin/zsh", 1)
        let dir = try makeFolder("slow-zsh-startup")
        let fakeZdot = try makeFolder("slow-zsh-zdot")

        try "sleep 1.2\n".write(
            to: URL(fileURLWithPath: fakeZdot).appendingPathComponent(".zshenv"),
            atomically: true,
            encoding: .utf8
        )
        let fakeZshrc = """
        echo ">> .zshrc cfg loaded! <<"
        claude() { echo "SLOW_ZSH_RESUMED:$*"; sleep 30; }
        """
        try fakeZshrc.write(
            to: URL(fileURLWithPath: fakeZdot).appendingPathComponent(".zshrc"),
            atomically: true,
            encoding: .utf8
        )

        let origZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", fakeZdot, 1)
        setenv("HISTFILE", "/dev/null", 1)
        defer {
            if let origZdot { setenv("ZDOTDIR", origZdot, 1) } else { unsetenv("ZDOTDIR") }
            unsetenv("HISTFILE")
        }

        let id = "11111111-1111-4111-8111-111111111111"
        let pane = try TerminalPane(cwd: dir, deferredStartup: true)
        defer { pane.close() }
        pane.typeAtFirstPrompt("claude --resume \(id)", fallback: 0.4)

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("SLOW_ZSH_RESUMED:--resume \(id)") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            pane.captureTail(maxRows: 24).contains("SLOW_ZSH_RESUMED:--resume \(id)"),
            "Resume command should still fire after a slow shell init exceeds fallback: \(pane.captureTail(maxRows: 24))"
        )
        XCTAssertNotNil(pane.firstPromptInputSentAt)
        XCTAssertFalse(pane.hasPendingFirstPromptInput)
    }

    func testTypeAtFirstPromptSurvivesDelayedDeferredPTYStartupBeyondFallback() throws {
        setenv("SHELL", "/bin/zsh", 1)
        let dir = try makeFolder("delayed-pty-startup")
        let fakeZdot = try makeFolder("delayed-pty-zdot")

        let fakeZshrc = """
        claude() { echo "DELAYED_PTY_RESUMED:$*"; sleep 30; }
        """
        try fakeZshrc.write(
            to: URL(fileURLWithPath: fakeZdot).appendingPathComponent(".zshrc"),
            atomically: true,
            encoding: .utf8
        )

        let origZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", fakeZdot, 1)
        setenv("HISTFILE", "/dev/null", 1)
        defer {
            if let origZdot { setenv("ZDOTDIR", origZdot, 1) } else { unsetenv("ZDOTDIR") }
            unsetenv("HISTFILE")
        }

        let slowStartup = PTYStartup { request in
            Thread.sleep(forTimeInterval: 1.0)
            return PTYStartup.launch(request)
        }
        let id = "22222222-2222-4222-8222-222222222222"
        let pane = try TerminalPane(cwd: dir, deferredStartup: true, startup: slowStartup)
        defer { pane.close() }
        pane.typeAtFirstPrompt("claude --resume \(id)", fallback: 0.4)

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("DELAYED_PTY_RESUMED:--resume \(id)") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            pane.captureTail(maxRows: 24).contains("DELAYED_PTY_RESUMED:--resume \(id)"),
            "Fallback timer must wait for PTY attach instead of dropping input while starting: \(pane.captureTail(maxRows: 24))"
        )
        XCTAssertNotNil(pane.firstPromptInputSentAt)
        XCTAssertFalse(pane.hasPendingFirstPromptInput)
    }

    func testTypeAtFirstPromptCancelledByUserInputBeforePrompt() throws {
        setenv("SHELL", "/bin/zsh", 1)
        let dir = try makeFolder("user-input-cancels")
        let fakeZdot = try makeFolder("user-input-zdot")

        try "sleep 0.8\n".write(
            to: URL(fileURLWithPath: fakeZdot).appendingPathComponent(".zshenv"),
            atomically: true,
            encoding: .utf8
        )
        let fakeZshrc = """
        claude() { echo "SHOULD_NOT_RUN:$*"; sleep 30; }
        """
        try fakeZshrc.write(
            to: URL(fileURLWithPath: fakeZdot).appendingPathComponent(".zshrc"),
            atomically: true,
            encoding: .utf8
        )

        let origZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", fakeZdot, 1)
        setenv("HISTFILE", "/dev/null", 1)
        defer {
            if let origZdot { setenv("ZDOTDIR", origZdot, 1) } else { unsetenv("ZDOTDIR") }
            unsetenv("HISTFILE")
        }

        let pane = try TerminalPane(cwd: dir, deferredStartup: true)
        defer { pane.close() }
        pane.typeAtFirstPrompt("claude --resume 33333333-3333-4333-8333-333333333333", fallback: 0.3)
        XCTAssertTrue(pane.hasPendingFirstPromptInput)

        // User explicitly types into the pane before the first prompt arrives.
        pane.send(Data("echo MANUAL_TYPED\r".utf8), userInitiated: true)
        XCTAssertFalse(pane.hasPendingFirstPromptInput)

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline, !pane.captureTail(maxRows: 24).contains("MANUAL_TYPED") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertFalse(pane.captureTail(maxRows: 24).contains("SHOULD_NOT_RUN"))
        XCTAssertNil(pane.firstPromptInputSentAt)
    }

    func testCapturePreservesPendingRestoredAgentWhenQuitOccursBeforeAgentStarts() throws {
        let dir = try makeFolder("capture-pending-restore")
        let id = "44444444-4444-4444-8444-444444444444"
        let savedAgent = SessionRestoreSnapshot.Agent(
            agent: CodingAgent.claude.rawValue,
            sessionID: id,
            skipPermissions: true,
            arguments: ["--dangerously-skip-permissions", "--model", "opus"]
        )
        // Shell stalls before emitting a prompt (simulating TCC prompt or slow init).
        let stallCommand = #"/bin/sh -c 'sleep 30'"#
        var prefs = TerminalSessionPreferences.standard
        prefs.startupCommand = stallCommand
        defaults.set(try JSONEncoder().encode(prefs), forKey: "terminalSession")

        let record = SessionRestoreSnapshot.Session(
            name: "Agent",
            cwd: dir,
            tabs: [
                .init(
                    label: "Claude Code",
                    layout: .pane(.init(
                        cwd: dir,
                        label: nil,
                        agent: savedAgent,
                        restoredTitle: "Pending Claude Session"
                    )),
                    floating: [],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )

        let model = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.restore(record), 1)
        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(pane.hasPendingFirstPromptInput)
        XCTAssertTrue(pane.restoredOnLaunch)

        // Quitting and capturing before the agent could start must keep the pending agent & title.
        let capturedPending = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertEqual(capturedPending.agent, savedAgent)
        XCTAssertEqual(capturedPending.restoredTitle, "Pending Claude Session")

        // Once the user actively types into the pane, do not resurrect the old pending agent.
        pane.send(Data("ls\r".utf8), userInitiated: true)
        let capturedAfterUserInput = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(capturedAfterUserInput.agent)
    }

    // MARK: - The server going away

    private func fugueServerBinary() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    /// A stand-in for Claude Code: `tail` copied as `claude`, so the kernel and Fugue name it
    /// `claude`, kept running by `-f /dev/null` whatever arguments follow.
    private func makeStandInClaude() throws -> String {
        let path = try makeFolder("stand-in") + "/claude"
        try FileManager.default.copyItem(atPath: "/usr/bin/tail", toPath: path)
        // A moved platform binary only runs signed again.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw XCTSkip("codesign could not sign the stand-in agent") }
        return path
    }

    private struct HostedSession {
        let delegate: AppDelegate
        let client: FugueServerClient
        let pane: TerminalPane
        let claude: String
        let server: Process
        /// Stops the server as the menu bar helper's Stop Server does: `server.shutdown` from another client.
        let stopServerLikeTheHelper: () -> Void
        /// The helper's `server.shutdown` alone, returning at once: the caller keeps the main run loop
        /// turning, as the Terminal's does while the helper stops the server.
        let askServerToStopLikeTheHelper: () -> Void
    }

    /// A Fugue window showing one session of a scratch fugue-server (its shell a plain `sh`), with
    /// Restore on Launch on.
    private func withHostedSession(_ body: (HostedSession) throws -> Void) throws {
        guard let serverBin = fugueServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let claude = try makeStandInClaude()
        let home = try makeFolder("hosted")
        let stateDir = URL(fileURLWithPath: "/tmp/fg-sr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: serverBin)
        server.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                            "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        // Terminals the server starts itself (no PTY holders): a stop or restart ends them, which is
        // what these tests are about. Holders are `InstallCatchUpLiveTests`'.
        var environment = ProcessInfo.processInfo.environment
        environment["FUGUE_PTY_HOLDERS"] = "0"
        environment["FUGUE_CODEX_APP_SERVER"] = "0"
        server.environment = environment
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(pollUntil(timeout: 5) { client.tryConnect() })
        defer { client.disconnect() }

        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let dto = try client.createSession(label: "agents", cwd: home, command: ["/bin/sh"])
        let model = delegate.makeServerModel(dto, client: client, store: WorkspaceSessionStore(), cwd: home)
        delegate.register(WorkspaceWindow(model: model))
        defer {
            delegate.sessionAutosave.stop()
            for window in Array(delegate.windows) { window.close() }
        }
        let pane = try XCTUnwrap(model.focusedPane)
        waitUntil("the server's shell is up") { pane.hostsProcessesOnThisMac }
        func askServerToStop() {
            let helper = FugueServerClient(stateDirectory: stateDir)
            if helper.tryConnect() {
                try? helper.requestServerShutdown()
                helper.disconnect()
            }
        }
        try body(HostedSession(delegate: delegate, client: client, pane: pane, claude: claude, server: server, stopServerLikeTheHelper: {
            askServerToStop()
            server.waitUntilExit()
            waitUntil("Fugue sees the server gone") { !client.isConnected }
        }, askServerToStopLikeTheHelper: askServerToStop))
    }

    /// Runs the stand-in agent as the foreground job of the pane's shell, as typing `claude --resume`
    /// does; returns its process group once a save would find it.
    @discardableResult
    private func startAgent(in session: HostedSession, sessionID: String) -> Int32 {
        let line = "set -m; '\(session.claude)' -f /dev/null --dangerously-skip-permissions --resume \(sessionID)\n"
        XCTAssertTrue(session.pane.send(Data(line.utf8), userInitiated: false))
        waitUntil("the agent runs") { SessionRestoreSnapshot.Pane.capture(session.pane).agent?.sessionID == sessionID }
        return session.pane.liveForegroundProcessAndDirectoryForCapture().foregroundGroup
    }

    /// The conversation each saved pane resumes, in order.
    private func savedAgentIDs() -> [String?] {
        guard let snapshot = SessionRestore.saved(in: defaults) else { return [] }
        var ids: [String?] = []
        _ = snapshot.mappingPanes { pane in
            ids.append(pane.agent?.sessionID)
            return pane
        }
        return ids
    }

    /// 2026-12-13: the menu bar helper's Stop Server ended every agent the server ran, and the
    /// Terminal, quit seconds later, saved its panes again. Their agents' processes were gone, so
    /// the save found none and replaced the snapshot that had them: the next launch reopened shells.
    func testAgentsRunningWhenTheServerStopsAreKeptForTheNextLaunch() throws {
        for killed in [false, true] {
            defaults.removeObject(forKey: SessionRestore.snapshotKey)
            try withHostedSession { session in
                let id = killed ? "ac13c2e9-38ad-4d56-9abc-d40de8fd0cff" : "245570ef-af19-4e8f-945e-ee72b898c836"
                let how = killed ? "killed" : "stopped by the helper"
                let group = startAgent(in: session, sessionID: id)
                session.delegate.autosaveSessions()
                waitUntil("the autosave records the running agent") { self.savedAgentIDs() == [id] }

                if killed {
                    kill(session.server.processIdentifier, SIGKILL)
                    session.server.waitUntilExit()
                    waitUntil("Fugue sees the server gone") { !session.client.isConnected }
                } else {
                    session.stopServerLikeTheHelper()
                }
                waitUntil("the agent ended with the server") { kill(-group, 0) != 0 }
                XCTAssertNil(SessionRestoreSnapshot.Pane.capture(session.pane).agent, "Nothing runs in the pane any more")
                XCTAssertNotNil(session.delegate.windows.first?.model.panes[session.pane.id], "The pane stays in its window")

                session.delegate.autosaveSessions()
                pollUntil(timeout: 0.5) { false }
                XCTAssertEqual(savedAgentIDs(), [id], "An autosave after the server was \(how) keeps the agent")
                XCTAssertNotNil(session.delegate.saveSessionsForRestore())
                XCTAssertEqual(savedAgentIDs(), [id], "Quitting after the server was \(how) keeps the agent")
                XCTAssertEqual(SessionRestore.take(from: defaults)?.resumedAgentPaneIDs, [session.pane.id])
            }
        }
    }

    /// The agents lost on 2026-12-13 had been restored at the previous launch, and each pane had
    /// seen its agent running, so it no longer offered the conversation it was reopened with.
    func testARestoredAgentSeenRunningIsKeptWhenTheServerStops() throws {
        try withHostedSession { session in
            let id = "c2c15065-f495-4554-b9f9-a30c51363840"
            let agent = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true,
                                                     arguments: ["--dangerously-skip-permissions"])
            // What `prepareRestoredPane` leaves on a pane; the resume command is typed below.
            session.pane.restoredAgent = agent
            session.pane.restoredAgentSessionKey = agent.sessionIdentityKey
            session.pane.markRestoredOnLaunch()
            let group = startAgent(in: session, sessionID: id)
            waitUntil("the pane sees its restored agent running") { session.pane.hasObservedRestoredAgentRunning }
            session.delegate.autosaveSessions()
            waitUntil("the autosave records the running agent") { self.savedAgentIDs() == [id] }

            session.stopServerLikeTheHelper()
            waitUntil("the agent ended with the server") { kill(-group, 0) != 0 }
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [id], "Quitting after the server went away keeps the restored agent")
        }
    }

    /// 2026-12-17: Fugue was quit 14 s after restoring on a Mac just rebooted. The agents it had
    /// typed the resume commands for were starting, slowly, and had not yet written what names their
    /// conversation; each pane had seen its agent running, so the save dropped the conversation and
    /// the next launch reopened shells. Until the user uses the pane, only the agent having run and
    /// its shell holding the terminal again means it ended.
    func testARestoredAgentRunningButNotYetNamedKeepsItsConversation() throws {
        try withHostedSession { session in
            let id = "3b6d33af-23dd-4bbe-b16e-59a363faee67"
            let agent = SessionRestoreSnapshot.Agent(agent: "claude", sessionID: id, skipPermissions: true,
                                                     arguments: ["--dangerously-skip-permissions"])
            func restore() {
                session.pane.restoredAgent = agent
                session.pane.restoredAgentSessionKey = agent.sessionIdentityKey
                session.pane.markRestoredOnLaunch()
            }
            /// The stand-in with nothing on its command line that names a conversation.
            func startUnnamedAgent() -> Int32 {
                XCTAssertTrue(session.pane.send(Data("set -m; '\(session.claude)' -f /dev/null\n".utf8), userInitiated: false))
                waitUntil("the pane sees its restored agent running") { session.pane.hasObservedRestoredAgentRunning }
                waitUntil("the agent holds the terminal") {
                    !session.pane.isForegroundInteractiveShell(live: true)
                        && session.pane.liveForegroundProcessAndDirectoryForCapture().program == "claude"
                }
                return session.pane.liveForegroundProcessAndDirectoryForCapture().foregroundGroup
            }

            restore()
            let group = startUnnamedAgent()
            XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(session.pane).agent, agent,
                           "An agent not yet named is the one the pane is reopening")

            // It ended by itself (a conversation that would not open): the shell has the terminal again.
            kill(-group, SIGTERM)
            waitUntil("the shell is back") { kill(-group, 0) != 0 && session.pane.isForegroundInteractiveShell(live: true) }
            XCTAssertNil(SessionRestoreSnapshot.Pane.capture(session.pane).agent, "An agent that ran and ended is not reopened")

            // Used by the user, the pane is an ordinary one again.
            restore()
            let second = startUnnamedAgent()
            XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(session.pane).agent, agent)
            XCTAssertTrue(session.pane.send(Data("x".utf8)))
            XCTAssertNil(SessionRestoreSnapshot.Pane.capture(session.pane).agent, "Input from the user ends the restore")
            kill(-second, SIGKILL)
        }
    }

    /// 2026-12-17: the menu bar helper stopped the server seconds after a restore, and the Terminal,
    /// quit meanwhile, did not know the server was going. The server now says `server.stopping`
    /// before it ends its terminals, and the Terminal saves then, while the agents still run.
    func testAServerStoppedByTheHelperSaysSoAndTheTerminalSavesItsAgentsFirst() throws {
        try withHostedSession { session in
            let id = "9b3bc9ca-ef51-4692-a335-fb11d2c0d4e5"
            let group = startAgent(in: session, sessionID: id)
            XCTAssertEqual(savedAgentIDs(), [], "Nothing was saved before the server stops")
            let previous = FugueServerRuntime.shared
            FugueServerRuntime.shared = session.client
            defer { FugueServerRuntime.shared = previous }
            MainActor.assumeIsolated { ServerStopNotice.shared.start(delegate: session.delegate) }

            session.askServerToStopLikeTheHelper()
            waitUntil("the Terminal hears the server is stopping") { session.client.isServerStopping }
            waitUntil("the Terminal saves the agent while it runs") { self.savedAgentIDs() == [id] }
            waitUntil("the server stops") { !session.server.isRunning }
            waitUntil("the agent ended with the server") { kill(-group, 0) != 0 }
            waitUntil("Fugue sees the server gone") { !session.client.isConnected }

            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [id], "Quitting afterwards keeps the agent")
        }
    }

    /// While the server says it is stopping, its connection still up, an agent a save does not find
    /// keeps the record the last save made, and one still running is taken as it runs.
    func testWhileTheServerSaysItIsStoppingASaveKeepsTheAgents() throws {
        try withHostedSession { session in
            let id = "488e4cd9-47da-4564-98bd-ed6eaf31509a"
            let group = startAgent(in: session, sessionID: id)
            session.delegate.autosaveSessions()
            waitUntil("the autosave records the running agent") { self.savedAgentIDs() == [id] }

            // A newer conversation in the same pane, still running when the notice comes.
            kill(-group, SIGKILL)
            waitUntil("the first agent ended") { kill(-group, 0) != 0 && session.pane.isForegroundInteractiveShell(live: true) }
            let newer = "01a27ead-6014-7a5c-8761-ef427c7fc2e3"
            let second = startAgent(in: session, sessionID: newer)
            session.client.noteServerStoppingForTesting()
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [newer], "An agent running now is newer than the last save")

            kill(-second, SIGKILL)
            waitUntil("the agent ended") { kill(-second, 0) != 0 && SessionRestoreSnapshot.Pane.capture(session.pane).agent == nil }
            XCTAssertTrue(session.client.isConnected, "The connection outlives the terminals")
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [newer], "An agent the stopping server ended keeps its record")
        }
    }

    /// The Terminal's own Stop Server and Restart Server save first, while the agents still run:
    /// an agent started since the last autosave is kept too.
    func testTheTerminalsStopAndRestartServerKeepTheAgents() throws {
        for restart in [false, true] {
            defaults.removeObject(forKey: SessionRestore.snapshotKey)
            try withHostedSession { session in
                let id = restart ? "7c261fae-a811-47c0-8c6e-e1f5f1cb5487" : "b1008104-2087-491c-9a4b-a816ef65ce10"
                let group = startAgent(in: session, sessionID: id)
                XCTAssertEqual(savedAgentIDs(), [], "Nothing was saved before the server stops")
                let previous = FugueServerRuntime.shared
                FugueServerRuntime.shared = session.client
                defer { FugueServerRuntime.shared = previous }
                MainActor.assumeIsolated {
                    if restart { session.delegate.restartFugueServer(nil) } else { session.delegate.stopFugueServer(nil) }
                }
                session.server.waitUntilExit()
                waitUntil("the agent ended with the server") { kill(-group, 0) != 0 }
                waitUntil("Fugue sees the server gone") { !session.client.isConnected }

                session.delegate.autosaveSessions()
                pollUntil(timeout: 0.5) { false }
                XCTAssertNotNil(session.delegate.saveSessionsForRestore())
                XCTAssertEqual(savedAgentIDs(), [id], restart ? "Restart Server" : "Stop Server")
            }
        }
    }

    /// The server ends its terminals before Fugue's connection to it closes. While the Terminal stops
    /// it, a save in between keeps what the save made before the stop recorded.
    func testWhileTheTerminalStopsTheServerASaveKeepsTheAgents() throws {
        try withHostedSession { session in
            let id = "67622f60-2418-4c8c-96ab-b4b37c6dc71c"
            let group = startAgent(in: session, sessionID: id)
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [id])
            session.delegate.localServerStopping = true
            kill(-group, SIGKILL)
            waitUntil("the agent ended") { kill(-group, 0) != 0 && SessionRestoreSnapshot.Pane.capture(session.pane).agent == nil }
            XCTAssertTrue(session.client.isConnected, "The connection outlives the terminals")
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [id])
        }
    }

    /// An agent the user ended is not brought back by a save made after the server went away: the
    /// pane's agent leaving schedules a save, so the snapshot such a save falls back on has it gone.
    func testAnAgentEndedBeforeTheServerStopsStaysEnded() throws {
        try withHostedSession { session in
            let autosave = session.delegate.sessionAutosave
            autosave.debounce = 0.05
            autosave.interval = 3600
            autosave.save = { [weak delegate = session.delegate] in delegate?.autosaveSessions() }
            autosave.start()
            let id = "98b2e602-f164-4ecb-8d60-36d6cca18a62"
            let group = startAgent(in: session, sessionID: id)
            session.delegate.autosaveSessions()
            waitUntil("the autosave records the running agent") { self.savedAgentIDs() == [id] }

            kill(-group, SIGTERM)
            waitUntil("the agent's leaving is saved without waiting for the slow timer") { self.savedAgentIDs() == [nil] }

            session.stopServerLikeTheHelper()
            XCTAssertNotNil(session.delegate.saveSessionsForRestore())
            XCTAssertEqual(savedAgentIDs(), [nil])
        }
    }

    func testKeepingAgentsTakesTheLastSavedRecordOfEachPaneWhoseServerWentAway() {
        typealias S = SessionRestoreSnapshot
        let gone = UUID(), restored = UUID(), restoredFrom = UUID(), alive = UUID(), unknown = UUID(), running = UUID()
        func agent(_ id: String) -> S.Agent { .init(agent: "claude", sessionID: id) }
        func snapshot(_ panes: [S.Pane]) -> S {
            S(windows: [.init(frame: nil, sessions: [.init(name: "s", cwd: "/", tabs: panes.map {
                .init(label: nil, layout: .pane($0), floating: [], focusedPane: 0)
            }, selectedTab: 0)], activeSession: 0)])
        }
        let previous = snapshot([
            .init(cwd: "/old", label: nil, agent: agent("gone"), previousPaneID: gone, restoredTitle: "Gone title"),
            .init(cwd: "/old", label: nil, agent: agent("restored"), previousPaneID: restoredFrom),
            .init(cwd: "/old", label: nil, agent: agent("alive-before"), previousPaneID: alive),
            .init(cwd: "/old", label: nil, agent: agent("older"), previousPaneID: running, restoredTitle: "Older title"),
        ])
        let current = snapshot([
            .init(cwd: "/a", label: "A", agent: nil, previousPaneID: gone),
            .init(cwd: "/b", label: nil, agent: nil, previousPaneID: restored),
            .init(cwd: "/c", label: nil, agent: nil, previousPaneID: alive),
            .init(cwd: "/d", label: nil, agent: agent("own"), previousPaneID: unknown),
            .init(cwd: "/e", label: nil, agent: agent("running-now"), previousPaneID: running),
        ])
        let kept = current.keepingAgents(of: [gone, restored, unknown, running], restoredFrom: [restored: restoredFrom], from: previous)
        var panes: [S.Pane] = []
        _ = kept.mappingPanes { panes.append($0); return $0 }
        XCTAssertEqual(panes.map { $0.agent?.sessionID }, ["gone", "restored", nil, "own", "running-now"],
                       "An agent found now (a stopping server has not ended it yet) is newer than the earlier save")
        XCTAssertNil(panes[4].restoredTitle)
        XCTAssertEqual(panes.map(\.cwd), ["/a", "/b", "/c", "/d", "/e"], "Only the agent comes from the earlier save")
        XCTAssertEqual(panes[0].label, "A")
        XCTAssertEqual(panes[0].restoredTitle, "Gone title")
        XCTAssertEqual(current.keepingAgents(of: [gone], restoredFrom: [:], from: nil), current)
    }

    @MainActor
    func testSessionRestoreCaptureRecordsLastAgentKindEvenWithoutSessionID() async throws {
        let defaults = UserDefaults(suiteName: "fugue.tests.session-restore-last-agent.\(UUID().uuidString)")!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand.testAgent("agy")))
        let deadline = Date().addingTimeInterval(5)
        while ProgramIconCatalog.normalized(pane.programName) != "agy" && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(ProgramIconCatalog.normalized(pane.programName), "agy")

        let captured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(captured.agent, "Sessionless agy must not fabricate a resumable session")
        XCTAssertEqual(captured.lastAgent, CodingAgent.agy.rawValue)

        let snapshot = SessionRestoreSnapshot(windows: [
            .init(
                frame: nil,
                sessions: [
                    .init(
                        name: "Agent",
                        cwd: "/tmp",
                        tabs: [.init(label: "agy-setup-guide", layout: .pane(captured), floating: [], focusedPane: 0)],
                        selectedTab: 0
                    )
                ],
                activeSession: 0
            )
        ])
        XCTAssertTrue(snapshot.resumedAgentPaneIDs.isEmpty, "Sessionless lastAgent must not mark pane as auto-resumed")

        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SessionRestoreSnapshot.self, from: encoded)
        guard case .pane(let decodedPane) = decoded.windows[0].sessions[0].tabs[0].layout else {
            return XCTFail("Expected pane layout")
        }
        XCTAssertEqual(decodedPane.lastAgent, CodingAgent.agy.rawValue)

        // Restoring into a fresh shell carries `restoredAgentKind` and propagates it across another capture.
        let restoredModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { restoredModel.closeAll() }
        XCTAssertEqual(restoredModel.restore(decoded.windows[0].sessions[0]), 1)
        let restoredPane = try XCTUnwrap(restoredModel.focusedPane)
        XCTAssertEqual(restoredPane.restoredAgentKind, CodingAgent.agy.rawValue)
        XCTAssertNil(restoredPane.restoredAgent)
        XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(restoredPane).lastAgent, CodingAgent.agy.rawValue)

        // Backwards compatibility: legacy snapshot JSON without `lastAgent` decodes cleanly to nil.
        let legacyJSON = #"{"cwd":"/tmp","label":"legacy"}"#.data(using: .utf8)!
        let legacyPane = try JSONDecoder().decode(SessionRestoreSnapshot.Pane.self, from: legacyJSON)
        XCTAssertNil(legacyPane.lastAgent)
    }

    /// Bug 2 regression (local/no-Feishu path): a restored agent process keeps its original
    /// `--conversation <old-id>` / `--resume <old-id>` in process `argv` for its entire lifetime.
    /// After the session is cleared via `SessionStart` hook (`source: "clear"`), an empty new
    /// conversation has no live lock file yet; `SessionRestoreSnapshot.Pane.capture` must NOT fall
    /// back to the stale startup `argv` session ID and resurrect the cleared conversation on the
    /// next restart, while still retaining `lastAgent`.
    @MainActor
    func testAgentHookSessionStartClearSuppressesStaleArgvResumeFallbackWithoutFeishuBridge() throws {
        let dir = try makeFolder("clear-suppresses-argv-hook")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let clearedID = "9523c7cf-ad12-417d-aecf-42bbca225f8c"
        let launch = TerminalLaunchCommand(arguments: [
            fakeAgy.path,
            "--dangerously-skip-permissions",
            "--conversation", clearedID,
        ])
        let model = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false)
        let pane = try XCTUnwrap(model.newTab(cwd: dir, command: launch, label: "agy-auto-approve"))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer { for w in delegate.windows.reversed() { w.close() } }

        // Simulate restore metadata left on the pane as well as live startup argv.
        pane.restoredAgent = SessionRestoreSnapshot.Agent(
            agent: CodingAgent.agy.rawValue,
            sessionID: clearedID,
            skipPermissions: true,
            arguments: ["--dangerously-skip-permissions"]
        )
        pane.restoredAgentSessionKey = "agy:\(clearedID)"
        pane.restoredAgentKind = CodingAgent.agy.rawValue

        pollUntil(timeout: 4, pollInterval: 0.02) {
            pane.controlMetrics.pid > 0
                && SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == clearedID
        }

        // Before clear: startup argv fallback legitimately captures the resumed conversation.
        let beforeClear = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertEqual(beforeClear.agent?.agent, CodingAgent.agy.rawValue)
        XCTAssertEqual(beforeClear.agent?.sessionID, clearedID)

        // Agent fires SessionStart(source: "clear") via `fugue block call agent_hook` (Feishu Bridge is nil).
        let router = LocalControlRouter(delegate)
        let hookResult = try router.call(
            "\(LocalControlAPI.terminalCreator).agent_hook",
            [
                "block_id": "block:" + pane.id.uuidString,
                "agent": "agy",
                "event": "SessionStart",
                "source": "clear",
            ]
        ) as? [String: Any]
        XCTAssertEqual(hookResult?["handled"] as? Bool, true)

        // After clear: capture must NOT resurrect the stale argv `--conversation <clearedID>`.
        let afterClear = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(afterClear.agent, "Cleared conversation must not be resurrected from startup argv")
        XCTAssertEqual(afterClear.lastAgent, CodingAgent.agy.rawValue, "Tab must still remember it runs agy")
        XCTAssertNil(pane.restoredAgent)
        XCTAssertNil(pane.restoredAgentSessionKey)
    }

    /// Bug 2 regression (hookless session transition): even without Feishu Bridge or a clear hook,
    /// once a resumed process has observed a different live session (`newID != oldID`), a later nil
    /// probe must never fall back to the obsolete startup `argv` (`oldID`).
    @MainActor
    func testPaneCaptureSuppressesStaleArgvFallbackAfterProcessObservedDifferentLiveSession() throws {
        let dir = try makeFolder("observed-new-session-suppresses-argv")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let oldID = "9523c7cf-ad12-417d-aecf-42bbca225f8c"
        let newID = "c0f740bd-2c7e-470d-8023-04254d5dcbc3"
        let launch = TerminalLaunchCommand(arguments: [fakeAgy.path, "--conversation", oldID])
        let pane = try TerminalPane(cwd: dir, launchCommand: launch)
        defer { pane.close() }

        pollUntil(timeout: 4, pollInterval: 0.02) {
            pane.controlMetrics.pid > 0
                && SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == oldID
        }
        XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID, oldID)

        let live = pane.liveForegroundProcessAndDirectoryForCapture()
        let pgKey = TerminalPane.foregroundProcessGroupKey(pid: live.pid, foregroundGroup: live.foregroundGroup)
        XCTAssertNotNil(pgKey)
        pane.recordObservedLiveSession(agent: .agy, sessionID: newID, processGroupKey: pgKey)

        let captured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(captured.agent, "Obsolete startup argv session must not be resurrected after moving to a newer session")
        XCTAssertEqual(captured.lastAgent, CodingAgent.agy.rawValue)
    }

    /// Suppression from a prior `/clear` is scoped to that foreground process group: if the user
    /// exits the cleared agent and later starts a fresh `agy --conversation <id>` in the same pane,
    /// startup `argv` fallback works again for the new process.
    @MainActor
    func testArgvFallbackSuppressionIsScopedToClearedProcessGroupAndAllowsFreshLaunch() throws {
        let dir = try makeFolder("scoped-clear-suppression")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let oldID = "9523c7cf-ad12-417d-aecf-42bbca225f8c"
        let freshID = "1ecd0d0d-cd18-47e5-8a76-c51060da53d3"
        let launch = TerminalLaunchCommand(arguments: ["/bin/zsh", "-f"])
        let pane = try TerminalPane(cwd: dir, launchCommand: launch)
        defer { pane.close() }

        pollUntil(timeout: 4, pollInterval: 0.02) { pane.isForegroundInteractiveShell(live: true) }

        // 1. Launch first `agy --conversation oldID` inside the shell.
        pane.send(Data("'\(fakeAgy.path)' --conversation \(oldID)\n".utf8))
        pollUntil(timeout: 4, pollInterval: 0.02) {
            SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == oldID
        }
        XCTAssertEqual(SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID, oldID)

        // Clear inside the first process -> suppresses argv fallback for PGID 1.
        pane.markAgentSessionCleared()
        XCTAssertNil(SessionRestoreSnapshot.Pane.capture(pane).agent)

        // 2. Exit the first `agy` (Ctrl-C) back to shell, then start a brand-new `agy --conversation freshID`.
        pane.send(Data([0x03]))
        pollUntil(timeout: 4, pollInterval: 0.02) { pane.isForegroundInteractiveShell(live: true) }

        pane.send(Data("'\(fakeAgy.path)' --conversation \(freshID)\n".utf8))
        pollUntil(timeout: 4, pollInterval: 0.02) {
            SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == freshID
        }
        let freshCaptured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertEqual(freshCaptured.agent?.agent, CodingAgent.agy.rawValue)
        XCTAssertEqual(freshCaptured.agent?.sessionID, freshID)
    }

    func testHostedConnectionIsNotReusableAcrossRestores() {
        let attach = ["--remote", "ws://127.0.0.1:50186", "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN"]
        let inline = ["--remote=ws://127.0.0.1:50186", "--remote-auth-token-env=FUGUE_APP_SERVER_TOKEN"]
        let flags = ["-C", "/tmp/a b", "--model", "gpt-5.4", "--no-alt-screen"]
        for agent in [CodingAgent.codex, .traex] {
            for saved in [attach, inline, attach + attach] {
                let args = saved + flags
                XCTAssertEqual(CodingAgent.sanitizeResumeArguments(args, for: agent), flags)
                XCTAssertEqual(agent.freshLaunchCommand(arguments: args), agent.freshLaunchCommand(arguments: flags))
                XCTAssertEqual(agent.resumeCommand(sessionID: "thread-1", arguments: args),
                               agent.resumeCommand(sessionID: "thread-1", arguments: flags))
            }
            let custom = ["--remote", "ws://localhost:9999", "--remote-auth-token-env", "MY_TOKEN"]
            XCTAssertEqual(CodingAgent.sanitizeResumeArguments(custom + ["--"] + attach, for: agent), custom)
        }
    }

    func testFreshLaunchCommandsAndNonInteractiveFilterPerAgent() {
        XCTAssertEqual(
            CodingAgent.claude.freshLaunchCommand(
                arguments: ["--resume", "old-id", "--model", "opus", "--dangerously-skip-permissions"],
                skipPermissions: true
            ),
            "claude --model opus --dangerously-skip-permissions"
        )
        XCTAssertEqual(
            CodingAgent.codex.freshLaunchCommand(
                arguments: ["resume", "old-id", "-c", "model_reasoning_effort=high"],
                skipPermissions: false
            ),
            "codex -c model_reasoning_effort=high"
        )
        XCTAssertEqual(
            CodingAgent.agy.freshLaunchCommand(
                arguments: ["--conversation", "old-id", "--dangerously-skip-permissions"],
                skipPermissions: true
            ),
            "agy --dangerously-skip-permissions"
        )
        XCTAssertEqual(
            CodingAgent.cursor.freshLaunchCommand(arguments: ["--resume", "old-id"], skipPermissions: false),
            "cursor-agent"
        )
        XCTAssertEqual(
            CodingAgent.traex.freshLaunchCommand(arguments: [], skipPermissions: false),
            "traex"
        )

        // Interactive invocations must pass.
        XCTAssertTrue(CodingAgent.isInteractiveFreshLaunchArguments([], for: .claude))
        XCTAssertTrue(CodingAgent.isInteractiveFreshLaunchArguments(["--model", "opus", "--dangerously-skip-permissions"], for: .claude))
        XCTAssertTrue(CodingAgent.isInteractiveFreshLaunchArguments(["--conversation", "abc-123", "--dangerously-skip-permissions"], for: .agy))
        XCTAssertTrue(CodingAgent.isInteractiveFreshLaunchArguments(["resume", "abc-123", "-c", "foo=bar"], for: .codex))

        // Non-interactive flags & administrative subcommands must be rejected.
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["-p", "reply ok"], for: .claude))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["--print", "reply ok"], for: .agy))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["--dangerously-skip-permissions", "-p", "hi"], for: .agy))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["exec", "fix tests"], for: .codex))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["--model", "o3", "exec", "fix tests"], for: .codex))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["mcp", "list"], for: .claude))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["login"], for: .codex))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["--help"], for: .claude))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["--version"], for: .agy))
        XCTAssertFalse(CodingAgent.isInteractiveFreshLaunchArguments(["doctor"], for: .claude))
    }

    @MainActor
    func testPaneCaptureRecordsFreshAgentForSessionlessInteractiveCLIAndRestoresIt() throws {
        let dir = try makeFolder("fresh-sessionless-agent")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let launch = TerminalLaunchCommand(arguments: [fakeAgy.path, "--dangerously-skip-permissions", "--model", "gemini-4-neon-high"])
        let pane = try TerminalPane(cwd: dir, launchCommand: launch)
        defer { pane.close() }

        pollUntil(timeout: 4, pollInterval: 0.02) {
            pane.controlMetrics.pid > 0 && SessionRestoreSnapshot.Pane.capture(pane).freshAgent != nil
        }

        let captured = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(captured.agent, "Sessionless fresh conversation must not synthesize a fake sessionID")
        XCTAssertEqual(captured.freshAgent?.agent, CodingAgent.agy.rawValue)
        XCTAssertEqual(captured.freshAgent?.skipPermissions, true)
        XCTAssertEqual(
            captured.freshAgent?.launchCommand,
            "agy --dangerously-skip-permissions --model gemini-4-neon-high"
        )
        XCTAssertEqual(captured.lastAgent, CodingAgent.agy.rawValue)

        // Codable round-trip & legacy snapshot decoding without `freshAgent`.
        let encoded = try JSONEncoder().encode(captured)
        let decoded = try JSONDecoder().decode(SessionRestoreSnapshot.Pane.self, from: encoded)
        XCTAssertEqual(decoded, captured)
        let legacyJSON = Data(#"{"cwd":"/tmp","lastAgent":"agy"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(SessionRestoreSnapshot.Pane.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.freshAgent)
        XCTAssertEqual(legacyDecoded.lastAgent, "agy")

        // Restore into a new WorkspaceModel: pane must queue the fresh CLI launch command at first prompt
        // and preserve `freshAgent` if autosaved again before the shell finishes typing it.
        let model = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let sessionRecord = SessionRestoreSnapshot.Session(
            name: "FreshTest",
            cwd: dir,
            tabs: [SessionRestoreSnapshot.Tab(label: "fresh-tab", layout: .pane(decoded), floating: [], focusedPane: 0)],
            selectedTab: 0
        )
        XCTAssertEqual(model.restore(sessionRecord), 1)
        let restoredPane = try XCTUnwrap(model.focusedPane)
        XCTAssertNil(restoredPane.restoredAgent)
        XCTAssertNil(restoredPane.restoredAgentSessionKey)
        XCTAssertEqual(restoredPane.restoredFreshAgent, decoded.freshAgent)
        XCTAssertEqual(restoredPane.restoredAgentKind, CodingAgent.agy.rawValue)
        XCTAssertTrue(restoredPane.hasPendingFirstPromptInput, "Restored fresh-agent pane must queue its launch command")

        let quickResave = SessionRestoreSnapshot.Pane.capture(restoredPane)
        XCTAssertEqual(quickResave.freshAgent, decoded.freshAgent, "Quick resave before first prompt must preserve freshAgent")
    }

    @MainActor
    func testPostClearPaneCapturesFreshAgentWithoutResurrectingOldSessionIDAndClearsAfterExit() throws {
        let dir = try makeFolder("post-clear-fresh-agent")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let oldID = "9523c7cf-ad12-417d-aecf-42bbca225f8c"
        let launch = TerminalLaunchCommand(arguments: ["/bin/zsh", "-f"])
        let pane = try TerminalPane(cwd: dir, launchCommand: launch)
        defer { pane.close() }

        pollUntil(timeout: 4, pollInterval: 0.02) { pane.isForegroundInteractiveShell(live: true) }

        pane.send(Data("'\(fakeAgy.path)' --dangerously-skip-permissions --conversation \(oldID)\n".utf8))
        pollUntil(timeout: 4, pollInterval: 0.02) {
            SessionRestoreSnapshot.Pane.capture(pane).agent?.sessionID == oldID
        }

        // `/clear` suppresses stale argv sessionID resurrection while keeping freshAgent launch flags!
        pane.markAgentSessionCleared()
        let afterClear = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(afterClear.agent, "Cleared conversation must not resurrect old sessionID")
        XCTAssertEqual(afterClear.freshAgent?.agent, CodingAgent.agy.rawValue)
        XCTAssertEqual(afterClear.freshAgent?.launchCommand, "agy --dangerously-skip-permissions")
        XCTAssertEqual(afterClear.lastAgent, CodingAgent.agy.rawValue)

        // Exiting back to plain zsh must drop freshAgent so restart stays an ordinary shell.
        pane.send(Data([0x03]))
        pollUntil(timeout: 4, pollInterval: 0.02) { pane.isForegroundInteractiveShell(live: true) }

        let afterExit = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(afterExit.agent)
        XCTAssertNil(afterExit.freshAgent, "Exited agent at plain zsh prompt must not relaunch on restart")
    }

    @MainActor
    func testNonInteractiveAgentInvocationIsNotCapturedAsFreshAgent() throws {
        let dir = try makeFolder("non-interactive-agent-skip")
        let fakeClaude = URL(fileURLWithPath: dir).appendingPathComponent("claude")
        let fakeCodex = URL(fileURLWithPath: dir).appendingPathComponent("codex")
        for url in [fakeClaude, fakeCodex] {
            try "#!/bin/sh\nsleep 30\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let claudePane = try TerminalPane(
            cwd: dir,
            launchCommand: TerminalLaunchCommand(arguments: [fakeClaude.path, "-p", "one-shot prompt"])
        )
        defer { claudePane.close() }
        pollUntil(timeout: 4, pollInterval: 0.02) { claudePane.controlMetrics.pid > 0 }
        XCTAssertNil(
            SessionRestoreSnapshot.Pane.capture(claudePane).freshAgent,
            "One-shot `claude -p` must not be captured as an interactive freshAgent"
        )

        let codexPane = try TerminalPane(
            cwd: dir,
            launchCommand: TerminalLaunchCommand(arguments: [fakeCodex.path, "exec", "one-shot task"])
        )
        defer { codexPane.close() }
        pollUntil(timeout: 4, pollInterval: 0.02) { codexPane.controlMetrics.pid > 0 }
        XCTAssertNil(
            SessionRestoreSnapshot.Pane.capture(codexPane).freshAgent,
            "One-shot `codex exec` must not be captured as an interactive freshAgent"
        )
    }

    @MainActor
    func testRestoredFreshAgentDoesNotPhantomRelaunchAfterRunningAndExiting() throws {
        let dir = try makeFolder("fresh-agent-exit-no-phantom")
        let fakeAgy = URL(fileURLWithPath: dir).appendingPathComponent("agy")
        try "#!/bin/sh\nsleep 30\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let model = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let record = SessionRestoreSnapshot.Pane(
            cwd: dir,
            label: nil,
            agent: nil,
            previousPaneID: UUID(),
            restoredTitle: nil,
            lastAgent: CodingAgent.agy.rawValue,
            freshAgent: SessionRestoreSnapshot.FreshAgent(agent: CodingAgent.agy.rawValue, skipPermissions: nil, arguments: nil)
        )
        let sessionRecord = SessionRestoreSnapshot.Session(
            name: "NoPhantom",
            cwd: dir,
            tabs: [SessionRestoreSnapshot.Tab(label: "t", layout: .pane(record), floating: [], focusedPane: 0)],
            selectedTab: 0
        )
        XCTAssertEqual(model.restore(sessionRecord), 1)
        let pane = try XCTUnwrap(model.focusedPane)

        // Wait for the shell prompt and run fake `agy` in the restored pane, then exit back to zsh.
        pollUntil(timeout: 4, pollInterval: 0.02) { !pane.hasPendingFirstPromptInput }
        pane.send(Data("'\(fakeAgy.path)'\n".utf8))
        pollUntil(timeout: 4, pollInterval: 0.02) {
            SessionRestoreSnapshot.Pane.capture(pane).freshAgent?.agent == CodingAgent.agy.rawValue
        }
        pane.send(Data([0x03]))
        pollUntil(timeout: 4, pollInterval: 0.02) { pane.isForegroundInteractiveShell(live: true) }

        let afterExit = SessionRestoreSnapshot.Pane.capture(pane)
        XCTAssertNil(afterExit.freshAgent, "Once the restored fresh agent has run and exited to zsh, resave must not phantom-relaunch it")
    }

    func testSessionDefaultFeishuRoutePersistsAcrossRestoreAndLegacySnapshotsDecode() throws {
        let home = try makeFolder("feishu-default-route")
        let model = WorkspaceModel(cwd: home, defaults: defaults)
        defer { model.closeAll() }
        model.setFeishuDefaultRoute(
            FeishuGroupDefaultRoute(chatID: "oc_dispatch_123", chatName: "project 讨论", chatMode: "topic")
        )

        let record = try roundTrip(try XCTUnwrap(model.sessionRestoreRecord()))
        XCTAssertEqual(record.feishuDefaultRoute?.chatID, "oc_dispatch_123")
        XCTAssertEqual(record.feishuDefaultRoute?.chatName, "project 讨论")
        XCTAssertEqual(record.feishuDefaultRoute?.chatMode, "topic")

        let restored = WorkspaceModel(cwd: home, defaults: defaults, startShell: false)
        defer { restored.closeAll() }
        XCTAssertEqual(restored.restore(record), 1)
        XCTAssertEqual(restored.feishuDefaultRoute, record.feishuDefaultRoute)

        // Legacy snapshots saved before `feishuDefaultRoute` existed must still decode with nil.
        let legacyJSON = #"{"name":"Legacy","cwd":"/tmp","tabs":[],"selectedTab":0}"#
        let legacy = try JSONDecoder().decode(SessionRestoreSnapshot.Session.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.name, "Legacy")
        XCTAssertNil(legacy.feishuDefaultRoute)
    }

    /// Reordering sessions (via sidebar drag, menu, or `session.reordered` from Fugue Agents)
    /// schedules `SessionAutosave` so the new order survives an unexpected quit before the 60 s timer.
    func testSessionAutosaveSchedulesWhenSessionsReorder() throws {
        let dir = try makeFolder("autosave-reorder")
        let store = WorkspaceSessionStore()
        let first = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false, sessionStore: store)
        let second = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false, sessionStore: store)
        defer { first.closeAll(); second.closeAll() }

        let autosave = SessionAutosave()
        autosave.debounce = 0.05
        autosave.interval = 60
        var saveCount = 0
        autosave.save = { saveCount += 1 }
        autosave.start()
        defer { autosave.stop() }

        autosave.observe(first)
        autosave.observe(second)
        pollUntil(timeout: 1.0, pollInterval: 0.01) { saveCount >= 1 }
        let baselineSaves = saveCount
        XCTAssertFalse(autosave.hasPendingSave)

        XCTAssertTrue(store.reorder([second.controlID, first.controlID], tellingServers: false))
        XCTAssertTrue(autosave.hasPendingSave, "reordering sessions schedules an autosave")
        pollUntil(timeout: 1.0, pollInterval: 0.01) { saveCount > baselineSaves }
        XCTAssertGreaterThan(saveCount, baselineSaves)
    }
}

/// The line fugue-server builds for a restored Claude Code (`agent.launch`), which names it `claude`.
private final class StubClaudeLaunchClient: AgentLaunchCommandClient {
    var supportsAgentLaunch = true
    func agentCommandLine(
        _ agent: CodingAgent, model: String?, effort: String?, fastMode: Bool, skipPermissions: Bool,
        skipUpdateCheck: Bool, resumeID: String?, resumeArguments: [String], prompt: String?,
        promptInline: Bool, cwd: String?, timeout: TimeInterval
    ) throws -> String {
        (["claude"] + resumeArguments + (skipPermissions ? ["--dangerously-skip-permissions"] : [])
            + (resumeID.map { ["--resume", $0] } ?? [])).joined(separator: " ")
    }
}

private extension SessionRestoreSnapshot {
    /// Panes of the run that saved this snapshot whose agent conversation the next launch resumes.
    var resumedAgentPaneIDs: Set<UUID> {
        func collect(_ layout: Layout, into ids: inout Set<UUID>) {
            switch layout {
            case .pane(let pane):
                if pane.agent != nil, let id = pane.previousPaneID { ids.insert(id) }
            case .split(_, _, let first, let second):
                collect(first, into: &ids)
                collect(second, into: &ids)
            }
        }
        var ids = Set<UUID>()
        for tab in windows.flatMap(\.sessions).flatMap(\.tabs) {
            collect(tab.layout, into: &ids)
            for floating in tab.floating { collect(floating.layout, into: &ids) }
        }
        return ids
    }
}
