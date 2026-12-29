import CTerminal
import Foundation
import FugueCodingAgents
import FugueControlProtocol
import FugueFoundation
import SQLite3
import XCTest
@testable import Fugue

/// Cursor CLI (`cursor-agent` / `agent`) support: process recognition, the chat store Track A reads,
/// the session-start and turn-end hooks, and the Feishu launcher.
final class CursorAgentTests: XCTestCase {
    // MARK: Process

    func testNodeLaunchedAsCursorAgentIsRecognised() {
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "cursor-agent"), "cursor-agent")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "agent"), "cursor-agent")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "vite"), "node")
        XCTAssertEqual(ProgramIconCatalog.displayName(for: "cursor-agent"), "Cursor")
        XCTAssertEqual(CodingAgent.detect(programName: "cursor-agent"), .cursor)
        XCTAssertNil(CodingAgent.detect(programName: "agent"), "a bare `agent` is only Cursor when it runs under node")
    }

    /// Cursor started as `agent --yolo` (argv of a live Cursor CLI 2026.12.04 tab, 2026-12-08):
    /// recognised, restored with the user's flags, and resumed as `cursor-agent`, the name Cursor
    /// always installs (`agent` is generic and may be another tool earlier on PATH).
    func testCursorStartedAsAgentIsRestoredAsCursorAgent() {
        let version = "/Users/me/.local/share/cursor-agent/versions/2026.12.04-3564be9"
        let argv = ["/Users/me/.local/bin/agent", "--disable-sigusr1", "--use-system-ca", "\(version)/index.js", "--yolo"]
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "agent"), "cursor-agent")
        XCTAssertEqual(CodingAgent.detect(programName: ProgramIconCatalog.programName(process: "node", command: "agent")), .cursor)
        let cliArgs = CodingAgent.cursor.extractCLIArguments(execPath: "\(version)/node", argv: argv)
        XCTAssertEqual(cliArgs, ["--yolo"])
        let captured = CodingAgent.sanitizeResumeArguments(cliArgs ?? [], for: .cursor)
        XCTAssertEqual(captured, ["--yolo"])
        XCTAssertEqual(CodingAgent.cursor.resumeCommand(sessionID: "3f668ffc-0000-4000-8000-000000000000", arguments: captured, skipPermissions: true),
                       "cursor-agent --yolo --resume 3f668ffc-0000-4000-8000-000000000000")
        // The same argv names no other agent.
        for other in CodingAgent.allCases where other != .cursor {
            XCTAssertNil(other.extractCLIArguments(execPath: "\(version)/node", argv: argv), "\(other)")
        }
    }

    func testChatStoreResolverFindsTheOpenStore() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-fd-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let chat = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/903e404f-2146-45c4-aaf2-b73695e6addc")
        try FileManager.default.createDirectory(at: chat, withIntermediateDirectories: true)
        let store = chat.appendingPathComponent("store.db")
        FileManager.default.createFile(atPath: store.path, contents: Data())
        let adapter = CodingAgent.cursor.adapter
        XCTAssertNil(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        let handle = try FileHandle(forReadingFrom: store)
        defer { try? handle.close() }
        let location = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        XCTAssertEqual(location.sessionID, "903e404f-2146-45c4-aaf2-b73695e6addc")
        XCTAssertEqual(location.url.resolvingSymlinksInPath().path, store.resolvingSymlinksInPath().path)
    }

    func testChatStoreResolverPrefersHighestOpenDescriptor() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-fd-order-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let firstID = "11111111-2222-3333-4444-555555555555"
        let secondID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let firstDir = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/\(firstID)")
        let secondDir = home.appendingPathComponent("chats/0123456789abcdef0123456789abcdef/\(secondID)")
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)
        let firstStore = firstDir.appendingPathComponent("store.db")
        let secondStore = secondDir.appendingPathComponent("store.db-wal")
        FileManager.default.createFile(atPath: firstStore.path, contents: Data())
        FileManager.default.createFile(atPath: secondStore.path, contents: Data())

        let h1 = try FileHandle(forReadingFrom: firstStore)
        defer { try? h1.close() }
        let h2 = try FileHandle(forReadingFrom: secondStore)
        defer { try? h2.close() }

        let adapter = CodingAgent.cursor.adapter
        let newest = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        let expectedNewestID = h2.fileDescriptor > h1.fileDescriptor ? secondID : firstID
        XCTAssertEqual(newest.sessionID, expectedNewestID)
        XCTAssertEqual(newest.url.lastPathComponent, "store.db")

        try h2.close()
        let remaining = try XCTUnwrap(adapter.locateSession(pid: getpid(), foregroundGroup: 0, homeDirectory: home))
        XCTAssertEqual(remaining.sessionID, firstID)
    }

    // MARK: Chat store

    /// Messages as the CLI stores them (taken from a real `store.db`, ids shortened).
    private static let messages: [(String, String)] = [
        ("a1", #"{"role":"system","content":"You are an AI coding assistant"}"#),
        ("a2", #"{"role":"user","content":"<user_info>\nOS Version: darwin\n</user_info>"}"#),
        ("a3", #"{"role":"user","content":[{"type":"text","text":"<timestamp>Tuesday</timestamp>\n<user_query>\nRun three commands\n</user_query>"}]}"#),
        ("a4", #"{"role":"assistant","content":[{"type":"reasoning","text":"**Executing Sequential Commands**\n\nthinking"},{"type":"text","text":"正在执行第一条命令。"},{"type":"tool-call","toolCallId":"t1","toolName":"Shell","args":{"command":"sleep 4; echo one","description":"first"}}]}"#),
        ("a5", #"{"role":"tool","content":[{"type":"tool-result","toolCallId":"t1","toolName":"Shell","result":"one"}]}"#),
        ("a6", #"{"role":"user","content":[{"type":"text","text":"Your previous response was interrupted. Continue from where you left off."}]}"#),
        ("a7", #"{"role":"assistant","content":[{"type":"tool-call","toolName":"StrReplace","args":{"path":"/repo/Sources/App.swift","old_string":"a","new_string":"b"}},{"type":"text","text":"FINISHED"},{"type":"reasoning","text":""}]}"#),
        // A dropped connection: Cursor asks to continue (as a plain string) and the model repeats itself.
        ("a8", #"{"role":"user","content":"Your previous response was interrupted. Continue from where you left off."}"#),
        ("a9", #"{"role":"assistant","content":[{"type":"text","text":"FINISHED"},{"type":"reasoning","text":""}]}"#)
    ]

    private func makeStore(ids: [String], name: String = "Shell Commands") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-store-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("store.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil)
        func blobID(_ short: String) -> String { String(repeating: short, count: 32).prefix(64).lowercased() }
        func insert(_ id: String, _ data: Data) {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO blobs VALUES (?, ?)", -1, &statement, nil)
            sqlite3_bind_text(statement, 1, id, -1, SQLiteQueryOnlyReader.transient)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), SQLiteQueryOnlyReader.transient) }
            sqlite3_step(statement); sqlite3_finalize(statement)
        }
        for (short, json) in Self.messages { insert(blobID(short), Data(json.utf8)) }
        // Root: field 1 (32-byte id) per message, plus unrelated fields Cursor also writes.
        var root = Data()
        for short in ids {
            root.append(contentsOf: [0x0A, 0x20])
            let hex = blobID(short)
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                root.append(UInt8(hex[index..<next], radix: 16)!)
                index = next
            }
        }
        root.append(contentsOf: [0x50, 0x01, 0x2A, 0x03, 0x61, 0x62, 0x63])
        let rootID = "f" + String(repeating: "0", count: 62) + String(ids.count)
        insert(rootID, root)
        let meta = try JSONSerialization.data(withJSONObject: ["agentId": "x", "latestRootBlobId": rootID, "name": name])
        let hex = meta.map { String(format: "%02x", $0) }.joined()
        sqlite3_exec(db, "INSERT OR REPLACE INTO meta VALUES ('0', '\(hex)')", nil, nil, nil)
        return url
    }

    func testChatStoreRendersPromptRepliesAndToolsWithoutThinking() throws {
        let url = try makeStore(ids: Self.messages.map(\.0))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let snapshot = try XCTUnwrap(CursorChatStoreReader.shared.snapshot(at: url))
        XCTAssertEqual(snapshot.title, "Shell Commands")
        let screen = try XCTUnwrap(AgentTranscriptTailReader.shared.virtualScreen(at: url, agent: .cursor))
        XCTAssertEqual(screen, [
            "> Run three commands",
            "",
            "  正在执行第一条命令。",
            "",
            "● Shell(sleep 4; echo one)",
            "● Edit(App.swift)",
            "",
            "  FINISHED"
        ])
        let joined = screen.joined(separator: "\n")
        XCTAssertFalse(joined.contains("Executing Sequential Commands"), "reasoning never reaches the screen")
        XCTAssertFalse(joined.contains("interrupted"), "retry notices are not user turns")
        XCTAssertFalse(joined.contains("user_info"))
    }

    func testChatStoreFollowsTheRootAsTheTurnAdvances() throws {
        let url = try makeStore(ids: ["a1", "a2", "a3", "a4"])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try XCTUnwrap(AgentTranscriptTailReader.shared.virtualScreen(at: url, agent: .cursor))
        XCTAssertEqual(first.last, "● Shell(sleep 4; echo one)")
        Thread.sleep(forTimeInterval: 0.01)
        _ = try makeStoreReplacing(url, ids: Self.messages.map(\.0))
        let second = try XCTUnwrap(AgentTranscriptTailReader.shared.virtualScreen(at: url, agent: .cursor))
        XCTAssertEqual(second.last, "  FINISHED")
        XCTAssertEqual(Array(second.prefix(first.count)), first, "earlier steps stay put")
    }

    private func makeStoreReplacing(_ url: URL, ids: [String]) throws -> URL {
        let fresh = try makeStore(ids: ids)
        defer { try? FileManager.default.removeItem(at: fresh.deletingLastPathComponent()) }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: fresh, to: url)
        return url
    }

    func testMetaAcceptsHexAndPlainJSON() {
        XCTAssertEqual(CursorChatStoreReader.decodeMeta("7b226e616d65223a2278227d")?["name"] as? String, "x")
        XCTAssertEqual(CursorChatStoreReader.decodeMeta(#"{"name":"y"}"#)?["name"] as? String, "y")
        XCTAssertNil(CursorChatStoreReader.decodeMeta("zz"))
    }

    func testRootParserSkipsOtherFieldsAndTruncation() {
        var root = Data([0x0A, 0x20]) + Data(repeating: 0xAB, count: 32)
        root += Data([0x08, 0x96, 0x01, 0x12, 0x02, 0x00, 0x00, 0x0A, 0x20]) + Data(repeating: 0xCD, count: 10)
        XCTAssertEqual(CursorChatStoreReader.messageIDs(inRoot: root), [String(repeating: "ab", count: 32)])
    }

    // MARK: Hooks

    private func context() throws -> (AgentIntegrationContext, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-hooks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        let cli = URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Resources/bin/fugue")
        return (AgentIntegrationContext(root: root, project: false, cli: cli, environment: ["PATH": ""]), root)
    }

    func testSessionStartHookKeepsForeignCursorHooks() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".cursor/hooks.json")
        let foreign = #"{"hooks":{"stop":[{"command":"'/x/OtherMonitorHooks' cursor stop  # othermonitor"}],"sessionStart":[{"command":"other"}]}}"#
        try Data(foreign.utf8).write(to: file)
        XCTAssertEqual(context.skill(.cursor).path, root.appendingPathComponent(".agents/skills/fugue").path)
        XCTAssertEqual(context.hook(.cursor)?.path, file.path)

        let installer = AgentIntegrationInstaller(context)
        _ = try installer.change(install: true, agents: [.cursor])
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var hooks = try XCTUnwrap(document["hooks"] as? [String: Any])
        let starts = try XCTUnwrap(hooks["sessionStart"] as? [[String: Any]])
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts.first?["command"] as? String, "other")
        let command = try XCTUnwrap(starts.last?["command"] as? String)
        XCTAssertTrue(command.contains("session-start --agent cursor"))
        XCTAssertFalse(command.contains("cat >/dev/null"), "Cursor SessionStart hook must preserve stdin JSON")
        XCTAssertTrue(command.contains("{}"), "Cursor always gets a JSON object")
        XCTAssertNil(document["version"], "an existing file keeps its shape")
        XCTAssertEqual((hooks["stop"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(installer.status().harnesses.first { $0.id == .cursor }?.items.first { $0.kind == "hook" }?.state, "current")

        _ = try installer.change(install: false, agents: [.cursor])
        document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        hooks = try XCTUnwrap(document["hooks"] as? [String: Any])
        XCTAssertEqual(document as NSDictionary, (try JSONSerialization.jsonObject(with: Data(foreign.utf8)) as? NSDictionary), "removal restores the file")
    }

    func testSessionStartHookCreatesAVersionedFile() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try AgentIntegrationInstaller(context).change(install: true, agents: [.cursor])
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(".cursor/hooks.json"))) as? [String: Any])
        XCTAssertEqual(document["version"] as? Int, 1)
        XCTAssertEqual(((document["hooks"] as? [String: Any])?["sessionStart"] as? [[String: Any]])?.count, 1)
    }

    func testTurnHookAddsAndRemovesOnlyFugueStopEntry() throws {
        let (context, root) = try context()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".cursor/hooks.json")
        try Data(#"{"version":1,"hooks":{"stop":[{"command":"foreign"}]}}"#.utf8).write(to: file)
        let installer = AgentTurnHookInstaller(context)
        XCTAssertTrue(AgentTurnHookInstaller.supportedAgents.contains(.cursor))
        _ = try installer.change(install: true, agents: [.cursor])
        var stops = try XCTUnwrap(((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["hooks"] as? [String: Any])?["stop"] as? [[String: Any]])
        XCTAssertEqual(stops.count, 2)
        let command = try XCTUnwrap(stops.last?["command"] as? String)
        XCTAssertTrue(command.contains(#"{"agent":"cursor","event":"Stop"}"#))
        XCTAssertTrue(command.contains("{}"), "no followup_message, so Cursor never starts another turn")
        XCTAssertFalse(command.contains("followup_message"))
        XCTAssertEqual(installer.status().first { $0.agent == .cursor }?.state, "current")
        _ = try installer.change(install: false, agents: [.cursor])
        stops = try XCTUnwrap(((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["hooks"] as? [String: Any])?["stop"] as? [[String: Any]])
        XCTAssertEqual(stops.map { $0["command"] as? String }, ["foreign"])
    }

    func testSessionStartOutputIsCursorAdditionalContext() throws {
        XCTAssertEqual(LocalControlCommand.sessionStartOutput(whoami: nil, agent: .cursor, naming: false), "{}")
        let output = try XCTUnwrap(LocalControlCommand.sessionStartOutput(
            whoami: ["block_id": "block:1", "session_id": "session:2"], agent: .cursor, naming: false))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["additional_context"])
        XCTAssertTrue((object["additional_context"] as? String)?.contains("block_id: block:1") == true)
        XCTAssertEqual(CodingAgent.parse("cursor-agent"), .cursor)
        XCTAssertEqual(CodingAgent.parse("cursor"), .cursor)

        let cursorStdin = ControlCLIParser.parseSessionStartHookInput(
            Data(#"{"conversation_id":"cur-conv-1","hook_event_name":"sessionStart"}"#.utf8)
        )
        XCTAssertEqual(cursorStdin, ControlCLIParser.SessionStartHookPayload(source: nil, sessionID: "cur-conv-1", hookEventName: "sessionStart"))
    }

    // MARK: Feishu

    func testLauncherAndModelCatalog() {
        XCTAssertEqual(FeishuLauncherAgent.cursor.buildLaunchCommandLine(), "cursor-agent")
        XCTAssertEqual(FeishuLauncherAgent.cursor.buildLaunchCommandLine(model: "gpt-5.3-codex-high", effort: "high", fastMode: true, initialPrompt: "fix it"),
                       "cursor-agent --model gpt-5.3-codex-high -- 'fix it'")
        XCTAssertEqual(FeishuLauncherAgent.cursor.relayHarness, .cursor)
        XCTAssertEqual(AgentRelayHarness.parse("cursor-agent"), .cursor)
        let output = "Available models\n\nauto - Auto (default)\ngpt-5.3-codex-high - Codex 5.3 High\ngrok-4.7-low-fast - Grok 4.7  Low Fast\u{200B}\u{200B}\n"
        let options = FeishuAgentModelCatalog.parseCursor(output)
        XCTAssertEqual(options.map(\.id), ["auto", "gpt-5.3-codex-high", "grok-4.7-low-fast"])
        XCTAssertEqual(options.map(\.label), ["Auto", "Codex 5.3 High", "Grok 4.7 Low Fast"])
        XCTAssertEqual(options.map(\.isDefault), [true, false, false])
    }

    func testCursorWorkingFooterCountsAsWorking() {
        XCTAssertTrue(FeishuViewportExtractor.detectLikelyWorking(in: [
            " ⠘⠆ Running  86 tokens",
            "  → Add a follow-up                                       ctrl+c to stop"
        ]))
        XCTAssertFalse(FeishuViewportExtractor.detectLikelyWorking(in: [
            "  → Add a follow-up",
            "  Gemini 4 Argon High · 1.9%                              Run Everything"
        ]))
    }

    func testScreenChromeIsStripped() {
        let idle = """
          Cursor Agent
          v2026.11.13-eacade1
          Tip: Use /skills to give Cursor specialized knowledge for tasks.
          Run these three shell commands one at a time.
          正在执行第一条命令。
          $ sleep 4; echo one 22s
            one
          所有三条命令均已依次执行完毕。 FINISHED
          → Add a follow-up
          Gemini 4 Argon High · 1.9%                                            Run Everything
          /private/tmp/cursor-probe
        """
        let lines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: idle)
        XCTAssertEqual(lines.first?.trimmingCharacters(in: .whitespaces), "Run these three shell commands one at a time.")
        XCTAssertEqual(lines.last?.trimmingCharacters(in: .whitespaces), "所有三条命令均已依次执行完毕。 FINISHED")
        XCTAssertFalse(lines.contains {
            $0.contains("Cursor Agent")
                || $0.contains("v2026.11.13")
                || $0.contains("Tip: Use /skills")
                || $0.contains("Add a follow-up")
                || $0.contains("Run Everything")
                || $0.contains("cursor-probe")
        })

        // Running capture in a git repo with queued follow-ups box, 2-cell Braille spinner, mid-turn
        // Tip, active draft, task count, model/MAX status row, and `path · branch` footer.
        let running = """
          正在执行第一条命令。
          $ sleep 4; echo one 0ms
         ┌─ follow-ups ────────────────────────────────────────────────────────────────────┐
         │ ○ 顺便修一下卡片                                                                  │
         │ enter steer · ↑ select/edit · esc cancel                                        │
         └─────────────────────────────────────────────────────────────────────────────────┘

         ⠠⠛ Running  174.01k tokens
            Tip: Use /mcp to connect Cursor to your tools and data sources.

          → 帮我看看测试
            还有第二行草稿

          2 tasks
          Gemini 4 Neon 1M Extra High · MAX · 25.7%                             Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        let runningLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: running)
        XCTAssertEqual(runningLines, ["  正在执行第一条命令。", "  $ sleep 4; echo one 0ms"])
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isAgentStatusLine("Gemini 4 Argon High · 1.9%"), "Allowlist mode has no label")
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isAgentStatusLine("Gemini 4 Neon 1M Extra High · MAX"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isAgentStatusLine("Composer 2.5 · 12%          Auto-review"))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.isAgentStatusLine("All tests passed"))

        // Freshly launched Cursor CLI in a git repo: shell launch + welcome header + tips + composer
        // + status bar + `path · branch` must produce zero card lines.
        let freshGitRepo = """
        \u{E0B6}\u{F0035} ~/repos/Fugue \u{E0B0} \u{F418} fix/session-restore-last-window !? \u{E0B4} ✔ agent --yolo

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /skills to give Cursor specialized knowledge for tasks.

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                     Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(FeishuTerminalOutputSegmenter.cleanTerminalLines(from: freshGitRepo), [])
        XCTAssertTrue(FeishuOutputClassifier.classifyTerminalOutput(freshGitRepo).coalescedItems(
            hiding: FeishuOutputClassifier.defaultFeishuHiddenCategories
        ).isEmpty)

        // Fresh Allowlist mode (no `%`, no approval mode label) + persistent-session welcome lines.
        let freshPersistentAllowlist = """
          Cursor Agent
          v2026.11.22-e9042b2
          Persistent session active
          This chat keeps running if your terminal or SSH connection closes.
          Detach: /detach · Reconnect: agent persist list

          → Plan, search, build anything

          Gemini 4 Argon High
          ~/repos/Fugue · main
        """
        XCTAssertEqual(FeishuTerminalOutputSegmenter.cleanTerminalLines(from: freshPersistentAllowlist), [])

        // Post-trust fresh screen: old Workspace Trust box above Cursor Agent header is also stripped.
        let postTrustFresh = """
          ~/repos/Fugue ✔ cd /tmp/work && cursor-agent
          ╭──────────────────────────────────────────────╮
          │ ⚠ Workspace Trust Required                   │
          │ Do you trust the contents of this directory? │
          │ [a] Trust this workspace                     │
          │ [q] Quit                                     │
          │ ⏳ Trusting workspace...                      │
          ╰──────────────────────────────────────────────╯

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Hit shift+tab to enable Plan Mode for large or complex changes.

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                     Run Everything
          /private/tmp/work
        """
        XCTAssertEqual(FeishuTerminalOutputSegmenter.cleanTerminalLines(from: postTrustFresh), [])

        // Shell launch detection recognizes `cursor-agent` and `agent` with prompt/flags, but never
        // treats ordinary prose starting with "agent" as a launch command.
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("~/repos/Fugue ✔ cursor-agent --yolo"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("~/repos/Fugue ✔ agent --yolo"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("cd /tmp && cursor-agent"))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("agent finished the migration cleanly"))

        // Glob tool `glob_pattern` summarizes cleanly in Track A.
        XCTAssertEqual(
            AgentTranscriptExtractor.summarizeToolInput(name: "Glob", input: ["glob_pattern": "Sources/**/*.swift"]),
            "Sources/**/*.swift"
        )

        // Ink redraws on resize can re-print the Cursor Agent + version + Tip welcome block mid-scrollback.
        let duplicatedWelcome = """
          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Type ? in the prompt bar to show in-app hints.

          修一下状态点

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /plan to plan execution and reach the right outcome faster.

          已定位并修复完成。
        """
        let dedupCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: duplicatedWelcome)
        XCTAssertFalse(dedupCleaned.contains { $0.contains("Cursor Agent") || $0.contains("v2026.11.22") || $0.contains("Tip:") })
        XCTAssertTrue(dedupCleaned.contains { $0.contains("已定位并修复完成。") })
        let dedupClassified = FeishuOutputClassifier.classifyTerminalOutput(duplicatedWelcome).coalescedItems(
            hiding: FeishuOutputClassifier.defaultFeishuHiddenCategories
        )
        XCTAssertFalse(dedupClassified.description.contains("v2026.11.22"))
        XCTAssertFalse(dedupClassified.description.contains("Tip: Use /plan"))
    }

    // MARK: Synthesized activity (working dots / blocked / done)

    func testActivityProbeClassifiesIdleWorkingDraftNarrowAndBlockedScreens() {
        let freshIdle = """
          Cursor Agent
          v2026.11.22-e9042b2

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High                                       Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: freshIdle), .idle(cancelled: false))

        let liveWorking = """
          ┌─ follow-ups ───────────────────────────────────────────────────────────────┐
          │ ○ 还有，优化一下输出卡片                                                     │
          │ enter steer · ↑ select/edit · esc cancel                                   │
          └────────────────────────────────────────────────────────────────────────────┘

         ⠠⠛ Running  174.01k tokens
            Tip: Use /mcp to connect Cursor to your tools and data sources.


          → Add a follow-up                                              ctrl+c to stop


          2 tasks
          Gemini 4 Neon 1M Extra High · MAX · 25.7%                         Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: liveWorking), .working)

        // While the user types a follow-up draft, Cursor hides `ctrl+c to stop`; the 2-cell Braille
        // spinner row above the composer (including frame 0 starting with U+2800 Braille Blank) keeps it working.
        let workingWithMultilineDraft = """
         ⠀⠞ Thinking  42.3k tokens
            Tip: Use /mcp to connect Cursor to your tools and data sources.

          → 第一行草稿
            第二行草稿

          2 tasks
          Gemini 4 Neon 1M Extra High · MAX · 25.7%                         Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: workingWithMultilineDraft), .working)

        // Narrow terminal where right-aligned `ctrl+c to stop` may be omitted/clipped.
        let narrowWorking = """
         ⠘⠆ Generating  12 tokens
          → Add a follow-up
          Gemini 4 · 1.2%
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: narrowWorking), .working)

        // Summarizing and Reconnecting spin even without `ctrl+c to stop` on an idle placeholder.
        let summarizing = """
         ⠰⠰ Summarizing
          → Add a follow-up
          Gemini 4 · 80.0%                                                  Run Everything
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: summarizing), .working)

        // Initial submitting phase: Cursor clears the prompt box to `→ Plan, search, build anything`
        // (without `ctrl+c to stop` yet) while `topStatus` spins `⠘⠣ Working` directly above it.
        let submittingFirstTurn = """
          Run shell command: sleep 3 && echo LIVE_OK, then reply DONE

         ⠘⠣ Working

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                 Run Everything
          /private/tmp/work
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: submittingFirstTurn), .working)

        // Idle composer must not false-positive when an earlier reply mentions `ctrl+c to stop`
        // or discusses spinner output inside prose/code blocks.
        let idleMentioningWorkingMarkers = """
          Cursor CLI renders `ctrl+c to stop` on the composer and:
          ```
          ⠠⠛ Running  174.01k tokens
          ```
          The turn has now finished.

          → Add a follow-up

          Gemini 4 Neon 1M Extra High · MAX · 28.0%                         Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: idleMentioningWorkingMarkers), .idle(cancelled: false))

        // Idle while typing a draft (no spinner above, no `ctrl+c to stop`).
        let idleWithDraft = """
          All tests passed.

          → next question here

          Gemini 4 Neon · 12.4%                                             Run Everything
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: idleWithDraft), .idle(cancelled: false))

        // Blocked takes priority over a mounted generating spinner when Cursor waits for approval.
        let blockedApproval = """
         ⠘⠆ Running  86 tokens
          $ rm -rf /tmp/demo
          ❯ Run (once) (y)
            Skip & tell the agent what to do instead (esc or n)
          Gemini 4 Argon High · 1.9%                                        Auto-review
        """
        if case .blocked(let kind, _) = CursorActivityProbe.observe(tailText: blockedApproval) {
            XCTAssertEqual(kind, 1)
        } else {
            XCTFail("Expected blocked permission state")
        }

        let blockedQuestion = """
          Which option do you prefer?
          → Answer questions (Enter to select/next, Esc to skip)
        """
        if case .blocked(let kind, _) = CursorActivityProbe.observe(tailText: blockedQuestion) {
            XCTAssertEqual(kind, 2)
        } else {
            XCTFail("Expected blocked question state")
        }

        let blockedPlan = """
          Suggested Plan
          Ready to build?
          ❯ 1. Yes, build locally (b)
            2. No, propose changes (p or Esc)
        """
        if case .blocked(let kind, _) = CursorActivityProbe.observe(tailText: blockedPlan) {
            XCTAssertEqual(kind, 1)
        } else {
            XCTFail("Expected blocked plan approval state")
        }

        let blockedTrust = """
          │  Do you trust the contents of this directory?  │
          │                                                │
          │    /private/tmp                                │
          │                                                │
          │                                                │
          │  ▶ [a] Trust this workspace                    │
          │    [q] Quit                                    │
          │                                                │
          │  Use arrow keys to navigate                    │
          │                                                │
          ╰────────────────────────────────────────────────╯
        """
        if case .blocked(let kind, _) = CursorActivityProbe.observe(tailText: blockedTrust) {
            XCTAssertEqual(kind, 1)
        } else {
            XCTFail("Expected blocked workspace trust state")
        }

        // After trusting the workspace, the old trust box remains in scrollback above the new composer.
        let idleAfterTrust = blockedTrust + "\n\n  Cursor Agent\n  v2026.11.22-e9042b2\n\n  → Plan, search, build anything\n\n  Gemini 4 Neon · MAX     Run Everything\n  /private/tmp\n"
        XCTAssertEqual(CursorActivityProbe.observe(tailText: idleAfterTrust), .idle(cancelled: false))

        let cancelledIdle = """
          Cancelled by user

          → Add a follow-up

          Gemini 4 Neon · 5.0%                                              Run Everything
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: cancelledIdle), .idle(cancelled: true))

        // OSC title fallback (`display.showStatusIndicators: true`) when screen chrome is absent.
        XCTAssertEqual(CursorActivityProbe.observe(tailText: "", oscTitle: "Chat - ⏳ Working .··"), .working)
        XCTAssertEqual(CursorActivityProbe.observe(tailText: "", oscTitle: "Chat - 🔐 Waiting for confirmation"), .blocked(kind: 1, message: "Waiting for confirmation"))
        XCTAssertEqual(CursorActivityProbe.observe(tailText: "", oscTitle: "Chat - ✅ Ready"), .idle(cancelled: false))
        XCTAssertEqual(CursorActivityProbe.observe(tailText: "", oscTitle: "Cursor Agent"), .unknown)

        // Every Cursor 2-cell spinner frame is also recognized by Feishu viewport detection.
        for frame in CursorActivityProbe.spinnerFrames {
            XCTAssertTrue(FeishuViewportExtractor.detectLikelyWorking(in: [" \(frame) Running  42 tokens"]), "frame \(frame)")
        }
    }

    /// `cursor-agent --resume <id>` (2026.12.04) draws its spinner beside "Loading conversation"
    /// above the composer for about a second while it loads the chat (screens read live). It is
    /// not a turn: counting it as working made every resume end in a false "done".
    func testResumeLoadingSpinnerIsNotATurn() {
        let loading = """
          C-OK
          → Add a follow-up
          Press Ctrl+C again to exit
          To resume this session: agent --resume=47919ce0-c42d-4b01-9e1e-9bc7002f36f4
        󰀵 …/scratchpad/cs-scratch2  ✔ cursor-agent --yolo --resume 47919ce0-c42d-4b01-9e1e-9bc7002f36f4
          Cursor Agent
          v2026.12.04-3564be9
          Tip: Use /debug to instrument and debug complex problems.
          ⠀⠞ Loading conversation
          → Plan, search, build anything
          Auto Balance · MAX                                                                                                         Run Everything
          /private/tmp/cs-scratch2
        """
        let loaded = """
            ✓ Done
          B-OK
          Run `sleep 8`, then reply C-OK.
          $ sleep 8 12s
          C-OK
          → Add a follow-up
          Auto Balance · MAX                                                                                                         Run Everything
          /private/tmp/cs-scratch2
        """
        XCTAssertEqual(CursorActivityProbe.observe(tailText: loading), .idle(cancelled: false))
        XCTAssertEqual(CursorActivityProbe.observe(tailText: loaded), .idle(cancelled: false))
        XCTAssertFalse(CursorActivityProbe.isSpinnerStatusLine("⠀⠞ Loading conversation"))
        // The spinner words of a turn still count.
        XCTAssertTrue(CursorActivityProbe.isSpinnerStatusLine("⠠⠛ Running subagent  1.73k tokens"))
        XCTAssertTrue(CursorActivityProbe.isSpinnerStatusLine("⠰⠰ Thinking  908 tokens"))
        // With Cursor's title status indicators on, its loading title is not work either.
        XCTAssertEqual(CursorActivityProbe.observe(tailText: "", oscTitle: "Chat - 📂 Loading conversation"), .unknown)

        var machine = CursorActivityStateMachine()
        let t0 = Date(timeIntervalSince1970: 3_000)
        XCTAssertEqual(machine.observe(CursorActivityProbe.observe(tailText: loading), foregroundGroup: 7, now: t0),
                       .publish(.idle))
        XCTAssertEqual(machine.observe(CursorActivityProbe.observe(tailText: loaded), foregroundGroup: 7,
                                       now: t0.addingTimeInterval(0.8)), .none)
        XCTAssertEqual(machine.observe(CursorActivityProbe.observe(tailText: loaded), foregroundGroup: 7,
                                       now: t0.addingTimeInterval(2)), .none)
        XCTAssertEqual(machine.state, .idle, "a resume must not end in done")
    }

    func testActivityStateMachineSettlesTransitionsInterruptsAndProtocolTakeover() {
        var machine = CursorActivityStateMachine(idleSettleInterval: 0.6, interruptGraceInterval: 2.0)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Fresh idle does not emit `done`.
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0), .publish(.idle))
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(1)), .none)

        // Startup trust prompt (`blocked` without prior `working`) settles to `idle`, not `done`.
        var trustMachine = CursorActivityStateMachine(idleSettleInterval: 0.6, interruptGraceInterval: 2.0)
        XCTAssertEqual(trustMachine.observe(.blocked(kind: 1, message: "Trust workspace"), foregroundGroup: 11, now: t0), .publish(.blocked(kind: 1, message: "Trust workspace")))
        XCTAssertEqual(trustMachine.observe(.idle(cancelled: false), foregroundGroup: 11, now: t0.addingTimeInterval(0.2)), .scheduleRecheck(0.6))
        XCTAssertEqual(trustMachine.observe(.idle(cancelled: false), foregroundGroup: 11, now: t0.addingTimeInterval(0.9)), .publish(.idle))

        // Working starts immediately.
        XCTAssertEqual(machine.observe(.working, foregroundGroup: 10, now: t0.addingTimeInterval(2)), .publish(.working))

        // Transient unknown redraw holds working.
        XCTAssertEqual(machine.observe(.unknown, foregroundGroup: 10, now: t0.addingTimeInterval(2.1)), .none)
        XCTAssertEqual(machine.state, .working)

        // Transient idle flash (< 0.6s) followed by working never flickers or emits `done`.
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(3.0)), .scheduleRecheck(0.6))
        XCTAssertEqual(machine.observe(.working, foregroundGroup: 10, now: t0.addingTimeInterval(3.3)), .none)
        XCTAssertEqual(machine.state, .working)

        // Sustained idle (>= 0.6s) settles into `done`.
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(4.0)), .scheduleRecheck(0.6))
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(4.65)), .publish(.done))

        // After user acknowledges `done`, staying idle must not re-emit `done`.
        machine.noteAcknowledged()
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(5.0)), .none)

        // Ctrl+C interrupt while working settles to `idle` instead of `done`.
        XCTAssertEqual(machine.observe(.working, foregroundGroup: 10, now: t0.addingTimeInterval(6.0)), .publish(.working))
        machine.noteUserInterrupt(now: t0.addingTimeInterval(6.5))
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(6.6)), .scheduleRecheck(0.6))
        XCTAssertEqual(machine.observe(.idle(cancelled: false), foregroundGroup: 10, now: t0.addingTimeInterval(7.3)), .publish(.idle))

        // Stop hook settles working -> done immediately without waiting for debounce.
        XCTAssertEqual(machine.observe(.working, foregroundGroup: 10, now: t0.addingTimeInterval(8.0)), .publish(.working))
        XCTAssertEqual(machine.noteStopHook(now: t0.addingTimeInterval(8.2)), .publish(.done))

        // Native OSC 7501 takes over for the same foreground group and disables synthesis.
        XCTAssertTrue(machine.noteProtocolStatusReceived(foregroundGroup: 10))
        XCTAssertEqual(machine.observe(.working, foregroundGroup: 10, now: t0.addingTimeInterval(9.0)), .none)
    }

    func testTerminalPaneSynthesizesWorkingDotsRespectsRenderHoldAndClearsOnExit() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.focusedPane)
        let tabID = try XCTUnwrap(model.selectedTab)
        let t0 = Date(timeIntervalSince1970: 2_000)

        func feed(_ text: String) {
            let bytes = Array(text.utf8)
            tc_terminal_write(pane.engine, bytes, bytes.count)
        }

        // Working Cursor CLI screen -> `isWorking` drives `WorkingDots` and close confirmation.
        // Resize to a tall 50-row viewport first so we also cover fresh sessions occupying only the top rows.
        pane.resize(columns: 120, rows: 50)
        feed("\u{1b}[2J\u{1b}[H ⠠⠛ Running  86 tokens\r\n  → Add a follow-up                                 ctrl+c to stop\r\n  Gemini 4 · 2.0%                                   Run Everything\r\n")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0, force: true)
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.tabAttention?.state, 1)
        XCTAssertEqual(pane.statuses[""]?.app, "cursor-agent")
        XCTAssertEqual(model.busyPrograms(.tab(tabID)).map(\.reason), [.working])

        // During DEC 2026 synchronized redraw, a cleared frame must not drop `isWorking`.
        feed("\u{1b}[?2026h\u{1b}[2J\u{1b}[H")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0.addingTimeInterval(1.0), force: true)
        XCTAssertTrue(pane.isWorking)

        // Redraw completes as idle -> settles to `done` after debounce, then clears on acknowledge.
        feed("\u{1b}[2J\u{1b}[H  Done reply\r\n  → Add a follow-up\r\n  Gemini 4 · 2.0%                                   Run Everything\r\n\u{1b}[?2026l")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0.addingTimeInterval(2.0), force: true)
        XCTAssertTrue(pane.isWorking, "still settling")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0.addingTimeInterval(2.7), force: true)
        XCTAssertFalse(pane.isWorking)
        XCTAssertEqual(pane.tabAttention?.state, 2)
        pane.acknowledge()
        XCTAssertTrue(pane.statuses.isEmpty)
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0.addingTimeInterval(3.5), force: true)
        XCTAssertTrue(pane.statuses.isEmpty, "acknowledged idle must not re-emit done")

        // Back to working, then Stop hook finishes turn immediately.
        feed("\u{1b}[2J\u{1b}[H ⠀⠞ Thinking\r\n  → draft\r\n")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 42, now: t0.addingTimeInterval(4.0), force: true)
        XCTAssertTrue(pane.isWorking)
        XCTAssertTrue(pane.receiveAgentHook(agent: "cursor", event: "Stop", now: t0.addingTimeInterval(4.2)))
        XCTAssertFalse(pane.isWorking)
        XCTAssertEqual(pane.tabAttention?.state, 2)

        // Leaving Cursor CLI back to zsh removes the synthesized record completely (including `done`).
        pane.refreshSynthesizedProgramStatus(programName: "zsh", foregroundGroup: 43, now: t0.addingTimeInterval(5.0), force: true)
        XCTAssertTrue(pane.statuses.isEmpty)

        // Native OSC 7501 takes precedence and cleans up any prior synthesized record.
        feed("\u{1b}[2J\u{1b}[H ⠘⠆ Running  10 tokens\r\n  → Add a follow-up                                 ctrl+c to stop\r\n")
        pane.refreshSynthesizedProgramStatus(programName: "cursor-agent", foregroundGroup: 44, now: t0.addingTimeInterval(6.0), force: true)
        XCTAssertTrue(pane.isWorking)
        feed("\u{1b}]7501;state=done:id=native:app=cursor-agent\u{7}")
        XCTAssertNil(pane.statuses[""])
        XCTAssertEqual(pane.statuses["native"]?.state, 2)
    }

    func testChatStoreReaderCachesRenderedReadingAndEnforcesLRUCapAndEviction() throws {
        let reader = CursorChatStoreReader(maxCachedEntries: 2)
        let url1 = try makeStore(ids: ["a1", "a2", "a3", "a4"], name: "First")
        let url2 = try makeStore(ids: ["a1", "a2", "a3", "a4", "a7"], name: "Second")
        let url3 = try makeStore(ids: Self.messages.map(\.0), name: "Third")
        defer {
            try? FileManager.default.removeItem(at: url1.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: url2.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: url3.deletingLastPathComponent())
        }

        let adapter = CodingAgent.cursor.adapter
        let noSummary = try XCTUnwrap(reader.reading(at: url1, maxTurns: 4, includeSummary: false, adapter: adapter))
        XCTAssertNil(noSummary.summary, "includeSummary: false must skip summary computation")
        XCTAssertEqual(noSummary.lines.last, "● Shell(sleep 4; echo one)")
        XCTAssertEqual(reader.cachedEntryCount, 1)

        let withSummary = try XCTUnwrap(reader.reading(at: url1, maxTurns: 4, includeSummary: true, adapter: adapter))
        XCTAssertEqual(withSummary.lines, noSummary.lines)
        XCTAssertEqual(withSummary.summary?.userPrompt, "Run three commands")

        // Stamp hit returns identical cached reading.
        let cachedHit = try XCTUnwrap(reader.reading(at: url1, maxTurns: 4, includeSummary: true, adapter: adapter))
        XCTAssertEqual(cachedHit.lines, withSummary.lines)
        XCTAssertEqual(cachedHit.summary, withSummary.summary)

        // LRU cap keeps at most 2 entries; touching url1 before inserting url3 evicts url2.
        _ = reader.snapshot(at: url2)
        XCTAssertEqual(reader.cachedEntryCount, 2)
        _ = reader.snapshot(at: url1)
        _ = reader.snapshot(at: url3)
        XCTAssertEqual(reader.cachedEntryCount, 2)

        reader.evict(path: url1.path)
        XCTAssertEqual(reader.cachedEntryCount, 1)
        reader.clear()
        XCTAssertEqual(reader.cachedEntryCount, 0)
    }

    func testChatStoreReaderSameRootStampBumpUpdatesTitleWithoutDroppingCachedReading() throws {
        let reader = CursorChatStoreReader(maxCachedEntries: 4)
        let url = try makeStore(ids: ["a1", "a2", "a3", "a4"], name: "Initial Title")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let adapter = CodingAgent.cursor.adapter
        let first = try XCTUnwrap(reader.reading(at: url, maxTurns: 4, includeSummary: true, adapter: adapter))
        XCTAssertEqual(first.lines.last, "● Shell(sleep 4; echo one)")
        XCTAssertEqual(reader.snapshot(at: url)?.title, "Initial Title")

        // Bump DB stamp with the exact same rootID (changing only meta name).
        Thread.sleep(forTimeInterval: 0.02)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sameRootID = "f" + String(repeating: "0", count: 62) + "4"
        let meta = try JSONSerialization.data(withJSONObject: ["agentId": "x", "latestRootBlobId": sameRootID, "name": "Renamed Title"])
        let hex = meta.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(sqlite3_exec(db, "INSERT OR REPLACE INTO meta VALUES ('0', '\(hex)')", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        XCTAssertEqual(reader.snapshot(at: url)?.title, "Renamed Title")
        let second = try XCTUnwrap(reader.reading(at: url, maxTurns: 4, includeSummary: true, adapter: adapter))
        XCTAssertEqual(second.lines, first.lines)
        XCTAssertEqual(second.summary, first.summary)
        XCTAssertEqual(reader.cachedEntryCount, 1)

        // Concurrent reads + eviction must leave cache empty after final evict.
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = reader.reading(at: url, maxTurns: 4, includeSummary: true, adapter: adapter)
                group.leave()
            }
        }
        group.wait()
        reader.evict(path: url.path)
        XCTAssertEqual(reader.cachedEntryCount, 0)
    }

    func testHexStringLookupTableMatchesAllByteValues() {
        XCTAssertEqual(CursorChatStoreReader.hexString(for: Data()), "")
        let allBytes = Data((0...255).map { UInt8($0) })
        let actual = CursorChatStoreReader.hexString(for: allBytes)
        let expected = (0...255).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(actual, expected)

        let idBytes = Data([0x00, 0x0A, 0x1F, 0xAB, 0xFF])
        XCTAssertEqual(CursorChatStoreReader.hexString(for: idBytes), "000a1fabff")
    }

    func testChatStoreReaderCapsRetainedTurnsPerChat() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cursor-turn-cap-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("store.db")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil)

        func insert(_ id: String, _ data: Data) {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO blobs VALUES (?, ?)", -1, &statement, nil)
            sqlite3_bind_text(statement, 1, id, -1, SQLiteQueryOnlyReader.transient)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), SQLiteQueryOnlyReader.transient) }
            sqlite3_step(statement); sqlite3_finalize(statement)
        }

        // Write 6 turns (user + assistant + tool-result per turn = 18 message blobs).
        var root = Data()
        var blobSeq = 1
        func appendBlob(_ json: String) {
            let bytes = Data((0..<31).map { _ in UInt8(0) } + [UInt8(blobSeq)])
            blobSeq += 1
            let id = CursorChatStoreReader.hexString(for: bytes)
            insert(id, Data(json.utf8))
            root.append(contentsOf: [0x0A, 0x20])
            root.append(bytes)
        }

        for turn in 1...6 {
            appendBlob(#"{"role":"user","content":[{"type":"text","text":"<user_query>\nTurn \#(turn) prompt\n</user_query>"}]}"#)
            appendBlob(#"{"role":"tool","content":[{"type":"tool-result","toolName":"Shell","result":"ignored"}]}"#)
            appendBlob(#"{"role":"assistant","content":[{"type":"text","text":"Turn \#(turn) answer"}]}"#)
        }
        let rootID = String(repeating: "f", count: 64)
        insert(rootID, root)
        let meta = try JSONSerialization.data(withJSONObject: ["agentId": "cap", "latestRootBlobId": rootID, "name": "Six Turns"])
        let hexMeta = CursorChatStoreReader.hexString(for: meta)
        sqlite3_exec(db, "INSERT OR REPLACE INTO meta VALUES ('0', '\(hexMeta)')", nil, nil, nil)

        let reader = CursorChatStoreReader(maxCachedEntries: 4, maxRetainedTurns: 2)
        let adapter = CodingAgent.cursor.adapter
        let reading2 = try XCTUnwrap(reader.reading(at: url, maxTurns: 2, includeSummary: true, adapter: adapter))
        let screen2 = reading2.lines.joined(separator: "\n")
        XCTAssertTrue(screen2.contains("Turn 5 prompt"))
        XCTAssertTrue(screen2.contains("Turn 6 answer"))
        XCTAssertFalse(screen2.contains("Turn 1 prompt"))
        XCTAssertFalse(screen2.contains("Turn 4 prompt"))
        let cachedCount2 = try XCTUnwrap(reader.cachedMessageCount(for: url.path))
        XCTAssertLessThanOrEqual(cachedCount2, 6, "Must stop scanning SQLite blobs once requiredTurns are retained")

        // Requesting a larger maxTurns transparently expands retained turns to satisfy the caller.
        let reading4 = try XCTUnwrap(reader.reading(at: url, maxTurns: 4, includeSummary: false, adapter: adapter))
        let screen4 = reading4.lines.joined(separator: "\n")
        XCTAssertTrue(screen4.contains("Turn 3 prompt"))
        XCTAssertTrue(screen4.contains("Turn 6 answer"))
        XCTAssertFalse(screen4.contains("Turn 2 prompt"))
    }

    /// T16: When a Cursor SQLite `-wal` file has a newer mtime than `store.db` and is later removed
    /// (checkpoint/close), `CursorChatStoreReader` must adopt the new on-disk stamp for the same
    /// `rootID` rather than returning the stale WAL stamp (which would otherwise cause a zero-delay
    /// spin in Feishu's Track A stamp comparison).
    func testChatStoreReaderWALDeletionAdoptsFreshFileStampWithoutStaleMismatch() throws {
        let storeURL = try makeStore(ids: ["a3", "a4"], name: "WAL Test")
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let walURL = URL(fileURLWithPath: storeURL.path + "-wal")

        // Switch the DB to real SQLite WAL mode and write while holding a connection open so a
        // valid non-empty `-wal` file exists on disk (not truncated by SQLite on read).
        var writerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(storeURL.path, &writerDB), SQLITE_OK)
        defer { if let db = writerDB { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_exec(writerDB, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writerDB, "INSERT OR REPLACE INTO blobs VALUES ('wal_probe', X'7B7D');", nil, nil, nil), SQLITE_OK)

        let past = Date(timeIntervalSinceNow: -20)
        let newer = Date(timeIntervalSinceNow: -2)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: storeURL.path)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: walURL.path)

        let reader = CursorChatStoreReader(maxCachedEntries: 4, maxRetainedTurns: 4)
        let adapter = CodingAgent.cursor.adapter
        let location = AgentSessionLocation(agent: .cursor, sessionID: "cursor-wal", url: storeURL)

        let readingWithWAL = try XCTUnwrap(reader.reading(at: storeURL, maxTurns: 4, includeSummary: false, adapter: adapter))
        let expectedWithWAL = try XCTUnwrap(AgentTranscriptTailReader.fileStamp(for: location))
        XCTAssertEqual(readingWithWAL.fileStamp, expectedWithWAL)
        XCTAssertGreaterThan(expectedWithWAL.walSize, 0)

        // Checkpoint and close writerDB so SQLite removes `-wal`, then set `store.db`'s mtime older
        // than the removed WAL's mtime (`past < newer`) to exercise the backwards-mtime case.
        XCTAssertEqual(sqlite3_exec(writerDB, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(writerDB)
        writerDB = nil
        try? FileManager.default.removeItem(at: walURL)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: storeURL.path)

        let readingAfterCheckpoint = try XCTUnwrap(reader.reading(at: storeURL, maxTurns: 4, includeSummary: false, adapter: adapter))
        let expectedAfterCheckpoint = try XCTUnwrap(AgentTranscriptTailReader.fileStamp(for: location))
        XCTAssertEqual(expectedAfterCheckpoint.walSize, 0)
        XCTAssertEqual(
            readingAfterCheckpoint.fileStamp,
            expectedAfterCheckpoint,
            "WAL deletion must update the returned fileStamp so Feishu sync converges cleanly instead of spinning"
        )
    }
}
