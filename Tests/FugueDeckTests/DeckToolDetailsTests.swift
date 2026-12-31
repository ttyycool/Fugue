import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Edits read from an agent's log come out as diffs, and other tools say what they acted on.
final class DeckToolDetailsTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testAReplacementBecomesALineDiffWithItsUnchangedLinesAsContext() {
        let hunk = DeckToolFileChange.replacementHunk(
            old: "let a = 1\nlet b = 2\nlet c = 3\n",
            new: "let a = 1\nlet b = 20\nlet bb = 21\nlet c = 3\n"
        )
        XCTAssertEqual(hunk.lines, [" let a = 1", "-let b = 2", "+let b = 20", "+let bb = 21", " let c = 3"])
        XCTAssertNil(hunk.oldStart, "an edit still running has no place in the file yet")
        XCTAssertEqual(
            DeckToolFileChange.lineDiff(["x", "a", "y", "b"], ["x", "A", "y", "B"]),
            [" x", "-a", "+A", " y", "-b", "+B"],
            "removals come before additions in each changed stretch, as git prints them"
        )
    }

    func testAUnifiedDiffKeepsItsLineNumbersAndCounts() {
        let change = DeckToolFileChange.unifiedDiff(path: "src/a.swift", text: """
        --- a/src/a.swift
        +++ b/src/a.swift
        @@ -13,3 +13,4 @@ func f() {
           let x = 1
        -  old()
        +  new()
        +  more()
        \\ No newline at end of file
        @@ -40,2 +41,2 @@
         a
        -b
        +c
        """)
        XCTAssertEqual(change.hunks.count, 2)
        XCTAssertEqual(change.hunks[0].oldStart, 13)
        XCTAssertEqual(change.hunks[1].newStart, 41)
        XCTAssertEqual(change.additions, 3)
        XCTAssertEqual(change.deletions, 2)

        let lines = DeckToolDiffView.lines(for: change)
        XCTAssertEqual(lines.first?.old, 13)
        XCTAssertEqual(lines.first(where: { $0.kind == .addition })?.new, 14)
        XCTAssertEqual(lines.filter { $0.kind == .separator }.count, 1, "a separator between the hunks")
    }

    func testALongCommandFoldsToItsFirstLines() {
        func script(_ count: Int) -> String { (1...count).map { "line \($0)" }.joined(separator: "\n") }
        XCTAssertNil(DeckCommandFold("swift build"))
        XCTAssertNil(DeckCommandFold(script(8)), "too few to fold")
        XCTAssertEqual(DeckCommandFold(script(9))?.preview, script(6))
        XCTAssertEqual(DeckCommandFold(script(9))?.hiddenLines, 3)
        // Blank lines count: they take room too.
        XCTAssertEqual(DeckCommandFold("a\n\nb\n\nc\n\nd\n\ne\n")?.hiddenLines, 4)
        // One long line is cut within it.
        let long = String(repeating: "x", count: 701)
        XCTAssertNil(DeckCommandFold(String(long.dropLast())))
        XCTAssertEqual(DeckCommandFold(long)?.preview, String(repeating: "x", count: 400) + "…")
        XCTAssertEqual(DeckCommandFold(long)?.hiddenLines, 0)
        // Long first lines: the cut ones and those after them are the rest.
        let wide = Array(repeating: String(repeating: "y", count: 199), count: 20).joined(separator: "\n")
        XCTAssertEqual(DeckCommandFold(wide)?.hiddenLines, 17)
    }

    func testCodexChangesInBothTheLogAndTheAppServerForm() {
        let fromLog = DeckToolFileChange.codexChanges([
            "/w/new.mjs": ["type": "add", "content": "one\ntwo\n"],
            "/w/old.mjs": ["type": "update", "unified_diff": "@@ -13,1 +13,1 @@\n-a\n+b\n", "move_path": NSNull()],
        ])
        XCTAssertEqual(fromLog.map(\.path), ["/w/new.mjs", "/w/old.mjs"])
        XCTAssertEqual(fromLog[0].status, .added)
        XCTAssertEqual(fromLog[0].additions, 2)
        XCTAssertEqual(fromLog[1].hunks.first?.oldStart, 13)

        let fromAppServer = DeckToolFileChange.codexChanges([
            ["path": "a.txt", "kind": ["type": "delete"], "diff": "gone\n"],
            ["path": "b.txt", "kind": ["type": "update", "move_path": "c.txt"], "diff": "@@ -1 +1 @@\n-x\n+y\n"],
        ])
        XCTAssertEqual(fromAppServer.map(\.status), [.deleted, .modified])
        XCTAssertEqual(fromAppServer[1].path, "c.txt", "a moved file is shown at its new path")
    }

    func testAHugeChangeIsCutButCountedWhole() {
        let content = (1...1000).map { "line \($0)" }.joined(separator: "\n")
        let change = DeckToolFileChange.added(path: "gen.txt", content: content)
        XCTAssertEqual(change.additions, 1000)
        XCTAssertEqual(change.hunks.reduce(0) { $0 + $1.lines.count }, DeckToolFileChange.maxLines)
        XCTAssertEqual(change.omittedLines, 1000 - DeckToolFileChange.maxLines)
    }

    /// A Claude Code log: the edit shows from its input while it runs, then with the line numbers
    /// of the result; a failed command is marked; reads and searches say how much they covered.
    func testClaudeToolsFromALog() throws {
        func line(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let cwd = "/repo"
        let assistantCalls: [String: Any] = [
            "type": "assistant", "cwd": cwd,
            "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "e1", "name": "Edit", "input": [
                    "file_path": "/repo/src/a.swift", "old_string": "let x = 1\nold()", "new_string": "let x = 1\nnew()",
                ]],
                ["type": "tool_use", "id": "b1", "name": "Bash", "input": ["command": "swift build", "description": "Build the app"]],
                ["type": "tool_use", "id": "r1", "name": "Read", "input": ["file_path": "/repo/README.md"]],
                ["type": "tool_use", "id": "g1", "name": "Grep", "input": ["pattern": "TODO", "path": "/repo/src"]],
                ["type": "tool_use", "id": "t1", "name": "TodoWrite", "input": ["todos": [
                    ["content": "Write tests", "status": "completed", "activeForm": "Writing tests"],
                    ["content": "Ship it", "status": "in_progress", "activeForm": "Shipping"],
                ]]],
            ]],
        ]
        var lines = [
            try line(["type": "user", "cwd": cwd, "message": ["role": "user", "content": "fix it"]]),
            try line(assistantCalls),
        ]
        let path = scratch.appendingPathComponent("s.jsonl")

        // While the edit is still running.
        try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
        var tools = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path)).last?.resolvedSteps.compactMap(\.tool) ?? []
        XCTAssertEqual(tools.first?.detail, "src/a.swift", "paths are shown relative to the project")
        XCTAssertEqual(tools.first?.fileChanges?.first?.hunks.first?.lines, [" let x = 1", "-old()", "+new()"])

        lines += [
            try line(["type": "user", "cwd": cwd, "toolUseResult": [
                "filePath": "/repo/src/a.swift",
                "structuredPatch": [["oldStart": 41, "oldLines": 2, "newStart": 41, "newLines": 2, "lines": [" let x = 1", "-old()", "+new()"]]],
            ], "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "e1", "content": "The file has been updated."]]]]),
            try line(["type": "user", "cwd": cwd, "toolUseResult": ["stdout": "", "stderr": "error: no such module"],
                      "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "b1", "is_error": true, "content": "error: no such module"]]]]),
            try line(["type": "user", "cwd": cwd, "toolUseResult": ["type": "text", "file": ["filePath": "/repo/README.md", "content": "", "numLines": 80, "startLine": 1, "totalLines": 80]],
                      "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "r1", "content": "1→# Readme"]]]]),
            try line(["type": "user", "cwd": cwd, "toolUseResult": ["mode": "files_with_matches", "numFiles": 7, "filenames": []],
                      "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "g1", "content": "Found 7 files"]]]]),
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
        tools = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path)).last?.resolvedSteps.compactMap(\.tool) ?? []
        XCTAssertEqual(tools.map(\.name), ["Edit", "Bash", "Read", "Grep", "TodoWrite"])

        let edit = tools[0]
        XCTAssertEqual(edit.fileChanges?.first?.hunks.first?.oldStart, 41, "the result brings the line numbers")
        XCTAssertEqual(edit.fileChanges?.first?.path, "src/a.swift")
        XCTAssertEqual(edit.fileChanges?.first?.additions, 1)

        XCTAssertEqual(tools[1].isError, true)
        XCTAssertEqual(tools[1].hint, "Build the app")
        XCTAssertEqual(tools[1].output, "error: no such module")
        XCTAssertEqual(tools[2].resultSummary, "80 行")
        XCTAssertTrue(tools[2].detailIsFilePath)
        XCTAssertEqual(tools[3].resultSummary, "7 个文件")
        XCTAssertEqual(tools[4].todos?.map(\.status), ["completed", "in_progress"])
        XCTAssertEqual(tools[4].resultSummary, "1/2")
        XCTAssertEqual(tools[4].detail, "Ship it")
    }

    /// Claude Code moved the tab's conversation into a background job (`"parkedJobId"`): the
    /// terminal shows the job, whose own process writes another log. Deck reads that log, not the
    /// one the terminal's process registered at start, which stops where the move happened.
    func testAClaudeTabFollowsItsConversationIntoABackgroundJob() throws {
        let home = scratch.appendingPathComponent("home-job")
        let cwd = "/Users/demo/proj"
        let projects = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let old = "f6daf028-7ed6-40f1-a39b-e848dde54539", moved = "9f8f7ae7-34c8-401a-b3fe-6100bd866bf2"
        try #"{"type":"user","message":{"role":"user","content":"FIRST"}}"#
            .write(to: projects.appendingPathComponent("\(old).jsonl"), atomically: true, encoding: .utf8)
        try [#"{"type":"user","message":{"role":"user","content":"FIRST"}}"#,
             #"{"type":"user","message":{"role":"user","content":"TYPED LATER"}}"#].joined(separator: "\n")
            .write(to: projects.appendingPathComponent("\(moved).jsonl"), atomically: true, encoding: .utf8)
        try #"{"pid":33892,"sessionId":"\#(old)","cwd":"\#(cwd)","kind":"interactive","parkedJobId":"9f8f7ae7"}"#
            .write(to: sessions.appendingPathComponent("33892.json"), atomically: true, encoding: .utf8)
        let jobRegistration = sessions.appendingPathComponent("83671.json")
        try #"{"pid":83671,"sessionId":"\#(moved)","cwd":"\#(cwd)","kind":"bg","jobId":"9f8f7ae7"}"#
            .write(to: jobRegistration, atomically: true, encoding: .utf8)
        // Another job of the same project, a spare: not this tab's.
        try #"{"pid":83951,"sessionId":"2feb3ed1-cf1f-4a6b-80d4-605ecd305b97","cwd":"\#(cwd)","kind":"bg","jobId":"2feb3ed1","spare":true}"#
            .write(to: sessions.appendingPathComponent("83951.json"), atomically: true, encoding: .utf8)

        let found = try XCTUnwrap(DeckLocalTrackAReader.claudeRegisteredSession(pids: [33892], homeDir: home.path))
        XCTAssertEqual(found.url.lastPathComponent, "\(moved).jsonl")
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: found.url))
        XCTAssertEqual(turns.map(\.text), ["FIRST", "TYPED LATER"])

        // The job's registration gone: its log is still the one named after the job.
        try FileManager.default.removeItem(at: jobRegistration)
        XCTAssertEqual(DeckLocalTrackAReader.claudeRegisteredSession(pids: [33892], homeDir: home.path)?.url.lastPathComponent, "\(moved).jsonl")

        // No job: the registered session, as before.
        try #"{"pid":33892,"sessionId":"\#(old)","cwd":"\#(cwd)","kind":"interactive"}"#
            .write(to: sessions.appendingPathComponent("33892.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(DeckLocalTrackAReader.claudeRegisteredSession(pids: [33892], homeDir: home.path)?.url.lastPathComponent, "\(old).jsonl")
    }

    /// A Claude Code tab through `/clear`: before it the old conversation, right after it an empty
    /// one (its log not written yet, then holding only the command), then the new conversation.
    /// Never the terminal screen, and never the cleared session's log.
    func testAClaudeTabAfterClearShowsTheNewEmptyConversation() throws {
        let home = scratch.appendingPathComponent("home")
        let cwd = "/Users/demo/proj"
        let projects = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        func register(_ sessionID: String) throws {
            try "{\"pid\":\(pid),\"sessionId\":\"\(sessionID)\",\"cwd\":\"\(cwd)\",\"kind\":\"interactive\"}"
                .write(to: sessions.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        }
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: cwd, cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let screen = """
         ▐▛███▜▌   Claude Code v2.1.333
          ⎿  SessionStart:clear says: hook notice
        > /clear
        ✔ Update installed · /restart to apply
        """
        func read() -> DeckStructuredTranscript {
            // Its Claude Code keeps its files in `<home>/.claude` (no CLAUDE_CONFIG_DIR of its own).
            DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: screen, homeDir: home.path,
                                                    processEnvironment: { _ in [:] }).transcript
        }

        try register("old")
        try """
        {"type":"user","message":{"role":"user","content":"old question"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"old answer"}]}}
        """.write(to: projects.appendingPathComponent("old.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(read().turns.map(\.text), ["old question", "old answer"])

        // `/clear`: Claude Code registers a new session before it writes the new log.
        try register("new")
        var transcript = read()
        XCTAssertEqual(transcript.source, "track_a_claude")
        XCTAssertTrue(transcript.turns.isEmpty, "not the cleared session's log: \(transcript.turns.map(\.text))")

        // The new log holds only bookkeeping and the command itself.
        try """
        {"type":"mode","mode":"default"}
        {"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>Caveat</local-command-caveat>"}}
        {"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>\\n<command-message>clear</command-message>"}}
        {"type":"system","subtype":"local_command","content":""}
        """.write(to: projects.appendingPathComponent("new.jsonl"), atomically: true, encoding: .utf8)
        transcript = read()
        XCTAssertEqual(transcript.source, "track_a_claude", "the agent's log, not the terminal screen")
        XCTAssertTrue(transcript.turns.isEmpty)

        try (String(contentsOf: projects.appendingPathComponent("new.jsonl"), encoding: .utf8)
            + "\n{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"new question\"}}\n")
            .write(to: projects.appendingPathComponent("new.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(read().turns.map(\.text), ["new question"])
    }

    /// A Claude Code started with its own config folder (`CLAUDE_CONFIG_DIR=… claude`, a wrapper):
    /// Deck reads the session it registered there, found by its own environment. Another session's
    /// newer log in `~/.claude/projects/<cwd>` is never shown for it, also not before it registers;
    /// only a Claude Code that keeps no registry is shown its own folder's newest log.
    func testAClaudeTabWithItsOwnConfigDirShowsItsOwnConversation() throws {
        let home = scratch.appendingPathComponent("home-own")
        let custom = scratch.appendingPathComponent("claude work")
        let cwd = "/Users/demo/proj"
        let encoded = DeckLocalTrackAReader.encodeClaudeProjectDir(cwd)
        let ownProject = custom.appendingPathComponent("projects/\(encoded)")
        let ownSessions = custom.appendingPathComponent("sessions")
        let defaultProject = home.appendingPathComponent(".claude/projects/\(encoded)")
        for dir in [ownProject, ownSessions, defaultProject, home.appendingPathComponent(".claude/sessions")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let ownLog = ownProject.appendingPathComponent("own-session.jsonl")
        try #"{"type":"user","message":{"role":"user","content":"own question"}}"#
            .write(to: ownLog, atomically: true, encoding: .utf8)
        try "{\"pid\":\(pid),\"sessionId\":\"own-session\",\"cwd\":\"\(cwd)\"}"
            .write(to: ownSessions.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.03)
        try #"{"type":"user","message":{"role":"user","content":"someone else's question"}}"#
            .write(to: defaultProject.appendingPathComponent("other-session.jsonl"), atomically: true, encoding: .utf8)
        let block = DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: cwd, cols: 80, rows: 24, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let customPath = custom.path
        let ownEnvironment: (Int32) -> [String: String]? = { $0 == pid ? ["CLAUDE_CONFIG_DIR": customPath] : nil }
        func read() -> DeckStructuredTranscript {
            DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home.path,
                                                    processEnvironment: ownEnvironment).transcript
        }

        XCTAssertEqual(read().turns.map(\.text), ["own question"])
        XCTAssertEqual(
            DeckLocalTrackAReader.claudeRegisteredSession(pids: [pid], homeDir: home.path, processEnvironment: ownEnvironment)?.url.path,
            ownLog.path
        )

        // Not registered (yet) in its own folder, which keeps a registry: not the other session's log.
        try FileManager.default.removeItem(at: ownSessions.appendingPathComponent("\(pid).json"))
        XCTAssertFalse(read().turns.map(\.text).contains("someone else's question"))
        XCTAssertNil(DeckLocalTrackAReader.claudeConfigDirectoryWithoutRegistry(pids: [pid], homeDir: home.path,
                                                                               processEnvironment: ownEnvironment))

        // A Claude Code that keeps no registry: its own folder's newest log, never `~/.claude`'s.
        try FileManager.default.removeItem(at: ownSessions)
        XCTAssertEqual(read().turns.map(\.text), ["own question"])
        // Processes that disagree on their folder: nothing.
        XCTAssertNil(DeckLocalTrackAReader.claudeConfigDirectoryWithoutRegistry(
            pids: [pid, 1], homeDir: home.path,
            processEnvironment: { $0 == pid ? ["CLAUDE_CONFIG_DIR": customPath] : [:] }
        ))
    }

    func testAProcessEnvironmentIsReadAfterItsArguments() throws {
        func buffer(argc: Int32, _ strings: String) -> [UInt8] {
            withUnsafeBytes(of: argc) { Array($0) } + Array(strings.utf8)
        }
        XCTAssertEqual(
            DeckLocalTrackAReader.parseProcessEnvironment(procargs2: buffer(argc: 1, "/opt/claude\0\0claude\0A=1\0CLAUDE_CONFIG_DIR=/w\0CLAUDE_CONFIG_DIR=/x\0\0\0ptr_munge=\0")),
            ["A": "1", "CLAUDE_CONFIG_DIR": "/w"]
        )
        XCTAssertNil(DeckLocalTrackAReader.parseProcessEnvironment(procargs2: buffer(argc: 1, "/bin/zsh\0\0-zsh\0")),
                     "Apple's platform binaries: withheld, not empty")

        // A live process (Xcode's Python; macOS withholds the environment of Apple's own `/bin/sleep`).
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("needs /usr/bin/python3") }
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import time; print('ready', flush=True); time.sleep(30)"]
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_CONFIG_DIR"] = "/tmp/claude work"
        child.environment = environment
        child.standardOutput = pipe
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        _ = try pipe.fileHandleForReading.read(upToCount: 6)
        XCTAssertEqual(DeckLocalTrackAReader.processEnvironment(pid: child.processIdentifier)?["CLAUDE_CONFIG_DIR"], "/tmp/claude work")
    }

    /// After a rewind (Esc Esc in Claude Code) Claude Code logs the next prompt as a new branch
    /// from an earlier record and keeps the old one: only the branch leading to the newest record
    /// is the conversation. Tool results that share a parent are not a branch.
    func testClaudeConversationFollowsTheBranchARewindStarted() throws {
        let path = scratch.appendingPathComponent("rewind.jsonl")
        func user(_ id: String, _ parent: String?, _ text: String) -> [String: Any] {
            ["type": "user", "uuid": id, "parentUuid": parent as Any, "message": ["role": "user", "content": text]]
        }
        func assistant(_ id: String, _ parent: String, _ content: [[String: Any]]) -> [String: Any] {
            ["type": "assistant", "uuid": id, "parentUuid": parent, "message": ["role": "assistant", "content": content]]
        }
        func result(_ id: String, _ parent: String, _ toolID: String) -> [String: Any] {
            ["type": "user", "uuid": id, "parentUuid": parent, "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": toolID, "content": "ok \(toolID)"]
            ]]]
        }
        let records: [[String: Any]] = [
            user("u1", nil, "ONE"),
            assistant("a1", "u1", [
                ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "ls"]],
                ["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "pwd"]],
            ]),
            // Parallel tool results with the same parent: both stay.
            result("r1", "a1", "t1"),
            result("r2", "a1", "t2"),
            assistant("a1b", "r2", [["type": "text", "text": "answer one"]]),
            user("u2", "a1b", "TWO"),
            assistant("a2", "u2", [["type": "text", "text": "answer two"]]),
            // Rewound to before TWO: THREE starts a new branch from the same record.
            user("u3", "a1b", "THREE"),
            assistant("a3", "u3", [["type": "text", "text": "answer three"]]),
        ]
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.filter { $0.kind == .user }.map(\.text), ["ONE", "THREE"])
        XCTAssertFalse(turns.contains { $0.text.contains("answer two") })
        let outputs = turns.flatMap { $0.resolvedSteps.compactMap(\.tool?.output) }
        XCTAssertEqual(outputs, ["ok t1", "ok t2"], "parallel tool results are not a rewind")
    }

    /// Slash commands show as commands with what they printed, in either tag order, and their
    /// expanded prompt (logged as a meta message) stays hidden. A command with arguments that
    /// expands into a prompt (a skill: "/demo:photostudioai 找一下…") is the user's message.
    /// `/model` and `/effort` are settings Deck's picker sends: neither they nor what they print show.
    func testClaudeSlashCommandsShowWithTheirResult() throws {
        let path = scratch.appendingPathComponent("cmd.jsonl")
        let records: [[String: Any]] = [
            ["type": "user", "message": ["role": "user", "content": "<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>opus</command-args>"]],
            ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Set model to `Opus 4.6`</local-command-stdout>"]],
            ["type": "user", "message": ["role": "user", "content": "<command-name>/init</command-name><command-args></command-args>"]],
            ["type": "user", "message": ["role": "user", "content": "<command-name>/effort</command-name>\n            <command-message>effort</command-message>\n            <command-args>max</command-args>"]],
            ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Set effort level to max (this session only): Maximum capability</local-command-stdout>"]],
            ["type": "user", "message": ["role": "user", "content": "<command-message>review is running…</command-message>\n<command-name>/review</command-name>\n<command-args>PR 12</command-args>"]],
            ["type": "user", "isMeta": true, "message": ["role": "user", "content": "Review the pull request PR 12 carefully…"]],
            ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "Reviewing PR 12."]]]],
            ["type": "user", "message": ["role": "user", "content": "<command-name>/compact</command-name><command-args></command-args>"]],
            ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>\u{1b}[2mCompacted (ctrl+o to see full summary)\u{1b}[22m\n\n</local-command-stdout>"]],
            ["type": "user", "message": ["role": "user", "content": "<command-message>demo:photostudioai</command-message>\n<command-name>/demo:photostudioai</command-name>\n<command-args>我用agy做过一个春节主题的网页 你能通过历史记录帮我找到么</command-args>"]],
            ["type": "user", "isMeta": true, "message": ["role": "user", "content": [["type": "text", "text": "Base directory for this skill: /tmp/demo\n\n# PhotoStudio AI"]]]],
            ["type": "attachment", "attachment": ["type": "skill_listing"]],
            ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "找到了。"]]]],
            ["type": "user", "message": ["role": "user", "content": "<command-name>/add-dir</command-name><command-args>../other</command-args>"]],
            ["type": "user", "isMeta": true, "message": ["role": "user", "content": "<local-command-caveat>Caveat: the messages below were generated by the user while running local commands.</local-command-caveat>"]],
        ]
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.command, .user, .assistant, .command, .user, .assistant, .command])
        XCTAssertEqual(turns.map(\.text), [
            "/init", "/review PR 12", "Reviewing PR 12.", "/compact",
            "/demo:photostudioai 我用agy做过一个春节主题的网页 你能通过历史记录帮我找到么", "找到了。",
            "/add-dir ../other",
        ])
        XCTAssertNil(turns[0].output, "a hidden /effort's result is not given to the command before it")
        XCTAssertEqual(turns[3].output, "Compacted (ctrl+o to see full summary)", "colours stripped")
        XCTAssertNil(turns[6].output, "the next command's caveat does not make it a prompt")
    }

    /// Screenshots in tool results (a megabyte of base64 each) do not push the conversation out
    /// of the part of the log that is read: the first prompt still shows after 6 MB of them.
    func testScreenshotsDoNotCrowdOutTheHistory() throws {
        let path = scratch.appendingPathComponent("shots.jsonl")
        let shot = String(repeating: "iVBORw0KGgo", count: 100_000)
        var records: [[String: Any]] = [
            ["type": "user", "message": ["role": "user", "content": "FIRST PROMPT"]],
        ]
        for n in 0..<6 {
            records.append(["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "t\(n)", "name": "Bash", "input": ["command": "shot \(n)"]],
            ]]])
            records.append(["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t\(n)", "content": [
                    ["type": "text", "text": "ok \(n)"],
                    ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": shot]],
                ]],
            ]]])
        }
        records.append(["type": "user", "message": ["role": "user", "content": "LAST PROMPT"]])
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? Int ?? 0, 6_000_000)

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.filter { $0.kind == .user }.map(\.text), ["FIRST PROMPT", "LAST PROMPT"])
        let outputs = turns.flatMap { $0.resolvedSteps.compactMap(\.tool?.output) }
        XCTAssertEqual(outputs, (0..<6).map { "ok \($0)\n[图片]" }, "the tool results stay, an image as its marker")
    }

    func testInlineImagesAreCutAndTheLineStaysJSON() throws {
        let long = String(repeating: "A", count: 9000)
        let line = Data(#"{"a":{"data":"\#(long)","media_type":"image/png"},"u":"data:image/png;base64,\#(long)","short":{"data":"abc"}}"#.utf8)
        let slim = DeckLocalTrackAReader.withoutInlineImages(line)
        XCTAssertLessThan(slim.count, 200)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: slim) as? [String: Any])
        XCTAssertEqual((obj["a"] as? [String: Any])?["data"] as? String, "")
        XCTAssertEqual((obj["a"] as? [String: Any])?["media_type"] as? String, "image/png")
        XCTAssertEqual(obj["u"] as? String, "data:image/png;base64,")
        XCTAssertEqual((obj["short"] as? [String: Any])?["data"] as? String, "abc", "short strings stay")
    }

    /// Background work: a subagent's launch is shown as running, its finish fills in the same row
    /// (never a raw `<task-notification>` message); a background command takes its exit code.
    /// An interrupt is a marker, and tools without a usual detail still say what ran.
    func testClaudeBackgroundWorkAndMarkers() throws {
        let path = scratch.appendingPathComponent("bg.jsonl")
        let notification = """
        <task-notification>
        <task-id>a1</task-id>
        <tool-use-id>t-agent</tool-use-id>
        <status>completed</status>
        <summary>Agent "Audit logs" finished</summary>
        <result># Report
        all good</result>
        <usage><subagent_tokens>211655</subagent_tokens><tool_uses>73</tool_uses><duration_ms>610972</duration_ms></usage>
        </task-notification>
        """
        let bashDone = "<task-notification><tool-use-id>t-bash</tool-use-id><status>completed</status><summary>Background command \"Build\" completed (exit code 1)</summary></task-notification>"
        let records: [[String: Any]] = [
            ["type": "user", "message": ["role": "user", "content": "audit the logs"]],
            ["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "t-agent", "name": "Agent", "input": ["description": "Audit logs", "prompt": "Read-only…", "subagent_type": "general-purpose", "run_in_background": true]],
                ["type": "tool_use", "id": "t-bash", "name": "Bash", "input": ["command": "make", "run_in_background": true]],
                ["type": "tool_use", "id": "t-repl", "name": "REPL", "input": ["code": "await sh('ls')"]],
            ]]],
            ["type": "user", "toolUseResult": ["status": "async_launched", "isAsync": true, "agentId": "a1"], "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t-agent", "content": [["type": "text", "text": "Async agent launched successfully. agentId: a1"]]]]]],
            ["type": "user", "toolUseResult": ["backgroundTaskId": "b1"], "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t-bash", "content": "Command running in background with ID: b1"]]]],
            ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user for tool use]"]]]],
            ["type": "system", "subtype": "compact_boundary", "compactMetadata": ["trigger": "auto", "preTokens": 241795]],
            ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "task-notification", "prompt": bashDone]],
            ["type": "user", "origin": ["kind": "task-notification"], "message": ["role": "user", "content": notification]],
        ]
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .notice])
        XCTAssertEqual(turns[2].text, "已中断")
        XCTAssertFalse(turns.contains { $0.text.contains("task-notification") })

        let tools = turns[1].steps.compactMap(\.tool)
        let agent = try XCTUnwrap(tools.first { $0.name == "Agent" })
        XCTAssertEqual(agent.detail, "Audit logs")
        XCTAssertEqual(agent.resultSummary, "73 次工具 · 212k tok")
        XCTAssertEqual(agent.durationMs, 610972)
        XCTAssertEqual(agent.output, "# Report\nall good")
        let bash = try XCTUnwrap(tools.first { $0.name == "Bash" })
        XCTAssertEqual(bash.exitCode, 1)
        XCTAssertEqual(bash.isError, true)
        XCTAssertNil(bash.output, "the launch text is bookkeeping")
        XCTAssertEqual(tools.first { $0.name == "REPL" }?.detail, "await sh('ls')")

        // The subagent's own log, every record of it on the side chain, reads as its steps.
        let subLog = scratch.appendingPathComponent("bg/subagents/agent-a1.jsonl")
        XCTAssertEqual(agent.subagentLog, subLog.path)
        XCTAssertNil(bash.subagentLog)
        try FileManager.default.createDirectory(at: subLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try [
            #"{"isSidechain":true,"agentId":"a1","type":"user","message":{"role":"user","content":"Read-only…"}}"#,
            #"{"isSidechain":true,"agentId":"a1","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Checking the logs."},{"type":"tool_use","id":"s1","name":"Bash","input":{"command":"ls logs"}}]}}"#,
            #"{"isSidechain":true,"agentId":"a1","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"s1","content":"a.log"}]}}"#,
            #"{"isSidechain":true,"agentId":"a1","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Report: one log."}]}}"#,
        ].joined(separator: "\n").write(to: subLog, atomically: true, encoding: .utf8)
        let sub = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: subLog))
        XCTAssertEqual(sub.map(\.kind), [.user, .assistant])
        XCTAssertEqual(sub[1].steps.map(\.kind), [.commentary, .tool, .text])
        XCTAssertEqual(sub[1].steps[1].tool?.output, "a.log")
        XCTAssertNil(DeckLocalTrackAReader.parseClaudeTranscript(at: subLog), "the main conversation leaves the side chain out")
    }

    /// Antigravity logs each result as the record after the calls, in order, with no id: the
    /// output, exit code and error land on their call; a background task's end, sent later as a
    /// system message, completes it; edits show their diff; reminders and retried errors do not show.
    func testAntigravityResultsLandOnTheirCalls() throws {
        let dir = scratch.appendingPathComponent("agy/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("transcript.jsonl")
        let records: [[String: Any]] = [
            ["type": "USER_INPUT", "content": "<USER_REQUEST>fix the import</USER_REQUEST>"],
            ["type": "ERROR_MESSAGE", "error": "API error (attempt 1): HTTP 503"],
            ["type": "PLANNER_RESPONSE", "tool_calls": [
                ["name": "edit_file", "args": ["Path": "\"/repo/a.ts\"", "Target": "\"import { a }\"", "Replacement": "\"import { a, b }\""]],
                ["name": "run_command", "args": ["CommandLine": "\"pnpm test\""]],
                ["name": "run_command", "args": ["CommandLine": "\"pnpm build\""]],
                ["name": "update_steps", "args": ["steps": "[{\"status\":\"done\",\"title\":\"Read\"},{\"status\":\"in_progress\",\"title\":\"Fix\"}]"]],
            ]],
            ["type": "GENERIC", "status": "ERROR", "error": "target content not found in the file",
             "content": "Created At: x\nEncountered error in step execution: target content not found in the file"],
            ["type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\nCommand exited with code 1.\n\nCommand output:\n1 failing"],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: x\nTool is running as a background task with task id: conv/task-7\nTask Description: pnpm build"],
            ["type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\nUpdated."],
            ["type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>\nReminder: work efficiently.\n</SYSTEM_MESSAGE>"],
            ["type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=t sender=conv/task-7 priority=MESSAGE_PRIORITY_LOW content=Task id \"conv/task-7\" finished with result:\nCommand exited with code 0.\n\nCommand output:\nbuilt\n</SYSTEM_MESSAGE>"],
        ]
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant], "the retried error and the reminder are not shown")
        let tools = turns[1].steps.compactMap(\.tool)
        XCTAssertEqual(tools.count, 4)
        XCTAssertEqual(tools[0].detail, "/repo/a.ts")
        XCTAssertEqual(tools[0].fileChanges?.first?.path, "/repo/a.ts")
        XCTAssertEqual(tools[0].isError, true)
        XCTAssertEqual(tools[0].output, "target content not found in the file")
        XCTAssertEqual(tools[1].exitCode, 1)
        XCTAssertEqual(tools[1].output, "1 failing")
        XCTAssertEqual(tools[2].exitCode, 0)
        XCTAssertEqual(tools[2].output, "built")
        XCTAssertNil(tools[2].resultSummary)
        XCTAssertEqual(tools[3].todos, [DeckToolTodo(text: "Read", status: "completed"), DeckToolTodo(text: "Fix", status: "in_progress")])
    }

    /// agy writes each conversation twice: `transcript_full.jsonl` whole, and `transcript.jsonl`
    /// with every string over about 4 KB cut to its head and tail around `<truncated N bytes>`
    /// (user report 2026-12-20: that marker in the middle of a long reply). The full log is read
    /// whenever it exists, whichever of the two the path names; without it, the compact one.
    func testAntigravityReadsTheFullLogNotTheCutOne() throws {
        let dir = scratch.appendingPathComponent("agy-cut/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func long(_ tag: String, _ bytes: Int) -> String {
            let half = String(repeating: "x", count: bytes / 2)
            return "\(tag)-HEAD \(half) \(tag)-MIDDLE \(half) \(tag)-TAIL"
        }
        func cut(_ s: String) -> String {
            s.utf8.count > 4096 ? String(s.prefix(2000)) + "<truncated \(s.utf8.count - 4000) bytes>" + String(s.suffix(2000)) : s
        }
        func encoded(_ s: String) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed), as: UTF8.self)
        }
        let reply = long("REPLY", 9000), edit = long("NEWCODE", 5000)
        let full: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>explain the build</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "tool_calls": [
                ["name": "run_command", "args": ["CommandLine": "make test", "WaitMsBeforeAsync": 500, "toolSummary": "Run the tests"]],
                ["name": "edit_file", "args": ["Path": "/w/a.rs", "Target": "old()", "Replacement": edit]],
            ]],
            ["step_index": 2, "type": "GENERIC", "status": "DONE", "content": "Command exited with code 0.\n\nCommand output:\nok"],
            ["step_index": 3, "type": "GENERIC", "status": "DONE", "content": "Edited."],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "content": reply],
        ]
        // The compact log (synthetic, after agy's): each argument JSON-encoded, long strings cut.
        let compact: [[String: Any]] = [
            full[0],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "truncated_fields": ["tool_calls[1].args.Replacement"], "tool_calls": [
                ["name": "run_command", "args": ["CommandLine": encoded("make test"), "WaitMsBeforeAsync": "500", "toolSummary": encoded("Run the tests")]],
                ["name": "edit_file", "args": ["Path": encoded("/w/a.rs"), "Target": encoded("old()"), "Replacement": cut(encoded(edit))]],
            ]],
            full[2], full[3],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "content": cut(reply), "truncated_fields": ["content"]],
        ]
        func write(_ records: [[String: Any]], to url: URL) throws {
            try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
                .joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let compactURL = dir.appendingPathComponent("transcript.jsonl")
        let fullURL = dir.appendingPathComponent("transcript_full.jsonl")
        try write(compact, to: compactURL)
        try write(full, to: fullURL)

        func shown(_ turns: [DeckTranscriptTurn]) -> String {
            String(decoding: try! JSONEncoder().encode(turns), as: UTF8.self)
        }
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: compactURL))
        XCTAssertEqual(DeckLocalTrackAReader.parseAntigravityTranscript(at: fullURL), turns)
        XCTAssertFalse(shown(turns).contains("<truncated"))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        XCTAssertEqual(turns[1].text, reply, "the whole reply")
        let tools = turns[1].steps.compactMap(\.tool)
        XCTAssertEqual(tools.map(\.detail), ["Run the tests", "/w/a.rs"])
        XCTAssertEqual(tools[0].output, "ok")
        let diff = tools[1].fileChanges?.first?.hunks.flatMap(\.lines) ?? []
        XCTAssertTrue(diff.contains("-old()") && diff.contains { $0.contains("NEWCODE-MIDDLE") }, "\(diff.prefix(3))")

        // An agy that writes no full log: the compact one, its arguments decoded, its cuts as cut.
        try FileManager.default.removeItem(at: fullURL)
        let cutTurns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: fullURL))
        XCTAssertTrue(cutTurns[1].text.hasPrefix("REPLY-HEAD") && cutTurns[1].text.contains("<truncated"))
        XCTAssertFalse(cutTurns[1].text.contains("REPLY-MIDDLE"))
        XCTAssertEqual(cutTurns[1].steps.compactMap(\.tool).map(\.detail), ["Run the tests", "/w/a.rs"])
    }

    /// The full log keeps tool arguments as JSON values (strings, numbers, lists, objects) where
    /// the compact one JSON-encodes each into a string: a call reads the same from either, and a
    /// value that looks JSON-encoded is the value. The server reads them the same way
    /// (`deck_log_agy.rs`, `tool_arguments_read_the_same_from_either_log`).
    func testAntigravityToolArgumentsReadTheSameFromEitherLog() throws {
        let calls: [(String, [String: Any])] = [
            ("edit_file", ["Path": "/w/a.rs", "Edits": [["Target": "x", "Replacement": "y"], ["TargetContent": "\"q\"", "ReplacementContent": "\"r\""]]]),
            ("edit_file", ["Path": "/w/b.rs", "Target": "    indented()\n", "Replacement": "    changed()\n"]),
            ("edit_file", ["Path": "/w/c.json", "Target": "\"a\": 1, \"b\"", "Replacement": "\"a\": 2, \"b\""]),
            ("replace_file_content", ["TargetFile": "/w/d.rs", "Target": "a", "Replacement": "b", "AllowMultiple": true, "StartLine": 3]),
            ("write_file", ["Path": "/w/e.json", "Content": "{\"k\": 1}\n", "Overwrite": true]),
            ("update_steps", ["steps": [["title": "A", "status": "done"], ["title": "B"]]]),
            ("call_mcp_tool", ["ServerName": "docs", "ToolName": "search", "Arguments": ["query": "login", "limit": 3]]),
            ("schedule", ["DurationSeconds": 30, "Prompt": "check CI", "IsDaemon": false]),
            ("manage_task", ["Action": "kill", "TaskId": "c/task-7"]),
            ("send_message", ["Recipient": "9f2c4e7a-1111", "Message": "hi"]),
            ("invoke_subagent", ["Role": "reviewer", "TypeName": "code-review", "Prompt": "review"]),
            ("generate_image", ["ImageName": "flow", "Prompt": "a flow", "ImagePaths": ["/w/x.png"]]),
            ("run_command", ["CommandLine": "make", "WaitMsBeforeAsync": 500, "IsDaemon": false]),
            ("read_file", ["Path": "/w/a.rs", "StartLine": 1, "EndLine": 40]),
            ("exit_plan_mode", ["plan": "1. a"]),
        ]
        func encoded(_ args: [String: Any]) -> [String: Any] {
            args.mapValues { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self) }
        }
        func tool(_ i: Int) -> DeckToolSummary {
            DeckLocalTrackAReader.antigravityTool(name: calls[i].0, args: calls[i].1, rawArguments: true)
        }
        for (i, (name, args)) in calls.enumerated() {
            XCTAssertEqual(tool(i), DeckLocalTrackAReader.antigravityTool(name: name, args: encoded(args)), name)
            XCTAssertFalse(tool(i).detail.isEmpty, name)
        }
        func lines(_ t: DeckToolSummary) -> [String] { t.fileChanges?.first?.hunks.flatMap(\.lines) ?? [] }
        XCTAssertEqual(lines(tool(0)), ["-x", "+y", "-\"q\"", "+\"r\""])
        XCTAssertEqual(lines(tool(1)), ["-    indented()", "+    changed()"])
        XCTAssertEqual(lines(tool(2)), ["-\"a\": 1, \"b\"", "+\"a\": 2, \"b\""], "a value that looks JSON-encoded is the value")
        XCTAssertEqual(tool(6).name, "mcp_docs.search")
        XCTAssertEqual(tool(6).detail, "login")
        XCTAssertEqual(tool(7).detail, "30s 后 · check CI")
        XCTAssertEqual(tool(5).todos?.count, 2)
        // A structured result: its JSON, as the server writes it.
        let finish = DeckLocalTrackAReader.antigravityTool(name: "finish", args: ["result": ["cases": [1], "batch_id": "b1"]], rawArguments: true)
        XCTAssertEqual(finish.output, #"{"batch_id":"b1","cases":[1]}"#)
        let compactFinish = DeckLocalTrackAReader.antigravityTool(name: "finish", args: ["result": #"{"batch_id":"b1"}"#])
        XCTAssertEqual(compactFinish.output, #"{"batch_id":"b1"}"#)
    }

    /// Before the finish arrives, the subagent shows as running in the background.
    func testAClaudeSubagentStillRunningSaysSo() throws {
        var tool = DeckClaudeTools.summary(name: "Agent", input: ["description": "Look", "subagent_type": "Explore"], cwd: nil)
        tool.output = "Async agent launched successfully."
        DeckClaudeTools.applyResult(["status": "async_launched", "isAsync": true], to: &tool)
        XCTAssertNil(tool.output)
        XCTAssertEqual(tool.resultSummary, "Explore · 后台运行中")
    }

    // MARK: - Errors an agent printed or logged

    private let agyScreen = """
      Pipeline finished, all nodes green.

    ────────────────────────────────────────────────────────────
    > asdasd

    ⚠ failed to construct executor: unknown model key MODEL_X: model not found
    Error ID: b7487846-2329

     How's the CLI experience so far? Help us improve:
     [1] Good  [2] Fine  [3] Bad  [0] Skip

    🤖 Orchestrator | 📁 repo | 🌿 develop ● | ⚡️ 90.8% · 464.7k tokens
    """

    func testAnErrorPrintedUnderAPromptIsFound() throws {
        let found = try XCTUnwrap(DeckTranscriptFallback.detectPromptError(agyScreen))
        XCTAssertEqual(found.prompt, "asdasd")
        XCTAssertEqual(found.message, "failed to construct executor: unknown model key MODEL_X: model not found\nError ID: b7487846-2329")

        // With the input box drawn under it, the error is still the latest thing that happened.
        let withInputBox = agyScreen + "\n────────────\n> half typed\n────────────\n🤖 status"
        XCTAssertEqual(DeckTranscriptFallback.detectPromptError(withInputBox)?.prompt, "asdasd")
    }

    func testAnOldErrorOrAWarningMidTurnIsNotTakenForTheAnswer() {
        let movedOn = agyScreen + "\n────────────\n> try again\n\nSure, done.\n"
        XCTAssertNil(DeckTranscriptFallback.detectPromptError(movedOn), "a later prompt was answered")
        let midTurn = "────────────\n> build it\n\n● Running npm run build\n\n⚠ slow network\n"
        XCTAssertNil(DeckTranscriptFallback.detectPromptError(midTurn), "not right under the prompt")
        XCTAssertNil(DeckTranscriptFallback.detectPromptError("> hi\n\nhello there\n"))
    }

    func testTheErrorGoesAfterItsPromptOnce() {
        var turns = [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "earlier"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "done"),
        ]
        XCTAssertTrue(DeckLocalTrackAReader.appendScreenError(from: agyScreen, to: &turns))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .user, .system], "the prompt the log never got, then the error")
        XCTAssertEqual(turns[2].text, "asdasd")

        // The log has the prompt: only the error is added. Ids stay the same between reads.
        var logged = [DeckTranscriptTurn(id: "u2", kind: .user, text: "asdasd")]
        XCTAssertTrue(DeckLocalTrackAReader.appendScreenError(from: agyScreen, to: &logged))
        XCTAssertEqual(logged.map(\.kind), [.user, .system])
        XCTAssertEqual(logged[1].id, turns[3].id)
    }

    func testClaudeApiErrorsAreErrorsNotAnswers() throws {
        let path = scratch.appendingPathComponent("api-error.jsonl")
        let records: [[String: Any]] = [
            ["type": "user", "message": ["role": "user", "content": "hello"]],
            ["type": "assistant", "isApiErrorMessage": true, "message": ["role": "assistant", "content": [["type": "text", "text": "You've hit your limit · resets 4am"]]]],
        ]
        try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.user, .system])
        XCTAssertEqual(turns[1].text, "You've hit your limit · resets 4am")
        // Claude Code idle after the error: the tab is in error, not idle.
        XCTAssertEqual(DeckLocalTrackAReader.settledActivity(.idle, turns: turns), .error)
    }
}

