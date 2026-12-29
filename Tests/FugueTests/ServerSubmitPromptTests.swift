import CTerminal
import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Text the Terminal app delivers into a server-backed pane with its Enter (the Feishu bridge's
/// `deliverText`, Agent Relay's kickoff): a server listing `block.submit_prompt` pastes it and
/// presses Enter once its screen shows the text (`TerminalPane.submitThroughServer`). An older
/// server, a local PTY and a single key (`y`) keep the paste and an Enter a pause later.
final class ServerSubmitPromptTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(block: String, text: String, bracketed: Bool)] = []
        func add(_ block: String, _ text: String, _ bracketed: Bool) { lock.lock(); list.append((block, text, bracketed)); lock.unlock() }
        var all: [(block: String, text: String, bracketed: Bool)] { lock.lock(); defer { lock.unlock() }; return list }
    }

    private func block(_ id: String, agent: String = "codex") -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(
            block_id: id, window_id: "window:\(UUID().uuidString)", session_id: "session:\(UUID().uuidString)",
            title: "", label: nil, program_name: agent, cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20,
            pid: 4242, foreground_group: 4243, starting: false, exited: nil, output_seq: 0, statuses: [:],
            agent: agent, agent_title: nil
        )
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            spin(0.02)
        }
        return condition()
    }

    func testSingleKeysStayRawAndBracketedPastesAreUnwrapped() {
        XCTAssertTrue(TerminalInputController.isSingleKey("y"))
        XCTAssertTrue(TerminalInputController.isSingleKey("好"))
        XCTAssertFalse(TerminalInputController.isSingleKey("yes"))
        XCTAssertFalse(TerminalInputController.isSingleKey("\n"))
        let pasted = TerminalPane.serverSubmitText(Array("\u{1b}[200~fix it\u{1b}[201~".utf8))
        XCTAssertEqual(pasted?.text, "fix it")
        XCTAssertEqual(pasted?.bracketed, true)
        let plain = TerminalPane.serverSubmitText(Array("fix it".utf8))
        XCTAssertEqual(plain?.text, "fix it")
        XCTAssertEqual(plain?.bracketed, false)
        XCTAssertNil(TerminalPane.serverSubmitText([]))
    }

    /// The Feishu bridge's prompt goes to the server's submit (bracketed when the program asked for
    /// bracketed paste), the pane noting the paste and its Enter at once and no Enter of its own
    /// after. A single key, and any text for a server without the feature, go as before.
    @MainActor
    func testTheFeishuBridgeHandsAPromptToTheServersSubmit() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        client.setFeaturesForTesting(["activity.v1", serverSubmitPromptFeature])
        let pane = try TerminalPane(serverClient: client, block: block("block:submit"))
        defer { pane.detach() }
        let calls = Calls()
        pane.submitPromptCall = { _, blockID, text, bracketed in calls.add(blockID, text, bracketed) }
        var sent: [Data] = []
        let token = pane.addInputObserver { data, origin in
            XCTAssertEqual(origin, .feishuBridge)
            sent.append(data)
        }
        defer { pane.removeInputObserver(token) }
        let suite = "fg-submit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("fg-submit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), exitCacheDirectory: cache)
        let sharing = coordinator.topicSharing

        sharing.deliverText(to: pane, text: "fix the lint", submit: true)
        XCTAssertTrue(waitUntil { calls.all.count == 1 })
        XCTAssertEqual(calls.all.first?.block, "block:submit")
        XCTAssertEqual(calls.all.first?.text, "fix the lint")
        XCTAssertEqual(calls.all.first?.bracketed, false)
        XCTAssertEqual(sent, [Data("fix the lint".utf8), Data("\r".utf8)])
        spin(FeishuBridgeTopicSharing.submitEnterDelay + 0.15)
        XCTAssertEqual(sent.count, 2, "no Enter of the pane's own after the server's")

        // The program asked for bracketed paste: the server pastes it so.
        let on = Array("\u{1b}[?2004h".utf8)
        tc_terminal_write(pane.engine, on, on.count)
        sharing.deliverText(to: pane, text: "/compact", submit: true)
        XCTAssertTrue(waitUntil { calls.all.count == 2 })
        XCTAssertEqual(calls.all.last?.text, "/compact")
        XCTAssertEqual(calls.all.last?.bracketed, true)

        // A single key: typed raw, Enter after a pause, never the server's submit.
        sent.removeAll()
        sharing.deliverText(to: pane, text: "y", submit: true)
        spin(FeishuBridgeTopicSharing.submitEnterDelay + 0.15)
        XCTAssertEqual(sent, [Data("y".utf8), Data("\r".utf8)])

        // A server without the feature: the paste, Enter after a pause.
        client.setFeaturesForTesting(["activity.v1"])
        sent.removeAll()
        sharing.deliverText(to: pane, text: "again", submit: true)
        spin(FeishuBridgeTopicSharing.submitEnterDelay + 0.15)
        XCTAssertEqual(sent, [Data("\u{1b}[200~again\u{1b}[201~".utf8), Data("\r".utf8)])
        XCTAssertEqual(calls.all.count, 2)
    }

    /// Feishu's `/esc` on Claude Code is written by the server, which deletes the prompt Claude Code
    /// puts back into its input box; another agent gets the key from the pane, as before.
    @MainActor
    func testFeishusEscapeStopsClaudeCodeThroughTheServer() throws {
        let suite = "fg-esc-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: cache) }
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), exitCacheDirectory: cache)
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        for (agent, asked) in [("claude", ["block:claude"]), ("codex", [])] {
            let pane = try TerminalPane(serverClient: client, block: block("block:\(agent)", agent: agent))
            defer { pane.detach() }
            let calls = Calls()
            pane.interruptCall = { _, blockID in calls.add(blockID, "", false) }
            var sent: [Data] = []
            let token = pane.addInputObserver { data, _ in sent.append(data) }
            defer { pane.removeInputObserver(token) }
            XCTAssertTrue(coordinator.topicSharing.deliverKey(to: pane, keySpec: "esc"))
            _ = waitUntil(1) { !calls.all.isEmpty }
            XCTAssertEqual(calls.all.map(\.block), asked, agent)
            XCTAssertEqual(sent, [Data("\u{1b}".utf8)], "\(agent): one key, noted once")
        }
    }

    // MARK: A real fugue-server and a busy terminal UI

    private func serverBinary() -> String? {
        let path = TestServerBinary.url(.debug).path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// A stand-in for an agent's terminal UI, in Python: input raw, bracketed paste on. Before each
    /// read it stalls (a busy TUI), then reads all that waits. A bracketed paste goes into its input;
    /// an Enter in the same read as a paste's end is held, with what follows it, until the next read
    /// (as Cursor CLI holds it); otherwise Enter submits, appending `SUBMIT:<input>` to the record.
    private static let pasteTUI = """
    import os, select, sys, time, tty
    record, stall = sys.argv[1], float(sys.argv[2])
    tty.setraw(0)
    os.write(1, b"\\x1b[?2004h")
    buf, held = b"", b""
    def draw():
        os.write(1, b"\\x1b[H\\x1b[2J\\xe2\\x80\\xba " + buf.replace(b"\\n", b"\\r\\n  "))
    draw()
    S, E = b"\\x1b[200~", b"\\x1b[201~"
    while True:
        select.select([0], [], [])
        time.sleep(stall)
        data = os.read(0, 65536)
        if not data:
            break
        data, held = held + data, b""
        i, paste, ended = 0, False, False
        while i < len(data):
            if data.startswith(S, i):
                paste, i = True, i + len(S); continue
            if data.startswith(E, i):
                paste, ended, i = False, True, i + len(E); continue
            b = data[i]; i += 1
            if paste:
                buf += b"\\n" if b == 13 else bytes([b]); continue
            if b == 13 and ended:
                held = data[i - 1:]; break
            if b == 13:
                with open(record, "a") as f:
                    f.write("SUBMIT:" + buf.decode("utf-8", "replace").replace("\\n", "⏎") + "\\n")
                buf = b""
            elif b == 0x15:
                buf = b""
            elif b == 3:
                sys.exit(0)
            else:
                buf += bytes([b])
        draw()
    """

    /// Against a real fugue-server built from this branch: the old way (the bracketed paste, Enter
    /// 250 ms later) reaches the busy stand-in in one read and its Enter is held; the pane's
    /// `submitThroughServer` gets the prompt submitted once.
    @MainActor
    func testTheServersSubmitReachesABusyAgentThatThePauseMisses() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("needs /usr/bin/python3") }
        guard let bin = serverBinary() else { throw XCTSkip("build server/ first (cargo build --bin fugue-server)") }
        let dir = URL(fileURLWithPath: "/tmp/fg-sub-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir.path, "--socket", dir.appendingPathComponent("server.sock").path,
                          "--control-socket", dir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            proc.terminate()
            proc.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }
        let client = FugueServerClient(stateDirectory: dir)
        XCTAssertTrue(waitUntil(5) { client.tryConnect() })
        defer { client.disconnect() }
        XCTAssertEqual(client.refreshFeatures()?.contains(serverSubmitPromptFeature), true, "the scratch server lists block.submit_prompt")

        let script = dir.appendingPathComponent("tui.py").path
        let record = dir.appendingPathComponent("record.txt").path
        try Self.pasteTUI.write(toFile: script, atomically: true, encoding: .utf8)
        let session = try client.createSession(label: "tui", cwd: dir.path, command: ["/usr/bin/python3", "-u", script, record, "0.6"], cols: 100, rows: 30)
        let snapshot = try XCTUnwrap(session.windows.first?.blocks.first)
        let records = { ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        let screen = { (try? client.callRaw(method: "block.capture", params: ["block_id": snapshot.block_id])).flatMap {
            (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["output"] as? String } ?? "" }
        XCTAssertTrue(waitUntil(10) { screen().contains("›") }, "the stand-in's input line")

        // The old way: the paste, Enter 250 ms later. Read together: Enter held, nothing sent.
        _ = try client.callRaw(method: "block.write", params: ["block_id": snapshot.block_id, "data": "\u{1b}[200~run the tests\u{1b}[201~"])
        spin(FeishuBridgeTopicSharing.submitEnterDelay)
        _ = try client.callRaw(method: "block.write", params: ["block_id": snapshot.block_id, "data": "\r"])
        spin(1.5)
        XCTAssertEqual(records(), [], "the paused Enter was held")
        // It goes with the next key only.
        _ = try client.callRaw(method: "block.write", params: ["block_id": snapshot.block_id, "data": "\u{15}"])
        XCTAssertTrue(waitUntil(10) { records().count == 1 })

        // The pane's submit, the program having asked for bracketed paste.
        let pane = try TerminalPane(serverClient: client, block: snapshot)
        defer { pane.detach() }
        let on = Array("\u{1b}[?2004h".utf8)
        tc_terminal_write(pane.engine, on, on.count)
        let encoded = TerminalInputController.encodedDeliveryBytes(for: "fix the lint", engine: pane.engine)
        XCTAssertTrue(pane.submitThroughServer(encoded, origin: .feishuBridge))
        XCTAssertTrue(waitUntil(10) { records().count == 2 }, "\(records())")
        XCTAssertEqual(records().last, "SUBMIT:fix the lint")
    }
}
