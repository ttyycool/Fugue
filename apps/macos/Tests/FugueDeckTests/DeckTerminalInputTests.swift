import XCTest
@testable import FugueDeck

/// A Claude Code / Codex input box as Deck sees it: typed text, the cursor, and what
/// Backspace, Delete, ⌃E and a bracketed paste do to it. `cursorAtEnd = false` puts the cursor in
/// front of the text; `suggestion` is the agent's own text, read as typed, shown until something
/// is typed; `stuck` takes no key. `cursorCLI` makes it Cursor CLI's bar: the cursor
/// drawn only while the terminal has focus (`CSI I` / `CSI O`), and a write holding a paste taken
/// whole as a paste, its Backspaces dropped, pasted at the end.
final class FakeAgentInput: @unchecked Sendable {
    private let lock = NSLock()
    private var _text = ""
    /// Characters after the cursor.
    private var _after = 0
    private var _suggestion = ""
    private var _stuck = false
    private var _showsBox = true
    private var _writes: [String] = []
    private var _focused = false
    let cursorCLI: Bool

    init(cursorCLI: Bool = false) {
        self.cursorCLI = cursorCLI
    }

    var focused: Bool { lock.withLock { _focused } }

    var text: String {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue; _after = 0 } }
    }
    var cursorAtEnd: Bool {
        get { lock.withLock { _after == 0 } }
        set { lock.withLock { _after = newValue ? 0 : _text.count } }
    }
    var suggestion: String {
        get { lock.withLock { _suggestion } }
        set { lock.withLock { _suggestion = newValue } }
    }
    var stuck: Bool {
        get { lock.withLock { _stuck } }
        set { lock.withLock { _stuck = newValue } }
    }
    var showsBox: Bool {
        get { lock.withLock { _showsBox } }
        set { lock.withLock { _showsBox = newValue } }
    }
    var writes: [String] { lock.withLock { _writes } }

    var port: DeckTerminalInputPort {
        DeckTerminalInputPort(
            readBox: { [self] in
                lock.withLock {
                    guard _showsBox else { return nil }
                    if _text.isEmpty, !_suggestion.isEmpty {
                        return DeckTerminalInputBox(text: _suggestion, cursorAtEnd: false, hasTokens: false)
                    }
                    let shown = !cursorCLI || _focused
                    // The box reads without its trailing spaces.
                    let read = String(_text.reversed().drop(while: { $0 == " " }).reversed())
                    return DeckTerminalInputBox(text: read, cursorAtEnd: shown ? _after == 0 : _text.isEmpty,
                                                hasTokens: _text.contains("[Pasted text"), cursorShown: shown)
                }
            },
            write: { [self] bytes in
                lock.withLock {
                    _writes.append(bytes)
                    if _stuck { return }
                    if cursorCLI {
                        if bytes == "\u{1B}[I" || bytes == "\u{1B}[O" {
                            _focused = bytes == "\u{1B}[I"
                            return
                        }
                        if let start = bytes.range(of: "\u{1B}[200~"), let end = bytes.range(of: "\u{1B}[201~"), bytes.contains("\u{7F}") {
                            _text += bytes[start.upperBound..<end.lowerBound]
                            return
                        }
                    }
                    var rest = Substring(bytes)
                    while let c = rest.first {
                        let at = _text.index(_text.endIndex, offsetBy: -_after)
                        if c == "\u{7F}" {
                            if at > _text.startIndex { _text.remove(at: _text.index(before: at)) }
                            rest = rest.dropFirst()
                        } else if c == "\u{05}" {
                            // The end of the cursor's own line.
                            _after = _text[at...].firstIndex(of: "\n").map { _text.distance(from: $0, to: _text.endIndex) } ?? 0
                            rest = rest.dropFirst()
                        } else if rest.hasPrefix("\u{1B}[3~") {
                            if _after > 0 {
                                _text.remove(at: at)
                                _after -= 1
                            }
                            rest = rest.dropFirst(4)
                        } else if rest.hasPrefix("\u{1B}[200~"), let end = rest.range(of: "\u{1B}[201~") {
                            _text += rest[rest.index(rest.startIndex, offsetBy: 6)..<end.lowerBound]
                            rest = rest[end.upperBound...]
                        } else {
                            _text.insert(c, at: at)
                            rest = rest.dropFirst()
                        }
                    }
                }
            }
        )
    }
}

