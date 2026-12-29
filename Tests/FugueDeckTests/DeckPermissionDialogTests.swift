import XCTest
@testable import FugueDeck

/// What an agent asks before it acts, read off its screen: the same screens as fugue-server's
/// reader (`server/crates/fugue-agents/tests/fixtures/screens`), so the Mac app and the web page
/// show one card.
final class DeckPermissionDialogTests: XCTestCase {
    static func screen(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("server/crates/fugue-agents/tests/fixtures/screens/\(name).txt"), encoding: .utf8)
    }

    /// A host's transcript carries the end of the screen without its blank rows.
    static func withoutBlankRows(_ screen: String) -> String {
        screen.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    private func gate(_ name: String) throws -> DeckAgentInterstitial {
        try XCTUnwrap(DeckAgentInterstitial.detect(Self.screen(name)), name)
    }

    func testACardSaysWhatIsAskedAndAboutWhat() throws {
        let codex = try gate("codex-approve-command")
        XCTAssertEqual(codex.kind, .permission)
        XCTAssertEqual(codex.heading, "Would you like to run the following command?")
        XCTAssertEqual(codex.prompt, """
        Reason: Do you want to allow network access to download the packages?
        $ make fetch \\
            --jobs 4 \\
            --mirror https://mirror.example.com
        """)
        XCTAssertEqual(codex.options.indices.map(codex.buttonLabel), [
            "Yes, proceed", "Yes, and don't ask again for commands that start with `make fetch`", "No, and tell Codex what to do differently",
        ])
        XCTAssertEqual(codex.options.map(\.role), [.accept, .accept, .decline])
        XCTAssertEqual(codex.keys(toChoose: 2), ["down", "down", "enter"])

        let edits = try gate("codex-approve-edits")
        XCTAssertEqual(edits.heading, "Would you like to make the following edits?")
        XCTAssertEqual(edits.prompt, "Reason: the file is outside the workspace")

        let network = try gate("codex-approve-network")
        XCTAssertEqual(network.heading, "Do you want to approve network access to \"api.example.com\"?")
        XCTAssertEqual(network.options.count, 4)

        let trae = try gate("trae-approve-command")
        XCTAssertEqual(trae.prompt, "Permission rule: git push needs approval\n$ git push origin demo")
        XCTAssertEqual(trae.buttonLabel(at: 3), "No, and tell TRAE CLI what to do differently")

        // Claude Code in a narrow terminal: the question and an option wrap.
        let claude = try gate("claude-edit-narrow")
        XCTAssertEqual(claude.heading, "Do you want to make this edit to settings.rs?")
        XCTAssertTrue(claude.prompt.hasPrefix("Edit file\nsrc/settings.rs\n"), claude.prompt)
        XCTAssertTrue(claude.prompt.contains("8 +    size: u16,"), claude.prompt)
        XCTAssertEqual(claude.buttonLabel(at: 1), "Yes, allow all edits during this session")

        // Cursor: no numbers, the command above the question and the reason below.
        let cursor = try gate("cursor-run-command")
        XCTAssertEqual(cursor.heading, "Run this command?")
        XCTAssertEqual(cursor.prompt, "$  git push origin demo in ~/work/demo\nNot in allowlist: git push")
        XCTAssertEqual(cursor.options.indices.map(cursor.buttonLabel), [
            "Run (once)", "Add Shell(git push) to allowlist?", "Run Everything", "Skip & tell the agent what to do instead",
        ])

        let agy = try gate("agy-approve-command")
        XCTAssertEqual(agy.heading, "Do you want to proceed?")
        XCTAssertEqual(agy.prompt, "Requesting permission for: make deploy")
    }

    /// TRAE's and Codex's model lists end with the same hint row as a request.
    func testAListTheUserOpenedAsksNothing() throws {
        let rule = String(repeating: "─", count: 40)
        let screens = [
            try Self.screen("trae-model-picker"),
            try Self.screen("codex-model-picker"),
            "  Update Model Permissions\n\n› 1. Read Only (current)  Can read files\n  2. Full Access          Can edit files\n\n  Press enter to confirm or esc to go back\n",
            "• Do you want me to go on?\n  1. Yes, with the tests\n  2. No, stop here\n\n› \n\n  ? for shortcuts\n",
            "• Which way?\n\n› yes, do the first\n  no need for the second\n\n  100% context left\n",
            "● It asks:\n  Would you like to run the following command?\n  ❯ 1. Yes, proceed\n    2. No\n\(rule)\n❯ \n\(rule)\n  ? for shortcuts\n",
        ]
        for screen in screens {
            for text in [screen, Self.withoutBlankRows(screen)] {
                XCTAssertNil(DeckPermissionDialog.read(text), text)
                XCTAssertNil(DeckAgentInterstitial.detect(text), text)
                XCTAssertNil(DeckTranscriptFallback.detectApproval(text), text)
            }
        }
    }

    /// A host on an older server says there is something to confirm for a model list as well.
    func testAnOldHostsConfirmationForAModelListIsDropped() throws {
        let screen = try Self.screen("trae-model-picker")
        var transcript = DeckStructuredTranscript(
            agent_name: "TRAE", activity: .waiting_for_user, source: "track_b", source_path: nil,
            approval: DeckApprovalPrompt(message: "Agent 正在等待你的确认", choices: []), turns: [], viewport_tail: screen
        )
        XCTAssertNil(DeckAgentInterstitial.applied(to: transcript, screen: screen).approval)
        transcript.approval?.message = "Trust the hooks?"
        XCTAssertNotNil(DeckAgentInterstitial.applied(to: transcript, screen: screen).approval, "a newer server says what it is")
    }

    /// The card drawn from a host's transcript is answered on the screen that has its blank rows.
    func testARequestIsTheSameWithoutItsBlankRows() throws {
        for name in ["codex-approve-command", "codex-approve-edits", "codex-approve-network", "trae-approve-command",
                     "claude-edit-narrow", "agy-approve-command", "cursor-run-command"] {
            let screen = try Self.screen(name)
            let whole = try XCTUnwrap(DeckAgentInterstitial.detect(screen), name)
            let bare = try XCTUnwrap(DeckAgentInterstitial.detect(Self.withoutBlankRows(screen)), name)
            XCTAssertTrue(whole.sameChoices(as: bare), "\(name): \(bare.prompt)")
            XCTAssertTrue(bare.sameChoices(as: whole), name)
        }
    }

    /// Codex asks for every command with the same choices: a click made for one is not for the next.
    func testAnotherCommandIsAnotherRequest() throws {
        let screen = try Self.screen("trae-approve-command")
        let first = try XCTUnwrap(DeckAgentInterstitial.detect(screen))
        let next = try XCTUnwrap(DeckAgentInterstitial.detect(screen.replacingOccurrences(of: "$ git push origin demo", with: "$ git push --force origin demo")))
        XCTAssertEqual(first.options, next.options)
        XCTAssertFalse(first.sameChoices(as: next))
        // The dialog half drawn, its command not there yet.
        var empty = first
        empty.prompt = ""
        XCTAssertFalse(first.sameChoices(as: empty))
    }

    /// The words of a trust screen in the conversation above are not what is asked.
    func testARequestUnderQuotedTrustWords() throws {
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect("• Codex asks \"Trust this folder?\" first.\n\n" + Self.screen("codex-approve-network")))
        XCTAssertEqual(gate.kind, .permission)
    }

    func testALongRequestIsShortenedInItsMiddle() throws {
        let body = (1...30).map { "  $ step \($0)\n" }.joined()
        let dialog = try XCTUnwrap(DeckPermissionDialog.read("  Would you like to run the following command?\n\n\(body)\n› 1. Yes, proceed (y)\n  2. No (esc)\n"))
        XCTAssertEqual(dialog.about.count, 14)
        XCTAssertEqual([dialog.about[0], dialog.about[8], dialog.about[13]], ["$ step 1", "…", "$ step 30"])
    }

    /// The generic approval (a transcript without a card, Feishu's words) says what it is for too.
    func testTheGenericApprovalQuotesTheRequest() throws {
        let approval = try XCTUnwrap(DeckTranscriptFallback.detectApproval(Self.screen("cursor-run-command")))
        XCTAssertEqual(approval.message, "$  git push origin demo in ~/work/demo\nNot in allowlist: git push\nRun this command?")
    }
}

