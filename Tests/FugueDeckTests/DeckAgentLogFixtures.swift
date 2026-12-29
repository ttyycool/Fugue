import CryptoKit
import Foundation

/// Agent logs written for tests, with every kind of record each reader handles, and a way to
/// grow them as an agent does.
enum DeckAgentLogFixtures {
    static func line(_ object: [String: Any]) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }


    /// A Claude Code log: prompts, answers with thinking and tool calls, results (parallel ones
    /// share their parent), slash commands and their output, a skill's expansion, task
    /// notifications completing earlier calls, compaction, interruptions, API errors, injected
    /// prompts, side-chain records and rewinds (a prompt whose parent is an earlier record).
    static func claudeLog(records count: Int, seed: UInt64) -> [Data] {
        var rng = SeededGenerator(seed: seed)
        var lines: [Data] = []
        var uuids: [String] = []
        var parent: String?
        var serial = 0
        var openCalls: [String] = []
        var backgroundCalls: [String] = []
        func add(_ object: [String: Any], sidechain: Bool = false, parentOverride: String?? = nil) {
            serial += 1
            var obj = object
            let uuid = "u-\(seed)-\(serial)"
            obj["uuid"] = uuid
            obj["parentUuid"] = (parentOverride ?? parent).map { $0 as Any } ?? NSNull()
            obj["sessionId"] = "s"
            if sidechain { obj["isSidechain"] = true } else {
                parent = uuid
                uuids.append(uuid)
            }
            lines.append(line(obj))
        }
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 40)
        while lines.count < count {
            switch Int.random(in: 0..<100, using: &rng) {
            case 0..<14:
                add(["type": "user", "message": ["role": "user", "content": "Prompt \(serial): fix module \(serial)"]])
            case 14..<34:
                let id = "toolu_\(serial)"
                openCalls.append(id)
                var content: [[String: Any]] = [["type": "tool_use", "id": id, "name": "Bash",
                                                 "input": ["command": "make \(serial)", "run_in_background": serial % 9 == 0]]]
                if Bool.random(using: &rng) { content.insert(["type": "thinking", "thinking": "Note \(serial)\n\n"], at: 0) }
                if Bool.random(using: &rng) { content.insert(["type": "text", "text": "Step \(serial)."], at: 0) }
                if serial % 9 == 0 { backgroundCalls.append(id) }
                add(["type": "assistant", "message": ["role": "assistant", "model": "claude-opus-4-5", "content": content], "cwd": "/repo"])
            case 34..<52:
                guard !openCalls.isEmpty else { continue }
                // Parallel results share the call's record as their parent.
                let shared = parent
                for id in openCalls.prefix(Int.random(in: 1...2, using: &rng)) {
                    add(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id,
                                                                                    "content": "out \(id)\n" + filler.prefix(Int.random(in: 10..<900, using: &rng))]]],
                         "toolUseResult": ["stdout": "out", "stderr": ""]], parentOverride: .some(shared))
                }
                openCalls.removeFirst(min(openCalls.count, 2))
            case 52..<62:
                add(["type": "assistant", "message": ["role": "assistant", "model": "claude-opus-4-5",
                                                      "content": [["type": "text", "text": "## Answer \(serial)\n\n" + filler.prefix(Int.random(in: 20..<2000, using: &rng))]]],
                     "effort": "high"])
            case 62..<65:
                add(["type": "user", "message": ["role": "user", "content": "/model sonnet"]])
                add(["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Set model to sonnet</local-command-stdout>"]])
            case 65..<68:
                add(["type": "user", "message": ["role": "user", "content": "<command-name>/review</command-name><command-args>the diff</command-args>"]])
                if Bool.random(using: &rng) {
                    add(["type": "user", "isMeta": true, "message": ["role": "user", "content": [["type": "text", "text": "Review the diff carefully."]]]])
                }
            case 68..<71:
                if let id = backgroundCalls.popLast() {
                    add(["type": "user", "message": ["role": "user", "content":
                        "<task-notification><tool-use-id>\(id)</tool-use-id><status>completed</status><summary>Background command \"make\" completed (exit code \(serial % 2))</summary><result>done \(serial)</result></task-notification>"]])
                }
            case 71..<73:
                add(["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": "This session is being continued from a previous conversation."]])
            case 73..<75:
                add(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]])
            case 75..<77:
                add(["type": "assistant", "isApiErrorMessage": true, "message": ["role": "assistant", "content": [["type": "text", "text": "API Error: overloaded \(serial)"]]]])
            case 77..<79:
                add(["type": "attachment", "attachment": ["type": "queued_command", "prompt": "queued \(serial)"]])
            case 79..<83:
                add(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "subagent \(serial)"]]]], sidechain: true)
            case 83..<86:
                add(["type": "system", "subtype": "api_error", "content": "retrying \(serial)", "level": "error"])
            case 86..<89:
                // A rewind: a new prompt from an earlier record leaves the branch after it behind.
                guard uuids.count > 6 else { continue }
                let back = uuids[uuids.count - Int.random(in: 2...min(uuids.count - 1, 40), using: &rng)]
                add(["type": "user", "message": ["role": "user", "content": "Rewound prompt \(serial)"]], parentOverride: .some(back))
            case 89..<92:
                // An unparseable line, and an empty one.
                lines.append(Data("{\"type\": \"user\", broken\n".utf8))
                lines.append(Data("\n".utf8))
            default:
                add(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "Look at this"],
                                                                              ["type": "text", "text": "and this \(serial)"]]]])
            }
        }
        return lines
    }

    /// A Codex rollout: turn contexts, legacy events first, then items; function calls before the
    /// item that reports them (which hides the call), outputs, scripts (`exec`), errors, aborts.
    static func codexLog(records count: Int, seed: UInt64, itemsFrom: Int) -> [Data] {
        var rng = SeededGenerator(seed: seed)
        var lines: [Data] = []
        var serial = 0
        func add(_ type: String, _ payload: [String: Any]) {
            lines.append(line(["type": type, "timestamp": "t", "payload": payload]))
        }
        while lines.count < count {
            serial += 1
            let items = lines.count >= itemsFrom
            switch Int.random(in: 0..<100, using: &rng) {
            case 0..<8:
                add("turn_context", ["model": serial % 2 == 0 ? "gpt-5.2-codex" : "gpt-5.1", "effort": "high"])
            case 8..<22:
                if items {
                    add("event_msg", ["type": "item_completed", "turn_id": "t\(serial)", "item": ["type": "UserMessage", "id": "um-\(serial)",
                                                                                                  "content": [["type": "text", "text": "Prompt \(serial)"]]]])
                } else {
                    add("event_msg", ["type": "user_message", "message": "Prompt \(serial)"])
                }
            case 22..<44:
                let call = "call_\(seed)_\(serial)"
                add("response_item", ["type": "function_call", "name": serial % 11 == 0 ? "exec" : "exec_command", "call_id": call,
                                       "arguments": "{\"cmd\":\"ls \(serial)\"}"])
                add("response_item", ["type": "function_call_output", "call_id": call, "output": "file \(serial)"])
                if items && Int.random(in: 0..<3, using: &rng) > 0 {
                    add("event_msg", ["type": "item_completed", "item": ["type": "CommandExecution", "id": "ce-\(serial)", "call_id": call,
                                                                         "command": "ls \(serial)", "aggregated_output": "file \(serial)", "exit_code": 0]])
                }
            case 44..<54:
                if items {
                    add("event_msg", ["type": "item_completed", "item": ["type": "McpToolCall", "id": "code-mode-nested:1:call_\(seed)_\(serial - 1):exec-1",
                                                                         "server": "fs", "tool": "read", "arguments": ["path": "/a"], "status": "completed"]])
                } else {
                    add("event_msg", ["type": "agent_reasoning", "text": "thinking \(serial)"])
                }
            case 54..<72:
                if items {
                    add("event_msg", ["type": "item_completed", "item": ["type": "AgentMessage", "id": "am-\(serial)",
                                                                         "content": [["type": "text", "text": "Answer \(serial)"]], "phase": serial % 3 == 0 ? "commentary" : "final"]])
                } else {
                    add("event_msg", ["type": "agent_message", "message": "Answer \(serial)"])
                }
            case 72..<80:
                add("response_item", ["type": "reasoning", "summary": [["type": "summary_text", "text": "Plan \(serial)"]]])
            case 80..<84:
                add("event_msg", ["type": "task_complete", "turn_id": "t\(serial)", "error": ["message": "usage limit \(serial)"]])
            case 84..<88:
                add("event_msg", ["type": "turn_aborted"])
            case 88..<92:
                if items {
                    add("event_msg", ["type": "item_completed", "item": ["type": "Reasoning", "id": "r-\(serial)", "summary_text": ["Why \(serial)"]]])
                }
            default:
                add("response_item", ["type": "custom_tool_call", "name": "apply_patch", "call_id": "call_c_\(serial)", "input": "*** Begin Patch"])
            }
        }
        return lines
    }

    /// Antigravity's log: prompts, planner responses with calls, results in order, background
    /// tasks finishing later, errors replaced by a retry's answer.
    static func antigravityLog(records count: Int, seed: UInt64) -> [Data] {
        var rng = SeededGenerator(seed: seed)
        var lines: [Data] = []
        var serial = 0
        var tasks: [String] = []
        while lines.count < count {
            serial += 1
            switch Int.random(in: 0..<100, using: &rng) {
            case 0..<15:
                lines.append(line(["type": "USER_INPUT", "content": "<USER_REQUEST>Prompt \(serial)</USER_REQUEST>"]))
            case 15..<45:
                let calls = (0..<Int.random(in: 0...2, using: &rng)).map { i -> [String: Any] in
                    ["name": "run_command", "args": ["CommandLine": "make \(serial)-\(i)"]]
                }
                lines.append(line(["type": "PLANNER_RESPONSE", "content": "Doing \(serial)", "thinking": "think \(serial)", "tool_calls": calls]))
            case 45..<70:
                let background = serial % 5 == 0
                if background { tasks.append("conv/task-\(serial)") }
                lines.append(line(["type": "GENERIC", "status": background ? "RUNNING" : "DONE",
                                   "content": background ? "background task with task id: conv/task-\(serial) started" : "Exit code: 0\nOutput:\nok \(serial)"]))
            case 70..<78:
                if let task = tasks.popLast() {
                    lines.append(line(["type": "SYSTEM_MESSAGE", "content": "Task \(task) finished.\n<task_result>done</task_result>"]))
                }
            case 78..<84:
                lines.append(line(["type": "ERROR_MESSAGE", "error": "quota \(serial)"]))
            case 84..<88:
                lines.append(line(["type": "CHECKPOINT"]))
            default:
                lines.append(line(["type": "PLANNER_RESPONSE", "content": "Answer \(serial)"]))
            }
        }
        return lines
    }

    /// A Cursor store at `url` listing `messages`, blobs named by their content as Cursor does.
    static func writeCursorStore(_ messages: [[String: Any]], at url: URL) throws {
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        try? FileManager.default.removeItem(at: url)
        var sql = "CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);"
        var root = Data()
        var seen = Set<String>()
        for message in messages {
            let json = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
            let id = Data(SHA256.hash(data: json))
            root.append(contentsOf: [0x0a, 0x20])
            root.append(id)
            if seen.insert(hex(id)).inserted { sql += "INSERT INTO blobs VALUES ('\(hex(id))', X'\(hex(json))');" }
        }
        let rootID = hex(Data(SHA256.hash(data: root)))
        sql += "INSERT INTO blobs VALUES ('\(rootID)', X'\(hex(root))');"
        let meta = try JSONSerialization.data(withJSONObject: ["latestRootBlobId": rootID])
        sql += "INSERT INTO meta VALUES ('0', '\(hex(meta))');"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [url.path, sql]
        try p.run()
        p.waitUntilExit()
    }

    /// A store holding `stored` as blobs, written in that order, whose root lists `listed`
    /// (each among `stored`): a summarised chat's root drops older messages its store still holds.
    static func writeCursorStore(stored: [[String: Any]], listed: [[String: Any]], at url: URL) throws {
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func id(_ message: [String: Any]) throws -> (id: Data, json: Data) {
            let json = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
            return (Data(SHA256.hash(data: json)), json)
        }
        try? FileManager.default.removeItem(at: url)
        var sql = "CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);"
        var seen = Set<String>()
        for message in stored {
            let (id, json) = try id(message)
            if seen.insert(hex(id)).inserted { sql += "INSERT INTO blobs VALUES ('\(hex(id))', X'\(hex(json))');" }
        }
        var root = Data()
        for message in listed {
            root.append(contentsOf: [0x0a, 0x20])
            root.append(try id(message).id)
        }
        let rootID = hex(Data(SHA256.hash(data: root)))
        sql += "INSERT INTO blobs VALUES ('\(rootID)', X'\(hex(root))');"
        let meta = try JSONSerialization.data(withJSONObject: ["latestRootBlobId": rootID])
        sql += "INSERT INTO meta VALUES ('0', '\(hex(meta))');"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [url.path, sql]
        try p.run()
        p.waitUntilExit()
    }

    static func cursorMessages(count: Int, seed: UInt64) -> [[String: Any]] {
        var rng = SeededGenerator(seed: seed)
        var messages: [[String: Any]] = [["role": "system", "content": "You are…"]]
        var serial = 0
        while messages.count < count {
            serial += 1
            switch Int.random(in: 0..<10, using: &rng) {
            case 0..<2:
                messages.append(["role": "user", "content": [["type": "text", "text": "<user_query>\nPrompt \(serial)\n</user_query>"]]])
            case 2..<6:
                messages.append(["role": "assistant", "content": [
                    ["type": "reasoning", "text": "Thinking \(serial)"],
                    ["type": "text", "text": "Answer \(serial)"],
                    ["type": "tool-call", "toolCallId": "tc-\(serial)", "toolName": "Shell", "args": ["command": "ls \(serial)"]],
                ]])
            case 6..<9:
                messages.append(["role": "tool", "content": [["type": "tool-result", "toolCallId": "tc-\(serial - 1)", "toolName": "Shell",
                                                              "result": "Exit code: 0\n\nCommand output:\n\n```\nfile\n```"]]])
            default:
                messages.append(["role": "user", "content": "<user_info>context \(serial)</user_info>"])
            }
        }
        return messages
    }

}

/// A repeatable random sequence (SplitMix64).
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