/// Deck's composer and a terminal tab's input box are two inputs: neither mirrors the other (they
/// did until 2026-12-13, when the user had the sync removed). What is left of Deck's dealings
/// with the box: it is emptied before Deck sends a prompt.
@MainActor
final class DeckTerminalInputTests: XCTestCase {
    private func store(with terminal: FakeAgentInput) throws -> (DeckStore, String) {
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
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "first")], viewport_tail: ""
        )
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        return (store, try XCTUnwrap(store.activeThreadKey))
    }

    private func settle(_ seconds: Double = 0.8) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testTextTypedInTheTerminalStaysOutOfDecksComposer() async throws {
        let terminal = FakeAgentInput()
        let (store, key) = try store(with: terminal)
        terminal.text = "fix the login"
        for _ in 0..<3 { await store.terminalInputTick() }
        XCTAssertEqual(store.draftText(for: key), "", "not brought into Deck")
        XCTAssertEqual(terminal.text, "fix the login", "left as typed")
        XCTAssertTrue(terminal.writes.isEmpty, "nothing written")
        XCTAssertNil(store.toastMessage, store.toastMessage ?? "")
    }

    func testADraftTypedInDeckIsNotTypedIntoTheTerminal() async throws {
        let terminal = FakeAgentInput()
        let (store, key) = try store(with: terminal)
        await store.terminalInputTick()
        store.setDraftText("run the tests", for: key)
        await settle()
        for _ in 0..<3 { await store.terminalInputTick() }
        XCTAssertEqual(terminal.text, "")
        XCTAssertTrue(terminal.writes.isEmpty, "the draft stays in Deck until it is sent")
        XCTAssertEqual(store.draftText(for: key), "run the tests")
    }

    /// Sending from Deck empties the terminal's input first: text typed there does not end up
    /// in front of the prompt.
    func testSendingFromDeckEmptiesTheTerminalInputFirst() async throws {
        let terminal = FakeAgentInput()
        let (store, key) = try store(with: terminal)
        terminal.text = "typed there"
        store.setDraftText("run the tests", for: key)
        store.sendComposerMessage()
        await settle(0.5)
        XCTAssertEqual(terminal.text, "", "emptied before the prompt is sent")
        XCTAssertEqual(store.draftText(for: key), "")
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["run the tests"])
        await store.terminalInputTick()
        XCTAssertEqual(store.draftText(for: key), "", "nothing read back into the composer")
    }

    func testSendingIsRefusedWhenTheTerminalInputCannotBeEmptied() async throws {
        let terminal = FakeAgentInput()
        let (store, key) = try store(with: terminal)
        terminal.text = "half typed"
        terminal.stuck = true
        store.setDraftText("from deck", for: key)
        store.sendComposerMessage()
        await settle(3)
        XCTAssertEqual(terminal.text, "half typed")
        XCTAssertEqual(store.draftText(for: key), "from deck", "kept, not sent")
        XCTAssertTrue(store.undeliveredPrompts(for: key, in: store.activeTranscript).isEmpty)
        XCTAssertTrue(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
        XCTAssertTrue(store.toastIsWarning, "not the tick of something done")
    }

    /// The cursor moved back in the terminal, on one line and on the first of several: emptied
    /// and sent, where it was refused (user report 2026-12-23).
    func testTextWithTheCursorMovedBackIsEmptiedToo() async throws {
        for text in ["half typed", "first line\nsecond\n\nthird 第四"] {
            let terminal = FakeAgentInput()
            let (store, key) = try store(with: terminal)
            terminal.text = text
            terminal.cursorAtEnd = false
            store.setDraftText("from deck", for: key)
            store.sendComposerMessage()
            await settle(1)
            XCTAssertEqual(terminal.text, "", text)
            XCTAssertFalse(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
            XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["from deck"], text)
        }
    }

    /// An agent's suggestion that reads as typed text gives way to typing: sent, and the space
    /// that told is gone again.
    func testASuggestionReadAsTypedTextDoesNotHoldThePrompt() async throws {
        let terminal = FakeAgentInput()
        let (store, key) = try store(with: terminal)
        terminal.suggestion = "run the tests again"
        store.setDraftText("from deck", for: key)
        store.sendComposerMessage()
        await settle(1.5)
        XCTAssertEqual(terminal.text, "")
        XCTAssertFalse(store.toastMessage?.contains("没有发送") == true, store.toastMessage ?? "")
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["from deck"])
    }
}