/// A click on the card, with the mock Fugue: the terminal's highlight is moved to the choice, and
/// Return goes only while the same request is up with the highlight there.
@MainActor
final class DeckPermissionDialogStoreTests: XCTestCase {
    func testAClickAnswersTheRequestItWasMadeFor() async throws {
        let asked = try DeckPermissionDialogTests.screen("trae-approve-command")
        let moved = asked.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "❯ 2.")
        let screens = [
            "moved": moved,
            // The highlight did not follow the arrow.
            "missed": asked,
            // Another command, asked with the same choices, took its place.
            "another": moved.replacingOccurrences(of: "$ git push origin demo", with: "$ git push --force origin demo"),
        ]
        for (name, next) in screens {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            let sessionID = "session:cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd"
            server.seedSession(id: sessionID, label: "Work", windows: [
                .init(id: "window:w-t", label: "TRAE", blockID: "block:b-t", programName: "traex", title: "traex", cwd: server.dir, statusState: "blocked"),
            ], captureText: asked)
            server.onKey = { [weak server] block, key in
                if key == "down" { server?.setCaptureTextLocked(blockID: block, text: next) }
            }
            let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
            defer { store.shutdownAllTransports() }
            await store.connectHost(id: DeckHostConfig.localMac.id)
            store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-t")
            await store.refreshActiveBlockDetails()

            let gate = try XCTUnwrap(store.activeTranscript?.interstitial, name)
            XCTAssertEqual(gate.kind, .permission)
            XCTAssertEqual(gate.prompt, "Permission rule: git push needs approval\n$ git push origin demo")
            XCTAssertNil(store.activeTranscript?.approval)
            store.chooseInterstitialOption(gate, index: 1)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let keys = server.recordedOps.filter { ($0["op"] as? String) == "send-key" }.compactMap { $0["text"] as? String }
            XCTAssertEqual(keys, name == "moved" ? ["down", "enter"] : ["down"], name)
        }
    }
}
