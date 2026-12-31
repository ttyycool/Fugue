import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import FugueDeck

/// Claude Code's dialogs in the middle of a session: "Session paused" when its model's
/// safeguards flag the session (user report 2026-12-08: the terminal showed it, Deck showed only
/// "思考中"), and its other numbered blocking prompts. They become a card in Deck, and keep Deck
/// from typing into them, like the trust screen.
final class DeckClaudeSessionDialogTests: XCTestCase {
    /// Claude Code 2.1.339 as the user's screenshot shows it (the text and its wrapping as on
    /// screen; the rule is yellow there). The conversation goes on above it.
    static let sessionPaused = """
    ⏺ Now rename and close. Rename sends the real tab id.

    ✻ Waiting for API response · will retry in 0s · check your network

    ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
      Session paused

      Opus 5.5's safeguards flagged this session. You may be seeing this for the first time: Opus 5.5 is more capable and has stronger
      safeguards as a result. We're improving these safeguards to reduce the amount of incorrectly flagged messages. Edit and retry, or
      continue with Opus 5. Send feedback with /feedback or learn more: https://support.claude.com/en/articles/8106465

      Details: `[frontier_llm]`

      ❯ 1. Switch to Opus 5
        2. Edit prompt and retry with Opus 5.5

    """

    /// A usage-limit menu (the heading is the message Claude Code logs for it, "You've hit your
    /// Fable limit · resets 4am (Asia/Singapore)"; the menu's layout as Claude's dialogs draw
    /// them, put together: not captured live).
    static let usageLimit = """
    ⏺ I'll run the tests next.

    ────────────────────────────────────────────────────────────────────────────────
      You've hit your Fable limit · resets 4am (Asia/Singapore)

      What do you want to do?

      ❯ 1. Stop and wait for limit to reset
        2. Switch to extra usage
        3. Upgrade your plan

      Enter to confirm · Esc to cancel
    """

    /// A model-switch prompt, with its highlight on the second option (put together).
    static let modelSwitch = """
    ────────────────────────────────────────────────────────────────────────────────
     Opus 5.5 is not available right now

     Switch to Opus 5 for the rest of this session?

       1. Yes, switch to Opus 5
     ❯ 2. No, keep waiting
    """

    // MARK: Reading the dialog