/// A thought is a row of the work log among the tool calls around it, as in t3code: one line
/// with the brain icon, the whole thought when opened.
@MainActor
final class DeckThoughtRowTests: XCTestCase {
    private func step(_ id: String, _ kind: DeckTimelineStepKind, _ text: String? = nil, tool: String? = nil) -> DeckTimelineStep {
        DeckTimelineStep(
            id: id,
            kind: kind,
            text: text,
            tool: tool.map { DeckToolSummary(name: $0, detail: "x") }
        )
    }

    func testThoughtsJoinTheRunOfToolCalls() {
        let turn = DeckTranscriptTurn(id: "a", kind: .assistant, text: "", steps: [
            step("t1", .thinking, "Looking at the layout."),
            step("c1", .tool, tool: "Bash"),
            step("t2", .thinking, "  "),
            step("t3", .thinking, "Now the script."),
            step("c2", .tool, tool: "Edit"),
            step("x1", .text, "Done."),
            step("t4", .thinking, "Checking once more."),
        ])
        let segments = DeckTurnSegment.segments(for: turn)
        XCTAssertEqual(segments.count, 3)
        guard case .work(_, let items) = segments[0] else { return XCTFail("a run of work first") }
        XCTAssertEqual(items.map(\.key), ["t1", "c1", "t3", "c2"], "in order, the empty thought dropped")
        XCTAssertEqual(items[0].kind, .thought("Looking at the layout."))
        guard case .text = segments[1], case .work(_, let tail) = segments[2] else { return XCTFail("then the answer, then a thought") }
        XCTAssertEqual(tail.map(\.key), ["t4"])
    }

