import Foundation
import XCTest
@testable import FugueDeck

/// The composer's model chip shows what the agent in the tab runs (live QA 2026-12-07, item 4):
/// a Codex tab running medium showed "Low" (the catalog's default for the model), one running
/// another model showed "GPT-6.2-Sol", and switching the new tab's picker from Codex to Claude
/// kept Codex's "Low".
@MainActor
final class DeckRunningModelTests: XCTestCase {
    /// Codex's catalog as its models cache has it: GPT-6.2-Sol, default effort low.
    private let codexCatalog = [
        DeckAppServerModel(id: "gpt-6.2-sol", model: "gpt-6.2-sol", displayName: "GPT-6.2-Sol",
                           supportedEfforts: ["low", "medium", "high", "xhigh"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low", isDefault: true),
        DeckAppServerModel(id: "gpt-6.2-astra", model: "gpt-6.2-astra", displayName: "GPT-6.2-Astra",
                           supportedEfforts: ["low", "medium", "high"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low"),
    ]

    /// The bottom of Codex's screen, as `capture` gives it (the footer under the input box).
    private func codexScreen(footer: String) -> String {
        """
        • Ran ls
          └ app.py notes.txt

        ────────────────────────────────────────────────────────────
        › Ask Codex to do anything
        ────────────────────────────────────────────────────────────
          \(footer) · /tmp/qa/repo · main · Context 3% used
          ← for agents · ? for shortcuts
        """
    }

    func testTheFooterAndConfigAreRead() {
        XCTAssertEqual(DeckRunningModel.codexFooter(codexScreen(footer: "GPT-6.2-Sol medium")).map { "\($0.model)|\($0.effort ?? "")" }, "GPT-6.2-Sol|medium")
        XCTAssertEqual(DeckRunningModel.codexFooter(codexScreen(footer: "qa-nonexistent-model high")).map(\.model), "qa-nonexistent-model")
        XCTAssertEqual(DeckRunningModel.codexFooter(codexScreen(footer: "GPT-6.2-Sol high fast")).map { "\($0.model)|\($0.effort ?? "")" }, "GPT-6.2-Sol|high")
        XCTAssertNil(DeckRunningModel.codexFooter("› hi\nnot a footer line"), "no effort, no footer")
        XCTAssertNil(DeckRunningModel.codexFooter("GPT-6.2-Sol medium · x"), "only under the input box")
        // TRAE 0.219 draws its input line with ❯ (seen in a terminal, 2026-12-08).
        let trae = """
        ────────────────────────────────────────
        ❯ Find and fix a bug in @filename
        ────────────────────────────────────────
          GPT-6.2-Sol low · ~ · Context 100% left
          ☢ Full Access (shift+tab to cycle) · ? for shortcuts
        """
        XCTAssertEqual(DeckRunningModel.codexFooter(trae).map { "\($0.model)|\($0.effort ?? "")" }, "GPT-6.2-Sol|low")

        let config = DeckRunningModel.configDefaults(toml: """
        model_reasoning_effort = "medium" # the default
        model = "gpt-6.2-sol"

        [profiles.fast]
        model = "gpt-6.2-astra"
        model_reasoning_effort = "low"
        """)
        XCTAssertEqual(config.model, "gpt-6.2-sol")
        XCTAssertEqual(config.effort, "medium")
    }

    /// Codex writes the model and effort of each turn (`turn_context`); every turn read after it
    /// carries them, so the latest turn tells what the tab runs since its last `/model`.
    func testACodexLogsTurnsCarryTheirModelAndEffort() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        func item(_ type: String, _ text: String) -> String {
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"\#(type)","id":"\#(UUID().uuidString)","content":[{"type":"text","text":"\#(text)"}]}}}"#
        }
        try [
            #"{"type":"session_meta","payload":{"id":"t"}}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-6.2-sol","effort":"medium","turn_id":"1"}}"#,
            item("UserMessage", "hi"), item("AgentMessage", "hello"),
            #"{"type":"turn_context","payload":{"model":"qa-nonexistent-model","effort":"high","turn_id":"2"}}"#,
            item("UserMessage", "again"),
        ].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: url))
        XCTAssertEqual(turns.map(\.model), ["gpt-6.2-sol", "gpt-6.2-sol", "qa-nonexistent-model"])
        XCTAssertEqual(turns.last?.effort, "high")
    }

    /// A Codex tab started in the terminal (mock socket): the chip shows its footer's model and
    /// effort, a model outside the catalog by its own name; without a footer, the log's latest turn.
    func testACodexTerminalTabsChipShowsWhatItRuns() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [.init(id: "window:qa-codex", label: "qa-codex", blockID: "block:qa-codex", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle")],
            captureText: codexScreen(footer: "GPT-6.2-Sol medium")
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.discoveredModelsByAgent[.codex] = codexCatalog
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:qa", windowID: "window:qa-codex")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-sol")
        XCTAssertEqual(store.effectiveComposerCatalogModel?.displayName, "GPT-6.2-Sol")
        XCTAssertEqual(store.effectiveComposerEffort, "medium", "what the footer says, not the catalog's low")

        // `codex -m qa-nonexistent-model`: shown by its own name, not as the catalog's default.
        server.setCaptureText(blockID: "block:qa-codex", text: codexScreen(footer: "qa-nonexistent-model medium"))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "qa-nonexistent-model")
        XCTAssertNil(store.effectiveComposerCatalogModel)
        XCTAssertEqual(store.effectiveComposerEffort, "medium")

        // No footer on screen (a picker open over it): the log's latest turn.
        store.activeRawTerminal = "Select model\n› 1. gpt-6.2-sol"
        var transcript = try XCTUnwrap(store.activeTranscript)
        var turn = DeckTranscriptTurn(id: "u9", kind: .user, text: "again")
        turn.model = "gpt-6.2-astra"
        turn.effort = "high"
        transcript.turns = [turn]
        store.activeTranscript = transcript
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-astra")
        XCTAssertEqual(store.effectiveComposerEffort, "high")
    }

    /// A Claude tab: a model picked in Deck shows until Claude logs an answer after the pick;
    /// from then on the log tells (a `/model` typed in the terminal included).
    func testAClaudeTabsPickShowsUntilAnAnswerComesAfterIt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [.init(id: "window:qa-claude", label: "qa-claude", blockID: "block:qa-claude", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")]
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        // Claude Code's own list, as `claude` reports it.
        let efforts = ["low", "medium", "high", "xhigh"].map { DeckReasoningEffortOption(effort: $0) }
        store.discoveredModelsByAgent[.claude] = [
            DeckAppServerModel(id: "default", model: "", displayName: "Default (Opus 5.5)", supportedEfforts: efforts, defaultEffort: "high", isDefault: true),
            DeckAppServerModel(id: "opus", model: "opus", displayName: "Opus 5.5", supportedEfforts: efforts, defaultEffort: "high"),
            DeckAppServerModel(id: "sonnet", model: "sonnet", displayName: "Sonnet 5.5", supportedEfforts: efforts, defaultEffort: "high"),
        ]
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:qa", windowID: "window:qa-claude")
        let key = try XCTUnwrap(store.activeThreadKey)
        func answer(_ id: String, model: String, effort: String? = nil) -> DeckTranscriptTurn {
            var turn = DeckTranscriptTurn(id: id, kind: .assistant, text: "ok")
            turn.model = model
            turn.effort = effort
            return turn
        }
        func show(_ turns: [DeckTranscriptTurn]) {
            store.activeTranscript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude",
                                                             source_path: "/s.jsonl", approval: nil, turns: turns, viewport_tail: "")
        }
        // Deck started it with Sonnet; it has answered with Opus since (`/model` in the terminal).
        store.selectedModelByThread[key] = "sonnet"
        show([answer("a1", model: "claude-opus-5-5", effort: "high")])
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        XCTAssertEqual(store.effectiveComposerEffort, "high")

        // Sonnet picked here: shown until an answer comes after the pick.
        store.selectComposerModel("sonnet")
        store.selectComposerEffort("low")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "sonnet")
        XCTAssertEqual(store.effectiveComposerEffort, "low")
        store.pendingTerminalSettingsByThread.removeValue(forKey: key) // typed into the agent
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "sonnet", "no answer after the pick yet")
        show([answer("a1", model: "claude-opus-5-5", effort: "high"), answer("a2", model: "claude-sonnet-5-5", effort: "low")])
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "sonnet")
        show([answer("a1", model: "claude-opus-5-5", effort: "high"), answer("a2", model: "claude-sonnet-5-5", effort: "low"),
              answer("a3", model: "claude-opus-5-5", effort: "xhigh")])
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus", "the terminal's /model, logged")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh")
    }

    /// The new tab's picker: Codex (Low picked), then Claude: Claude's own default effort.
    /// Codex's default is its config's effort, not the catalog's.
    func testThePickerResetsTheEffortPerAgent() {
        let store = DeckStore(autoStart: false)
        store.discoveredModelsByAgent[.codex] = codexCatalog
        store.agentConfigDefaults[.codex] = (Date(), "gpt-6.2-sol", "medium")
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex)
        XCTAssertEqual(store.effectiveComposerEffort, "medium", "Codex's config, not the catalog's low")
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-sol")
        store.selectComposerEffort("low")
        XCTAssertEqual(store.effectiveComposerEffort, "low")
        store.selectProviderModel(agent: .claude, modelID: "")
        XCTAssertEqual(store.effectiveComposerAgent, .claude)
        XCTAssertEqual(store.effectiveComposerEffort, "high", "Claude's default, not Codex's Low")
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-sol")
        XCTAssertEqual(store.effectiveComposerEffort, "medium")
    }

    func testCodexIsLaunchedWithThePickedEffort() {
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .codex, modelID: "gpt-6.2-sol", effort: "medium"),
            ["codex", "-c", "check_for_update_on_startup=false", "--model", "gpt-6.2-sol", "-c", "model_reasoning_effort=\"medium\""]
        )
        XCTAssertEqual(DeckModelCatalog.cliLaunchArguments(agent: .codex, modelID: nil, effort: nil),
                       ["codex", "-c", "check_for_update_on_startup=false"])
    }

    // MARK: Cursor

    /// The bottom of Cursor's screen as `capture` gives it (three of the user's tabs, 2026-12-18).
    private func cursorScreen(footer: String, bar: String = "  → Add a follow-up") -> String {
        """
          ● Done. The refresh no longer re-reads the files · 12% of them changed.


        \(bar)


          \(footer)
          ~/repos/Fugue · main
        """
    }

    /// Cursor's own list as the server gives it: the footer's 1M variant is not in it.
    private let cursorCatalog = [
        DeckAppServerModel(id: "auto", model: "auto", displayName: "Auto", isDefault: true),
        DeckAppServerModel(id: "composer-2.5", model: "composer-2.5", displayName: "Composer 2.5"),
        DeckAppServerModel(id: "gemini-4-neon-xhigh", model: "gemini-4-neon-xhigh", displayName: "Gemini 4 Neon Extra High"),
        DeckAppServerModel(id: "gpt-5.6-sol-xhigh", model: "gpt-5.6-sol-xhigh", displayName: "GPT-5.6 Sol 1M Extra High"),
    ]

    func testCursorsFooterNamesItsModel() {
        let wide = "Gemini 4 Neon 1M Extra High · MAX · 8.3%                      Run Everything"
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: wide)), "Gemini 4 Neon 1M Extra High")
        // Without MAX mode, without the context in use, with another approval mode, on a narrow terminal.
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: "Composer 2.5 · 12%          Auto-review")), "Composer 2.5")
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: "Auto                      Run in Sandbox")), "Auto")
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: "Gemini 4 Argon High · 1.9%")), "Gemini 4 Argon High")
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: "Auto Balance · MAX")), "Auto Balance")
        // Text typed in the bar wraps under its arrow: the footer is still the line under it.
        let typed = "  → Explain the change · 50%\n    and say why"
        XCTAssertEqual(DeckRunningModel.cursorFooter(cursorScreen(footer: wide, bar: typed)), "Gemini 4 Neon 1M Extra High")

        // Not a footer: the folder and branch under it, a line of the conversation, a screen
        // without the prompt bar, a menu open under the bar.
        XCTAssertNil(DeckRunningModel.cursorFooter("  → Add a follow-up\n\n  ~/repos/Fugue · main"))
        XCTAssertNil(DeckRunningModel.cursorFooter("  → Add a follow-up\n\n  All tests passed"))
        XCTAssertNil(DeckRunningModel.cursorFooter("  \(wide)\n  ~/repos/Fugue · main"), "only under the prompt bar")
        XCTAssertNil(DeckRunningModel.cursorFooter("  → /model\n\n  → Auto\n    Composer 2.5\n    GPT-5.2"))
    }

    func testCursorsFooterNameFindsItsEntryInTheList() {
        XCTAssertEqual(DeckRunningModel.cursorCatalogEntry(named: "Composer 2.5", in: cursorCatalog)?.id, "composer-2.5")
        XCTAssertEqual(DeckRunningModel.cursorCatalogEntry(named: "GPT-5.6 Sol 1M Extra High", in: cursorCatalog)?.id, "gpt-5.6-sol-xhigh",
                       "a name the list carries with its 1M is that entry")
        XCTAssertEqual(DeckRunningModel.cursorCatalogEntry(named: "Gemini 4 Neon 1M Extra High", in: cursorCatalog)?.id, "gemini-4-neon-xhigh",
                       "the 1M variant of a model the list carries without it")
        XCTAssertNil(DeckRunningModel.cursorCatalogEntry(named: "Some New Model", in: cursorCatalog))
    }

    /// A Cursor tab (mock socket): the chip names the model of Cursor's footer, not Deck's default
    /// ("Auto"); the picker marks its entry of the list; the name stays while the footer is covered.
    func testACursorTerminalTabsChipShowsWhatItRuns() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [.init(id: "window:qa-cursor", label: "qa-cursor", blockID: "block:qa-cursor", programName: "cursor-agent", title: "Cursor Agent", cwd: "/tmp", statusState: "idle")],
            captureText: cursorScreen(footer: "Gemini 4 Neon 1M Extra High · MAX · 8.3%                      Run Everything")
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.discoveredModelsByAgent[.cursor] = cursorCatalog
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:qa", windowID: "window:qa-cursor")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.effectiveComposerAgent, .cursor)
        XCTAssertEqual(store.activeTerminalCursorModelName, "Gemini 4 Neon 1M Extra High")
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "Gemini 4 Neon 1M Extra High", "the chip, as Cursor names it")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-4-neon-xhigh")
        XCTAssertEqual(store.effectiveComposerCatalogModel?.id, "gemini-4-neon-xhigh", "the entry the picker marks")

        // `/model` typed in the terminal: the footer names the new model.
        server.setCaptureText(blockID: "block:qa-cursor", text: cursorScreen(footer: "Composer 2.5 · 9%          Run Everything"))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "Composer 2.5")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "composer-2.5")

        // A model the list does not carry: by its own name, not as the default.
        server.setCaptureText(blockID: "block:qa-cursor", text: cursorScreen(footer: "Some New Model · 2%          Run Everything"))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "Some New Model")
        XCTAssertNil(store.effectiveComposerCatalogModel)

        // A menu over the footer: the last name read stays.
        store.activeRawTerminal = "  → /model\n\n  → Auto\n    Composer 2.5"
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "Some New Model")

        // Another agent's tab is not told by Cursor's footer.
        XCTAssertNil(DeckRunningModel.codexFooter(cursorScreen(footer: "Composer 2.5 · 9%          Run Everything")))
    }
}
