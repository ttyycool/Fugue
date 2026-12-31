import CTerminal
import Foundation
import FugueCodingAgents
import FugueControlProtocol
import FugueFoundation
import XCTest
@testable import Fugue

/// Cursor CLI (`cursor-agent` / `agent`) support: process recognition, the session it has open,
/// the session-start and turn-end hooks, and what its screen draws around the conversation.
final class CursorAgentTests: XCTestCase {
    // MARK: Process

    func testNodeLaunchedAsCursorAgentIsRecognised() {
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "cursor-agent"), "cursor-agent")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "agent"), "cursor-agent")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "vite"), "node")
        XCTAssertEqual(ProgramIconCatalog.displayName(for: "cursor-agent"), "Cursor")
        XCTAssertEqual(CodingAgent.detect(programName: "cursor-agent"), .cursor)
        XCTAssertNil(CodingAgent.detect(programName: "agent"), "a bare `agent` is only Cursor when it runs under node")
    }

    /// Cursor started as `agent --yolo` (argv of a live Cursor CLI 2026.12.04 tab, 2026-12-08):
    /// recognised, restored with the user's flags, and resumed as `cursor-agent`, the name Cursor
    /// always installs (`agent` is generic and may be another tool earlier on PATH).
    func testCursorStartedAsAgentIsRestoredAsCursorAgent() {
        let version = "/Users/me/.local/share/cursor-agent/versions/2026.12.04-3564be9"
        let argv = ["/Users/me/.local/bin/agent", "--disable-sigusr1", "--use-system-ca", "\(version)/index.js", "--yolo"]
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "agent"), "cursor-agent")
        XCTAssertEqual(CodingAgent.detect(programName: ProgramIconCatalog.programName(process: "node", command: "agent")), .cursor)
        let cliArgs = CodingAgent.cursor.extractCLIArguments(execPath: "\(version)/node", argv: argv)
        XCTAssertEqual(cliArgs, ["--yolo"])
        let captured = CodingAgent.sanitizeResumeArguments(cliArgs ?? [], for: .cursor)
        XCTAssertEqual(captured, ["--yolo"])
        XCTAssertEqual(CodingAgent.cursor.resumeCommand(sessionID: "3f668ffc-0000-4000-8000-000000000000", arguments: captured, skipPermissions: true),
                       "cursor-agent --yolo --resume 3f668ffc-0000-4000-8000-000000000000")
        // The same argv names no other agent.
        for other in CodingAgent.allCases where other != .cursor {
            XCTAssertNil(other.extractCLIArguments(execPath: "\(version)/node", argv: argv), "\(other)")
        }
    }

    func testChatStoreResolverFindsTheOpenStore() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-fd-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let chat = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/903e404f-2146-45c4-aaf2-b73695e6addc")
        try FileManager.default.createDirectory(at: chat, withIntermediateDirectories: true)
        let store = chat.appendingPathComponent("store.db")
        FileManager.default.createFile(atPath: store.path, contents: Data())
        let adapter = CodingAgent.cursor.adapter
        XCTAssertNil(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        let handle = try FileHandle(forReadingFrom: store)
        defer { try? handle.close() }
        let location = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        XCTAssertEqual(location.sessionID, "903e404f-2146-45c4-aaf2-b73695e6addc")
        XCTAssertEqual(location.url.resolvingSymlinksInPath().path, store.resolvingSymlinksInPath().path)
    }

    func testChatStoreResolverPrefersHighestOpenDescriptor() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-fd-order-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let firstID = "11111111-2222-3333-4444-555555555555"
        let secondID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let firstDir = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/\(firstID)")
        let secondDir = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/\(secondID)")
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)
        let firstStore = firstDir.appendingPathComponent("store.db")
        let secondStore = secondDir.appendingPathComponent("store.db-wal")
        FileManager.default.createFile(atPath: firstStore.path, contents: Data())
        FileManager.default.createFile(atPath: secondStore.path, contents: Data())

        let h1 = try FileHandle(forReadingFrom: firstStore)
        defer { try? h1.close() }
        let h2 = try FileHandle(forReadingFrom: secondStore)
        defer { try? h2.close() }

        let adapter = CodingAgent.cursor.adapter
        let newest = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        let expectedNewestID = h2.fileDescriptor > h1.fileDescriptor ? secondID : firstID
        XCTAssertEqual(newest.sessionID, expectedNewestID)
        XCTAssertEqual(newest.url.lastPathComponent, "store.db")

        try h2.close()
        let remaining = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        XCTAssertEqual(remaining.sessionID, firstID)
    }

    // MARK: Hooks

    private func context() throws -> (AgentIntegrationContext, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-hooks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        let cli = URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Resources/bin/fugue")
        return (AgentIntegrationContext(root: root, project: false, cli: cli, environment: ["PATH": ""]), root)
    }

    func testSessionStartHookKeepsForeignCursorHooks() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".cursor/hooks.json")
        let foreign = #"{"hooks":{"stop":[{"command":"'/x/OtherMonitorHooks' cursor stop  # othermonitor"}],"sessionStart":[{"command":"other"}]}}"#
        try Data(foreign.utf8).write(to: file)
        XCTAssertEqual(context.skill(.cursor).path, root.appendingPathComponent(".agents/skills/fugue").path)
        XCTAssertEqual(context.hook(.cursor)?.path, file.path)

        let installer = AgentIntegrationInstaller(context)
        _ = try installer.change(install: true, agents: [.cursor])
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var hooks = try XCTUnwrap(document["hooks"] as? [String: Any])
        let starts = try XCTUnwrap(hooks["sessionStart"] as? [[String: Any]])
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts.first?["command"] as? String, "other")
        let command = try XCTUnwrap(starts.last?["command"] as? String)
        XCTAssertTrue(command.contains("session-start --agent cursor"))
        XCTAssertFalse(command.contains("cat >/dev/null"), "Cursor SessionStart hook must preserve stdin JSON")
        XCTAssertTrue(command.contains("{}"), "Cursor always gets a JSON object")
        XCTAssertNil(document["version"], "an existing file keeps its shape")
        XCTAssertEqual((hooks["stop"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(installer.status().harnesses.first { $0.id == .cursor }?.items.first { $0.kind == "hook" }?.state, "current")

        _ = try installer.change(install: false, agents: [.cursor])
        document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        hooks = try XCTUnwrap(document["hooks"] as? [String: Any])
        XCTAssertEqual(document as NSDictionary, (try JSONSerialization.jsonObject(with: Data(foreign.utf8)) as? NSDictionary), "removal restores the file")
    }

    func testSessionStartHookCreatesAVersionedFile() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try AgentIntegrationInstaller(context).change(install: true, agents: [.cursor])
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(".cursor/hooks.json"))) as? [String: Any])
        XCTAssertEqual(document["version"] as? Int, 1)
        XCTAssertEqual(((document["hooks"] as? [String: Any])?["sessionStart"] as? [[String: Any]])?.count, 1)
    }

    func testTurnHookAddsAndRemovesOnlyFugueStopEntry() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".cursor/hooks.json")
        try Data(#"{"version":1,"hooks":{"stop":[{"command":"foreign"}]}}"#.utf8).write(to: file)
        let installer = AgentTurnHookInstaller(context)
        XCTAssertTrue(AgentTurnHookInstaller.supportedAgents.contains(.cursor))
        _ = try installer.change(install: true, agents: [.cursor])
        var stops = try XCTUnwrap(((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["hooks"] as? [String: Any])?["stop"] as? [[String: Any]])
        XCTAssertEqual(stops.count, 2)
        let command = try XCTUnwrap(stops.last?["command"] as? String)
        XCTAssertTrue(command.contains(#"{"agent":"cursor","event":"Stop"}"#))
        XCTAssertTrue(command.contains("{}"), "no followup_message, so Cursor never starts another turn")
        XCTAssertFalse(command.contains("followup_message"))
        XCTAssertEqual(installer.status().first { $0.agent == .cursor }?.state, "current")
        _ = try installer.change(install: false, agents: [.cursor])
        stops = try XCTUnwrap(((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["hooks"] as? [String: Any])?["stop"] as? [[String: Any]])
        XCTAssertEqual(stops.map { $0["command"] as? String }, ["foreign"])
    }

    func testCursorsNamesAreRecognised() {
        XCTAssertEqual(CodingAgent.parse("cursor-agent"), .cursor)
        XCTAssertEqual(CodingAgent.parse("cursor"), .cursor)
    }

    // MARK: Launching

    func testLaunchCommandLine() {
        XCTAssertEqual(CodingAgent.cursor.buildLaunchCommandLine(), "cursor-agent")
        XCTAssertEqual(CodingAgent.cursor.buildLaunchCommandLine(model: "gpt-5.3-codex-high", effort: "high", fastMode: true, initialPrompt: "fix it"),
                       "cursor-agent --model gpt-5.3-codex-high -- 'fix it'")
        XCTAssertEqual(AgentRelayHarness.parse("cursor-agent"), .cursor)
    }

    func testScreenChromeIsStripped() {
        let idle = """
          Cursor Agent
          v2026.11.13-eacade1
          Tip: Use /skills to give Cursor specialized knowledge for tasks.
          Run these three shell commands one at a time.
          正在执行第一条命令。
          $ sleep 4; echo one 22s
            one
          所有三条命令均已依次执行完毕。 FINISHED
          → Add a follow-up
          Gemini 4 Argon High · 1.9%                                            Run Everything
          /private/tmp/cursor-probe
        """
        let lines = AgentScreenCleaner.cleanTerminalLines(from: idle)
        XCTAssertEqual(lines.first?.trimmingCharacters(in: .whitespaces), "Run these three shell commands one at a time.")
        XCTAssertEqual(lines.last?.trimmingCharacters(in: .whitespaces), "所有三条命令均已依次执行完毕。 FINISHED")
        XCTAssertFalse(lines.contains {
            $0.contains("Cursor Agent")
                || $0.contains("v2026.11.13")
                || $0.contains("Tip: Use /skills")
                || $0.contains("Add a follow-up")
                || $0.contains("Run Everything")
                || $0.contains("cursor-probe")
        })

        // Running capture in a git repo with queued follow-ups box, 2-cell Braille spinner, mid-turn
        // Tip, active draft, task count, model/MAX status row, and `path · branch` footer.
        let running = """
          正在执行第一条命令。
          $ sleep 4; echo one 0ms
         ┌─ follow-ups ────────────────────────────────────────────────────────────────────┐
         │ ○ 顺便修一下卡片                                                                  │
         │ enter steer · ↑ select/edit · esc cancel                                        │
         └─────────────────────────────────────────────────────────────────────────────────┘

         ⠠⠛ Running  174.01k tokens
            Tip: Use /mcp to connect Cursor to your tools and data sources.

          → 帮我看看测试
            还有第二行草稿

          2 tasks
          Gemini 4 Neon 1M Extra High · MAX · 25.7%                             Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        let runningLines = AgentScreenCleaner.cleanTerminalLines(from: running)
        XCTAssertEqual(runningLines, ["  正在执行第一条命令。", "  $ sleep 4; echo one 0ms"])
        XCTAssertTrue(AgentScreenCleaner.isAgentStatusLine("Gemini 4 Argon High · 1.9%"), "Allowlist mode has no label")
        XCTAssertTrue(AgentScreenCleaner.isAgentStatusLine("Gemini 4 Neon 1M Extra High · MAX"))
        XCTAssertTrue(AgentScreenCleaner.isAgentStatusLine("Composer 2.5 · 12%          Auto-review"))
        XCTAssertFalse(AgentScreenCleaner.isAgentStatusLine("All tests passed"))

        // Freshly launched Cursor CLI in a git repo: shell launch + welcome header + tips + composer
        // + status bar + `path · branch` leave no line.
        let freshGitRepo = """
        \u{E0B6}\u{F0035} ~/repos/Fugue \u{E0B0} \u{F418} fix/session-restore-last-window !? \u{E0B4} ✔ agent --yolo

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /skills to give Cursor specialized knowledge for tasks.

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                     Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(AgentScreenCleaner.cleanTerminalLines(from: freshGitRepo), [])

        // Fresh Allowlist mode (no `%`, no approval mode label) + persistent-session welcome lines.
        let freshPersistentAllowlist = """
          Cursor Agent
          v2026.11.22-e9042b2
          Persistent session active
          This chat keeps running if your terminal or SSH connection closes.
          Detach: /detach · Reconnect: agent persist list

          → Plan, search, build anything

          Gemini 4 Argon High
          ~/repos/Fugue · main
        """
        XCTAssertEqual(AgentScreenCleaner.cleanTerminalLines(from: freshPersistentAllowlist), [])

        // Post-trust fresh screen: old Workspace Trust box above Cursor Agent header is also stripped.
        let postTrustFresh = """
          ~/repos/Fugue ✔ cd /tmp/work && cursor-agent
          ╭──────────────────────────────────────────────╮
          │ ⚠ Workspace Trust Required                   │
          │ Do you trust the contents of this directory? │
          │ [a] Trust this workspace                     │
          │ [q] Quit                                     │
          │ ⏳ Trusting workspace...                      │
          ╰──────────────────────────────────────────────╯

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Hit shift+tab to enable Plan Mode for large or complex changes.

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                     Run Everything
          /private/tmp/work
        """
        XCTAssertEqual(AgentScreenCleaner.cleanTerminalLines(from: postTrustFresh), [])

        // Shell launch detection recognizes `cursor-agent` and `agent` with prompt/flags, but never
        // treats ordinary prose starting with "agent" as a launch command.
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("~/repos/Fugue ✔ cursor-agent --yolo"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("~/repos/Fugue ✔ agent --yolo"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("cd /tmp && cursor-agent"))
        XCTAssertFalse(AgentScreenCleaner.isShellAgentLaunchCommand("agent finished the migration cleanly"))

        // Ink redraws on resize can re-print the Cursor Agent + version + Tip welcome block mid-scrollback.
        let duplicatedWelcome = """
          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Type ? in the prompt bar to show in-app hints.

          修一下状态点

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /plan to plan execution and reach the right outcome faster.

          已定位并修复完成。
        """
        let dedupCleaned = AgentScreenCleaner.cleanTerminalLines(from: duplicatedWelcome)
        XCTAssertFalse(dedupCleaned.contains { $0.contains("Cursor Agent") || $0.contains("v2026.11.22") || $0.contains("Tip:") })
        XCTAssertTrue(dedupCleaned.contains { $0.contains("已定位并修复完成。") })
    }

    // MARK: Spinner row

    func testASpinnerRowIsRecognised() {
        for frame in CursorSpinner.frames {
            XCTAssertTrue(CursorSpinner.isStatusLine("\(frame) Running  42 tokens"), "frame \(frame)")
        }
        XCTAssertTrue(CursorSpinner.isStatusLine("⠠⠛ Running subagent  1.73k tokens"))
        XCTAssertTrue(CursorSpinner.isStatusLine("⠰⠰ Thinking  908 tokens"))
        // `cursor-agent --resume` draws it while it loads the chat: not a turn.
        XCTAssertFalse(CursorSpinner.isStatusLine("⠀⠞ Loading conversation"))
    }
}
