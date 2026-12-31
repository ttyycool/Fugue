import FugueTestDefaults
import XCTest
@testable import FugueDeck

/// A remote host's conversation as its server reads the agent's log (`block.deck_transcript`): all
/// that a row opens to, sent whole once and then by what changed.
@MainActor
final class DeckRemoteTranscriptTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    private func reply(_ json: String) throws -> DeckServedTranscriptReply {
        try JSONDecoder().decode(DeckServedTranscriptReply.self, from: Data(json.utf8))
    }

    private let head = #""agent_name":"Claude Code","activity":"working","source":"track_a_claude","source_path":"/log.jsonl","approval":null"#

    // MARK: Replies

    func testAPatchGivesTheConversationAsItIsNow() throws {
        let first = try XCTUnwrap(try reply(#"""
        {"hash":"h1","viewport_tail":"$ ","transcript":{\#(head),"earlier_offset":120,"turns":[
          {"id":"u1","kind":"user","text":"hi","tools":[],"steps":[],"at":120},
          {"id":"a1","kind":"assistant","text":"","at":200,"steps":[
            {"id":"s1","kind":"thinking","text":"a plan"},
            {"id":"s2","kind":"tool","tool":{"name":"Bash","detail":"make","output":"ok","exitCode":0}}]}]}}
        """#).transcript(after: nil))
        XCTAssertEqual(first.earlier_offset, 120)
        XCTAssertEqual(first.turns.map(\.logOffset), [120, 200])
        XCTAssertEqual(first.viewport_tail, "", "the screen is beside the conversation")
        XCTAssertEqual(first.turns[1].tools.map(\.name), ["Bash"], "what the steps repeat is filled in")
        XCTAssertEqual(first.turns[1].thinking, "a plan")

        let held = DeckServedTranscripts.Held(hash: "h1", transcript: first)
        XCTAssertEqual(try reply(#"{"same":true,"hash":"h1"}"#).transcript(after: held), first)

        let patch = try reply(#"""
        {"base":"h1","hash":"h2","patch":{\#(head),"earlier_offset":120,"turns":["u1",
          {"id":"a1","kind":"assistant","text":"Done.","at":200,"keep":1,"steps":[
            {"id":"s2","kind":"tool","tool":{"name":"Bash","detail":"make","output":"ok\nmore"}},
            {"id":"s3","kind":"text","text":"Done."}]},
          {"id":"u2","kind":"user","text":"next","tools":[],"steps":[]}]}}
        """#)
        let second = try XCTUnwrap(patch.transcript(after: held))
        XCTAssertEqual(second.turns.map(\.id), ["u1", "a1", "u2"])
        XCTAssertEqual(second.turns[0], first.turns[0])
        XCTAssertEqual(second.turns[1].steps.map(\.id), ["s1", "s2", "s3"])
        XCTAssertEqual(second.turns[1].tools.map(\.output), ["ok\nmore"])
        XCTAssertEqual(second.turns[1].text, "Done.")
    }

    /// A reply against a reading this side does not have cannot be used: the whole is asked for.
    func testAReplyAgainstAnotherReadingIsNotUsed() throws {
        let transcript = try XCTUnwrap(try reply(#"{"hash":"h1","transcript":{\#(head),"turns":[]}}"#).transcript(after: nil))
        let held = DeckServedTranscripts.Held(hash: "h1", transcript: transcript)
        let patch = #"{"base":"h9","hash":"h2","patch":{\#(head),"turns":[]}}"#
        XCTAssertNil(try reply(patch).transcript(after: held))
        XCTAssertNil(try reply(patch.replacingOccurrences(of: "h9", with: "h1")).transcript(after: nil))
        XCTAssertNil(try reply(#"{"base":"h1","hash":"h2","patch":{\#(head),"turns":["gone"]}}"#).transcript(after: held))
        XCTAssertNotNil(try reply(patch.replacingOccurrences(of: "h9", with: "h1")).transcript(after: held))
    }

    func testAServersLayoutOfBackgroundWorkIsTaken() throws {
        let work = DeckBackgroundWork(phase: .alongside, tasks: [
            DeckBackgroundTask(id: "a1", title: "one", kind: .agent),
            DeckBackgroundTask(id: "a2", title: "two", kind: .agent),
            DeckBackgroundTask(id: "a3", title: "under one", kind: .agent),
        ])
        let served = try JSONDecoder().decode(DeckServedBackground.self, from: Data(#"""
        {"phase":"alongside","tasks":[{"id":"a1","kind":"agent","title":"one","depth":0,"log":"/s/a1"},
          {"id":"a3","kind":"agent","title":"under one","depth":1},{"id":"a2","kind":"agent","title":"two","depth":0}]}
        """#.utf8))
        XCTAssertEqual(work.laidOut(as: served).tasks.map { "\($0.id) \($0.depth)" }, ["a1 0", "a3 1", "a2 0"])
        let other = DeckBackgroundWork(phase: .alongside, tasks: [DeckBackgroundTask(id: "b1", title: "", kind: .shell)])
        XCTAssertEqual(other.laidOut(as: served), other, "a listing older than the work is not used")
    }

    // MARK: A real remote server

    private func record(_ id: String, parent: String?, _ type: String, _ content: Any, extra: [String: Any] = [:]) -> String {
        var record: [String: Any] = ["type": type, "uuid": id, "sessionId": "s1", "message": ["role": type, "content": content]]
        if let parent { record["parentUuid"] = parent }
        record.merge(extra) { $1 }
        return String(decoding: try! JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    /// The tab of a remote host shows a tool's output whole, follows the log as it grows, reads the
    /// records before what it shows, and opens a subagent's log, none of it on this Mac.
    func testARemoteTabShowsAllItsServerReads() async throws {
        let home = "/private/tmp/fg-rt-\(UUID().uuidString.prefix(6))"
        let folder = home + "/work"
        let project = home + "/.claude/projects/" + folder.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let files = FileManager.default
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try files.createDirectory(atPath: project + "/s1/subagents", withIntermediateDirectories: true)
        try files.createDirectory(atPath: home + "/.claude/sessions", withIntermediateDirectories: true)
        defer { try? files.removeItem(atPath: home) }

        let output = (1...300).map { "line \($0) of the build" }.joined(separator: "\n")
        var text = ""
        // More than the reader takes at once: 80 turns.
        for n in 0..<60 {
            text += record("u\(n)", parent: n == 0 ? nil : "a\(n - 1)", "user", "question \(n)")
            text += record("a\(n)", parent: "u\(n)", "assistant", [["type": "text", "text": "answer \(n)"]])
        }
        text += record("u60", parent: "a59", "user", "build it")
        text += record("a60", parent: "u60", "assistant", [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "make"]]])
        text += record("r60", parent: "a60", "user", [["type": "tool_result", "tool_use_id": "t1", "content": output]])
        text += record("a61", parent: "r60", "assistant", [["type": "tool_use", "id": "t2", "name": "Agent", "input": ["description": "look around", "prompt": "Look."]]])
        text += record("r61", parent: "a61", "user", [["type": "tool_result", "tool_use_id": "t2", "content": "found"]], extra: ["toolUseResult": ["agentId": "abc", "status": "completed"]])
        let log = project + "/s1.jsonl"
        try text.write(toFile: log, atomically: true, encoding: .utf8)
        let subagent = record("b1", parent: nil, "user", "Look.", extra: ["isSidechain": true, "agentId": "abc"])
            + record("b2", parent: "b1", "assistant", [["type": "tool_use", "id": "t9", "name": "Read", "input": ["file_path": "/work/a.txt"]]], extra: ["isSidechain": true, "agentId": "abc"])
        try subagent.write(toFile: project + "/s1/subagents/agent-abc.jsonl", atomically: true, encoding: .utf8)
        try #"{"agentType":"Explore","description":"look around","finished":true}"#
            .write(toFile: project + "/s1/subagents/agent-abc.meta.json", atomically: true, encoding: .utf8)

        let server = try Server.startServer(environment: ["HOME": home])
        defer { server.stop() }
        let client = try await Server.connectedClient(server)
        defer { client.disconnect() }
        // It registers its session as Claude Code does.
        let script = "open F, \">$ENV{HOME}/.claude/sessions/$$.json\"; print F '{\"sessionId\":\"s1\",\"cwd\":\"\(folder)\"}'; close F;"
            + "$| = 1; print \"\\e]7501;state=done:app=claude-code\\a\"; sleep 600;"
        let created = try await client.rpcRaw(method: "session.create", params: ["cwd": folder, "command": Server.rawInput(["/usr/bin/perl", "-e", script])])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let window = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first)

        let control = home + "/ctl"
        try files.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        let hostID = await store.attachTestRemoteHost(name: "far", url: "http://127.0.0.1:\(server.port)", token: "tok")
        try await Server.waitUntil("the tab is Claude Code's") {
            await store.refreshHostState(id: hostID)
            return store.hosts.first { $0.id == hostID }?.allSessions.first?.windows.first?.blocks.first?.agent == "claude"
        }
        store.selectThread(hostID: hostID, sessionID: try XCTUnwrap(session["session_id"] as? String), windowID: try XCTUnwrap(window["window_id"] as? String))
        try await Server.waitUntil("the conversation") {
            await store.refreshActiveBlockDetails(silent: true)
            return store.activeTranscript?.turns.last?.tools.count == 2
        }

        let shown = try XCTUnwrap(store.activeTranscript)
        XCTAssertEqual(shown.source_path, log)
        let onHost = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: URL(fileURLWithPath: log))?.turns)
        XCTAssertEqual(shown.turns.map(\.id), onHost.map(\.id))
        for (turn, there) in zip(shown.turns, onHost) {
            XCTAssertEqual(turn.steps, there.steps, "as on the host itself")
            XCTAssertEqual([turn.text, "\(turn.logOffset ?? -1)"], [there.text, "\(there.logOffset ?? -1)"])
        }
        XCTAssertTrue(shown.turns.last?.tools.first?.output?.hasPrefix("line 1 of the build\nline 2 of the build\n") == true)

        // As the log grows, the next reading has what was added, and the turns before it as they were.
        let more = record("a62", parent: "r61", "assistant", [["type": "text", "text": "Built."]])
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: log))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(more.utf8))
        try handle.close()
        try await Server.waitUntil("the answer") {
            await store.refreshActiveBlockDetails(silent: true)
            return store.activeTranscript?.turns.last?.text == "Built."
        }
        XCTAssertEqual(store.activeTranscript?.turns.dropLast(), shown.turns.dropLast())
        XCTAssertEqual(store.activeTranscript?.turns.last?.tools, shown.turns.last?.tools)

        // The records before the shown ones.
        XCTAssertTrue(store.activeConversationHasEarlierTurns)
        while store.activeConversationHasEarlierTurns { await store.loadEarlierTurns() }
        XCTAssertEqual(store.activeTranscript?.turns.first?.text, "question 0")
        XCTAssertEqual(store.activeTranscript?.turns.count, 122)

        // The subagent's log, on the host.
        let path = try XCTUnwrap(store.activeTranscript?.turns.last?.tools.last?.subagentLog)
        store.openSubagent(logPath: path, title: "look around")
        let opened = try XCTUnwrap(store.openedSubagent)
        XCTAssertNotNil(opened.logs.client)
        let read = await opened.logs.read(path)
        XCTAssertEqual(read?.turns.map(\.kind), [.user, .assistant])
        XCTAssertEqual(read?.meta?.agentType, "Explore")
        XCTAssertEqual(read?.running, false)
        let steps = await opened.logs.steps(at: path)
        XCTAssertEqual(steps?.compactMap { $0.tool?.name }, ["Read"])
    }
}