/// Cursor CLI: its bar read off the screen, its cursor shown only with focus.
@MainActor
final class DeckCursorTerminalInputTests: XCTestCase {
    private func store(with terminal: FakeAgentInput) throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "Cursor Agent", label: nil,
                                  program_name: "cursor-agent", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Cursor", activity: .idle, source: "track_a_cursor", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "first")], viewport_tail: ""
        )
        let port = terminal.port
        store.terminalInputPortOverride = { _ in port }
        return (store, try XCTUnwrap(store.activeThreadKey))
    }

    private func settle(_ seconds: Double = 0.8) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// The user is in Deck, so the terminal has no focus and Cursor draws no cursor: Deck reveals
    /// it for a moment before deleting, and tells Cursor the focus left again.
    func testSendingFromDeckEmptiesAnUnfocusedCursorFirst() async throws {
        let terminal = FakeAgentInput(cursorCLI: true)
        let (store, key) = try store(with: terminal)
        terminal.text = "typed there"
        store.setDraftText("sent from deck", for: key)
        store.sendComposerMessage()
        await settle(0.8)
        XCTAssertEqual(terminal.text, "", "emptied before the prompt is sent")
        XCTAssertTrue(terminal.writes.contains("\u{1B}[I"), "the cursor was asked for")
        XCTAssertFalse(terminal.focused, "told the focus left again")
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["sent from deck"])
    }

    func testACursorMovedBackInTheTerminalIsEmptiedToo() async throws {
        let terminal = FakeAgentInput(cursorCLI: true)
        let (store, key) = try store(with: terminal)
        terminal.text = "abc"
        terminal.cursorAtEnd = false
        store.setDraftText("from deck", for: key)
        store.sendComposerMessage()
        await settle(0.8)
        XCTAssertEqual(terminal.text, "")
        XCTAssertFalse(terminal.focused)
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["from deck"])
    }
}

/// Against real agents: with `FUGUE_DECK_SYNC_SOCKET` (a fugue-server's `server.sock`, not the
/// user's) and `FUGUE_DECK_SYNC_BLOCKS` (comma-separated blocks running Claude Code, Codex or
/// Cursor CLI at an empty prompt): text typed in the terminal is read off each agent's screen,
/// stays out of Deck, and is emptied for a send.
@MainActor
final class DeckTerminalInputLiveProbeTests: XCTestCase {
    func testEmptyingRealAgentsInput() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let socket = env["FUGUE_DECK_SYNC_SOCKET"], let blocks = env["FUGUE_DECK_SYNC_BLOCKS"] else {
            throw XCTSkip("FUGUE_DECK_SYNC_SOCKET / FUGUE_DECK_SYNC_BLOCKS not set")
        }
        for blockID in blocks.split(separator: ",").map(String.init) {
            let server = DeckServerClient(host: .localMac, localSocketPath: socket)
            try await server.connect()
            defer { server.disconnect() }
            let port = DeckStore.terminalInputPort(server: server, blockID: blockID)
            func shown() async -> String? { await port.readBox().map { DeckTerminalInputBox.normalized($0.text) } }
            let store = DeckStore(autoStart: false)
            var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
            runtime.allSessions = [DeckSessionSnapshot(
                session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
                windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                    DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "agent", label: nil,
                                      program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                      exited: nil, output_seq: 0, statuses: [:]),
                ])]
            )]
            runtime.sessions = runtime.allSessions
            store.hosts.append(runtime)
            store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
            store.terminalInputPortOverride = { _ in port }
            let key = try XCTUnwrap(store.activeThreadKey)
            func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

            let start = await shown()
            XCTAssertEqual(start, "", "\(blockID) starts at an empty prompt")
            // Typed in the terminal, a few keys at a time, as a user would.
            let typed = "fix the login bugs, then 加测试"
            for chunk in ["fix the login", " bugs, then ", "加测试"] {
                try? await server.writeBlock(blockID: blockID, text: chunk)
                await pause(0.15)
            }
            await pause(0.4)
            let read = await shown()
            XCTAssertEqual(read, DeckTerminalInputBox.normalized(typed), "\(blockID): read off the screen")
            await store.terminalInputTick()
            XCTAssertEqual(store.draftText(for: key), "", "\(blockID): not brought into Deck")

            let emptied = await store.clearTerminalInputBeforeSending()
            XCTAssertTrue(emptied)
            let after = await shown()
            XCTAssertEqual(after, "", "\(blockID): emptied for a send")
        }
    }
}
