import XCTest
@testable import FugueDeck

/// What Codex and TRAE items show as: in a terminal tab (the rollout file) and in an app-server
/// thread (read back, or live), which share one mapping.
final class DeckCodexItemTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("codex-items-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func rollout(_ records: [[String: Any]]) throws -> [DeckTranscriptTurn] {
        let path = scratch.appendingPathComponent("rollout.jsonl")
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        return try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: path))
    }

    private func completed(_ item: [String: Any]) -> [String: Any] {
        ["type": "event_msg", "payload": ["type": "item_completed", "item": item]]
    }

    /// The code-mode script that ran a command, and the call the command item reports, are not
    /// shown beside the command; newer items' fields (string exit code, `{secs, nanos}`) are read.
    func testARolloutShowsEachCommandOnceWithItsResult() throws {
        let nested = "code-mode-nested:29:call_A:exec-1"
        let turns = try rollout([
            completed(["type": "UserMessage", "id": "u1", "content": [["type": "text", "text": "build it"]]]),
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "exec", "call_id": "call_A", "input": "await tools.exec_command({cmd: 'make'})"]],
            completed(["type": "CommandExecution", "id": nested, "command": ["/bin/zsh", "-lc", "make"], "status": "failed",
                       "exit_code": "2", "duration": ["secs": 3, "nanos": 500_000_000], "formatted_output": "make: *** [all] Error 2"]),
            ["type": "response_item", "payload": ["type": "custom_tool_call_output", "call_id": "call_A", "output": "Script completed"]],
            completed(["type": "CommandExecution", "id": "code-mode-nested:29:call_B:exec-2", "command": ["/bin/zsh", "-lc", "swift build"],
                       "status": "backgrounded", "exit_code": "0"]),
            completed(["type": "ImageView", "id": "img", "path": "/tmp/shot.png"]),
            completed(["type": "Extension", "kind": "web.search", "id": "w1", "query": "x", "action": ["type": "openPage", "url": "https://example.com"]]),
            completed(["type": "McpToolCall", "id": "m1", "server": "eh", "tool": "ui", "arguments": ["intention": "import"], "status": "failed",
                       "result": ["content": [["type": "text", "text": "step 2 failed"]]]]),
            completed(["type": "ContextCompaction", "id": "c1"]),
            ["type": "event_msg", "payload": ["type": "turn_aborted", "reason": "interrupted"]],
        ])
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .notice])
        XCTAssertEqual(turns[2].text, "已中断")
        let tools = turns[1].steps.compactMap(\.tool)
        XCTAssertEqual(tools.map(\.name), ["Bash", "Bash", "ImageView", "WebFetch", "eh.ui"])
        XCTAssertEqual(tools[0].exitCode, 2)
        XCTAssertEqual(tools[0].durationMs, 3500)
        XCTAssertEqual(tools[0].output, "make: *** [all] Error 2")
        XCTAssertNil(tools[1].exitCode, "a backgrounded command has not exited")
        XCTAssertEqual(tools[1].resultSummary, "后台运行")
        XCTAssertEqual(tools[3].detail, "https://example.com")
        XCTAssertEqual(tools[4].detail, "import")
        XCTAssertEqual(tools[4].output, "step 2 failed")
        XCTAssertEqual(tools[4].isError, true)
    }

    /// An app-server item started with nothing to show ends with its diff, result or report.
    func testAnAppServerItemEndsWithWhatItDid() throws {
        let started = try XCTUnwrap(DeckAppServerItems.tool(type: "fileChange", item: ["id": "f", "changes": [], "status": "inProgress"]))
        XCTAssertEqual(started.detail, "修改文件")
        let done = try XCTUnwrap(DeckAppServerItems.tool(type: "fileChange", item: [
            "id": "f", "status": "completed",
            "changes": [["path": "/repo/a.swift", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-a\n+b\n"]],
        ]))
        XCTAssertEqual(done.filePaths, ["/repo/a.swift"])
        XCTAssertNil(done.isError)

        let mcp = try XCTUnwrap(DeckAppServerItems.tool(type: "mcpToolCall", item: [
            "server": "eh", "tool": "status", "arguments": ["action": "status"], "status": "failed",
            "error": ["message": "not running"], "durationMs": 180,
        ]))
        XCTAssertEqual(mcp.name, "eh.status")
        XCTAssertEqual(mcp.detail, "status")
        XCTAssertEqual(mcp.output, "not running")
        XCTAssertEqual(mcp.isError, true)
        XCTAssertEqual(mcp.durationMs, 180)

        let find = try XCTUnwrap(DeckAppServerItems.tool(type: "webSearch", item: [
            "query": "q", "action": ["type": "findInPage", "url": "https://a.dev", "pattern": "TIMEOUT"],
        ]))
        XCTAssertEqual(find.name, "WebFetch")
        XCTAssertEqual(find.detail, "“TIMEOUT” · https://a.dev")

        let spawn = try XCTUnwrap(DeckAppServerItems.tool(type: "collabAgentToolCall", item: [
            "tool": "spawnAgent", "status": "completed", "prompt": "Audit the reader\nRead-only.",
            "model": "gpt-5.5", "reasoningEffort": "high", "receiverThreadIds": ["thread-0123456789"],
            "agentsStates": ["thread-0123456789": ["status": "completed", "message": "Found 3 gaps."]],
        ]))
        XCTAssertEqual(spawn.name, "Agent")
        XCTAssertEqual(spawn.detail, "Audit the reader")
        XCTAssertEqual(spawn.resultSummary, "gpt-5.5 · high")
        XCTAssertEqual(spawn.output, "[23456789 · completed]\nFound 3 gaps.")
        XCTAssertNil(DeckAppServerItems.tool(type: "agentMessage", item: [:]))
    }

    /// A thread read back from the server: the plan is not the answer, and a compaction does not
    /// split the answer.
    func testAnAppServerThreadShowsThePlanApartFromTheAnswer() {
        let turns = DeckAppServerClient.parseTurns(from: [[
            "id": "t1",
            "items": [
                ["type": "userMessage", "id": "u", "content": [["type": "text", "text": "go"]]],
                ["type": "plan", "id": "p", "text": "1. read\n2. fix"],
                ["type": "imageView", "id": "i", "path": "/tmp/a.png"],
                ["type": "contextCompaction", "id": "c"],
                ["type": "agentMessage", "id": "a", "text": "Done."],
            ],
        ]])
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        XCTAssertEqual(turns[1].steps.compactMap(\.tool).map(\.name), ["Plan", "ImageView"])
        XCTAssertEqual(turns[1].text, "Done.")
    }
}
