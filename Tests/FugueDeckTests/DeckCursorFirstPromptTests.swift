import XCTest
@testable import FugueDeck

/// Which first prompts Deck puts on an agent's command line (every agent's) and how.
final class DeckCursorFirstPromptTests: XCTestCase {
    func testOnlyCursorsPlainFirstPromptsGoOnItsCommandLine() {
        XCTAssertEqual(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: "  test msg \n", hasImages: false), "test msg")
        XCTAssertEqual(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: "it's \"q\"\n@src/a.swift 你好", hasImages: false),
                       "it's \"q\"\n@src/a.swift 你好")
        // Typed as before: pasted images, a lone /command, nothing to send.
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: "look at this", hasImages: true))
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: "/model", hasImages: false))
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: "  ", hasImages: false))
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .cursor, prompt: nil, hasImages: false))
        XCTAssertEqual(DeckAgentLaunch.commandLinePromptFeature(for: .cursor), DeckServerFeatureName.agentLaunchCursorPrompt)
    }

    /// Every other agent too (Codex and TRAE on the server's app-server, Antigravity):
    /// a plain first prompt goes on the command line, gated by the agent's own server feature
    /// (`agent_launch.<agent>_prompt.v1`), each in a form that is only ever its prompt; pasted
    /// images and a lone `/command` stay typed.
    func testEveryAgentsPlainFirstPromptGoesOnItsCommandLine() {
        for agent in DeckAgentPreset.allCases {
            XCTAssertEqual(DeckAgentLaunch.commandLinePrompt(agent: agent, prompt: " test msg\n", hasImages: false), "test msg", "\(agent)")
            XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: agent, prompt: "look", hasImages: true), "\(agent)")
            XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: agent, prompt: "/model", hasImages: false), "\(agent)")
            XCTAssertEqual(DeckAgentLaunch.commandLinePromptFeature(for: agent), "agent_launch.\(agent.serverAgentID)_prompt.v1", "\(agent)")
        }
        func tail(_ agent: DeckAgentPreset, _ prompt: String) -> [String] {
            let base = DeckAgentLaunch.make(agent: agent, modelID: nil, effort: nil, claudeMode: .bypassPermissions)
            let launch = base.withFirstPrompt(prompt)
            XCTAssertEqual(launch.prompt, prompt)
            XCTAssertEqual(Array(launch.command.prefix(base.command.count)), base.command)
            return Array(launch.command.dropFirst(base.command.count))
        }
        // `codex -- exec` can never run Codex's exec; `-p hi` is no option.
        XCTAssertEqual(tail(.codex, "exec"), ["--", "exec "])
        XCTAssertEqual(tail(.codex, "-p hi"), ["--", "-p hi"])
        XCTAssertEqual(tail(.trae, "login"), ["--", "login "])
        XCTAssertEqual(tail(.agy, "-p update"), ["-i", "-p update"])
    }

    /// Claude Code too (user report, Claude Code 2.1.348 starting slowly): the user's kind of
    /// prompt, an `@path` mention and Chinese text on a new line, goes on its command line whole;
    /// pasted images and a lone `/command` stay typed.
    func testClaudesPlainFirstPromptsGoOnItsCommandLine() {
        XCTAssertEqual(DeckAgentLaunch.commandLinePrompt(agent: .claude, prompt: "@/Users/me/ink/\n看看这个目录\n", hasImages: false),
                       "@/Users/me/ink/\n看看这个目录")
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .claude, prompt: "look at this", hasImages: true))
        XCTAssertNil(DeckAgentLaunch.commandLinePrompt(agent: .claude, prompt: "/compact", hasImages: false))
        XCTAssertEqual(DeckAgentLaunch.commandLinePromptFeature(for: .claude), DeckServerFeatureName.agentLaunchClaudePrompt)

        let base = DeckAgentLaunch.make(agent: .claude, modelID: "default", effort: "high", claudeMode: .bypassPermissions)
        let launch = base.withFirstPrompt("-p hi")
        XCTAssertEqual(launch.command, base.command + ["--", "-p hi"])
        XCTAssertEqual(launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)["prompt"] as? String,
                       "-p hi")
        // `claude -- update` would update Claude Code instead of starting a conversation.
        XCTAssertEqual(base.withFirstPrompt("update").command.suffix(2), ["--", "update "])
    }

    func testTheFirstPromptFollowsDoubleDashAndALoneWordNamesNoCommand() {
        let base = DeckAgentLaunch.make(agent: .cursor, modelID: "auto", effort: nil, claudeMode: .plan)
        XCTAssertNil(base.prompt)
        XCTAssertNil(base.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)["prompt"])

        let launch = base.withFirstPrompt("-v fix it")
        XCTAssertEqual(launch.command, base.command + ["--", "-v fix it"])
        XCTAssertEqual(launch.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)["prompt"] as? String,
                       "-v fix it")
        // `cursor-agent -- status` would run its status command.
        XCTAssertEqual(base.withFirstPrompt("status").command.suffix(2), ["--", "status "])
        XCTAssertEqual(DeckAgentLaunch.promptArgument("gpt-5.2"), "gpt-5.2 ")
        XCTAssertEqual(DeckAgentLaunch.promptArgument("你好"), "你好")
        XCTAssertEqual(DeckAgentLaunch.promptArgument("fix it"), "fix it")
    }
}
