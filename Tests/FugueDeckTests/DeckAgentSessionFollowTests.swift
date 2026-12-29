import Foundation
import XCTest
@testable import FugueDeck

/// A Codex / TRAE tab through `/clear` and `/resume`, read from the agent's own records built in
/// a temporary home: the app-server's log (`logs_2.sqlite`, rows as Codex 0.174 and TRAE 0.219
/// write them) and the thread index (`state_5.sqlite`). The agent process is a stand-in named
/// after the agent, so Deck finds it in the tab as it finds the real one.
final class DeckAgentSessionFollowTests: XCTestCase {
    private var scratch: URL!
    private var agentProcess: Process?

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-follow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        agentProcess?.terminate()
        agentProcess?.waitUntilExit()
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Runs a copy of `sleep` (or `tool`, with `arguments`) named `name`: a process Deck takes for
    /// that agent.
    private func startAgent(named name: String, tool: String = "/bin/sleep", arguments: [String] = ["60"]) throws -> Int32 {
        let bin = scratch.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let exe = bin.appendingPathComponent(name)
        try FileManager.default.copyItem(atPath: tool, toPath: exe.path)
        // A copy of a system binary is killed at launch unless it is signed again.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "-s", "-", exe.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        let p = Process()
        p.executableURL = exe
        p.arguments = arguments
        try p.run()
        agentProcess = p
        return p.processIdentifier
    }