    func testThePreviewIsOneLineOfPlainText() {
        XCTAssertEqual(
            DeckThoughtRowView.preview("## Plan\n\n- **Read** the `config`\n- then  write it\n```\ncode\n```"),
            "Plan Read the config then write it code"
        )
        XCTAssertEqual(DeckThoughtRowView.preview(String(repeating: "a", count: 900)).count, 600)
    }

    private func height(_ view: some View, width: CGFloat) -> CGFloat {
        NSApplication.shared.setActivationPolicy(.accessory)
        let hosting = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize.height
    }

    /// Closed, a long thought takes the one line a short one does; opened, it shows whole.
    func testAClosedThoughtIsOneLineHigh() {
        let long = String(repeating: "The view returns to the same spot under load. ", count: 12)
        let row = { (text: String, open: Bool) in
            DeckThoughtRowView(text: text, isExpanded: open, isActive: false, palette: .light) { _ in }
        }
        let short = height(row("short", false), width: 500)
        XCTAssertEqual(height(row(long, false), width: 500), short, accuracy: 0.5)
        XCTAssertLessThan(short, 26)
        XCTAssertGreaterThan(height(row(long, true), width: 500), short * 3)
    }
}

/// Disclosure of individual calls and folding the middle of a run of calls.
final class DeckToolClusterFoldTests: XCTestCase {
    @MainActor
    func testEditStartsCollapsedAndKeepsItsDisclosureAcrossUpdates() throws {
        let path = "README.md"
        let change = DeckToolFileChange.unifiedDiff(path: path, text: "@@ -1 +1 @@\n-before\n+after")
        let edit = DeckToolSummary(name: "Edit", detail: path, fileChanges: [change])
        func cluster(_ tools: [DeckToolSummary]) -> some View {
            let items = tools.enumerated().map { DeckWorkItem(key: "step-\($0.offset)", kind: .tool($0.element)) }
            return DeckInlineToolClusterView(items: items, isWorking: true, palette: .light)
                .frame(width: 500).fixedSize(horizontal: false, vertical: true)
        }

        _ = NSApplication.shared
        let enhanced = NSApp.value(forKey: "accessibilityEnhancedUserInterface")
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer { NSApp.setValue(enhanced, forKey: "accessibilityEnhancedUserInterface") }
        let read = DeckToolSummary(name: "Read", detail: path)
        let host = NSHostingView(rootView: cluster([read]))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func height() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        func toggleFirstEdit() throws {
            let header = try XCTUnwrap(host.accessibilityChildren()?.first { element in
                (element as AnyObject).accessibilityRole?() == .button
            })
            XCTAssertTrue((header as AnyObject).accessibilityPerformPress?() == true)
        }

        let singleLine = height()
        host.rootView = cluster([read, read])
        let twoLines = height()
        for name in ["edit_file", "replace_file_content", "multi_replace_file_content", "MultiEdit", "Edit", "write_file", "Create", "Write", "apply_patch"] {
            host.rootView = cluster([DeckToolSummary(name: name, detail: path, fileChanges: [change])])
            XCTAssertEqual(height(), singleLine, accuracy: 1, name)
            try toggleFirstEdit()
            XCTAssertGreaterThan(height(), singleLine * 2, "\(name) expands on click")
            try toggleFirstEdit()
            XCTAssertEqual(height(), singleLine, accuracy: 1, "\(name) collapses on second click")
        }
        host.rootView = cluster([edit])
        XCTAssertEqual(height(), singleLine, accuracy: 1)
        try toggleFirstEdit()
        let expanded = height()
        XCTAssertGreaterThan(expanded, singleLine * 2)

        // A streamed update may deliver the output and the patch separately.
        host.rootView = cluster([DeckToolSummary(name: "Edit", detail: path, output: "Updating")])
        XCTAssertGreaterThan(height(), singleLine)

        // Two edits of the same file have independent disclosure state.
        var completed = edit
        completed.durationMs = 100
        host.rootView = cluster([completed, edit])
        XCTAssertEqual(height(), twoLines + expanded - singleLine, accuracy: 1)
        try toggleFirstEdit()
        XCTAssertEqual(height(), twoLines, accuracy: 1)
        var failed = edit
        failed.isError = true
        failed.output = "No matching lines"
        host.rootView = cluster([failed, completed])
        XCTAssertEqual(height(), twoLines, accuracy: 1)
        try toggleFirstEdit()
        XCTAssertGreaterThan(height(), twoLines + expanded - singleLine, "The error is shown alongside the diff")
    }