    func testReadsSessionPausedWithItsTextDetailsAndOptions() throws {
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect(Self.sessionPaused))
        XCTAssertEqual(gate.kind, .sessionPaused)
        XCTAssertTrue(gate.isSessionDialog)
        XCTAssertEqual(gate.heading, "Session paused")
        XCTAssertEqual(gate.prompt, """
        Opus 5.5's safeguards flagged this session. You may be seeing this for the first time: Opus 5.5 is more capable and has \
        stronger safeguards as a result. We're improving these safeguards to reduce the amount of incorrectly flagged messages. \
        Edit and retry, or continue with Opus 5. Send feedback with /feedback or learn more: https://support.claude.com/en/articles/8106465
        """)
        XCTAssertEqual(gate.details, "[frontier_llm]")
        XCTAssertEqual(gate.options.map(\.label), ["Switch to Opus 5", "Edit prompt and retry with Opus 5.5"])
        XCTAssertEqual(gate.highlighted, 0)
        XCTAssertEqual(gate.keys(toChoose: 0), ["enter"])
        XCTAssertEqual(gate.keys(toChoose: 1), ["down", "enter"])
        XCTAssertNil(gate.keys(toChoose: 2))
        // Never answered on its own when an agent is being launched: only an update is skipped.
        XCTAssertNil(gate.skipUpdateIndex)
    }

    func testReadsOtherClaudeNumberedDialogsAsChoiceDialogs() throws {
        let limit = try XCTUnwrap(DeckAgentInterstitial.detect(Self.usageLimit))
        XCTAssertEqual(limit.kind, .choiceDialog)
        XCTAssertEqual(limit.heading, "You've hit your Fable limit · resets 4am (Asia/Singapore)")
        XCTAssertEqual(limit.prompt, "What do you want to do?")
        XCTAssertNil(limit.details)
        XCTAssertEqual(limit.options.map(\.label), ["Stop and wait for limit to reset", "Switch to extra usage", "Upgrade your plan"])
        XCTAssertEqual(limit.keys(toChoose: 2), ["down", "down", "enter"])

        let model = try XCTUnwrap(DeckAgentInterstitial.detect(Self.modelSwitch))
        XCTAssertEqual(model.kind, .choiceDialog)
        XCTAssertEqual(model.heading, "Opus 5.5 is not available right now")
        XCTAssertEqual(model.highlighted, 1)
        XCTAssertEqual(model.keys(toChoose: 0), ["up", "enter"])
        XCTAssertEqual(model.keys(toChoose: 1), ["enter"])
    }

    func testTheDialogIsNotReadAsTheConversationAndItWaitsForTheUser() {
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Claude Code", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 160, rows: 40, pid: 0, foreground_group: 0, starting: false, exited: nil,
            output_seq: 0, statuses: [:]
        )
        var base = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: Self.sessionPaused)
        base.activity = .working
        let applied = DeckAgentInterstitial.applied(to: base, screen: Self.sessionPaused)
        XCTAssertEqual(applied.interstitial?.kind, .sessionPaused)
        XCTAssertEqual(applied.activity, .waiting_for_user, "Claude waits on the dialog, not on the API")
        XCTAssertFalse(applied.turns.contains { $0.kind == .user }, "\(applied.turns.map(\.text))")
        XCTAssertFalse(applied.turns.contains { $0.text.contains("Switch to Opus 5") || $0.text.contains("safeguards flagged") },
                       "\(applied.turns.map(\.text))")
    }

    // MARK: Not one of these dialogs

    func testAskUserQuestionsPickerIsLeftToItsOwnCard() {
        XCTAssertNil(DeckAgentInterstitial.detect(DeckClaudeQuestionTests.pickerScreen))
        // A single question, without the tab bar and "Chat about this".
        let single = """
        ⏺ Which one?

        ────────────────────────────────────────────────
         Pick a database?

         ❯ 1. SQLite
              file based
           2. Postgres
              server
           3. Type something.

         Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        XCTAssertNil(DeckAgentInterstitial.detect(single))
    }

    func testThePermissionDialogIsNotASessionDialog() throws {
        let screen = DeckPermissionModeTests.claudePermissionDialog
        XCTAssertNil(DeckAgentInterstitial.locateClaudeDialog(screen.components(separatedBy: "\n")))
        let gate = try XCTUnwrap(DeckAgentInterstitial.detect(screen))
        XCTAssertEqual(gate.kind, .permission)
        XCTAssertFalse(gate.isSessionDialog)
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Claude Code", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, pid: 0, foreground_group: 0, starting: false, exited: nil,
            output_seq: 0, statuses: [:]
        )
        let applied = DeckAgentInterstitial.applied(
            to: DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: screen), screen: screen
        )
        XCTAssertEqual(applied.interstitial, gate)
        XCTAssertNil(applied.approval, "one card, with what is asked on it")
        // Without its last hint line, too.
        let bare = screen.replacingOccurrences(of: " Esc to cancel · Tab to amend · ctrl+x r to report unwanted prompt", with: "")
        XCTAssertEqual(DeckAgentInterstitial.detect(bare), gate)
    }

    func testTheInputBoxAndNumberedRepliesAreNotDialogs() {
        let screens = [
            // Idle, empty input box.
            "⏺ Done.\n\n────────────────────\n❯ \n────────────────────\n  ? for shortcuts",
            // A reply ending in a numbered list, the input box under it.
            """
            ⏺ Two ways to fix it:
              1. Retry the request
              2. Switch models

            ────────────────────────────────────────
            ❯ 1. retry it
            ────────────────────────────────────────
              ⏵⏵ bypass permissions on (shift+tab to cycle)
            """,
            // The user typing a numbered list into the input box.
            "────────────────────\n❯ 1. first\n  2. second\n────────────────────\n  ? for shortcuts",
            // A numbered list at the very end with nothing highlighted.
            "────────────────────\nSteps\n  1. Build\n  2. Test\n",
            // A highlighted numbered menu with no rule above (a shell tool's menu).
            "Pick one\n❯ 1. Alpha\n  2. Beta\n",
        ]
        for screen in screens {
            XCTAssertNil(DeckAgentInterstitial.detect(screen), screen)
        }
        XCTAssertTrue(DeckAgentInterstitial.looksReadyForInput(screens[0]))
    }

    func testNoInputBoxIsReadInTheDialog() {
        var vt = ""
        let lines = Self.sessionPaused.components(separatedBy: "\n")
        for line in lines { vt += line + "\r\n" }
        let row = (lines.firstIndex { $0.contains("❯ 1. Switch") } ?? 0) + 1
        XCTAssertNil(DeckTerminalInputBox.parse(vt: vt + "\u{1B}[\(row);5H"))
    }

    // MARK: Launching into it

    /// A Claude started by Deck that shows the dialog: nothing is typed, the user is told once.
    func testALaunchWaitsForTheUserAndAnswersNothing() async {
        final class Box: @unchecked Sendable {
            var keys: [[String]] = []
            var told: [DeckAgentInterstitial.Kind] = []
            var time = Date(timeIntervalSince1970: 0)
        }
        let box = Box()
        let probe = DeckAgentInterstitial.LaunchProbe(
            screen: { Self.sessionPaused },
            shellInFront: { false },
            keys: { box.keys.append($0) }
        )
        let outcome = await DeckAgentInterstitial.waitForInput(
            probe: probe, pollInterval: 0, timeout: 2, userTimeout: 5,
            now: { box.time = box.time.addingTimeInterval(0.5); return box.time },
            waitingForUser: { box.told.append($0.kind) }
        )
        guard case .needsUser(let gate) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(gate.kind, .sessionPaused)
        XCTAssertEqual(box.keys, [], "never answered for the user")
        XCTAssertEqual(box.told, [.sessionPaused])
    }

    // MARK: Waiting for the API

    func testReadsClaudesRetryLine() throws {
        let waiting = try XCTUnwrap(DeckLocalTrackAReader.terminalAPIRetry(Self.sessionPaused))
        XCTAssertEqual(waiting.seconds, 0)
        XCTAssertTrue(waiting.checkNetwork)
        XCTAssertEqual(waiting.label, "等待 API 响应，正在重试 · 请检查网络")

        let screen = """
        ⏺ Reading the file.

        ✳ Waiting for API response · will retry in 12s · check your network

        ────────────────────
        ❯ \n────────────────────
          ? for shortcuts
        """
        XCTAssertEqual(DeckLocalTrackAReader.terminalAPIRetry(screen)?.label, "等待 API 响应，12s 后重试 · 请检查网络")

        let older = """
        ⏺ Bash(swift build)
          ⎿  API Error (Request timed out.) · Retrying in 5 seconds… (attempt 2/10)
        ────────────────────
        ❯ \n────────────────────
        """
        let retry = try XCTUnwrap(DeckLocalTrackAReader.terminalAPIRetry(older))
        XCTAssertEqual(retry.seconds, 5)
        XCTAssertEqual(retry.attempt, 2)
        XCTAssertEqual(retry.maxAttempts, 10)
        XCTAssertEqual(retry.label, "等待 API 响应，5s 后重试 · 第 2/10 次")

        // A reply that talks about it is not Claude's status line.
        XCTAssertNil(DeckLocalTrackAReader.terminalAPIRetry("⏺ Done.\nWaiting for API response · will retry in 3s is what it printed\n❯ \n"))
        XCTAssertNil(DeckLocalTrackAReader.terminalAPIRetry("✻ Thinking… (esc to interrupt)\n❯ \n"))
    }

    // MARK: In Claude's log

    /// What Claude Code 2.1.339 logged around a flagged session on this machine (the records
    /// trimmed to the fields the reader uses; ids shortened): the refused reply, the notice that it
    /// went on once, then the session flagged and Opus 5 answering; and the API error form of it.
    func testTheSafeguardRecordsInTheLogStayVisibleAsRows() throws {
        let fallback = "Opus 5.5's safeguards flagged this session. You may be seeing this for the first time: Opus 5.5 is more capable and has stronger safeguards as a result. We're improving these safeguards to reduce the amount of incorrectly flagged messages. Opus 5 is answering instead, or you can edit and retry with Opus 5.5. Send feedback with /feedback or learn more: https://support.claude.com/en/articles/8106465\n\nDetails: `[frontier_llm]`"
        let apiError = "API Error: Opus 5.5's safeguards flagged this session (https://www.anthropic.com/legal/aup). You may be seeing this for the first time: Opus 5.5 is more capable and has stronger safeguards as a result. We're improving these safeguards to reduce the amount of incorrectly flagged messages. Claude Code can't respond to your last message with Opus 5.5.\n\nDouble press esc to edit your last message, or try a different model with /model.\n\nDetails: `[frontier_llm]`"
        let records: [[String: Any]] = [
            ["type": "user", "uuid": "u1", "parentUuid": NSNull(), "message": ["role": "user", "content": "rename the tab"]],
            ["type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": [
                "id": "msg_1", "model": "claude-opus-5-5", "role": "assistant", "stop_reason": "refusal",
                "stop_details": ["type": "refusal", "category": "frontier_llm"],
                "content": [["type": "text", "text": "Now rename and close."]],
            ]],
            ["type": "system", "uuid": "s1", "parentUuid": "a1", "subtype": "informational", "level": "notice", "isMeta": false,
             "content": "Opus 5.5's safeguards stopped the response above · continuing once with that noted"],
            ["type": "user", "uuid": "m1", "parentUuid": "s1", "isMeta": true, "message": ["role": "user", "content": "Your response above was stopped by a safety classifier"]],
            ["type": "system", "uuid": "s2", "parentUuid": "m1", "subtype": "model_refusal_fallback", "level": "warning", "isMeta": false,
             "content": fallback, "apiRefusalCategory": "frontier_llm"],
            ["type": "assistant", "uuid": "a2", "parentUuid": "s2", "message": [
                "id": "msg_2", "model": "claude-opus-5", "role": "assistant", "stop_reason": "end_turn",
                "content": [["type": "text", "text": "Renamed."]],
            ]],
            ["type": "system", "uuid": "s3", "parentUuid": "a2", "subtype": "turn_duration", "durationMs": 1200],
            ["type": "user", "uuid": "u2", "parentUuid": "s3", "message": ["role": "user", "content": "and close it"]],
            ["type": "assistant", "uuid": "a3", "parentUuid": "u2", "isApiErrorMessage": true, "error": "invalid_request", "message": [
                "id": "e1", "model": "<synthetic>", "role": "assistant", "stop_reason": "refusal",
                "content": [["type": "text", "text": apiError]],
            ]],
        ]
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-paused-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.jsonl")
        let text = try records.map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }.joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: url))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .notice, .system, .assistant, .user, .system],
                       "\(turns.map { "\($0.kind): \($0.text.prefix(40))" })")
        XCTAssertEqual(turns[2].text, "安全防护拦下了上面的回复 · 已继续")
        XCTAssertEqual(turns[3].text, fallback)
        XCTAssertTrue(turns[6].text.hasPrefix("API Error: Opus 5.5's safeguards flagged this session"))
    }
}

/// Deck with the mock Fugue: a Claude tab showing "Session paused" gets the card, holds what the
/// user sends, keeps the terminal input tick and the permission switch off it, and a button sends the
/// arrow and Enter to that tab only.
@MainActor
final class DeckClaudeSessionDialogStoreTests: XCTestCase {
    func testThePausedSessionIsACardThatHoldsPromptsAndAnswersWithKeys() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:abababab-abab-abab-abab-abababababab"
        server.seedSession(
            id: sessionID, label: "Work",
            windows: [.init(id: "window:w-c", label: "Claude", blockID: "block:b-c", programName: "claude",
                            title: "Claude", cwd: server.dir, statusState: "working")],
            captureText: DeckClaudeSessionDialogTests.sessionPaused
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-c")
        await store.refreshActiveBlockDetails()

        let gate = try XCTUnwrap(store.activeTranscript?.interstitial)
        XCTAssertEqual(gate.kind, .sessionPaused)
        XCTAssertEqual(store.activeTranscript?.activity, .waiting_for_user)
        XCTAssertNil(store.activeThreadAPIRetry, "the dialog, not the retry, is what it waits on")
        func inputOps() -> [String] {
            server.recordedOps.compactMap { op in
                guard let name = op["op"] as? String, name == "send" || name == "send-key" else { return nil }
                return "\(name) \((op["text"] as? String) ?? "")"
            }
        }

        let key = try XCTUnwrap(store.activeThreadKey)
        store.draftsByThread[key] = "keep going"
        store.sendComposerMessage()
        await store.terminalInputTick()
        store.switchClaudePermissionMode(to: .plan)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.draftsByThread[key], "keep going", "the prompt stays in the input box")
        XCTAssertEqual(inputOps(), [], "nothing typed into the dialog")

        store.chooseInterstitialOption(gate, index: 1)
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(inputOps(), ["send-key down", "send-key enter"])

        // The screen changed under the card: nothing is sent.
        server.setBlockCaptureText(blockID: "block:b-c", text: DeckClaudeSessionDialogTests.usageLimit)
        store.chooseInterstitialOption(gate, index: 0)
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(inputOps(), ["send-key down", "send-key enter"])
    }

    /// The working strip says Claude is waiting on the API when its spinner line does.
    func testTheRetryLineIsTheActiveThreadsStatus() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd"
        server.seedSession(
            id: sessionID, label: "Work",
            windows: [.init(id: "window:w-c", label: "Claude", blockID: "block:b-c", programName: "claude",
                            title: "Claude", cwd: server.dir, statusState: "working")],
            captureText: "⏺ Reading.\n\n✻ Waiting for API response · will retry in 7s · check your network\n\n────────────────────\n❯ \n────────────────────\n  ? for shortcuts"
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-c")
        await store.refreshActiveBlockDetails()
        XCTAssertNil(store.activeTranscript?.interstitial)
        XCTAssertEqual(store.activeThreadAPIRetry?.label, "等待 API 响应，7s 后重试 · 请检查网络")
    }
}

/// With `FUGUE_DECK_RENDER_DIR` set, saves the conversation of a Claude tab waiting on the API
/// (the working strip) with the safeguard rows from its log. A visual check, skipped otherwise.
@MainActor
final class DeckClaudeSessionDialogRenderProbeTests: XCTestCase {
    func testRenderRetryStripAndSafeguardRows() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:efefefef-efef-efef-efef-efefefefefef"
        server.seedSession(
            id: sessionID, label: "Work",
            windows: [.init(id: "window:w-c", label: "Claude", blockID: "block:b-c", programName: "claude",
                            title: "Claude", cwd: server.dir, statusState: "working")],
            captureText: "⏺ Reading.\n\n✻ Waiting for API response · will retry in 7s · check your network\n\n────────────────────\n❯ \n────────────────────\n  ? for shortcuts"
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-c")
        await store.refreshActiveBlockDetails()
        var transcript = try XCTUnwrap(store.activeTranscript)
        transcript.activity = .working
        transcript.turns = [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "rename the tab"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Now rename and close."),
            DeckTranscriptTurn(id: "n1", kind: .notice, text: "安全防护拦下了上面的回复 · 已继续"),
            DeckTranscriptTurn(id: "s1", kind: .system, text: "Opus 5.5's safeguards flagged this session. You may be seeing this for the first time: Opus 5.5 is more capable and has stronger safeguards as a result. We're improving these safeguards to reduce the amount of incorrectly flagged messages. Opus 5 is answering instead, or you can edit and retry with Opus 5.5. Send feedback with /feedback or learn more: https://support.claude.com/en/articles/8106465\n\nDetails: `[frontier_llm]`"),
        ]
        store.activeTranscript = transcript
        if let key = store.activeThreadKey { store.threadActivityByKey[key] = .working }
        XCTAssertNotNil(store.activeThreadAPIRetry)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let root = DeckConversationView(store: store, palette: palette).frame(width: 900, height: 640).background(palette.canvasBg)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 900, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            // Awaiting, not a nested run loop: the conversation reveals itself from main-actor tasks.
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                hosting.layoutSubtreeIfNeeded()
            }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("claude-api-retry-\(dark ? "dark" : "light").png"))
        }
    }
}
