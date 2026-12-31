import XCTest
@testable import FugueDeck

/// A terminal of this Mac as fugue-server lists it: the program is the raw process name, which
/// for Claude Code is its version ("2.1.345") and for Cursor's agent "node", and the server names
/// the agent. Deck must still read the agent's own log (seen live on 2026-12-11: every Claude tab
/// showed the raw terminal because the reader keyed on the program name alone).
final class DeckServerAgentTranscriptTests: XCTestCase {
    private func block(program: String, agent: String?, pid: Int32, cwd: String, title: String) throws -> DeckBlockSnapshot {
        var obj: [String: Any] = [
            "block_id": "block:\(UUID().uuidString)", "window_id": "window:w", "session_id": "session:s",
            "title": title, "program_name": program, "cwd": cwd, "cols": 120, "rows": 36,
            "pid": Int(pid), "foreground_group": Int(pid), "starting": false, "output_seq": 0,
            "statuses": [String: Any](), "server_features": ["agent_meta.v1"],
        ]
        if let agent { obj["agent"] = agent }
        return try JSONDecoder().decode(DeckBlockSnapshot.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    func testAClaudeTabNamedByTheServerShowsItsConversation() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("deck-agent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = home.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let pid = getpid()
        let sessionID = UUID().uuidString.lowercased()
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": sessionID, "cwd": cwd])
            .write(to: sessions.appendingPathComponent("\(pid).json"))
        let project = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try [
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"which model is hard-coded?"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"The client pins gpt-image."}]}}"#,
        ].joined(separator: "\n").write(to: project.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)

        let tab = try block(program: "2.1.345", agent: "claude", pid: pid, cwd: cwd, title: "Text-checking/client.ts 配置硬编码")
        XCTAssertEqual(tab.agentName, "Claude Code")
        let read = DeckLocalTrackAReader.extractTranscript(block: tab, capturedPlain: "", homeDir: home.path).transcript
        XCTAssertEqual(read.source, "track_a_claude", "the conversation, not the terminal screen")
        XCTAssertEqual(read.turns.map(\.text), ["which model is hard-coded?", "The client pins gpt-image."])
        XCTAssertTrue(DeckStore.readsTerminalInput(source: "", programName: tab.program_name, agentName: tab.agentName))
    }

    func testRawProcessNamesStillNameNoAgentWithoutTheServer() throws {
        let shell = try block(program: "zsh", agent: nil, pid: 1, cwd: "/tmp", title: "zsh")
        XCTAssertNil(shell.detectedAgentName)
        XCTAssertEqual(shell.agentName, "zsh")
        let cursor = try block(program: "node", agent: "cursor", pid: 1, cwd: "/tmp", title: "Optimize Rust Server")
        XCTAssertEqual(cursor.agentName, "Cursor")
        XCTAssertTrue(DeckStore.readsTerminalInput(source: "", programName: "node", agentName: cursor.agentName))
    }
}
