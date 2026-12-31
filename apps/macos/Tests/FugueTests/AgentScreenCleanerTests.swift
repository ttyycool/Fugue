import FugueCodingAgents
import XCTest
@testable import Fugue

extension AgentScreenCleaner {
    /// A capture's lines without the agent's chrome.
    static func cleanTerminalLines(
        from rawCapture: String,
        viewportSnapshot: TerminalViewportCursorSnapshot? = nil
    ) -> [String] {
        extractCleanAndActivityTailLines(from: rawCapture, viewportSnapshot: viewportSnapshot, maxActivityLines: 0).cleanLines
    }
}

/// What is left of an agent's screen once its own chrome is cut away (`/clear` detection compares it).
final class AgentScreenCleanerTests: XCTestCase {
    private static let agyBanner = [
        "  Antigravity CLI 1.5.10",
        "  user@example.com (Google AI Ultra)",
        "  Orchestrator (Carbon)",
        "  ~/work/demo",
        ""
    ]
    private static let agyRule = String(repeating: "─", count: 100)
    private static let agyStatus = String(repeating: " ", count: 80) + "auto · Orchestrator (Carbon)"

    private func cleanText(screen lines: [String]) -> String {
        AgentScreenCleaner.cleanTerminalLines(from: lines.joined(separator: "\n")).joined(separator: "\n")
    }

    func testAgyModelPickerAndSlashTypeaheadAreCut() {
        let conversation = ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let picker = Self.agyBanner + conversation + [
            Self.agyRule, ">", Self.agyRule,
            "Switch Model", "",
            "  Search:", "          " + String(repeating: "─", count: 20), "",
            "  Gemini 4 Carbon", "  Gemini 4 Argon",
            "> Orchestrator          (current)",
            "  Claude Opus 5.5", "",
            "  Planner   [Carbon]   Argon", "",
            "Keyboard: ↑/↓ Navigate  ←/→/tab Planner  enter Select  esc Go Back", "",
            Self.agyStatus
        ]
        let typeahead = Self.agyBanner + conversation + [
            Self.agyRule, "> /model", Self.agyRule,
            "> /model              Set a model, or run a single prompt on another model",
            "  /add-dir            Add a directory to the workspace",
            "   ↓ 50 more",
            "  ↑/↓ Navigate · enter Select · tab Complete",
            "esc to cancel" + Self.agyStatus
        ]
        for (name, screen) in [("picker", picker), ("typeahead", typeahead)] {
            let text = cleanText(screen: screen)
            XCTAssertTrue(text.contains("这是一个演示项目。"), "\(name): \(text)")
            for noise in ["Switch Model", "Gemini 4 Argon", "Orchestrator          (current)", "Keyboard:", "Navigate",
                          "Set a model", "50 more", "auto · Orchestrator"] {
                XCTAssertFalse(text.contains(noise), "\(name) leaked \(noise): \(text)")
            }
        }
    }

    func testAgySlashCommandPanelsUnderTheComposerAreCut() {
        let conversation = ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let promo = [" ┃ Introducing a new model", " ┃ esc to dismiss"]
        let panels: [(String, [String])] = [
            // /resume: two stacked hint rows, and a promo box directly above the composer (its
            // removal takes the composer's top rule with it).
            ("resume", promo + [Self.agyRule, ">", Self.agyRule,
                                "  Conversations",
                                "> Building Always-On Agents Article        demo    3398 steps",
                                "  [1-10 of 131 items]",
                                "Keyboard: ↑/↓ Navigate  ←/→ Page  enter Select  f2 Rename  tab Switch",
                                "  esc Go back / Clear search", Self.agyStatus]),
            ("context", [Self.agyRule, ">", Self.agyRule,
                         "└ Context Usage", "  System prompt   4.1k", "  Messages        12k",
                         "  ↑/↓ Scroll · pgup/pgdown Page · ctrl+end Bottom · ctrl+home Top · esc Close", Self.agyStatus]),
            ("hooks", [Self.agyRule, ">", Self.agyRule,
                       " Hooks", "   5 hook types", " > PreToolUse      Before tool execution  1 hook",
                       "   ↑/↓ Navigate · enter Select", Self.agyStatus])
        ]
        for (name, panel) in panels {
            let text = cleanText(screen: Self.agyBanner + conversation + panel)
            XCTAssertTrue(text.contains("这是一个演示项目。"), "\(name): \(text)")
            for noise in ["Conversations", "3398 steps", "Keyboard:", "Clear search", "Context Usage", "pgup/pgdown",
                          "hook types", "PreToolUse", "Navigate", "auto · Orchestrator"] {
                XCTAssertFalse(text.contains(noise), "\(name) leaked \(noise): \(text)")
            }
        }
    }

