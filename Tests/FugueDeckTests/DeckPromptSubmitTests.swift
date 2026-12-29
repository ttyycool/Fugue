import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// A prompt Deck types into a terminal agent, and its Enter (`DeckPromptDelivery.typeAndSubmit`).
/// A server with `block.submit_prompt` types the prompt itself and presses Enter once its screen
/// of the terminal shows the text and is still; Deck types it and presses Enter after
/// `submitDelay` on an older server. Keys (an approval's `y⏎`) go as they are either way.
@MainActor
final class DeckPromptSubmitTests: XCTestCase {
    private let local = DeckHostConfig.localMac.id

    // MARK: The choice

    private actor Calls {
        var list: [String] = []
        func add(_ call: String) { list.append(call) }
    }

    func testTheServerSubmitsWhenItCanAndDeckPausesBeforeEnterOtherwise() async throws {
        let calls = Calls()
        let write: @Sendable (String) async throws -> Void = { await calls.add("write:\($0)") }
        let enter: @Sendable () async throws -> Void = { await calls.add("enter") }
        let submit: @Sendable (String) async throws -> Void = { await calls.add("submit:\($0)") }

        try await DeckPromptDelivery.typeAndSubmit("/model gpt-5.4", serverSubmit: submit, write: write, enter: enter)
        let first = await calls.list
        XCTAssertEqual(first, ["submit:/model gpt-5.4"], "the server types it and presses Enter: nothing typed by Deck")

        let started = Date()
        try await DeckPromptDelivery.typeAndSubmit("fix the build", serverSubmit: nil, write: write, enter: enter)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), DeckPromptDelivery.submitDelay)
        let second = await calls.list
        XCTAssertEqual(second.suffix(2), ["write:fix the build", "enter"])

        // Nothing to type: Enter alone, not the server's call.
        try await DeckPromptDelivery.typeAndSubmit("", serverSubmit: submit, write: write, enter: enter)
        let third = await calls.list
        XCTAssertEqual(third.last, "enter")
        XCTAssertEqual(third.count, second.count + 1)
    }

    /// A picker's own-words answer and the Enter that sends it go as one submit (Claude Code's,
    /// Cursor's, Codex's and TRAE's pickers); keys and text without an Enter stay as they were.
    func testAPickersOwnWordsAndTheirEnterAreOneSubmit() async throws {
        let actions: [DeckClaudePickerAction] = [
            .key("down"), .text("DuckDB"), .key("enter"), .waitForScreen(["Question 2"]), .text("partial"), .key("space"), .key("enter"),
        ]
        XCTAssertEqual(DeckClaudePickerAction.submittingText(actions), [
            .key("down"), .submitText("DuckDB"), .waitForScreen(["Question 2"]), .text("partial"), .key("space"), .key("enter"),
        ])

        let calls = Calls()
        let driver = DeckStore.ClaudeTerminalDriver(
            key: { await calls.add("key:\($0)") },
            raw: { await calls.add("raw:\($0)") },
            screen: { "" },
            submit: { await calls.add("submit:\($0)") }
        )
        try await driver.typeAndSubmit("DuckDB")
        let list = await calls.list
        XCTAssertEqual(list, ["submit:DuckDB"], "a server that submits types it and presses Enter itself")
    }

    // MARK: The store, against a server with and without it

    private func seededStore(_ server: MockLocalControlServer, submits: Bool, program: String = "claude", queues: Bool = false) async -> DeckStore {
        server.setListedFeatures(MockLocalControlServer.serverFeatures + (submits ? [DeckServerFeatureName.submitPrompt] : [])
            + (queues ? [DeckServerFeatureName.agentQueue] : [])
            + (program == "codex" ? [DeckServerFeatureName.codexAppServer] : []))
        server.seedSession(id: "session:mac", label: "Mac", windows: [
            .init(id: "window:mac", label: "", blockID: "block:mac", programName: program, title: program == "claude" ? "Claude Code" : "Codex", cwd: "/tmp", statusState: nil),
        ], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: "session:mac", windowID: "window:mac")
        return store
    }

    private func submitted(_ server: MockLocalControlServer) -> [String] {
        server.recordedOps.compactMap { op in
            guard (op["server_rpc"] as? String) == "block.submit_prompt" else { return nil }
            return (op["params"] as? [String: Any])?["text"] as? String
        }
    }

    private func typed(_ server: MockLocalControlServer, op: String, text: String) -> Bool {
        server.recordedOps.contains { ($0["op"] as? String) == op && ($0["text"] as? String) == text }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func testAsyncCodexAnswerIsPastedAndSubmittedOnceInTheOriginalTerminal() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true, program: "codex")
        defer { store.shutdownAllTransports() }
        let question = DeckCodexAsyncQuestion.pendingQuestion(callID: "call_a", questions: [
            .init(title: "Which one?", options: ["One", "Two"]), .init(title: "Why?", options: [])
        ], agent: "codex")
        let answer = DeckClaudeQuestionAnswer(selected: [[1], []], custom: [nil, "第二项\n更快"])
        let expected = DeckCodexAsyncQuestion.replyText(callID: "call_a", answers: answer.asyncReplyEntries(for: question))
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Codex", activity: .waiting_for_user,
            source: "track_a_codex", source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.activeTranscript?.pending_question = question
        store.answerClaudeQuestion(question, answer: answer)
        store.answerClaudeQuestion(question, answer: answer)
        try await waitUntil("terminal submission") { !self.submitted(server).isEmpty }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(submitted(server), [expected])
        let op = try XCTUnwrap(server.recordedOps.first { ($0["server_rpc"] as? String) == "block.submit_prompt" })
        let params = try XCTUnwrap(op["params"] as? [String: Any])
        XCTAssertEqual(params["block_id"] as? String, "block:mac")
        XCTAssertEqual(params["bracketed"] as? Bool, true)
        XCTAssertFalse(server.recordedOps.contains { $0["server_rpc"] as? String == "app_server.prompt" })
        XCTAssertFalse(typed(server, op: "send-key", text: "enter"))
    }

    func testAsyncAnswerDoesNotGoToAShellAndCanBeRetried() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true, program: "codex")
        defer { store.shutdownAllTransports() }
        let question = DeckCodexAsyncQuestion.pendingQuestion(callID: "stale", questions: [
            .init(title: "Which?", options: ["one", "two"])
        ], agent: "codex")
        let answer = DeckClaudeQuestionAnswer(selected: [[1]])
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Codex", activity: .waiting_for_user,
            source: "track_a_codex", source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.activeTranscript?.pending_question = question
        server.replaceSessions([])
        server.seedSession(id: "session:mac", label: "Mac", windows: [
            .init(id: "window:mac", label: "", blockID: "block:mac", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil)
        ], captureText: "$ ")
        store.answerClaudeQuestion(question, answer: answer)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(submitted(server).isEmpty)
        XCTAssertFalse(store.answeringClaudeQuestionIDs.contains(question.tool_use_id))
        XCTAssertEqual(store.claudeQuestionDrafts[question.tool_use_id]?.selected, [[1]])
    }

    func testAgyPermissionRechecksTheToolAndHighlightBeforeEnter() async throws {
        for change in ["moved", "unchanged", "differentTool"] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            let initial = DeckAgentInterstitialTests.agyPermission
            let moved = initial.replacingOccurrences(of: "> 2.", with: "  2.")
                .replacingOccurrences(of: "  1.", with: "> 1.")
            server.onKey = { [weak server] block, key in
                guard key == "up" else { return }
                let screen = change == "unchanged" ? initial : change == "moved" ? moved
                    : moved.replacingOccurrences(of: "manage_task", with: "other_tool")
                server?.setCaptureTextLocked(blockID: block, text: screen)
            }
            let store = await seededStore(server, submits: false, program: "agy")
            defer { store.shutdownAllTransports() }
            server.setCaptureText(blockID: "block:mac", text: initial)
            await store.refreshActiveBlockDetails()
            let gate = try XCTUnwrap(store.activeTranscript?.interstitial)
            store.chooseInterstitialOption(gate, index: 0)
            store.chooseInterstitialOption(gate, index: 0)
            try await waitUntil("agy cursor moved") { self.typed(server, op: "send-key", text: "up") }
            try await Task.sleep(nanoseconds: 700_000_000)
            let keys = server.recordedOps.filter { ($0["op"] as? String) == "send-key" }.compactMap { $0["text"] as? String }
            XCTAssertEqual(keys, change == "moved" ? ["up", "enter"] : ["up"], change)
        }
    }

    func testPromptAfterManualInterruptGoesStraightToOriginalCodexTerminal() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true, program: "codex")
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Codex", activity: .idle,
            source: "track_a_codex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "n1", kind: .notice, text: "已中断")], viewport_tail: "")
        store.threadActivityByKey[key] = .idle
        server.setVTScreen(blockID: "block:mac", "\u{1b}[1;1H────────────────────\r\n› \r\n────────────────────\u{1b}[2;3H")
        store.setDraftText("next step\nwith context", for: key)
        store.sendComposerMessage()
        try await waitUntil("direct submit", timeout: 2) { !self.submitted(server).isEmpty }
        XCTAssertEqual(submitted(server), ["next step\nwith context"])
        let params = server.recordedOps.first { $0["server_rpc"] as? String == "block.submit_prompt" }?["params"] as? [String: Any]
        XCTAssertEqual(params?["block_id"] as? String, "block:mac")
        XCTAssertEqual(params?["bracketed"] as? Bool, true)
        XCTAssertFalse(server.recordedOps.contains { $0["server_rpc"] as? String == "app_server.prompt" })
    }

    /// The server decides whether a prompt goes to Codex's own queue (only while it works); one it
    /// does not take is typed.
    func testTheServerQueuesAPromptForCodexOrItIsTyped() async throws {
        for queued in [true, false] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            server.queuesPrompts = queued
            let store = await seededStore(server, submits: true, program: "codex", queues: true)
            defer { store.shutdownAllTransports() }
            let key = try XCTUnwrap(store.activeThreadKey)
            func added() -> [String] {
                server.recordedOps.compactMap { op in
                    guard op["server_rpc"] as? String == "block.agent_queue", let params = op["params"] as? [String: Any],
                          params["op"] as? String == "add" else { return nil }
                    return params["text"] as? String
                }
            }
            store.setDraftText("fix the login page", for: key)
            store.sendComposerMessage()
            try await waitUntil("asked the server") { !added().isEmpty }
            if queued {
                try await Task.sleep(nanoseconds: 300_000_000)
            } else {
                try await waitUntil("typed") { !self.submitted(server).isEmpty }
            }
            XCTAssertEqual(added(), ["fix the login page"])
            XCTAssertEqual(submitted(server), queued ? [] : ["fix the login page"])
            XCTAssertEqual(store.agentQueueDeliveries[key], queued ? ["fix the login page"] : nil)
        }
    }

    func testAfterAnInterruptTwoDraftsAreKeptSeparate() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true, program: "codex")
        defer { store.shutdownAllTransports() }
        let key = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Codex", activity: .idle,
            source: "track_a_codex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "n1", kind: .notice, text: "已中断")], viewport_tail: "")
        server.setVTScreen(blockID: "block:mac", "\u{1b}[1;1H────────────────────\r\n› my own draft\r\n────────────────────\u{1b}[2;15H")
        store.setDraftText("keep this too", for: key)
        store.sendComposerMessage()
        try await waitUntil("draft restored") { store.draftText(for: key) == "keep this too" }
        XCTAssertTrue(submitted(server).isEmpty)
        XCTAssertFalse(server.recordedOps.contains { ["send", "send-key"].contains($0["op"] as? String ?? "") })
    }

    func testAPromptGoesToTheServersSubmitAndKeysStayKeys() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true)
        defer { store.shutdownAllTransports() }
        XCTAssertTrue(store.serverSubmitsPrompts(hostID: local))

        store.sendPrompt("run the tests")
        try await waitUntil("the server's submit") { submitted(server) == ["run the tests"] }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(typed(server, op: "send", text: "run the tests"), "Deck did not type it itself")
        XCTAssertFalse(typed(server, op: "send-key", text: "enter"), "nor press Enter after it")

        // An approval's choice is keys: typed, then Enter, never the server's submit.
        store.sendRawInput("y\r")
        try await waitUntil("the key's Enter") { typed(server, op: "send-key", text: "enter") }
        XCTAssertTrue(typed(server, op: "send", text: "y"))
        XCTAssertEqual(submitted(server), ["run the tests"])
    }

    /// The server still found the prompt in Claude Code's input box after its Enter: Deck says so
    /// and sends nothing again. Nothing is said of a sent one, nor by a server that does not tell.
    func testAPromptLeftInTheTerminalsInputBoxIsToldOf() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: true)
        defer { store.shutdownAllTransports() }

        for (index, left) in [nil, false, true].enumerated() {
            server.setLeavesPromptsInInput(left)
            store.sendPrompt("prompt \(index)")
            try await waitUntil("submit \(index)") { submitted(server).count == index + 1 }
            if left == true {
                try await waitUntil("told") { store.toastMessage == DeckStore.leftInInputMessage && store.toastIsWarning }
            } else {
                try await Task.sleep(nanoseconds: 300_000_000)
                XCTAssertNotEqual(store.toastMessage, DeckStore.leftInInputMessage)
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(submitted(server), ["prompt 0", "prompt 1", "prompt 2"], "each sent once")
        XCTAssertFalse(typed(server, op: "send-key", text: "enter"))
    }

    func testAnOlderServerGetsTheTextThenEnterFromDeck() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await seededStore(server, submits: false)
        defer { store.shutdownAllTransports() }
        XCTAssertFalse(store.serverSubmitsPrompts(hostID: local))

        store.sendPrompt("run the tests")
        try await waitUntil("typed") { typed(server, op: "send", text: "run the tests") }
        try await waitUntil("Enter") { typed(server, op: "send-key", text: "enter") }
        XCTAssertEqual(submitted(server), [], "an older server is not asked")
    }

    // MARK: A real server and a terminal UI that reads its input late

    /// A stand-in for Codex's terminal UI, in Python: input raw; before each read it stalls (a busy
    /// TUI), then reads all that waits. An Enter after two or more characters of the same read, or
    /// within 120 ms of such a burst, is a newline (Codex's paste rule); otherwise it submits,
    /// appending `SUBMIT:<input>` to the record file.
    private static let pasteTUI = """
    import os, select, sys, time, tty
    record, stall = sys.argv[1], float(sys.argv[2])
    tty.setraw(0)
    buf, last_burst = b"", None
    def draw():
        os.write(1, b"\\x1b[H\\x1b[2J\\xe2\\x80\\xba " + buf.replace(b"\\n", b"\\r\\n  "))
    draw()
    while True:
        select.select([0], [], [])
        time.sleep(stall)
        data = os.read(0, 65536)
        if not data:
            break
        now, typed = time.monotonic(), 0
        for b in data:
            if b == 13:
                if typed >= 2 or (last_burst is not None and now - last_burst < 0.12):
                    buf += b"\\n"
                else:
                    with open(record, "a") as f:
                        f.write("SUBMIT:" + buf.decode("utf-8", "replace").replace("\\n", "⏎") + "\\n")
                    buf = b""
            elif b == 0x15:
                buf = b""
            elif b == 3:
                sys.exit(0)
            else:
                buf += bytes([b])
                typed += 1
        if typed >= 2:
            last_burst = now
        draw()
    """

    /// The server's `block.submit_prompt` submits a prompt the old way (text, `submitDelay`, Enter)
    /// leaves in the busy TUI's input with a newline under it.
    func testTheServersSubmitReachesABusyTerminalUIThatThePauseMisses() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("needs /usr/bin/python3") }
        let server = try DeckTestFugueServer.startServer()
        defer { server.stop() }
        let client = try await DeckTestFugueServer.connectedClient(server)
        defer { client.disconnect() }
        let features = await client.fetchFeatures() ?? []
        guard features.contains(DeckServerFeatureName.submitPrompt) else {
            throw XCTSkip("fugue-server predates block.submit_prompt: rebuild it")
        }
        let script = server.dir + "/paste-tui.py"
        let record = server.dir + "/record.txt"
        try Self.pasteTUI.write(toFile: script, atomically: true, encoding: .utf8)
        let data = try await client.rpcRaw(method: "session.create", params: [
            "label": "tui", "cwd": server.dir, "cols": 100, "rows": 30,
            "command": ["/usr/bin/python3", "-u", script, record, "0.6"],
        ])
        let created = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let windows = try XCTUnwrap(created["windows"] as? [[String: Any]])
        let blocks = try XCTUnwrap(windows.first?["blocks"] as? [[String: Any]])
        let blockID = try XCTUnwrap(blocks.first?["block_id"] as? String)
        func screen() async -> String { (try? await client.captureBlockPlain(blockID: blockID)) ?? "" }
        func records() -> [String] {
            ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        try await DeckTestFugueServer.waitUntil("the stand-in's input line") { await screen().contains("›") }
        let write: @Sendable (String) async throws -> Void = { try await client.writeBlock(blockID: blockID, text: $0) }
        let enter: @Sendable () async throws -> Void = { try await client.sendKey(blockID: blockID, key: "enter") }

        // An older server's way: the text, the pause, Enter. Read together: a newline, nothing sent.
        try await DeckPromptDelivery.typeAndSubmit("fix the flaky build", serverSubmit: nil, write: write, enter: enter)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(records(), [], "the paused Enter submitted")
        let left = await screen()
        XCTAssertTrue(left.contains("› fix the flaky build\n"), "left in the input with a new line under it: \(left)")
        try await client.writeBlock(blockID: blockID, text: "\u{15}")
        try await DeckTestFugueServer.waitUntil("the input emptied") {
            await screen().trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("›")
        }

        // The server's submit: Enter once the text shows, submitted whole and once.
        let submit: @Sendable (String) async throws -> Void = { try await client.submitPrompt(blockID: blockID, text: $0) }
        try await DeckPromptDelivery.typeAndSubmit("fix the flaky build", serverSubmit: submit, write: write, enter: enter)
        try await DeckTestFugueServer.waitUntil("the prompt submitted") { records().count == 1 }
        XCTAssertEqual(records(), ["SUBMIT:fix the flaky build"])

        let reply = DeckCodexAsyncQuestion.replyText(callID: "call_terminal", answers: [(0, "选哪个？", "第二项")])
        try await client.submitPrompt(blockID: blockID, text: reply, bracketed: true)
        try await DeckTestFugueServer.waitUntil("one complete question reply") { records().count == 2 }
        let pasted = "\u{1b}[200~" + reply.replacingOccurrences(of: "\n", with: "⏎") + "\u{1b}[201~"
        XCTAssertEqual(records().last, "SUBMIT:" + pasted)
    }
}