    func testFoldsOnlyThreeOrMoreSteps() {
        XCTAssertEqual(DeckInlineToolClusterView.foldedCount(toolCount: 5), 0)
        XCTAssertEqual(DeckInlineToolClusterView.foldedCount(toolCount: 6), 0, "one step is shown, not folded")
        XCTAssertEqual(DeckInlineToolClusterView.foldedCount(toolCount: 7), 0, "two steps are shown, not folded")
        XCTAssertEqual(DeckInlineToolClusterView.foldedCount(toolCount: 8), 3)
        XCTAssertEqual(DeckInlineToolClusterView.foldedCount(toolCount: 20), 15)
    }
}

/// Reads a real Claude log given in `FUGUE_DECK_CLAUDE_LOG` and prints its prompts.
final class DeckClaudeLogProbeTests: XCTestCase {
    func testPrintThePromptsOfALog() throws {
        if let pid = ProcessInfo.processInfo.environment["FUGUE_DECK_CLAUDE_PID"].flatMap(Int32.init) {
            print("PROBE pid \(pid) ->", DeckLocalTrackAReader.claudeRegisteredSession(pids: [pid])?.url.lastPathComponent ?? "none")
        }
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_CLAUDE_LOG"], !path.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_CLAUDE_LOG")
        }
        let start = Date()
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: path)))
        print("PROBE \(turns.count) turns in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        for turn in turns where turn.kind == .user { print("PROBE user:", turn.text.prefix(60)) }
        if let answer = turns.last(where: { $0.kind == .assistant }) {
            print("PROBE last answer: \(answer.text.count) characters, ends", answer.text.suffix(60).debugDescription)
        }
    }
}