    func testAgyFullScreenPanelIsCutUsingTheViewport() {
        let scrollback = Self.agyBanner + ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let changelog = [
            "   Antigravity CLI Changelog", "",
            "  ## 1.5.10", "  • Added accept-edits mode to remote sessions.",
            "  (1–56 of 2855 lines)",
            "  ↑/↓ Navigate · esc Cancel", Self.agyStatus
        ]
        let viewport = changelog + Array(repeating: "", count: 3)
        let snapshot = TerminalViewportCursorSnapshot(
            viewportLines: viewport, cursorRow: 0, cursorColumn: 0, cursorVisible: false, isScrolledToBottom: true
        )
        let clean = AgentScreenCleaner.cleanTerminalLines(
            from: (scrollback + viewport).joined(separator: "\n"),
            viewportSnapshot: snapshot
        )
        XCTAssertTrue(clean.contains("● 这是一个演示项目。"), "\(clean)")
        XCTAssertFalse(clean.contains { $0.contains("Changelog") || $0.contains("accept-edits") || $0.contains("Navigate") }, "\(clean)")

        // The folder-trust question takes the whole viewport too, but it must be answered: it stays.
        let trust = [
            "Accessing workspace:", "~/work/demo", "",
            "Do you trust the contents of this project?",
            "> Yes, I trust this folder", "  No, exit",
            "  ↑/↓ Navigate · enter Confirm", Self.agyStatus
        ]
        let trustClean = AgentScreenCleaner.cleanTerminalLines(
            from: trust.joined(separator: "\n"),
            viewportSnapshot: TerminalViewportCursorSnapshot(
                viewportLines: trust, cursorRow: 0, cursorColumn: 0, cursorVisible: false, isScrolledToBottom: true
            )
        )
        XCTAssertTrue(trustClean.contains("Do you trust the contents of this project?"), "\(trustClean)")
    }

    func testApprovalMenusUnderTheComposerStayVisible() {
        let screen = Self.agyBanner + [
            "● Bash(rm -rf build)",
            Self.agyRule, ">", Self.agyRule,
            "Do you want to run this command?",
            "❯ 1. Yes",
            "  2. No",
            "  ↑/↓ Navigate · enter Select"
        ]
        let clean = AgentScreenCleaner.cleanTerminalLines(from: screen.joined(separator: "\n"))
        XCTAssertTrue(clean.contains("Do you want to run this command?"), "\(clean)")
        XCTAssertTrue(clean.contains("❯ 1. Yes"), "\(clean)")
    }

    /// Claude Code registers each running session as `~/.claude/sessions/<pid>.json`, so the pane's own
    /// process resolves to its exact transcript (never "the newest file in this cwd").
    func testAgentTranscriptLocatorResolvesClaudeSessionFromProcessRegistration() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/someone/repos/Fugue"
        let sessionID = "11111111-2222-3333-4444-555555555555"
        let pid = ProcessInfo.processInfo.processIdentifier

        let sessions = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": sessionID, "cwd": cwd, "status": "busy"])
            .write(to: sessions.appendingPathComponent("\(pid).json"))

        let projectDirectory = try XCTUnwrap(ClaudeAgentAdapter.projectDirectories(cwd: cwd, homeDirectory: home).first)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let transcript = projectDirectory.appendingPathComponent("\(sessionID).jsonl")
        try Data().write(to: transcript)
        // A newer, unrelated session in the same cwd must not be picked.
        try Data("{}\n".utf8).write(to: projectDirectory.appendingPathComponent("99999999-other-session.jsonl"))

        let location = AgentRegistry.locateSession(programName: "claude", pid: 1, foregroundGroup: pid, homeDirectory: home)
        XCTAssertEqual(location?.agent, .claude)
        XCTAssertEqual(location?.identityKey, "claude:" + sessionID)
        XCTAssertEqual(location?.url.lastPathComponent, "\(sessionID).jsonl")

        XCTAssertNil(
            AgentRegistry.locateSession(programName: "zsh", pid: 1, foregroundGroup: 0, homeDirectory: home),
            "Without a registered agent process the pane keeps using the screen"
        )
    }

    func testStripsMultiCommandPreAgentShellHistoryBeforeStartupBanner() throws {
        let capture = """
        .../repos/Features/EditorAPI/ttjs-migaration develop ⇡3 ✔ cd ../../../

        ~/repos ✔ ls
        Games   Features   build-tools-platform
        ~/repos ✔ cd Fugue

        ~/repos/Fugue feat/feishu-turn-completion-mention !? ✔ agy --dangerously-skip-permissions

              ▄▀▀▄        Antigravity CLI 1.5.9
             ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)
            ▀▀▀▀▀▀▀▀      Orchestrator (Carbon)
           ▄▀▀    ▀▀▄     ~/repos/Fugue
          ▄▀▀      ▀▀▄

        > 你好
        ● 你好，请问有什么可以帮您？
        """

        let cleaned = AgentScreenCleaner.cleanTerminalLines(from: capture)
        let joinedCleaned = cleaned.joined(separator: "\n")
        XCTAssertFalse(joinedCleaned.contains("cd ../../../"))
        XCTAssertFalse(joinedCleaned.contains("AGame"))
        XCTAssertFalse(joinedCleaned.contains("cd Fugue"))
        XCTAssertFalse(joinedCleaned.contains("agy --dangerously-skip-permissions"))
        XCTAssertEqual(cleaned.first, "Antigravity CLI 1.5.9")
        XCTAssertTrue(joinedCleaned.contains("你好，请问有什么可以帮您？"))
    }
}
