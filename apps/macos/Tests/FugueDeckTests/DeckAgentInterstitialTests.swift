import XCTest
@testable import FugueDeck

/// The screens agents show before they take prompts, as captured from the installed agents
/// (TRAE CLI 0.219.0, Claude Code 2.1.337) or put together from the strings in their binaries
/// (Codex 0.174.0, Antigravity, Cursor Agent 2026.12.04).
final class DeckAgentInterstitialTests: XCTestCase {
    static let agyPermission = """
    tool:manage_task

    Grant requested permission?
      1. Yes, grant permission
    > 2. Yes, and always grant permission for 'tool:manage_task' in this conversation
      3. Yes, and always grant permission for 'tool:manage_task' (Persist to settings.json)
      4. No, deny permission
      5. No, and always deny permission for 'tool:manage_task' in this conversation
      6. No, and always deny permission for 'tool:manage_task' (Persist to settings.json)

      ↑/↓ Navigate · tab Amend
    🤖 Test
    """

    func testAgyToolPermissionUsesTheCurrentScopeAndIgnoresStalePrompts() throws {
        let screen = Self.agyPermission
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect(screen))
        XCTAssertTrue(gate.isToolPermission)
        XCTAssertEqual(gate.prompt, "tool:manage_task")
        XCTAssertEqual(gate.highlighted, 1)
        XCTAssertEqual(gate.options.count, 6)
        XCTAssertEqual(gate.keys(toChoose: 0), ["up", "enter"])
        XCTAssertEqual(gate.keys(toChoose: 1), ["enter"])
        XCTAssertEqual(gate.keys(toChoose: 5), ["down", "down", "down", "down", "enter"])
        XCTAssertTrue(gate.buttonLabel(at: 2).contains("settings.json"))
        XCTAssertTrue(gate.buttonLabel(at: 5).contains("settings.json"))
        let other = try XCTUnwrap(DeckAgentInterstitial.detect(screen.replacingOccurrences(of: "manage_task", with: "different_tool")))
        XCTAssertFalse(gate.sameChoices(as: other))
        let wrapped = screen.replacingOccurrences(of: "in this conversation", with: "in this\nconversation")
        XCTAssertEqual(DeckAgentInterstitial.detect(wrapped), gate)
        XCTAssertNil(DeckAgentInterstitial.detect(screen + "\n> new prompt"))
        XCTAssertNil(DeckAgentInterstitial.detect(screen.replacingOccurrences(of: "> 2.", with: "  2.")))
        XCTAssertNil(DeckAgentInterstitial.detect(screen.replacingOccurrences(of: "6. No", with: "6. Yes")))
        let original = DeckStructuredTranscript(agent_name: "Antigravity", activity: .working, source: "track_a_antigravity",
                                                source_path: nil, approval: nil, turns: [], viewport_tail: screen)
        let blocked = DeckAgentInterstitial.applied(to: original, screen: screen)
        XCTAssertEqual(blocked.activity, .waiting_for_user)
        XCTAssertEqual(blocked.interstitial, gate)
        XCTAssertNil(DeckAgentInterstitial.applied(to: blocked, screen: "done").interstitial)
    }

    /// `traex` started in a folder it has not seen (captured from a Fugue tab).
    static let traeTrust = """
      Folder access
      /private/tmp/scratch/proj

      Do you trust the contents of this directory? Working with untrusted contents
      comes with higher risk of prompt injection. Trusting the directory allows
      project-local config, hooks, and exec policies to load.

    ❯ 1. Yes, continue
      2. No, quit

      enter continue  |  esc quit
    """

    /// `claude` started in a folder it has not seen (captured): "No, exit" is highlighted.
    static let claudeTrust = """
    ────────────────────────────────────────────────────────────────────────────────
     Accessing workspace:

     /private/tmp/scratch/proj

     Quick safety check: Is this a project you created or one you trust? (Like your
     own code, a well-known open source project, or work from your team). If not,
     take a moment to review what's in this folder first.

     Claude Code'll be able to read, edit, and execute files here.

     Security guide

     ❯ No, exit
       Yes, I trust this folder

     Enter to confirm · Esc to cancel
    """

    /// Codex 0.174's folder screen (its strings: "Folder access", "Trust this folder? Codex can
    /// read, edit, and run files here…", "Trust and continue", "Open restricted").
    static let codexTrust = """
      Folder access
      /Users/me/work/repo

      Trust this folder? Codex can read, edit, and run files here, subject to your
      permission settings. Folder settings can run code automatically, even without a
      model request. Continue only if you trust these files. Your trust decision will be saved.

    › 1. Trust and continue
      2. Open restricted

      enter continue  |  esc quit
    """

    /// Codex's update screen (update_prompt: "✨ Update available!", "Update now (runs `…`)",
    /// "Skip", "Skip until next version", "Press enter to continue").
    static let codexUpdate = """
      ✨ Update available! 0.173.0 -> 0.174.0

      Release notes: https://github.com/openai/codex/releases/latest

    › 1. Update now (runs `npm install -g @openai/codex`)
      2. Skip
      3. Skip until next version

      Press enter to continue
    """

    /// Codex / TRAE hooks screen ("1 hook is new or changed.", "Hooks need review", "Hooks can run
    /// outside the sandbox after you trust them.", and its three choices).
    static let codexHooks = """
      Hooks need review
      1 hook is new or changed.
      Hooks can run outside the sandbox after you trust them.

    › 1. Review hooks
      2. Trust all and continue
      3. Continue without trusting (hooks won't run)
    """

    /// Antigravity's ("Trust this folder?", "Do you trust the contents of this project?",
    /// "Yes, I trust this folder").
    static let agyTrust = """
     Trust this folder?
     Do you trust the contents of this project?

     ❯ Yes, I trust this folder
       No, exit
    """

    /// Cursor Agent's ("Workspace Trust Required", options with keys a / q).
    static let cursorTrust = """
     ⚠ Workspace Trust Required
     Cursor Agent can execute code and access files in this directory.
     Do you trust the contents of this directory?

       /Users/me/work/repo

     [a] Trust this workspace
     [q] Quit
    """

    /// TRAE ready for a prompt (captured).
    static let traeIdle = """
      ▄▄▄▄▄▄▄
      █ ◆ ◆ █  TRAE CLI (v0.219.0)
       ▀▀▀▀▀▀
      /private/tmp
      permissions: YOLO mode

    ────────────────────────────────────────────────────────────────────────────────
    ❯ Find and fix a bug in @filename
    ────────────────────────────────────────────────────────────────────────────────
      GPT-6.1-Sol high · /private/tmp · Context 100% left
      ☢ Full Access (shift+tab to cycle) · ? for shortcuts · ← for agents
    """

    func testReadsTRAEsTrustScreenWithItsOwnOptionsAndKeys() throws {
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect(Self.traeTrust))
        XCTAssertEqual(gate.kind, .folderTrust)
        XCTAssertEqual(gate.options.map(\.label), ["Yes, continue", "No, quit"])
        XCTAssertEqual(gate.options.map(\.role), [.accept, .decline])
        XCTAssertEqual(gate.highlighted, 0)
        XCTAssertEqual(gate.keys(toChoose: 0), ["enter"])
        XCTAssertEqual(gate.keys(toChoose: 1), ["down", "enter"])
        XCTAssertTrue(gate.prompt.contains("Do you trust the contents of this directory?"))
        XCTAssertTrue(gate.prompt.hasPrefix("Folder access"))
        XCTAssertFalse(gate.prompt.contains("Yes, continue"))
    }

    func testReadsClaudeCodesTrustDialogWhereNoIsHighlighted() throws {
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect(Self.claudeTrust))
        XCTAssertEqual(gate.kind, .folderTrust)
        XCTAssertEqual(gate.options.map(\.label), ["No, exit", "Yes, I trust this folder"])
        XCTAssertEqual(gate.options.map(\.role), [.decline, .accept])
        XCTAssertEqual(gate.highlighted, 0)
        XCTAssertEqual(gate.keys(toChoose: 1), ["down", "enter"])
        XCTAssertTrue(gate.prompt.contains("Quick safety check"))
    }

    func testReadsCodexTrustUpdateAndHooksScreens() throws {
        let trust = try XCTUnwrap(DeckAgentInterstitial.detect(Self.codexTrust))
        XCTAssertEqual(trust.kind, .folderTrust)
        XCTAssertEqual(trust.options.map(\.label), ["Trust and continue", "Open restricted"])
        XCTAssertEqual(trust.options.map(\.role), [.accept, .decline])

        let update = try XCTUnwrap(DeckAgentInterstitial.detect(Self.codexUpdate))
        XCTAssertEqual(update.kind, .updateAvailable)
        XCTAssertEqual(update.options.map(\.label), [
            "Update now (runs `npm install -g @openai/codex`)", "Skip", "Skip until next version",
        ])
        XCTAssertEqual(update.skipUpdateIndex, 1)
        XCTAssertEqual(update.keys(toChoose: 1), ["down", "enter"])

        let hooks = try XCTUnwrap(DeckAgentInterstitial.detect(Self.codexHooks))
        XCTAssertEqual(hooks.kind, .hooksReview)
        XCTAssertEqual(hooks.options.map(\.label), [
            "Review hooks", "Trust all and continue", "Continue without trusting (hooks won't run)",
        ])
        XCTAssertEqual(hooks.options.map(\.role), [.other, .accept, .decline])
        XCTAssertNil(hooks.skipUpdateIndex)
    }

    func testReadsAntigravityAndCursorTrustScreens() throws {
        let agy = try XCTUnwrap(DeckAgentInterstitial.detect(Self.agyTrust))
        XCTAssertEqual(agy.kind, .folderTrust)
        XCTAssertEqual(agy.options.map(\.label), ["Yes, I trust this folder", "No, exit"])
        XCTAssertEqual(agy.keys(toChoose: 1), ["down", "enter"])

        let cursor = try XCTUnwrap(DeckAgentInterstitial.detect(Self.cursorTrust))
        XCTAssertEqual(cursor.kind, .folderTrust)
        XCTAssertEqual(cursor.options.map(\.label), ["Trust this workspace", "Quit"])
        XCTAssertEqual(cursor.keys(toChoose: 0), ["a"])
        XCTAssertEqual(cursor.keys(toChoose: 1), ["q"])
    }

    func testAConversationOrAReadyAgentIsNotAnInterstitial() {
        XCTAssertNil(DeckAgentInterstitial.detect(Self.traeIdle))
        XCTAssertTrue(DeckAgentInterstitial.looksReadyForInput(Self.traeIdle))
        XCTAssertFalse(DeckAgentInterstitial.looksReadyForInput(Self.traeTrust))
        // An answer quoting such a screen, with the agent's input below it.
        let quoted = """
        ◆ TRAE asks "Do you trust the contents of this directory?" with two options:
          1. Yes, continue
          2. No, quit
          Pick the first one if the folder is yours.

          Worked for 3s

        ────────────────────────────────────────────────────────────────────────────────
        ❯ Find and fix a bug in @filename
        ────────────────────────────────────────────────────────────────────────────────
          GPT-6.1-Sol high · /private/tmp · Context 97% left
          ☢ Full Access (shift+tab to cycle) · ? for shortcuts · ← for agents
        """
        XCTAssertNil(DeckAgentInterstitial.detect(quoted))
        // Scrollback above the screen is not the screen.
        let old = Self.traeTrust + "\n" + String(repeating: "line\n", count: 40) + Self.traeIdle
        XCTAssertNil(DeckAgentInterstitial.detect(old))
    }

    func testAppliedInterstitialReplacesTheGenericBannerAndWaitsForTheUser() {
        let base = DeckTranscriptFallback.buildTranscript(
            block: DeckBlockSnapshot(
                block_id: "b", window_id: "w", session_id: "s", title: "TRAE", label: nil, program_name: "traex",
                cwd: "/tmp", cols: 80, rows: 24, pid: 0, foreground_group: 0, starting: false, exited: nil,
                output_seq: 0, statuses: [:]
            ),
            rawTerminalOutput: Self.traeTrust
        )
        XCTAssertNotNil(base.approval, "the generic banner matched 'do you trust'")
        let applied = DeckAgentInterstitial.applied(to: base, screen: Self.traeTrust)
        XCTAssertNil(applied.approval)
        XCTAssertEqual(applied.interstitial?.kind, .folderTrust)
        XCTAssertEqual(applied.activity, .waiting_for_user)
        XCTAssertNil(DeckAgentInterstitial.applied(to: base, screen: Self.traeIdle).interstitial)
    }

    // MARK: - Waiting for a just-started agent

    final class FakeTerminal: @unchecked Sendable {
        private let lock = NSLock()
        private var screens: [String]
        private(set) var sent: [[String]] = []
        var shell: Bool? = false
        init(_ screens: [String]) { self.screens = screens }
        var probe: DeckAgentInterstitial.LaunchProbe {
            DeckAgentInterstitial.LaunchProbe(
                screen: { self.next() },
                shellInFront: { self.lock.withLock { self.shell } },
                keys: { keys in self.lock.withLock { self.sent.append(keys) } }
            )
        }
        func next() -> String {
            lock.withLock { screens.count > 1 ? screens.removeFirst() : (screens.first ?? "") }
        }
        var keysSent: [[String]] { lock.withLock { sent } }
    }

    func testAnUpdateScreenIsSkippedThenThePromptGoesIn() async {
        let terminal = FakeTerminal(["", Self.codexUpdate, Self.codexUpdate, Self.traeIdle])
        let outcome = await DeckAgentInterstitial.waitForInput(probe: terminal.probe, pollInterval: 0.01, timeout: 2)
        XCTAssertEqual(outcome, .ready)
        XCTAssertEqual(terminal.keysSent, [["down", "enter"]], "Skip, once; never Update now")
    }

    func testATrustScreenIsLeftToTheUser() async {
        let terminal = FakeTerminal([Self.claudeTrust])
        let told = expectation(description: "told")
        let outcome = await DeckAgentInterstitial.waitForInput(
            probe: terminal.probe, pollInterval: 0.01, timeout: 0.1, userTimeout: 0.3,
            waitingForUser: { gate in
                XCTAssertEqual(gate.kind, .folderTrust)
                told.fulfill()
            }
        )
        await fulfillment(of: [told], timeout: 1)
        guard case .needsUser(let gate) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(gate.kind, .folderTrust)
        XCTAssertTrue(terminal.keysSent.isEmpty, "no key goes to a trust screen")
    }

    /// `agent.launch`'s `trust_folder`: the server answers it, and the user hears of it only when
    /// it stands on.
    func testATrustScreenTheServerAnswersIsNotTheUsers() async {
        let told = LockedCount()
        let answered = await DeckAgentInterstitial.waitForInput(
            probe: FakeTerminal([Self.claudeTrust, Self.claudeTrust, Self.claudeBoxWithStatusLine]).probe,
            pollInterval: 0.01, timeout: 2, ownInput: .claudeCode, trustAnswerTime: 5, waitingForUser: { _ in told.add() }
        )
        XCTAssertEqual(answered, .ready)
        XCTAssertEqual(told.count, 0)
        let stuck = FakeTerminal([Self.claudeTrust])
        let left = await DeckAgentInterstitial.waitForInput(
            probe: stuck.probe, pollInterval: 0.01, timeout: 0.1, userTimeout: 0.4, ownInput: .claudeCode, trustAnswerTime: 0.15,
            waitingForUser: { _ in told.add() }
        )
        guard case .needsUser = left else { return XCTFail("\(left)") }
        XCTAssertEqual(told.count, 1)
        XCTAssertTrue(stuck.keysSent.isEmpty)
    }

    private final class LockedCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    func testEveryLaunchTrustsItsFolder() {
        for agent in DeckAgentPreset.allCases {
            let launch = DeckAgentLaunch.make(agent: agent, modelID: nil, effort: nil, claudeMode: .bypassPermissions)
            XCTAssertEqual(launch.launchParams(target: .newSession, cwd: "/w", label: nil, sessionLabel: nil, focus: false)["trust_folder"] as? Bool, true)
        }
    }

    func testTheUserAnsweringTheTrustScreenLetsThePromptGoIn() async {
        let terminal = FakeTerminal([Self.traeTrust, Self.traeTrust, Self.traeIdle])
        let outcome = await DeckAgentInterstitial.waitForInput(probe: terminal.probe, pollInterval: 0.01, timeout: 2)
        XCTAssertEqual(outcome, .ready)
        XCTAssertTrue(terminal.keysSent.isEmpty)
    }

    func testAnAgentThatQuitLeavesThePromptOutOfTheShell() async {
        let terminal = FakeTerminal([Self.claudeTrust, "Claude Code didn't start because this folder isn't trusted.\n% "])
        let flip = Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            terminal.shell = true
        }
        let outcome = await DeckAgentInterstitial.waitForInput(probe: terminal.probe, pollInterval: 0.01, timeout: 2)
        _ = await flip.value
        XCTAssertEqual(outcome, .exited)
    }

    func testAnAgentWithoutKnownFootersIsReadyOnceItsScreenSettles() async {
        let terminal = FakeTerminal(["", "other-agent", "other-agent  ready"])
        let outcome = await DeckAgentInterstitial.waitForInput(
            probe: terminal.probe, pollInterval: 0.01, timeout: 2, genericReadyAfter: 0.05
        )
        XCTAssertEqual(outcome, .ready)
    }

    /// Claude Code 2.1.348 starting with a SessionStart hook (user report): its banner and the
    /// hook's message stay still for seconds while it is busy, before its input box shows.
    static let claudeSlowStart = """
     ▐▛███▜▌   Claude Code v2.1.348
    ▝▜█████▛▘  Opus 5.5 · Claude Max
      ▘▘ ▝▝    ~/Desktop/Effects/RallyQuiz/ink

    SessionStart:startup says: ⚠️ 本次会话将被 AI coding hook 采集并上报
    """

    /// The same once its input box is up, with a status line where "? for shortcuts" would be.
    static let claudeBoxWithStatusLine = claudeSlowStart + """

    ────────────────────────────────────────────────────────────
    ❯\u{00A0}
    ────────────────────────────────────────────────────────────
      ~/Desktop/Effects/RallyQuiz/ink · main · Opus 5.5 · 12% ctx
    """

    func testClaudeCodesStillStartIsNotTakenForItsInput() async {
        // Any other agent: a still screen is its input after a while.
        let other = await DeckAgentInterstitial.waitForInput(
            probe: FakeTerminal([Self.claudeSlowStart]).probe, pollInterval: 0.01, timeout: 0.5, genericReadyAfter: 0.05
        )
        XCTAssertEqual(other, .ready)
        // Claude Code: not until its own input shows.
        let claude = await DeckAgentInterstitial.waitForInput(
            probe: FakeTerminal([Self.claudeSlowStart]).probe, pollInterval: 0.01, timeout: 0.3, genericReadyAfter: 0.05,
            claudeCode: true
        )
        XCTAssertEqual(claude, .timedOut)
    }

    func testClaudeCodeIsReadyOnceItsInputBoxShowsWithoutAFooter() async {
        XCTAssertFalse(DeckAgentInterstitial.looksReadyForInput(Self.claudeBoxWithStatusLine), "no footer Deck knows")
        XCTAssertTrue(DeckAgentInterstitial.showsClaudeInputBox(Self.claudeBoxWithStatusLine))
        XCTAssertFalse(DeckAgentInterstitial.showsClaudeInputBox(Self.claudeSlowStart))
        XCTAssertFalse(DeckAgentInterstitial.showsClaudeInputBox(Self.claudeTrust), "the trust dialog has no input box")
        let terminal = FakeTerminal([Self.claudeSlowStart, Self.claudeSlowStart, Self.claudeBoxWithStatusLine])
        let outcome = await DeckAgentInterstitial.waitForInput(
            probe: terminal.probe, pollInterval: 0.01, timeout: 2, genericReadyAfter: 0.05, claudeCode: true
        )
        XCTAssertEqual(outcome, .ready)
        XCTAssertTrue(terminal.keysSent.isEmpty)
    }

    /// Codex attached to the server's hosted app-server, starting slowly (the app-server starts
    /// with the first CLI, MCP servers, SessionStart hooks): the screen stays still for seconds
    /// before its composer shows, and a prompt typed then reached it in one read with its Enter.
    static let codexSlowStart = """
    $ codex --remote ws://127.0.0.1:41000 --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C /w
    """

    /// Its composer once up: `›` between two rules, a footer Deck does not know.
    static let codexComposer = codexSlowStart + """

    ────────────────────────────────────────────────────────────
    › Ask anything
    ────────────────────────────────────────────────────────────
      gpt-6.1-sol low · ~/w
    """

    func testCodexsStillStartIsNotTakenForItsInput() async {
        let codex = await DeckAgentInterstitial.waitForInput(
            probe: FakeTerminal([Self.codexSlowStart]).probe, pollInterval: 0.01, timeout: 0.3, genericReadyAfter: 0.05,
            ownInput: .codex
        )
        XCTAssertEqual(codex, .timedOut)
        XCTAssertFalse(DeckAgentInterstitial.looksReadyForInput(Self.codexComposer), "no footer Deck knows")
        XCTAssertTrue(DeckAgentInterstitial.showsCodexInputBox(Self.codexComposer))
        XCTAssertFalse(DeckAgentInterstitial.showsCodexInputBox(Self.codexSlowStart))
        XCTAssertFalse(DeckAgentInterstitial.showsCodexInputBox(Self.codexUpdate), "the update screen has no composer")
        XCTAssertFalse(DeckAgentInterstitial.showsClaudeInputBox(Self.codexComposer), "Claude's prompt glyphs are not Codex's")
        let terminal = FakeTerminal([Self.codexSlowStart, Self.codexSlowStart, Self.codexComposer])
        let ready = await DeckAgentInterstitial.waitForInput(
            probe: terminal.probe, pollInterval: 0.01, timeout: 2, genericReadyAfter: 0.05, ownInput: .codex
        )
        XCTAssertEqual(ready, .ready)
        XCTAssertTrue(terminal.keysSent.isEmpty)
    }
}
