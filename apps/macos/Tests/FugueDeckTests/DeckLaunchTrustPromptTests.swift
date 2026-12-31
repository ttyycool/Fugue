import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Claude Code started from Deck's new-agent page, with a first prompt, in a folder it has never
/// trusted (live QA 2026-12-07, item 4): the trust card showed, then within a second Claude's
/// dialog was answered "No, exit", the prompt was lost, the tab dropped out of the sidebar and
/// Deck jumped to another tab. Fugue is the mock control socket, which records every op Deck
/// sends; the new tab's screen is Claude Code's own trust dialog.
@MainActor
final class DeckLaunchTrustPromptTests: XCTestCase {
    private let prompt = "Reply with exactly: TRUST-PROMPT-DELIVERED"

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// The ops that write to a terminal, as (op, block, text), in the order Fugue got them.
    private func inputOps(_ server: MockLocalControlServer) -> [(op: String, block: String, text: String)] {
        server.recordedOps.compactMap { op in
            guard let name = op["op"] as? String, name == "send" || name == "send-key" else { return nil }
            return (name, (op["block"] as? String) ?? "", (op["text"] as? String) ?? "")
        }
    }

    /// New Tab in an existing session ("qa-main"), Claude Code, first prompt, send: the prompt goes
    /// on Claude's command line (after `--`), nothing reaches any terminal while the trust dialog
    /// is up, the card's button sends the arrow and Enter, and once Claude takes input nothing
    /// more is typed (Claude submits its command line's prompt itself). The new tab stays listed
    /// and selected.
    func testDeckLaunchWithTheTrustDialogUpSendsNothingUntilTheCardIsAnswered() async throws {
        try await launchWithTheTrustDialogUp(selectionDefaults: nil)
    }

