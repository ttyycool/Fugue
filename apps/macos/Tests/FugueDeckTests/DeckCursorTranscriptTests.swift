import AppKit
import Foundation
import XCTest
@testable import FugueDeck

/// Cursor's chats (`~/.cursor/chats/…/store.db`) read as conversations, not from the screen.
final class DeckCursorTranscriptTests: XCTestCase {
    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private func store(_ messages: [[String: Any]], wal: Bool = false) throws -> URL {
        try Self.store(messages, wal: wal)
    }

    /// A store with the root listing `messages` in order, written with the sqlite3 tool.
    static func store(_ messages: [[String: Any]], wal: Bool = false) throws -> URL {
        let dir = NSTemporaryDirectory() + "cursor-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var sql = (wal ? "PRAGMA journal_mode=WAL;" : "") + "CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);"
        var root = Data()
        for (i, message) in messages.enumerated() {
            let id = Data((0..<32).map { UInt8(($0 + i * 7) & 0xff) })
            root.append(contentsOf: [0x0a, 0x20])
            root.append(id)
            sql += "INSERT INTO blobs VALUES ('\(hex(id))', X'\(hex(try JSONSerialization.data(withJSONObject: message)))');"
        }
        root.append(contentsOf: [0x50, 0x01]) // another field, skipped
        let rootID = String(repeating: "ab", count: 32)
        sql += "INSERT INTO blobs VALUES ('\(rootID)', X'\(hex(root))');"
        let meta = try JSONSerialization.data(withJSONObject: ["latestRootBlobId": rootID, "name": "t"])
        sql += "INSERT INTO meta VALUES ('0', '\(hex(meta))');"
        if wal { sql += "PRAGMA wal_checkpoint(TRUNCATE);" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dir + "/store.db", sql]
        try p.run()
        p.waitUntilExit()
        return URL(fileURLWithPath: dir + "/store.db")
    }

    func testPromptsAnswersToolsAndResultsComeFromTheStore() throws {
        let url = try store([
            ["role": "system", "content": "You are…"],
            ["role": "user", "content": "<user_info>\nOS Version: darwin\n</user_info>"],
            ["role": "user", "content": [["type": "text", "text": "<timestamp>Sunday</timestamp>\n<user_query>\n列出文件\n</user_query>"]]],
            ["role": "assistant", "content": [
                ["type": "reasoning", "text": "", "signature": "x"],
                ["type": "text", "text": "我先看看目录。"],
                ["type": "tool-call", "toolCallId": "c1", "toolName": "Shell", "args": ["command": "ls", "description": "List"]],
                ["type": "tool-call", "toolCallId": "c2", "toolName": "StrReplace", "args": ["path": "/w/a.txt", "old_string": "a", "new_string": "b"]],
            ]],
            ["role": "tool", "content": [
                ["type": "tool-result", "toolCallId": "c1", "toolName": "Shell",
                 "result": "Exit code: 0\n\nCommand output:\n\n```\na.txt\nb.txt\n```\n\nCommand completed in 12 ms."],
                ["type": "tool-result", "toolCallId": "c2", "toolName": "StrReplace", "result": "The file /w/a.txt has been updated."],
            ]],
            ["role": "assistant", "content": [["type": "text", "text": "有两个文件。"]]],
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        XCTAssertEqual(turns[0].text, "列出文件")
        let steps = turns[1].steps
        XCTAssertEqual(steps.map(\.kind), [.commentary, .tool, .tool, .text])
        XCTAssertEqual(steps[1].tool?.name, "Bash")
        XCTAssertEqual(steps[1].tool?.detail, "ls")
        XCTAssertEqual(steps[1].tool?.output, "a.txt\nb.txt")
        XCTAssertEqual(steps[1].tool?.exitCode, 0)
        XCTAssertEqual(steps[1].tool?.durationMs, 12)
        XCTAssertEqual(steps[2].tool?.name, "Edit")
        XCTAssertEqual(steps[2].tool?.fileChanges?.first?.path, "/w/a.txt")
        XCTAssertEqual(steps[3].text, "有两个文件。")
    }

    /// Cursor keeps its chats in WAL mode; one its agent has closed (after `/clear`, or the
    /// agent quit) has no `-wal` / `-shm`, which a read-only open cannot create.
    func testAClosedChatIsStillRead() throws {
        let url = try store([["role": "user", "content": "<user_query>\nhello\n</user_query>"]], wal: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // As the agent leaves it once it closes the chat: checkpointed, the side files gone.
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
        XCTAssertEqual(DeckLocalTrackAReader.parseCursorTranscript(at: url)?.map(\.text), ["hello"])
    }

    func testAFailedCommandIsAnError() {
        let result = DeckLocalTrackAReader.cursorShellResult("Exit code: 1\n\nCommand output:\n\n```\nunknown flag\n```\n\nCommand completed in 721 ms.")
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertEqual(result.output, "unknown flag")
        XCTAssertEqual(result.durationMs, 721)
    }

    func testOnlyTheUsersOwnWordsAreShown() {
        XCTAssertNil(DeckLocalTrackAReader.cursorUserQuery("[Previous conversation summary]: …"))
        XCTAssertEqual(DeckLocalTrackAReader.cursorUserQuery("<timestamp>x</timestamp>\n<user_query>\nhi\n</user_query>"), "hi")
        // A background task finished: Cursor writes its own query after the notification
        // (cursor-agent 2026.12.04, every such message in the chats on this Mac).
        XCTAssertNil(DeckLocalTrackAReader.cursorUserQuery(Self.taskFinished))
        XCTAssertNil(DeckLocalTrackAReader.cursorUserQuery(
            "<timestamp>Friday, Jul 3, 2026, 3:26 PM (UTC+8)</timestamp>\n<system_notification>\nThe following task has finished.\n\n<task>\nkind: subagent\nstatus: success\n</task>\n</system_notification>\n"
                + "<user_query>The beginning of the above subagent result is already visible to the user. Perform any follow-up actions (if needed).</user_query>"))
    }

    static let taskFinished = "<timestamp>Friday, Aug 28, 2026, 5:20 PM (UTC+8)</timestamp>\n<system_notification>\nThe following task has finished. If you were already aware, ignore this notification and do not restate prior responses.\n\n<task>\nkind: shell\nstatus: error\ntask_id: 624610\ntitle: 终止卡住的进程并用干净 profile 重试截图\n</task>\n</system_notification>\n<user_query>Briefly inform the user about the task result and perform any follow-up actions (if needed).</user_query>"

    // MARK: - Prompts typed in the terminal, not in the chat yet

    /// A user message as cursor-agent 2026.12.04 writes it.
    static func prompt(_ text: String, at time: String = "3:13 PM") -> [String: Any] {
        ["role": "user",
         "content": [["type": "text", "text": "<timestamp>Tuesday, Dec 8, 2026, \(time) (UTC+8)</timestamp>\n<user_query>\n\(text)\n</user_query>"]],
         "providerOptions": ["cursor": ["requestId": UUID().uuidString]]]
    }

    /// A chat folder: its store, `prompt_history.json` (newest first) and `pasted_text.json`.
    private func chat(_ messages: [[String: Any]], history: [String], pastes: [String: String] = [:]) throws -> URL {
        let folder = try store(messages).deletingLastPathComponent()
        try JSONSerialization.data(withJSONObject: history).write(to: folder.appendingPathComponent("prompt_history.json"))
        try JSONSerialization.data(withJSONObject: ["entries": pastes]).write(to: folder.appendingPathComponent("pasted_text.json"))
        return folder
    }

    private func typed(in folder: URL, agentStarted: Date = Date().addingTimeInterval(-60)) -> [DeckTranscriptTurn] {
        let turns = DeckLocalTrackAReader.parseCursorTranscript(at: folder.appendingPathComponent("store.db")) ?? []
        return DeckLocalTrackAReader.cursorTypedPrompts(chat: folder, turns: turns, agentStarted: agentStarted)
    }

    /// Cursor's installer links the CLI as `cursor-agent` and as `agent`; its launcher runs
    /// `exec -a "$0" node …/index.js`, so argv[0] is whichever the user typed. argv read from a live
    /// `agent --yolo` (Cursor CLI 2026.12.04, 2026-12-08). `agent` alone is too common a name.
    func testTheAgentIsKnownByItsBundleAsWellAsItsName() {
        let version = "/Users/me/.local/share/cursor-agent/versions/2026.12.04-3564be9"
        let launcher = ["--disable-sigusr1", "--use-system-ca", "\(version)/index.js"]
        XCTAssertTrue(DeckLocalTrackAReader.isCursorAgent(arguments: ["/Users/me/.local/bin/agent"] + launcher + ["--yolo"]))
        XCTAssertTrue(DeckLocalTrackAReader.isCursorAgent(arguments: ["agent"] + launcher))
        XCTAssertTrue(DeckLocalTrackAReader.isCursorAgent(arguments: ["/Users/me/.local/bin/cursor-agent"] + launcher + ["--resume", "782f645b"]))
        XCTAssertTrue(DeckLocalTrackAReader.isCursorAgent(arguments: ["cursor-agent"]))
        // Run by Node itself, or the worker it starts from its bundle.
        XCTAssertTrue(DeckLocalTrackAReader.isCursorAgent(arguments: ["\(version)/node", "\(version)/index.js", "worker-server"]))

        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: []))
        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: ["/usr/local/bin/agent", "--serve"]))
        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: ["agent", "/tmp/agent/index.js"]))
        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: ["node", "/Users/me/app/index.js"]))
        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: ["vim", "\(version)/index.js"]))
        XCTAssertFalse(DeckLocalTrackAReader.isCursorAgent(arguments: ["agent", "--flag=\(version)/index.js"]))
    }

    // MARK: Pasted images

    /// A JPEG of `width` x `height`.
    static func jpeg(width: Int, height: Int) -> Data {
        let png = DeckTurnImageTests.png(width: width, height: height, color: .systemTeal)
        return NSBitmapImageRep(data: png)!.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!
    }

    /// An image pasted into Cursor's prompt: the user message has an AI SDK image part whose
    /// bytes Cursor CLI writes as `{"__type": "Uint8Array", "hex": …}`, and the prompt keeps its
    /// "[Image #1]" (shape of a real chat, Cursor CLI 2026, a 255 x 255 JPEG). The bubble names it
    /// by hash and size; its bytes are read from the store when shown; a store read again (the
    /// agent writes on) decodes nothing; an image a tool returned is not the prompt's.
    func testPastedImagesShowInTheirPrompt() async throws {
        let first = Self.jpeg(width: 255, height: 255)
        let second = DeckTurnImageTests.png(width: 40, height: 30, color: .systemPink, noise: true)
        func image(_ data: Data, _ type: String) -> [String: Any] {
            ["type": "image", "image": ["__type": "Uint8Array", "hex": Self.hex(data)], "mimeType": type]
        }
        let prompt: [String: Any] = ["role": "user", "content": [
            image(first, "image/jpeg"),
            ["type": "text", "text": "<timestamp>Friday, Jul 3, 2026, 8:00 PM (UTC+8)</timestamp>\n<user_query>\n[Image #1] 这是一个提示\n</user_query>"],
        ], "providerOptions": ["cursor": ["requestId": "9a2cef40-0928-4a25-83b5-9fe536d0ec62"]]]
        let two: [String: Any] = ["role": "user", "content": [
            image(first, "image/jpeg"), image(second, "image/png"),
            ["type": "text", "text": "<user_query>\n比较 [Image #2] 和 [Image #3] 哪个好\n</user_query>"],
        ]]
        let toolImage: [String: Any] = ["role": "tool", "content": [[
            "type": "tool-result", "toolCallId": "c1", "toolName": "Read", "result": "Read image file: /tmp/s.png",
            "experimental_content": [image(second, "image/png")],
        ]]]
        let messages: [[String: Any]] = [
            prompt,
            ["role": "assistant", "content": [["type": "tool-call", "toolCallId": "c1", "toolName": "Read", "args": ["path": "/tmp/s.png"]]]],
            toolImage,
            ["role": "assistant", "content": [["type": "text", "text": "这是一张青色的图。"]]],
            two,
        ]
        let url = try store(messages, wal: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let users = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url)).filter { $0.kind == .user }
        XCTAssertEqual(users.map(\.text), ["[Image #1] 这是一个提示", "比较 [Image #2] 和 [Image #3] 哪个好"])
        XCTAssertEqual(users[0].images.map(\.hash), [DeckTurnImages.hash(of: first)])
        XCTAssertEqual(users[0].images.map { [$0.width, $0.height] }, [[255, 255]])
        XCTAssertEqual(users[0].images.first?.mediaType, "image/jpeg")
        XCTAssertEqual(users[1].images.map(\.hash), [DeckTurnImages.hash(of: first), DeckTurnImages.hash(of: second)])
        XCTAssertEqual(DeckTurnImages.displayText(users[0].text, imageCount: users[0].images.count), "这是一个提示")
        XCTAssertEqual(DeckTurnImages.displayText(users[1].text, imageCount: users[1].images.count), "比较 [图1] 和 [图2] 哪个好")
        // The model holds no bytes.
        XCTAssertLessThan(try JSONEncoder().encode(users[1]).count, 600)

        // Shown: read back from the store.
        let firstData = await DeckTurnImages.shared.data(for: DeckTurnImages.hash(of: first))
        XCTAssertEqual(firstData, first)
        let secondData = await DeckTurnImages.shared.data(for: DeckTurnImages.hash(of: second))
        XCTAssertEqual(secondData, second)

        // Base64 and data URLs, as the AI SDK also writes them.
        XCTAssertEqual(DeckLocalTrackAReader.cursorImageBytes(["type": "image", "image": second.base64EncodedString()])?.data, second)
        let dataURL = DeckLocalTrackAReader.cursorImageBytes(["type": "image", "image": "data:image/png;base64," + second.base64EncodedString()])
        XCTAssertEqual(dataURL?.data, second)
        XCTAssertEqual(dataURL?.mediaType, "image/png")
        XCTAssertEqual(DeckLocalTrackAReader.cursorImageBytes(["type": "file", "data": second.base64EncodedString(), "mediaType": "image/png"])?.data, second)
        XCTAssertNil(DeckLocalTrackAReader.cursorImageBytes(["type": "file", "data": "aGk=", "mediaType": "text/plain"]))

        // The agent writes on: the store is read again, its images are not decoded again.
        let decodes = DeckTurnImages.shared.decodeCount
        let more = try store(messages + [["role": "assistant", "content": [["type": "text", "text": "第二张更清楚。"]]]], wal: true)
        defer { try? FileManager.default.removeItem(at: more.deletingLastPathComponent()) }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: more, to: url)
        let again = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url))
        XCTAssertEqual(again.last?.text, "第二张更清楚。", "the store was read again")
        XCTAssertEqual(again.filter { $0.kind == .user }.map(\.images), users.map(\.images))
        XCTAssertEqual(DeckTurnImages.shared.decodeCount, decodes, "no image was decoded again")
    }

    /// A prompt typed with an image shows at once as typed (its image shows once Cursor stores
    /// the prompt); one typed after an image prompt shows too: the image prompt's empty text
    /// before "[Image #1]" no longer matches every prompt of the chat.
    func testPromptsTypedWithImagesShowBeforeCursorWritesThem() throws {
        let stored = try chat([Self.prompt("上一个问题")], history: ["[Image #1] 这张图哪里不对", "上一个问题"])
        defer { try? FileManager.default.removeItem(at: stored) }
        XCTAssertEqual(typed(in: stored).map(\.text), ["[Image #1] 这张图哪里不对"])

        let afterImage = try chat([Self.prompt("[Image #1] 这张图哪里不对")], history: ["再看一下", "[Image #1] 这张图哪里不对", "上一个问题"])
        defer { try? FileManager.default.removeItem(at: afterImage) }
        XCTAssertEqual(typed(in: afterImage).map(\.text), ["再看一下"])
        XCTAssertTrue(DeckLocalTrackAReader.cursorPrompt("[Image #1] 这张图哪里不对", pastes: [:], matches: "[Image #1] 这张图哪里不对"))
        XCTAssertFalse(DeckLocalTrackAReader.cursorPrompt("[Image #1] 这张图哪里不对", pastes: [:], matches: "上一个问题"))
        XCTAssertTrue(DeckLocalTrackAReader.cursorPrompt("看 [Image #1]", pastes: [:], matches: "看 这里"))
    }

    /// Cursor writes a prompt to its store only with the first step of the answer (10–20 s with
    /// Gemini, live 2026-12-08); `prompt_history.json` has it as soon as Enter is pressed.
    func testAPromptTypedInTheTerminalShowsBeforeCursorWritesIt() throws {
        let answered: [[String: Any]] = [
            ["role": "system", "content": "You are an AI coding assistant, powered by Gemini."],
            ["role": "user", "content": "<user_info>\nOS Version: darwin 25.5.0\n</user_info>"],
            Self.prompt("直接push"),
            ["role": "assistant", "content": [["type": "text", "text": "已提交并推送到 `origin/main`。"], ["type": "reasoning", "text": ""]]],
        ]
        let newPrompt = "工作区里的那俩文件直接删除吧 然后在主模型那里加一个备用模型设置"
        let folder = try chat(answered, history: [newPrompt, "直接push", "用b吧 快一点也好"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let shown = typed(in: folder)
        XCTAssertEqual(shown.map(\.text), [newPrompt])
        XCTAssertEqual(shown.first?.kind, .user)
        // The same turn from one read to the next.
        XCTAssertEqual(typed(in: folder).map(\.id), shown.map(\.id))

        // Written with the first step of the answer: the chat's own turn, not a second one.
        let written = try chat(answered + [Self.prompt(newPrompt, at: "3:15 PM"),
                                           ["role": "assistant", "content": [["type": "reasoning", "text": "**Starting to Process**\n\nDeleting the two files."]]]],
                               history: [newPrompt, "直接push", "用b吧 快一点也好"])
        defer { try? FileManager.default.removeItem(at: written) }
        XCTAssertEqual(typed(in: written), [])
    }

    /// Typed while the agent works: queued, written only once the running turn ends.
    func testPromptsQueuedBehindTheRunningTurnShowInOrder() throws {
        let folder = try chat([Self.prompt("run the tests")], history: ["now say banana", "and then apple", "run the tests"])
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(typed(in: folder).map(\.text), ["and then apple", "now say banana"])
    }

    func testSlashCommandsAreNotPrompts() throws {
        let folder = try chat([Self.prompt("hi")], history: ["/rename 最后的测试", "/model gpt-5", "hi"])
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(typed(in: folder), [])
        // A prompt that starts with a path is a prompt.
        let path = "/Users/developer/Downloads/01-shop-notes-session.md 你参照这个文档的格式写一个md"
        let withPath = try chat([Self.prompt("hi")], history: [path, "/model gpt-5", "hi"])
        defer { try? FileManager.default.removeItem(at: withPath) }
        XCTAssertEqual(typed(in: withPath).map(\.text), [path])
    }

    /// A list the agent has not written since it started is an earlier session's; a list without
    /// the chat's last prompt says nothing about what is on its way.
    func testNothingIsGuessedFromAnOldOrUnrelatedList() throws {
        let folder = try chat([Self.prompt("你补充到那张表之中")], history: ["never sent", "你补充到那张表之中"])
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(typed(in: folder, agentStarted: Date().addingTimeInterval(60)), [])
        let unrelated = try chat([Self.prompt("你补充到那张表之中")], history: ["/rename 最后的测试", "继续探索优化方案 要比上次快才行"])
        defer { try? FileManager.default.removeItem(at: unrelated) }
        XCTAssertEqual(typed(in: unrelated), [])
        // Cursor's own query after a finished task is not the last prompt the list is read against.
        let notified = try chat([Self.prompt("上次的回答 你查一下"),
                                 ["role": "user", "content": [["type": "text", "text": Self.taskFinished]]]],
                                history: ["没合入啊", "上次的回答 你查一下"])
        defer { try? FileManager.default.removeItem(at: notified) }
        XCTAssertEqual(typed(in: notified).map(\.text), ["没合入啊"])
    }

    /// The list names a paste "[Pasted text #1 +20 lines]"; the chat has its text.
    func testPastesAreMatchedAndShownWithTheirText() throws {
        let pasted = "Audit all unstructured agent-facing text in this repo.\n\n1. Inventory: list every doc."
        let folder = try chat([Self.prompt(pasted, at: "11:01 AM")],
                              history: ["测试了case没有退化么 [Pasted text #2 +3 lines]", "[Pasted text #1 +20 lines]"],
                              pastes: ["1": pasted, "2": "a\nb\nc"])
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(typed(in: folder).map(\.text), ["测试了case没有退化么 a\nb\nc"])
    }

    /// The first prompt of a new chat: its folder has no store until it is written.
    func testTheFirstPromptOfANewChatShows() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cursor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONSerialization.data(withJSONObject: ["say the word pineapple and nothing else"])
            .write(to: folder.appendingPathComponent("prompt_history.json"))
        XCTAssertEqual(DeckLocalTrackAReader.cursorTypedPrompts(chat: folder, turns: [], agentStarted: Date().addingTimeInterval(-5)).map(\.text),
                       ["say the word pineapple and nothing else"])
    }

    // MARK: - Reasoning summaries as narration

    private static func call(_ id: String, _ name: String, _ args: [String: Any], signed: Bool = false) -> [String: Any] {
        var part: [String: Any] = ["type": "tool-call", "toolCallId": id, "toolName": name, "args": args]
        if signed { part["providerOptions"] = ["cursor": ["geminiThoughtSignature": "AY89a1+sig"]] }
        return part
    }

    private static func result(_ id: String, _ name: String, _ text: String) -> [String: Any] {
        ["role": "tool", "content": [["type": "tool-result", "toolCallId": id, "toolName": name, "result": text,
                                      "experimental_content": [["type": "text", "text": text]]]]]
    }

    private static func reasoning(_ text: String, model: String) -> [String: Any] {
        ["type": "reasoning", "text": text, "providerOptions": ["cursor": ["modelName": model]]]
    }

    /// A Gemini chat as Cursor stores it (anonymised from a real `store.db`): each step is one
    /// assistant message holding a thought summary ("**Title**\n\nbody", sometimes several) and
    /// the step's tool calls, no text of its own; the results follow, one message each.
    static func geminiChat() -> [[String: Any]] {
        let model = "gemini-4-neon-xhigh"
        return [
            ["role": "system", "content": "You are an AI coding assistant, powered by Gemini."],
            ["role": "user", "content": "<user_info>\nOS Version: darwin 25.5.0\n</user_info>"],
            ["role": "user", "content": [["type": "text", "text": "<timestamp>Tuesday, Dec 8, 2026, 11:01 AM (UTC+8)</timestamp>\n<user_query>\nAudit the agent-facing docs in this repo.\n</user_query>"]]],
            ["role": "assistant", "content": [
                reasoning("**Clarifying Understanding**\n\nI'm focusing on a thorough review of your request, ensuring complete comprehension of all requirements.\n\n**Eliminating Redundancy**\n\nI'm inventorying all documentation and rules, sorting each into what could become code, types, linters or tests.\n\n", model: model),
                call("g1", "Glob", ["glob_pattern": "**/*"], signed: true),
                call("s1", "Shell", ["command": "git status --short && git log -n 10 --oneline", "description": "check git status"]),
                call("s2", "Shell", ["command": "find . -maxdepth 4 -name '*.md'", "description": "list docs"]),
                call("d1", "GetDynamicTools", ["namespace": "cursor"]),
            ]],
            result("g1", "Glob", "Result of search in '.':\n- package.json\n- src/index.ts"),
            result("s1", "Shell", "Exit code: 0\n\nCommand output:\n\n```\n M package.json\n```\n\nCommand completed in 620 ms."),
            result("s2", "Shell", "Exit code: 0\n\nCommand output:\n\n```\n./README.md\n```\n\nCommand completed in 789 ms."),
            result("d1", "GetDynamicTools", "{\"mode\":\"namespace\"}"),
            ["role": "assistant", "content": [
                call("s3", "Shell", ["command": "ls -la && git diff", "description": "inspect root"], signed: true),
                call("r1", "Read", ["path": "/w/project/package.json"]),
            ]],
            result("s3", "Shell", "Exit code: 0\n\nCommand output:\n\n```\ntotal 8\n```\n\nCommand completed in 534 ms."),
            result("r1", "Read", "{\n  \"name\": \"project\"\n}"),
            ["role": "assistant", "content": [
                reasoning("**Reviewing Uncommitted Changes**\n\nI'm diving into the uncommitted files now, specifically `scripts/qa.ts` and `package.json`, to grasp the current context and ensure no reverts are made.\n\n", model: model),
                call("r2", "Read", ["path": "/w/project/scripts/qa.ts"], signed: true),
                call("r3", "Read", ["path": "/w/project/test/rules.test.ts"]),
                call("p1", "Grep", ["pattern": "(skills/|docs/)", "path": "/w/project/src", "output_mode": "content"]),
            ]],
            result("r2", "Read", "export {}"),
            result("r3", "Read", "import test from 'node:test'"),
            result("p1", "Grep", "src/a.ts\n  28:} from \"./b.js\";"),
            ["role": "assistant", "content": [
                reasoning("**Refining Test Execution**\n\nI've discovered that `pnpm test --test-name-pattern=...` doesn't actually filter files as I expected.\n\n", model: model),
                call("s4", "Shell", ["command": "pnpm check", "description": "type-check"], signed: true),
            ]],
            result("s4", "Shell", "Exit code: 0\n\nCommand output:\n\n```\nok\n```\n\nCommand completed in 1200 ms."),
            ["role": "assistant", "content": [
                reasoning("**Summarizing Findings**\n\nI've gathered everything needed for the report.\n\n", model: model),
                ["type": "text", "text": "审计完成：共 12 份文档，其中 5 份可以改成测试。"],
            ]],
        ]
    }

    /// Gemini's thought summaries are the step's narration, as Claude's remarks between its
    /// calls are: prose that splits the tool calls, the whole summary with its bold titles. The
    /// last step says something itself, so its summary stays a thought.
    func testAGeminiThoughtSummaryIsTheStepsNarration() throws {
        let url = try store(Self.geminiChat())
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        let steps = turns[1].steps
        XCTAssertEqual(steps.map(\.kind), [
            .commentary, .tool, .tool, .tool, .tool,
            .tool, .tool,
            .commentary, .tool, .tool, .tool,
            .commentary, .tool,
            .thinking, .text,
        ])
        XCTAssertEqual(steps[0].text, "**Clarifying Understanding**\n\nI'm focusing on a thorough review of your request, ensuring complete comprehension of all requirements.\n\n**Eliminating Redundancy**\n\nI'm inventorying all documentation and rules, sorting each into what could become code, types, linters or tests.")
        XCTAssertEqual(steps[1].tool?.name, "Glob")
        XCTAssertEqual(steps[2].tool?.exitCode, 0)
        XCTAssertEqual(turns[1].text, "审计完成：共 12 份文档，其中 5 份可以改成测试。")
        XCTAssertEqual(turns[1].thinking, "**Summarizing Findings**\n\nI've gathered everything needed for the report.")

        // On screen: each narration breaks the run of calls and stands on its own.
        let segments = DeckTurnSegment.segments(for: turns[1])
        let shape = segments.map { segment -> String in
            switch segment {
            case .commentary(_, let text): return "says:" + (text.split(separator: "\n").first.map(String.init) ?? "")
            case .work(_, let items): return "work:\(items.count)"
            case .text: return "answer"
            }
        }
        XCTAssertEqual(shape, [
            "says:**Clarifying Understanding**", "work:6",
            "says:**Reviewing Uncommitted Changes**", "work:3",
            "says:**Refining Test Execution**", "work:2",
            "answer",
        ])
        // The last run: the call, then the final step's own summary as a thought row.
        guard segments.count == 7, case .work(_, let last) = segments[5] else { return XCTFail("not a run of work") }
        XCTAssertEqual(last.map { if case .thought = $0.kind { "thought" } else { "tool" } }, ["tool", "thought"])
    }

    /// OpenAI models in Cursor write both a titled summary and a remark for the reader: the
    /// remark is the narration and the summary stays a thought, as in Codex. A step with only the
    /// summary has it as its narration.
    func testASummaryBesideTheStepsOwnWordsStaysAThought() throws {
        let model = "gpt-5.5-extra-high"
        let url = try store([
            ["role": "user", "content": [["type": "text", "text": "<user_query>\n解第七题\n</user_query>"]]],
            ["role": "assistant", "content": [
                Self.reasoning("**Inspecting files for solution**\n\nI need to check all the relevant files.", model: model),
                ["type": "text", "text": "题目顺序确认了，接下来分析附件。"],
                Self.call("c1", "Glob", ["glob_pattern": "*"]),
            ]],
            Self.result("c1", "Glob", "a"),
            ["role": "assistant", "content": [
                Self.reasoning("**Checking workspace setup**\n\nI need to unzip the attachment first.", model: model),
                Self.call("c2", "Shell", ["command": "unzip a.zip"]),
            ]],
            Self.result("c2", "Shell", "Exit code: 0\n\nCommand output:\n\n```\n```"),
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let steps = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url)?.last).steps
        XCTAssertEqual(steps.map(\.kind), [.thinking, .commentary, .tool, .commentary, .tool])
        XCTAssertEqual(steps[1].text, "题目顺序确认了，接下来分析附件。")
        XCTAssertEqual(steps[3].text, "**Checking workspace setup**\n\nI need to unzip the attachment first.")
    }

    /// Claude's (and Kimi's) reasoning in Cursor is the chain of thought itself, not a summary:
    /// it stays a thought row even in a step that says nothing else. Hidden reasoning (empty
    /// with a signature, or redacted) shows nothing.
    func testRawReasoningStaysAThought() throws {
        let url = try store([
            ["role": "user", "content": [["type": "text", "text": "<user_query>\n修一下\n</user_query>"]]],
            ["role": "assistant", "content": [
                Self.reasoning("The user wants a fix. I should look at the hook first, then decide.", model: "claude-opus-4-8-thinking-max"),
                Self.call("c1", "Read", ["path": "/w/a.ts"]),
            ]],
            Self.result("c1", "Read", "x"),
            ["role": "assistant", "content": [
                ["type": "reasoning", "text": "", "signature": "{\"encrypted_content\":\"gAAAA\"}", "providerOptions": ["cursor": ["modelName": "gpt-5.5-medium"]]],
                ["type": "redacted-reasoning", "data": "TfRki", "providerOptions": ["cursor": ["modelName": "gpt-5.5-medium"]]],
                Self.call("c2", "Read", ["path": "/w/b.ts"]),
            ]],
            Self.result("c2", "Read", "y"),
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let steps = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url)?.last).steps
        XCTAssertEqual(steps.map(\.kind), [.thinking, .tool, .tool])
    }

    func testWhatCountsAsNarration() {
        let narration = DeckLocalTrackAReader.reasoningIsNarration
        // A titled summary (Gemini's and OpenAI's shape), in a step with nothing else to say.
        XCTAssertTrue(narration("**Reviewing Changes**\n\nI'm diving in.", nil, false))
        XCTAssertFalse(narration("**Reviewing Changes**\n\nI'm diving in.", nil, true))
        // Gemini only ever gives summaries; Antigravity keeps them without the title.
        XCTAssertTrue(narration("Checking task status and comparing builds.", "gemini-4-neon-xhigh", false))
        // Raw reasoning from other models, and Antigravity's stand-in when there was none.
        XCTAssertFalse(narration("The user wants a fix. I should look first.", "claude-opus-4-8-thinking-max", false))
        XCTAssertFalse(narration("I'm thinking through how to approach this.", "gemini-4-neon-xhigh", false))
        XCTAssertFalse(narration("**bold** start of a sentence that goes on", nil, false))
    }

    // MARK: Goal

    private static func createGoal(_ objective: String) -> [String: Any] {
        ["role": "assistant", "content": [["type": "tool-call", "toolCallId": "g1", "toolName": "CallDynamicTool",
                                           "args": ["namespace": "cursor", "toolName": "CreateGoal", "arguments": ["objective": objective]]]]]
    }

    private static func updateGoal(_ status: String, id: String) -> [String: Any] {
        ["role": "assistant", "content": [["type": "tool-call", "toolCallId": id, "toolName": "CallDynamicTool",
                                           "args": ["namespace": "cursor", "toolName": "UpdateGoal", "arguments": ["status": status]]]]]
    }

    private static func work(_ count: Int, from: Int) -> [[String: Any]] {
        (from..<(from + count)).map { i in
            ["role": "assistant", "content": [["type": "text", "text": "Step \(i) done."],
                                              ["type": "tool-call", "toolCallId": "s\(i)", "toolName": "Shell", "args": ["command": "make \(i)"]]]]
        }
    }

    /// Shape of the user's chat (2026-12-14, `3b6d33af…`, 523 messages listed): a goal created,
    /// Cursor summarising the chat into a root that no longer lists the `CreateGoal` (its store
    /// still holds it), then `UpdateGoal` complete naming only its status. Read once while the
    /// goal ran, then by a Deck started afresh: the completed goal keeps `CreateGoal`'s text.
    func testACompletedGoalKeepsTheTextOfACreateGoalSummarisedAway() throws {
        let dir = NSTemporaryDirectory() + "cursor-goal-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir + "/store.db")
        let objective = "Every item in docs/tracker.md is verified and fixed"
        let system: [String: Any] = ["role": "system", "content": "You are…"]
        let prompt: [String: Any] = ["role": "user", "content": [["type": "text", "text": "<user_query>\n/goal fix the tracker\n</user_query>"]]]
        let early = [system, prompt, Self.createGoal(objective)] + Self.work(40, from: 0)
        try DeckAgentLogFixtures.writeCursorStore(stored: early, listed: early, at: url)
        XCTAssertEqual(DeckLocalTrackAReader.cursorStoreRead(at: url).facts.goal, DeckGoalState(objective: objective, status: .active))

        // Deck quits; Cursor summarises the chat and completes the goal; Deck starts again.
        DeckLocalTrackAReader.cursorChatMemory.forget()
        DeckLocalTrackAReader.cursorGoalObjectives.forget()
        let lookupsBefore = DeckLocalTrackAReader.cursorGoalObjectives.lookups
        let summary: [String: Any] = ["role": "user", "content": [["type": "text", "text": "<user_info>Summary of the chat so far</user_info>"]]]
        let late = Self.work(30, from: 40) + [Self.updateGoal("complete", id: "u1")]
        try DeckAgentLogFixtures.writeCursorStore(stored: early + [summary] + late, listed: [system, summary] + late, at: url)
        let completed = DeckLocalTrackAReader.cursorStoreRead(at: url).facts.goal
        XCTAssertEqual(completed, DeckGoalState(objective: objective, status: .complete))
        XCTAssertEqual(DeckGoalParser.merged(completed, screen: " → Add a follow-up\n")?.objective, objective,
                       "the completed card stays, with its text, once the banner is gone")
        XCTAssertEqual(DeckLocalTrackAReader.cursorGoalObjectives.lookups - lookupsBefore, 1)

        // More messages: the store is not searched again.
        let later = late + Self.work(3, from: 70)
        try DeckAgentLogFixtures.writeCursorStore(stored: early + [summary] + later, listed: [system, summary] + later, at: url)
        XCTAssertEqual(DeckLocalTrackAReader.cursorStoreRead(at: url).facts.goal?.objective, objective)
        XCTAssertEqual(DeckLocalTrackAReader.cursorGoalObjectives.lookups - lookupsBefore, 1, "found once, kept")
    }

    /// The store holds no `CreateGoal` any more: the root's `/goal <objective>` prompt is the text.
    func testACompletedGoalWithNoCreateGoalStoredTakesThePromptsText() throws {
        let dir = NSTemporaryDirectory() + "cursor-goal-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir + "/store.db")
        let listed: [[String: Any]] = [
            ["role": "system", "content": "You are…"],
            ["role": "user", "content": [["type": "text", "text": "<user_query>\n/goal fix the tracker\n</user_query>"]]],
        ] + Self.work(5, from: 0) + [Self.updateGoal("complete", id: "u2")]
        try DeckAgentLogFixtures.writeCursorStore(stored: listed, listed: listed, at: url)
        XCTAssertEqual(DeckLocalTrackAReader.cursorStoreRead(at: url).facts.goal, DeckGoalState(objective: "fix the tracker", status: .complete))
    }

    /// The real chats on this Mac, when FUGUE_DECK_CURSOR_PROBE names a store.db.
    func testProbeARealChat() throws {
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_CURSOR_PROBE"] else { throw XCTSkip("probe only") }
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: URL(fileURLWithPath: path)))
        for turn in turns.suffix(6) {
            print("PROBE \(turn.kind): \(turn.text.prefix(80).replacingOccurrences(of: "\n", with: " ")) | steps \(turn.steps.count) tools \(turn.steps.compactMap { $0.tool.map { "\($0.name)(\($0.output == nil ? "-" : "out"))" } }.suffix(5))")
        }
    }
}