/// A Claude Code turn that ended with a shell (or Monitor) left in the background: the agent is
/// not working, and what runs is listed. Records as Claude Code reported them in a live probe.
final class DeckBackgroundTaskStatusTests: XCTestCase {
    private func block(_ statuses: [String: DeckProgramStatus]) -> DeckBlockSnapshot {
        DeckBlockSnapshot(
            block_id: "b", window_id: "w", session_id: "s", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
    }

    private func status(_ id: String, _ state: String, msg: String = "", title: String = "", at: Int64 = 0) -> DeckProgramStatus {
        DeckProgramStatus.parse(
            id: id,
            record: ["app": "claude-code", "state": state, "msg": msg, "title": title, "updated_at_ms": NSNumber(value: at)]
        )
    }

    func testAShellLeftRunningIsNotTheAgentWorking() {
        let task = status("bqi5xuk3r", "working", title: "Run sleep 90 then echo done in background", at: 5)
        // During the turn: working, nothing listed as background.
        let during = block(["": status("", "working", msg: "Running sleep 90 then echo done in background"), "bqi5xuk3r": task])
        XCTAssertEqual(during.statusActivity, .working)
        XCTAssertEqual(during.backgroundTasks, [])

        // After it: idle, with the shell listed.
        let after = block(["": status("", "working", msg: "1 shell still running"), "bqi5xuk3r": task])
        XCTAssertEqual(after.statusActivity, .idle)
        XCTAssertEqual(after.backgroundTasks.map(\.title), ["Run sleep 90 then echo done in background"])
        let screen = "❯ \n  ⏵⏵ auto mode on · 1 shell · ← 1 agent · ↓ to manage"
        XCTAssertEqual(DeckLocalTrackAReader.extractTranscript(block: after, capturedPlain: screen).transcript.activity, .idle)

        // Only the count known: it is still listed.
        let countOnly = block(["": status("", "working", msg: "2 shells still running")])
        XCTAssertEqual(countOnly.statusActivity, .idle)
        XCTAssertEqual(countOnly.backgroundTasks.map(\.title), ["2 shells still running"])

        // A question while it runs still asks for the user.
        let asking = block(["": status("", "working", msg: "1 shell still running"), "q": status("q", "waiting")])
        XCTAssertEqual(asking.statusActivity, .waiting_for_user)

        // Finished: nothing left.
        let done = block(["": status("", "idle")])
        XCTAssertNil(done.statusActivity, "idle records leave it to the screen, as before")
        XCTAssertEqual(done.backgroundTasks, [])
    }
}