    /// The same launch with Deck remembering its selection, as the app does: the tab selected
    /// before the launch ("qa-claude") is the remembered one while the new tab is on its way, and
    /// the fallback that reopens on it must not take the selection back from the new tab. Once
    /// the new tab is selected it is the one remembered.
    func testDeckLaunchWithTheTrustDialogUpKeepsTheNewTabOverTheRememberedOne() async throws {
        let suite = TestDefaults.name("deck-trust-selection-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await launchWithTheTrustDialogUp(selectionDefaults: defaults)
    }

    private func launchWithTheTrustDialogUp(selectionDefaults: UserDefaults?) async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:qa-main", label: "qa-main",
            windows: [.init(id: "window:qa-claude", label: "qa-claude", blockID: "block:qa-claude", programName: "claude",
                            title: "Claude Code", cwd: "/tmp", statusState: "idle")],
            captureText: "❯ \n────────────────────\n  ? for shortcuts"
        )
        server.seedSession(
            id: "session:other", label: "Fugue",
            windows: [.init(id: "window:other", label: "restore", blockID: "block:other", programName: "claude",
                            title: "Claude Code", cwd: "/tmp", statusState: "idle")],
            captureText: "❯ \n────────────────────\n  ? for shortcuts"
        )
        // Fugue lists the new window with its shell first, then sees Claude run in it; Claude
        // draws its trust dialog.
        server.setAgentsStartLater(true)
        server.setNewWindowCaptureText(DeckAgentInterstitialTests.claudeTrust)

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.selectionDefaults = selectionDefaults
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: "session:qa-main", windowID: "window:qa-claude")
        if selectionDefaults != nil {
            XCTAssertEqual(store.rememberedThreadKey, DeckStore.threadKey(hostID: localID, sessionID: "session:qa-main", windowID: "window:qa-claude"))
        }

        // A folder no agent log is kept for: the conversation is read off the screen.
        let tab = store.createNewTab(hostID: localID, sessionID: "session:qa-main", cwd: server.dir)
        // Deck's own poll, faster, while the launch runs.
        let polling = Task { @MainActor in
            while !Task.isCancelled {
                await store.refreshHostState(id: localID)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        defer { polling.cancel() }
        let launch = Task { await store.launchAgentInPendingTab(tabID: tab.id, agent: .claude, initialPrompt: prompt) }

        let opened = await waitUntil(timeout: 5) { server.recordedOps.contains { $0["op"] as? String == "new" } }
        XCTAssertTrue(opened)
        let newOp = try XCTUnwrap(server.recordedOps.first { $0["op"] as? String == "new" })
        let script = try XCTUnwrap((newOp["command"] as? [String])?.last)
        XCTAssertTrue(script.contains("'--' '\(prompt)'"), script)
        let window = try XCTUnwrap(server.snapshotSessions().first { $0.id == "session:qa-main" }?.windows.last)
        XCTAssertNotEqual(window.id, "window:qa-claude")
        let key = DeckStore.threadKey(hostID: localID, sessionID: "session:qa-main", windowID: window.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        server.startLaunchedAgents()

        // Well past the old 0.9 s typing: the selection stays on the new tab, listed, and the
        // dialog gets nothing.
        let handedOver = await waitUntil(timeout: 5) { store.pendingTabs.isEmpty && store.selectedWindowID == window.id }
        XCTAssertTrue(handedOver)
        var left: [String] = []
        let watchUntil = Date().addingTimeInterval(2.5)
        while Date() < watchUntil {
            if store.selectedWindowID != window.id { left.append("selected \(store.selectedWindowID ?? "nil")") }
            if !DeckSidebarView.listedRows(store: store, hostID: localID).contains(where: { $0.key == key }) { left.append("unlisted") }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertEqual(Set(left), [], "the new tab stays listed and selected")
        XCTAssertTrue(inputOps(server).isEmpty, "nothing typed while the trust dialog is up: \(inputOps(server))")

        // Deck shows the card, and no user bubble for the dialog's highlighted option.
        await store.refreshActiveBlockDetails(silent: true, background: true)
        let gate = try XCTUnwrap(store.activeTranscript?.interstitial)
        XCTAssertEqual(gate.kind, .folderTrust)
        XCTAssertFalse(store.activeTranscript?.turns.contains { $0.kind == .user } ?? true,
                       "\(store.activeTranscript?.turns.map(\.text) ?? [])")
        // The terminal input tick and the permission switch keep off it too.
        await store.terminalInputTick()
        store.switchClaudePermissionMode(to: .plan)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(inputOps(server).isEmpty, "\(inputOps(server))")

        // The card's "Yes, I trust this folder": the arrow and Enter, to the new tab only.
        let accept = try XCTUnwrap(gate.options.firstIndex { $0.role == .accept })
        store.chooseInterstitialOption(gate, index: accept)
        let answered = await waitUntil(timeout: 3) { self.inputOps(server).count >= 2 }
        XCTAssertTrue(answered)
        XCTAssertEqual(inputOps(server).map { "\($0.op) \($0.block) \($0.text)" },
                       ["send-key \(window.blockID) down", "send-key \(window.blockID) enter"])

        // Claude starts and takes its command line's prompt: Deck types nothing more.
        server.setBlockCaptureText(blockID: window.blockID, text: "❯ \n────────────────────\n  ⏵⏵ bypass permissions on (shift+tab to cycle)")
        await launch.value
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(inputOps(server).map { "\($0.op) \($0.block) \($0.text)" }, [
            "send-key \(window.blockID) down", "send-key \(window.blockID) enter",
        ])
        XCTAssertEqual(store.selectedWindowID, window.id)
        XCTAssertTrue(DeckSidebarView.listedRows(store: store, hostID: localID).contains { $0.key == key })
        if selectionDefaults != nil {
            XCTAssertEqual(store.rememberedThreadKey, key, "the new tab is the one Deck reopens on")
        }
    }

    /// The trust dialog shown by a terminal with no agent log yet: the screen fallback does not
    /// make its highlighted "❯ No, exit" a user message, nor its text Claude's reply.
    func testTheTrustDialogIsNotReadAsAConversation() {
        let screen = "% claude\n" + DeckAgentInterstitialTests.claudeTrust
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Claude Code", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, pid: 0, foreground_group: 0, starting: false, exited: nil,
            output_seq: 0, statuses: [:]
        )
        let base = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: screen)
        XCTAssertTrue(base.turns.contains { $0.kind == .user && $0.text == "No, exit" }, "the bare fallback reads it as a prompt")
        let applied = DeckAgentInterstitial.applied(to: base, screen: screen)
        XCTAssertNotNil(applied.interstitial)
        XCTAssertFalse(applied.turns.contains { $0.kind == .user }, "\(applied.turns.map(\.text))")
        XCTAssertFalse(applied.turns.contains { $0.text.contains("Quick safety check") || $0.text.contains("Yes, I trust") },
                       "the dialog is the card's, not the conversation's: \(applied.turns.map(\.text))")
        XCTAssertTrue(applied.turns.contains { $0.text.contains("% claude") }, "what is above it stays")
    }

    /// The selected tab shows the trust card: Deck neither reads nor writes the terminal's input
    /// until the card is answered (a key there picks an option).
    func testDeckKeepsOffTheTerminalInputWhileTheCardIsUp() async throws {
        let terminal = FakeAgentInput()
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "Claude Code", label: nil,
                                  program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        let base = DeckTranscriptFallback.buildTranscript(block: runtime.allSessions[0].windows[0].blocks[0],
                                                          rawTerminalOutput: DeckAgentInterstitialTests.claudeTrust)
        store.activeTranscript = DeckAgentInterstitial.applied(to: base, screen: DeckAgentInterstitialTests.claudeTrust)
        XCTAssertNotNil(store.activeTranscript?.interstitial)
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        let key = try XCTUnwrap(store.activeThreadKey)

        XCTAssertNil(store.terminalInputTarget(), "no terminal input to reach while the card is up")
        store.setDraftText("left from before", for: key)
        await store.terminalInputTick()
        let cleared = await store.clearTerminalInputBeforeSending()
        XCTAssertTrue(cleared, "nothing to empty")
        XCTAssertEqual(terminal.writes, [], "nothing written while the card is up")
        XCTAssertEqual(store.draftText(for: key), "left from before")
    }

    /// Claude Code's trust dialog as fugue-server's styled screen: Deck reads no input box in
    /// it, so it never writes there.
    func testNoInputBoxIsReadInTheTrustDialog() {
        var vt = ""
        let lines = DeckAgentInterstitialTests.claudeTrust.components(separatedBy: "\n")
        for line in lines { vt += line + "\r\n" }
        let optionRow = (lines.firstIndex { $0.contains("❯ No, exit") } ?? 0) + 1
        vt += "\u{1B}[\(optionRow);4H"
        XCTAssertNil(DeckTerminalInputBox.parse(vt: vt))
        // Even drawn the way an input box is: under a rule, at the left edge, with the cursor.
        let boxed = "────────────────────\r\n" + DeckAgentInterstitialTests.claudeTrust
            .replacingOccurrences(of: "\n ❯ No, exit", with: "\n────────────────────\n❯ No, exit\n────────────────────")
            .components(separatedBy: "\n").joined(separator: "\r\n")
        let boxedRows = boxed.components(separatedBy: "\r\n")
        let row = (boxedRows.firstIndex { $0.hasPrefix("❯ No, exit") } ?? 0) + 1
        XCTAssertNil(DeckTerminalInputBox.parse(vt: boxed + "\u{1B}[\(row);11H"))
    }
}