    private func sqlite(_ path: String, _ sql: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [path, sql]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    private func request(_ method: String, client: String, requestID: String, connection: String, spanThread: String? = nil) -> String {
        let span = spanThread.map { " app_server.thread_id=\"\($0)\"" } ?? ""
        return "app_server.request{otel.kind=\"server\" rpc.method=\"\(method)\" rpc.transport=\"in-process\" rpc.request_id=\(requestID) "
            + "app_server.connection_id=\(connection) app_server.api_version=\"v2\" app_server.client_name=\"\(client)\"\(span)}: x"
    }

    private struct Agent {
        let name: String, agent: String, client: String, connection: String, threadInSpan: Bool
    }

    private func rollout(_ dataDir: String, _ id: String, prompt: String) throws -> String {
        let path = dataDir + "/sessions/rollout-\(id).jsonl"
        try FileManager.default.createDirectory(atPath: dataDir + "/sessions", withIntermediateDirectories: true)
        try """
        {"type":"session_meta","payload":{"id":"\(id)"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"\(prompt)"}}
        """.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func runClearAndResume(_ a: Agent) throws {
        let home = scratch.appendingPathComponent("home-\(a.agent)").path
        let dataDir = DeckLocalTrackAReader.codexDataDir(agent: a.agent, homeDir: home)
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        let pid = try startAgent(named: a.name)
        let started = Int(try XCTUnwrap(DeckLocalTrackAReader.processStartTime(pid: pid)).timeIntervalSince1970)
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: a.name, label: nil,
            program_name: a.name, cwd: "/w", cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let first = "01a24fa6-ad76-7830-962c-c8fe4122d377", cleared = "01a24fa7-c9e6-74b2-b154-e55969dd4c9c"
        let me = "pid:\(pid):cc8b9db4", other = "pid:1:aaaa"
        let log = dataDir + "/logs_2.sqlite"
        try sqlite(log, "CREATE TABLE logs (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, ts_nanos INTEGER, thread_id TEXT, feedback_log_body TEXT, process_uuid TEXT);")
        func logStart(_ ts: Int, _ process: String, _ thread: String, method: String = "thread/start", requestID: String) throws {
            let body = request(method, client: a.client, requestID: requestID, connection: a.connection, spanThread: a.threadInSpan ? thread : nil)
            let column = a.threadInSpan ? "NULL" : "'\(thread)'"
            try sqlite(log, "INSERT INTO logs (ts, ts_nanos, thread_id, feedback_log_body, process_uuid) VALUES (\(ts), 0, \(column), '\(body)', '\(process)');")
        }
        let firstLog = try rollout(dataDir, first, prompt: "FIRSTCONV")
        try sqlite(dataDir + "/state_5.sqlite", """
            CREATE TABLE threads (id TEXT, rollout_path TEXT, cwd TEXT, title TEXT, name TEXT, archived INTEGER, updated_at INTEGER);
            INSERT INTO threads VALUES ('\(first)', '\(firstLog)', '/w', 'FIRSTCONV', NULL, 0, \(started + 1));
            """)
        // Another tab's in-process server, the same connection id, a thread started meanwhile.
        try logStart(started + 1, other, "01a24fa0-0000-7000-8000-00000000000a", requestID: "startup-1")

        func shown() -> DeckLocalTrackAReader.CodexTabConversation {
            DeckLocalTrackAReader.codexConversation(block: block, agent: a.agent, homeDir: home)
        }

        try logStart(started + 1, me, first, requestID: "startup-thread-start-1")
        XCTAssertEqual(shown(), .rollout(URL(fileURLWithPath: firstLog)), a.name)
        XCTAssertEqual(DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home).transcript.turns.map(\.text), ["FIRSTCONV"])

        // `/clear`: a new thread, not written before its first prompt. Not the cleared one.
        try logStart(started + 2, me, cleared, requestID: "8")
        XCTAssertEqual(shown(), .notWritten, a.name)
        let empty = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "› Ask Codex to do anything", homeDir: home).transcript
        XCTAssertEqual(empty.source, "track_a_codex")
        XCTAssertTrue(empty.turns.isEmpty, "\(a.name): \(empty.turns.map(\.text))")
        XCTAssertEqual(DeckStore.linkedTerminalThreads([("k", a.agent == "codex" ? .codex : .traex, block)], homeDir: home)["k"],
                       DeckLinkedTerminalThread(threadID: cleared, written: false))

        // `/resume` back to the first conversation.
        try logStart(started + 3, me, first, method: "thread/resume", requestID: "13")
        XCTAssertEqual(shown(), .rollout(URL(fileURLWithPath: firstLog)), a.name)
        XCTAssertEqual(DeckStore.linkedTerminalThreads([("k", a.agent == "codex" ? .codex : .traex, block)], homeDir: home)["k"],
                       DeckLinkedTerminalThread(threadID: first, written: true))

        // It asks without waiting (`request_user_input_async`): working while it works on, with the
        // question to answer; waiting for the user once it stops.
        let ask = #"{"type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","call_id":"call_q","arguments":"{\"questions\":[{\"title\":\"Rebase or merge?\"}]}"}}"#
        try (String(contentsOfFile: firstLog, encoding: .utf8) + "\n" + ask + "\n").write(toFile: firstLog, atomically: true, encoding: .utf8)
        for (screen, activity) in [("• Working (3s • esc to interrupt)", DeckActivityState.working), ("› Ask Codex to do anything", .waiting_for_user)] {
            let asked = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: screen, homeDir: home).transcript
            XCTAssertEqual(asked.pending_question?.tool_use_id, "call_q", a.name)
            XCTAssertEqual(asked.activity, activity, a.name)
        }
    }

    /// Cursor holds the loaded chat's `store.db` open; `/clear` closes it and makes the new chat's
    /// folder at once, its store only at the first prompt. Not the cleared chat, the newest store.
    func testACursorTabFollowsClear() throws {
        let home = scratch.appendingPathComponent("home-cursor").path
        let cwd = "/w/cursor"
        let folder = home + "/.cursor/chats/" + Insecure_md5(cwd)
        let pid = try startAgent(named: "cursor-agent")
        let started = try XCTUnwrap(DeckLocalTrackAReader.processStartTime(pid: pid)).timeIntervalSince1970
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Cursor Agent", label: nil,
            program_name: "cursor-agent", cwd: cwd, cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        func chat(_ id: String, createdAt: TimeInterval, store: Bool) throws -> URL {
            let dir = folder + "/" + id
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try "{\"schemaVersion\":1,\"createdAtMs\":\(Int(createdAt * 1000)),\"cwd\":\"\(cwd)\"}"
                .write(toFile: dir + "/meta.json", atomically: true, encoding: .utf8)
            if store { FileManager.default.createFile(atPath: dir + "/store.db", contents: Data()) }
            return URL(fileURLWithPath: dir + "/store.db").resolvingSymlinksInPath()
        }
        func shown() -> DeckLocalTrackAReader.CursorTabChat {
            // Paths compared once symlinks are resolved (/var is /private/var).
            switch DeckLocalTrackAReader.cursorChat(block: block, homeDir: home) {
            case .store(let url): return .store(url.resolvingSymlinksInPath())
            case .notWritten(let chat): return .notWritten(chat: chat.map { URL(fileURLWithPath: $0.resolvingSymlinksInPath().path) })
            case let other: return other
            }
        }

        // An older chat of the folder, from before this agent: a new agent has not started one.
        _ = try chat("older", createdAt: started - 3600, store: true)
        XCTAssertEqual(shown(), .notWritten(chat: nil))
        // The first prompt makes its chat.
        let first = try chat("first", createdAt: started + 1, store: true)
        XCTAssertEqual(shown(), .store(first))
        // `/clear`: the new chat's folder, no store yet. Not the cleared chat.
        let cleared = URL(fileURLWithPath: try chat("cleared", createdAt: started + 2, store: false).deletingLastPathComponent().path)
        XCTAssertEqual(shown(), .notWritten(chat: cleared))
        // The agent gone, its tab shows the folder's latest chat as before.
        agentProcess?.terminate()
        agentProcess?.waitUntilExit()
        XCTAssertNotEqual(shown(), .notWritten(chat: nil))
        XCTAssertNotEqual(shown(), .notWritten(chat: cleared))
    }

    /// A prompt typed into a live Cursor tab's terminal shows in the tab's conversation at once,
    /// before Cursor writes it to the chat (with the first step of its answer), and once only
    /// after (live 2026-12-08: "cursor在terminal里输入prompt，deck里没有显示").
    func testACursorPromptTypedInTheTerminalShowsAtOnce() throws {
        let home = scratch.appendingPathComponent("home-cursor-typed").path
        let cwd = "/w/cursor-typed"
        let pid = try startAgent(named: "cursor-agent")
        let started = try XCTUnwrap(DeckLocalTrackAReader.processStartTime(pid: pid)).timeIntervalSince1970
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Code Not Prose", label: nil,
            program_name: "cursor-agent", cwd: cwd, cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let chat = home + "/.cursor/chats/" + Insecure_md5(cwd) + "/782f645b-d364-4f02-b531-34f099d7ab64"
        try FileManager.default.createDirectory(atPath: chat, withIntermediateDirectories: true)
        try "{\"schemaVersion\":1,\"createdAtMs\":\(Int((started + 1) * 1000)),\"cwd\":\"\(cwd)\"}"
            .write(toFile: chat + "/meta.json", atomically: true, encoding: .utf8)
        func write(_ messages: [[String: Any]]) throws {
            let made = try DeckCursorTranscriptTests.store(messages)
            try? FileManager.default.removeItem(atPath: chat + "/store.db")
            try FileManager.default.moveItem(at: made, to: URL(fileURLWithPath: chat + "/store.db"))
            try? FileManager.default.removeItem(at: made.deletingLastPathComponent())
        }
        let newPrompt = "工作区里的那俩文件直接删除吧 然后在主模型那里加一个备用模型设置"
        let answered: [[String: Any]] = [
            ["role": "user", "content": "<user_info>\nOS Version: darwin 25.5.0\n</user_info>"],
            DeckCursorTranscriptTests.prompt("直接push"),
            ["role": "assistant", "content": [["type": "text", "text": "已提交并推送到 `origin/main`。"]]],
        ]
        try write(answered)
        // Enter: Cursor puts the prompt at the top of the chat's list at once.
        try JSONSerialization.data(withJSONObject: [newPrompt, "直接push"]).write(to: URL(fileURLWithPath: chat + "/prompt_history.json"))
        func users() -> [String] {
            DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home).transcript.turns
                .filter { $0.kind == .user }.map(\.text)
        }
        XCTAssertEqual(users(), ["直接push", newPrompt])

        // Written with the first step of the answer: shown once.
        try write(answered + [DeckCursorTranscriptTests.prompt(newPrompt, at: "3:15 PM"),
                              ["role": "assistant", "content": [["type": "reasoning", "text": "**Starting to Process**\n\nDeleting the files."]]]])
        XCTAssertEqual(users(), ["直接push", newPrompt])
        let last = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home).transcript.turns.last { $0.kind == .user }
        XCTAssertEqual(last?.id.hasPrefix("cursor-u-"), true)

        // The agent gone: nothing is added from the list.
        try JSONSerialization.data(withJSONObject: ["never sent", newPrompt, "直接push"]).write(to: URL(fileURLWithPath: chat + "/prompt_history.json"))
        XCTAssertEqual(users(), ["直接push", newPrompt, "never sent"])
        agentProcess?.terminate()
        agentProcess?.waitUntilExit()
        XCTAssertEqual(users(), ["直接push", newPrompt])
    }

    /// A Cursor tab started as `agent` (the name Cursor's installer also links): the agent is
    /// found by its bundle, so a prompt typed in the terminal shows before Cursor writes it, as for
    /// `cursor-agent` (live 2026-12-08, tab "Claude Agy Review": the prompt never showed). The
    /// worker the agent starts from its bundle is not a second agent.
    func testACursorTabStartedAsAgentShowsItsTypedPrompt() throws {
        let home = scratch.appendingPathComponent("home-cursor-alias").path
        let cwd = "/w/cursor-alias"
        let bundle = scratch.path + "/cursor-agent/versions/2026.12.04-3564be9/index.js"
        // The shell runs `agent`, which Cursor's launcher `exec`s as `agent … index.js --yolo`;
        // perl stands in for Node: it sets argv[0] as `exec -a` does.
        let launch = scratch.appendingPathComponent("launch.pl")
        try #"""
            my ($bundle) = @ARGV;
            my $pid = fork();
            if ($pid == 0) {
              exec {"/usr/bin/perl"} "agent", "-e", 'my $b = $ARGV[2]; if (!fork) { exec {"/usr/bin/perl"} "node", "-e", "sleep 60", "--", $b, "worker-server" } sleep 60', "--", "--disable-sigusr1", "--use-system-ca", $bundle, "--yolo";
            }
            waitpid($pid, 0);
            """#.write(to: launch, atomically: true, encoding: .utf8)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        shell.arguments = [launch.path, bundle]
        try shell.run()
        agentProcess = shell
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Claude Agy Review", label: nil,
            program_name: "cursor-agent", cwd: cwd, cols: 80, rows: 24, pid: shell.processIdentifier,
            foreground_group: shell.processIdentifier, starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        var processes: (all: [Int32], agents: [Int32]) = ([], [])
        for _ in 0..<40 where processes.all.count < 3 {
            Thread.sleep(forTimeInterval: 0.05)
            processes = DeckLocalTrackAReader.cursorProcesses(block: block)
        }
        defer { for pid in processes.all where pid != shell.processIdentifier { kill(pid, SIGTERM) } }
        XCTAssertEqual(processes.all.count, 3, "the shell, the agent and its worker")
        XCTAssertEqual(processes.agents.count, 1)
        let agent = try XCTUnwrap(processes.agents.first)
        XCTAssertEqual(DeckLocalTrackAReader.processArguments(pid: agent).first, "agent")
        let started = try XCTUnwrap(DeckLocalTrackAReader.processStartTime(pid: agent)).timeIntervalSince1970

        let chat = home + "/.cursor/chats/" + Insecure_md5(cwd) + "/3f668ffc-0000-4000-8000-000000000000"
        try FileManager.default.createDirectory(atPath: chat, withIntermediateDirectories: true)
        try "{\"schemaVersion\":1,\"createdAtMs\":\(Int((started + 1) * 1000)),\"cwd\":\"\(cwd)\"}"
            .write(toFile: chat + "/meta.json", atomically: true, encoding: .utf8)
        let made = try DeckCursorTranscriptTests.store([
            ["role": "user", "content": "<user_info>\nOS Version: darwin 25.5.0\n</user_info>"],
            DeckCursorTranscriptTests.prompt("跑一下训练"),
            ["role": "assistant", "content": [["type": "text", "text": "训练完成。"]]],
        ])
        try FileManager.default.moveItem(at: made, to: URL(fileURLWithPath: chat + "/store.db"))
        let newPrompt = "现在感觉计算比较慢 是啥原因？"
        try JSONSerialization.data(withJSONObject: [newPrompt, "跑一下训练"]).write(to: URL(fileURLWithPath: chat + "/prompt_history.json"))

        let users = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home).transcript.turns
            .filter { $0.kind == .user }.map(\.text)
        XCTAssertEqual(users, ["跑一下训练", newPrompt])
    }

    /// agy holds its session's presence lock open; right after `/clear` (or before the first
    /// prompt) that session has no log yet: an empty conversation, not the screen's banner.
    func testAnAgyTabWithASessionNotLoggedYetIsEmpty() throws {
        // The path as the kernel reports open files: symlinks resolved.
        let real = realpath(scratch.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? scratch.path
        let data = real + "/home-agy/.gemini/antigravity-cli"
        let id = "6c647b9b-aab8-4d23-9194-02f1e45b4d98"
        try FileManager.default.createDirectory(atPath: data + "/presence", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: data + "/presence/\(id).lock", contents: Data())
        // `tail -f` keeps the lock open, as agy does.
        let pid = try startAgent(named: "agy", tool: "/usr/bin/tail", arguments: ["-f", data + "/presence/\(id).lock"])
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Antigravity", label: nil,
            program_name: "agy", cwd: "/w", cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let banner = "  ▄▀▀▄        Antigravity CLI 1.5.25\n ▀▀▀▀▀▀       someone (Starter Quota)\n>\n"
        var hint: DeckAgentSessionHint?
        for _ in 0..<20 where hint == nil {
            hint = DeckLocalTrackAReader.locateAgentSessionHint(block: block)
            if hint == nil { Thread.sleep(forTimeInterval: 0.1) }
        }
        XCTAssertEqual(hint?.sessionID, id)
        var transcript = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: banner).transcript
        XCTAssertEqual(transcript.source, "track_a_antigravity")
        XCTAssertTrue(transcript.turns.isEmpty, "\(transcript.turns.map(\.text))")

        // The first prompt: the session's log.
        let logs = data + "/brain/\(id)/.system_generated/logs"
        try FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logs + "/transcript.jsonl", contents: Data())
        transcript = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: banner).transcript
        XCTAssertEqual(transcript.source_path, logs + "/transcript.jsonl")
        // agy writes the full log a moment after the compact one: the conversation is read from
        // it from then on (the compact one cuts long strings), and the transcript names it.
        try (#"{"type":"USER_INPUT","content":"<USER_REQUEST>hello</USER_REQUEST>"}"# + "\n")
            .write(toFile: logs + "/transcript_full.jsonl", atomically: true, encoding: .utf8)
        transcript = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: banner).transcript
        XCTAssertEqual(transcript.source_path, logs + "/transcript_full.jsonl")
        XCTAssertEqual(transcript.turns.map(\.text), ["hello"])
    }

    /// agy just started holds no session at all yet: empty too.
    func testAnAgyJustStartedIsEmpty() throws {
        let pid = try startAgent(named: "agy")
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "Antigravity", label: nil,
            program_name: "agy", cwd: "/w", cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let transcript = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "  ▄▀▀▄        Antigravity CLI 1.5.25\n>\n").transcript
        XCTAssertEqual(transcript.source, "track_a_antigravity")
        XCTAssertTrue(transcript.turns.isEmpty)
    }

    func testACodexTabFollowsClearAndResume() throws {
        try runClearAndResume(Agent(name: "codex", agent: "codex", client: "codex-tui", connection: "0", threadInSpan: false))
    }

    func testATRAETabFollowsClearAndResume() throws {
        try runClearAndResume(Agent(name: "traex", agent: "traex", client: "traex-tui", connection: "18446744073709551615", threadInSpan: true))
    }
}

/// A Deck thread's linked tab (its terminal UI on Deck's app-server): `/clear` or `/resume`
/// typed there moves the tab to another thread, and its row follows, as a terminal tab does.
@MainActor
final class DeckLinkedTabFollowTests: XCTestCase {
    func testTheRowFollowsItsTabToTheThreadItShowsNow() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let oldKey = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "codex-demo-1")
        let link = DeckTerminalLink(socketPath: "demo", appPID: 0, sessionID: "s", windowID: "w-linked", blockID: "b-linked")
        store.linkedTerminalByAppServerKey[oldKey] = link
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        store.centerMode = .terminal
        store.bottomTerminalVisible = true
        XCTAssertFalse(store.activeTranscript?.turns.isEmpty ?? true)

        // `/clear` in the tab: a new thread with nothing in it yet.
        store.followLinkedTerminal(from: oldKey, to: DeckLinkedTerminalThread(threadID: "cleared-1", written: false))
        let newKey = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "cleared-1")
        XCTAssertEqual(store.selectedAppServerThreadKey, newKey)
        XCTAssertEqual(store.linkedTerminalByAppServerKey[newKey], link)
        XCTAssertNil(store.linkedTerminalByAppServerKey[oldKey])
        XCTAssertEqual(store.activeTranscript?.turns.count, 0, "the new conversation, empty, not the cleared one")
        XCTAssertTrue(store.appServerThreadsAwaitingFirstTurn.contains(newKey))
        XCTAssertTrue(store.linkedAppServerThreadsForDeckSession.contains { $0.id == newKey })
        XCTAssertFalse(store.linkedAppServerThreadsForDeckSession.contains { $0.id == oldKey }, "the cleared thread is no longer the tab's row")
        XCTAssertEqual(store.centerMode, .terminal)
        XCTAssertTrue(store.bottomTerminalVisible)

        // A thread another linked tab shows stays with that tab.
        let otherKey = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "codex-demo-2")
        let otherLink = DeckTerminalLink(socketPath: "demo", appPID: 0, sessionID: "s", windowID: "w-2", blockID: "b-2")
        store.linkedTerminalByAppServerKey[otherKey] = otherLink
        store.followLinkedTerminal(from: newKey, to: DeckLinkedTerminalThread(threadID: "codex-demo-2", written: true))
        XCTAssertEqual(store.linkedTerminalByAppServerKey[newKey], link)
        XCTAssertEqual(store.linkedTerminalByAppServerKey[otherKey], otherLink)

        // `/resume` of a written thread.
        store.followLinkedTerminal(from: newKey, to: DeckLinkedTerminalThread(threadID: "codex-demo-1", written: true))
        XCTAssertEqual(store.selectedAppServerThreadKey, oldKey)
        XCTAssertEqual(store.linkedTerminalByAppServerKey[oldKey], link)
        XCTAssertFalse(store.activeTranscript?.turns.isEmpty ?? true)
    }
}

import CryptoKit

/// The folder Cursor keeps a working directory's chats in.
private func Insecure_md5(_ text: String) -> String {
    Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}
