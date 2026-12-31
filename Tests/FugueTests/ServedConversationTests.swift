import FugueTestDefaults
import XCTest
@testable import Fugue

/// What the Terminal takes from its server's reading of an agent's conversation: the text find in
/// history searches (`AgentHistoryText`) and the last turn a relay packet hands on
/// (`AgentRelayConversation`). The same for a terminal of this Mac and of a remote host.
@MainActor
final class ServedConversationTests: XCTestCase {
    func testAReadingsWordsAreItsMessagesAndToolCalls() throws {
        let reply = try JSONDecoder().decode(ServedConversation.Reply.self, from: Data(#"""
        {"agent_name":"Claude Code","source":"track_a_claude","earlier_offset":120,"viewport_tail":"x","turns":[
          {"id":"u1","kind":"user","text":"fix the build\nplease","at":120},
          {"id":"a1","kind":"assistant","text":"Fixed.","at":200,"steps":[
            {"id":"s1","kind":"thinking","text":"hidden"},
            {"id":"s2","kind":"commentary","text":"Looking."},
            {"id":"s3","kind":"tool","tool":{"name":"Bash","detail":"make","output":"ok"}},
            {"id":"s4","kind":"text","text":"Fixed."}]},
          {"id":"a2","kind":"assistant","text":"Done.","steps":[{"id":"s5","kind":"tool","tool":{"name":"Read","detail":"a.txt"}}]}]}
        """#.utf8))
        XCTAssertTrue(reply.isAgentsRecord)
        XCTAssertEqual(reply.turns.map(\.said.lines), [["fix the build", "please"], ["Looking.", "Bash(make)", "Fixed."], ["Read(a.txt)", "Done."]])
        let relayed = AgentRelayConversation(reply)
        XCTAssertEqual(relayed.prompt, "fix the build\nplease")
        XCTAssertEqual(relayed.reply, "Fixed.\n\nDone.")
        XCTAssertEqual(relayed.recentTools.map { "\($0.name) \($0.detail)" }, ["Bash make", "Read a.txt"])
        let screen = try JSONDecoder().decode(ServedConversation.Reply.self, from: Data(#"{"source":"track_b_terminal","turns":[]}"#.utf8))
        XCTAssertFalse(screen.isAgentsRecord, "the terminal's own text is searched already")
    }

    private func record(_ id: String, parent: String?, _ type: String, _ content: Any) throws -> String {
        var record: [String: Any] = ["type": type, "uuid": id, "sessionId": "s1", "message": ["role": type, "content": content]]
        if let parent { record["parentUuid"] = parent }
        return String(decoding: try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    /// A real server (the debug build, in a home of its own) and a stand-in for Claude Code whose
    /// screen shows nothing of its log.
    func testFindReachesWhatTheServerReadsBeforeTheScreen() throws {
        let home = "/private/tmp/fg-ah-\(UUID().uuidString.prefix(6))", folder = home + "/work"
        let project = home + "/.claude/projects/" + folder.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let files = FileManager.default
        for path in [folder, project, home + "/.claude/sessions", home + "/state"] {
            try files.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(atPath: home) }
        var text = ""
        for n in 0..<90 {  // the server reads 80 turns at a time
            text += try record("u\(n)", parent: n == 0 ? nil : "a\(n - 1)", "user", "question number-\(n)")
            text += try record("a\(n)", parent: "u\(n)", "assistant", [["type": "text", "text": "answer \(n)"]])
        }
        try text.write(toFile: project + "/s1.jsonl", atomically: true, encoding: .utf8)

        let binary = TestServerBinary.url(.debug)
        try XCTSkipUnless(files.isExecutableFile(atPath: binary.path), "fugue-server is not built (cargo build -p fugue-server)")
        let state = URL(fileURLWithPath: home + "/state", isDirectory: true)
        let server = Process()
        server.executableURL = binary
        server.arguments = ["--state-dir", state.path, "--http-bind", "none"]
        server.environment = IsolatedTestServer.environment(directory: state, extra: ["HOME": home])
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        func waitUntil(_ what: String, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(15)
            while !condition(), Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(condition(), what)
        }
        let client = FugueServerClient(stateDirectory: state)
        defer { client.disconnect() }
        waitUntil("the server answers") { files.fileExists(atPath: state.path + "/server.sock") && client.tryConnect() }
        waitUntil("its features are known") { client.features?.contains(ServedConversation.feature) == true }

        // Named as the agent is: the server names a terminal's agent by its program.
        try files.createSymbolicLink(atPath: home + "/claude", withDestinationPath: "/usr/bin/perl")
        let script = "open F, \">$ENV{HOME}/.claude/sessions/$$.json\"; print F '{\"sessionId\":\"s1\",\"cwd\":\"\(folder)\"}'; close F;"
            + "$| = 1; print \"\\e]7501;state=done:app=claude-code\\aready\"; sleep 600;"
        let created = try client.callRaw(method: "session.create", params: ["cwd": folder, "command": ["/bin/sh", "-c", "stty -icanon -echo; exec \"$0\" \"$@\"", home + "/claude", "-e", script]])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let window = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first)
        let raw = try XCTUnwrap((window["blocks"] as? [[String: Any]])?.first)
        let block = try JSONDecoder().decode(ServerBlockSnapshotDTO.self, from: JSONSerialization.data(withJSONObject: raw))
        waitUntil("the server reads the log") { AgentHistoryText.read(blockID: block.block_id, from: client)?.agentName == "Claude Code" }

        let read = try XCTUnwrap(AgentHistoryText.read(blockID: block.block_id, from: client))
        XCTAssertEqual(read.agentName, "Claude Code")
        XCTAssertEqual(read.turns.count, 180, "the parts before the last one are read too")
        XCTAssertEqual(read.lines.first, "question number-0")
        XCTAssertEqual(AgentHistoryText.read(blockID: block.block_id, from: client, held: read), read)

        let pane = try TerminalPane(serverClient: client, block: block)
        defer { pane.close() }

        let snapshot = AgentRelaySourceSnapshot(
            workspaceName: "w", sourcePaneID: pane.id, sourceBlockID: block.block_id, sourceTitle: "", sourceProgram: "claude",
            cwd: folder, server: client, serverBlockID: block.block_id, preferences: AgentRelayPreferences()
        )
        func packet() -> AgentRelayPacket {
            AgentRelayBuilder.assemblePacket(from: snapshot, target: .codex, disposition: .splitRight, role: .continueTask)
        }
        let relayed = packet()
        XCTAssertEqual(relayed.conversation, AgentRelayConversation(prompt: "question number-89", reply: "answer 89"))
        XCTAssertTrue(relayed.renderMarkdown().contains("### Original User Request\nquestion number-89"))
        XCTAssertEqual(relayed.savedFilePath, folder + "/.fugue/relay/latest.md")
        // Of a remote host's terminal, the folder's path names nothing on this Mac.
        try files.removeItem(atPath: folder + "/.fugue")
        client.remoteHostID = UUID()
        let remote = packet()
        client.remoteHostID = nil
        XCTAssertEqual(remote.conversation, relayed.conversation)
        XCTAssertNil(remote.savedFilePath)
        XCTAssertNil(remote.gitContext)
        XCTAssertFalse(files.fileExists(atPath: folder + "/.fugue"))
        XCTAssertTrue(remote.buildKickoffPrompt(relativeFilePath: remote.preferredRelativePacketPath).contains("Prior context: answer 89"))

        pane.openSearch()
        pane.updateSearchQuery("number-3")
        waitUntil("what was said long ago is found") { pane.totalHistoryMatches == 11 }  // 3, 30…39
        XCTAssertEqual(pane.historyMatches.last?.text, "question number-3")
        XCTAssertEqual(pane.historyMatches.last?.source, .agentTranscript("Claude Code"))
    }
}
