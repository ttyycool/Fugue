import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import FugueDeck

final class FugueDeckTests: XCTestCase {
    func testWireFrameEncodeDecodeAndPtyOutputUnpack() {
        let payload = Data("hello-deck".utf8)
        var ptyBody = Data()
        var seq = UInt64(123456789).littleEndian
        withUnsafeBytes(of: &seq) { ptyBody.append(contentsOf: $0) }
        ptyBody.append(payload)

        let frame = DeckWireFrame(kind: .ptyOutput, streamID: 9, payload: ptyBody)
        let encoded = frame.encode()
        XCTAssertEqual(encoded.count, DeckWireFrame.headerLength + ptyBody.count)

        let decoded = DeckWireFrame.decode(encoded)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.kind, .ptyOutput)
        XCTAssertEqual(decoded?.streamID, 9)

        let unpacked = decoded?.unpackPtyOutput()
        XCTAssertEqual(unpacked?.seq, 123456789)
        XCTAssertEqual(unpacked?.data, payload)
    }

    func testNormalizeServerURL() {
        let fromPairing = normalizeDeckServerURL("http://192.0.2.22:17777/mobile?token=abc999", manualToken: "")
        XCTAssertEqual(fromPairing?.baseURL, "http://192.0.2.22:17777")
        XCTAssertEqual(fromPairing?.token, "abc999")

        let bare = normalizeDeckServerURL("192.0.2.22:17777", manualToken: "manual")
        XCTAssertEqual(bare?.baseURL, "http://192.0.2.22:17777")
        XCTAssertEqual(bare?.token, "manual")

        let wss = normalizeDeckServerURL("wss://host.example.com:8443/v1/ws", manualToken: "t")
        XCTAssertEqual(wss?.baseURL, "https://host.example.com:8443")
        XCTAssertEqual(wss?.token, "t")

        let relayed = normalizeDeckServerURL("http://192.0.2.22:8765/t/win-12345678/mobile?token=reltok", manualToken: "")
        XCTAssertEqual(relayed?.baseURL, "http://192.0.2.22:8765/t/win-12345678")
        XCTAssertEqual(relayed?.token, "reltok")
    }

    func testFallbackParserExtractsStructuredTurnsAndApproval() {
        let block = DeckBlockSnapshot(
            block_id: "block:1",
            window_id: "window:1",
            session_id: "session:1",
            title: "agy",
            label: nil,
            program_name: "agy",
            cwd: "/tmp/repo",
            cols: 80,
            rows: 24,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: nil,
            output_seq: 1,
            statuses: [:]
        )
        let raw = "\u{1B}H\u{1B}[1;32muser@box\u{1B}[0m:~/repo$ agy\n" +
            "> 帮我检查单元测试\n" +
            "● Ran (swift test)\n" +
            "▸ Thought for 3s\n" +
            "测试全部通过。\n" +
            "Do you trust this folder? [y/N]\u{1B}[>4;2m"

        let transcript = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: raw)
        XCTAssertEqual(transcript.agent_name, "Antigravity")
        XCTAssertEqual(transcript.activity, .waiting_for_user)
        XCTAssertNotNil(transcript.approval)
        XCTAssertTrue(transcript.turns.contains(where: { $0.kind == .command }))
        XCTAssertTrue(transcript.turns.contains(where: { $0.kind == .user && $0.text == "帮我检查单元测试" }))
        XCTAssertTrue(transcript.turns.contains(where: { $0.kind == .assistant && $0.tools.count == 1 && $0.thinking != nil }))
    }

    /// Against a real remote `fugue-server`: `FUGUE_DECK_REMOTE_URL` and `FUGUE_DECK_REMOTE_TOKEN`
    /// (its `server.token`). No host or token is kept in the code.
    func testLiveRemoteDevboxConnection() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["FUGUE_DECK_REMOTE_URL"], !url.isEmpty else {
            throw XCTSkip("Set FUGUE_DECK_REMOTE_URL and FUGUE_DECK_REMOTE_TOKEN to test a remote fugue-server")
        }
        let client = DeckServerClient(host: DeckHostConfig(
            id: "live-remote", name: "Live remote", isLocal: false,
            url: url, token: env["FUGUE_DECK_REMOTE_TOKEN"] ?? ""
        ))
        defer { client.disconnect() }

        do {
            try await client.connect()
        } catch {
            throw XCTSkip("\(url) unreachable in current environment: \(error)")
        }

        let state = try await client.fetchState()
        XCTAssertFalse(state.sessions.isEmpty, "Expected at least one session on live Devbox fugue-server")
        let agySession = state.sessions.first(where: { $0.label == "devbox-agy" }) ?? state.sessions[0]
        let block = try XCTUnwrap(agySession.windows.first?.focusedBlock)
        let plain = try await client.captureBlockPlain(blockID: block.block_id)
        let transcript = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: plain)
        XCTAssertFalse(transcript.viewport_tail.isEmpty)
    }

    func testLiveLocalMacUDSConnection() async throws {
        // Talks to the fugue-server this Mac runs (the user's own): only when asked for.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_LOCAL_SERVER"] == "1",
                          "Set FUGUE_DECK_LIVE_LOCAL_SERVER=1 to connect to this Mac's running fugue-server")
        let sock = DeckServerClient.defaultLocalSocketPath()
        XCTAssertTrue(sock.hasSuffix("server.sock"), "Must target binary server.sock, never legacy FUGUE_SOCKET")
        guard FileManager.default.fileExists(atPath: sock) else {
            throw XCTSkip("No local fugue-server socket at \(sock)")
        }
        let client = DeckServerClient(host: .localMac)
        defer { client.disconnect() }

        try await client.connect()
        XCTAssertTrue(client.isConnected)
        let state = try await client.fetchState()
        XCTAssertEqual(state.protocol, 1)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(client.isConnected, "Local UDS connection should remain open")
    }

    func testAgentOnlyFilteringHidesShellsAndExitedBlocks() {
        func makeBlock(id: String, prog: String, title: String = "", exited: Int? = nil) -> DeckBlockSnapshot {
            DeckBlockSnapshot(
                block_id: id,
                window_id: "w-\(id)",
                session_id: "s-1",
                title: title,
                label: nil,
                program_name: prog,
                cwd: "/tmp",
                cols: 80,
                rows: 24,
                pid: 100,
                foreground_group: 100,
                starting: false,
                exited: exited,
                output_seq: 1,
                statuses: [:]
            )
        }

        // Plain shells, non-agent CLIs, and exited agents must NOT be shown
        XCTAssertFalse(makeBlock(id: "b1", prog: "zsh", title: "zsh ~").isActiveAgent)
        XCTAssertFalse(makeBlock(id: "b2", prog: "-zsh", title: "Claude Code").isActiveAgent, "Exited back to zsh with stale title must be hidden")
        XCTAssertFalse(makeBlock(id: "b3", prog: "bash", title: "bash").isActiveAgent)
        XCTAssertFalse(makeBlock(id: "b4", prog: "fish").isActiveAgent)
        XCTAssertFalse(makeBlock(id: "b5", prog: "vim", title: "main.swift").isActiveAgent)
        XCTAssertFalse(makeBlock(id: "b6", prog: "node", title: "server.js").isActiveAgent)
        XCTAssertFalse(makeBlock(id: "b7", prog: "claude", title: "Claude Code", exited: 0).isActiveAgent)

        // Active agents (direct binary or node wrapper with agent title) MUST be shown
        XCTAssertEqual(makeBlock(id: "a1", prog: "claude").detectedAgentName, "Claude Code")
        XCTAssertEqual(makeBlock(id: "a2", prog: "node", title: "✳ Refactor auth").detectedAgentName, "Claude Code")
        XCTAssertEqual(makeBlock(id: "a3", prog: "codex").detectedAgentName, "Codex")
        XCTAssertEqual(makeBlock(id: "a4", prog: "traex").detectedAgentName, "TRAE")
        XCTAssertEqual(makeBlock(id: "a5", prog: "agy").detectedAgentName, "Antigravity")
        XCTAssertEqual(makeBlock(id: "a6", prog: "cursor-agent").detectedAgentName, "Cursor")
        // Cursor's CLI runs as `cursor-agent` or `agent` and titles itself "Grok Build": Cursor by its process.
        XCTAssertEqual(makeBlock(id: "a9", prog: "agent").detectedAgentName, "Cursor")
        XCTAssertEqual(makeBlock(id: "a10", prog: "cursor-agent", title: "Grok Build · Fugue").detectedAgentName, "Cursor")
        XCTAssertEqual(makeBlock(id: "a11", prog: "node", title: "Grok Build · Fugue").detectedAgentName, "Cursor")
        // A process literally named `grok` is another program: its own name, no Deck preset.
        XCTAssertEqual(makeBlock(id: "a8", prog: "grok").detectedAgentName, "Grok")
        XCTAssertNil(makeBlock(id: "a7", prog: "opencode").detectedAgentName)
        XCTAssertNil(makeBlock(id: "a12", prog: "pi").detectedAgentName)

        // Session with only zsh windows is dropped completely
        let shellWin = DeckWindowSnapshot(window_id: "w-shell", session_id: "s-shell", label: "zsh", focused_block_id: "b1", blocks: [makeBlock(id: "b1", prog: "zsh")])
        let shellOnlySession = DeckSessionSnapshot(session_id: "s-shell", label: "developer", cwd: "/tmp", active_window_id: "w-shell", revision: 1, windows: [shellWin])
        XCTAssertNil(shellOnlySession.filteredForAgents())

        // Mixed session keeps ONLY the active agent window
        let agentWin = DeckWindowSnapshot(window_id: "w-agent", session_id: "s-mix", label: "agy", focused_block_id: "a5", blocks: [makeBlock(id: "a5", prog: "agy")])
        let mixedSession = DeckSessionSnapshot(session_id: "s-mix", label: "work", cwd: "/tmp", active_window_id: "w-shell", revision: 1, windows: [shellWin, agentWin])
        let filtered = mixedSession.filteredForAgents()
        XCTAssertEqual(filtered?.windows.map(\.window_id), ["w-agent"])
        XCTAssertEqual(filtered?.active_window_id, "w-agent")
    }

    func testMarkdownParserHandlesHeadingsListsTablesBlockquotesAndCodeBlocks() {
        let md = """
        # Top Title

        Intro paragraph with `inline` code.

        - First item
        - Second item

        1. Step one
        2. Step two

        > Important note

        | Col A | Col B |
        | --- | --- |
        | foo | bar |

        ```swift
        // comment
        let x = 42
        ```

        ---
        """

        let items = DeckMarkdownParser.parse(md)
        XCTAssertEqual(items.count, 8)
        XCTAssertEqual(items[0].block, .heading(level: 1, text: "Top Title"))
        XCTAssertEqual(items[1].block, .paragraph("Intro paragraph with `inline` code."))
        XCTAssertEqual(items[2].block, .bulletList(["First item", "Second item"]))
        XCTAssertEqual(items[3].block, .orderedList([
            DeckOrderedListItem(number: 1, text: "Step one"),
            DeckOrderedListItem(number: 2, text: "Step two")
        ]))
        XCTAssertEqual(items[4].block, .blockquote("Important note"))
        XCTAssertEqual(items[5].block, .table(headers: ["Col A", "Col B"], rows: [["foo", "bar"]]))
        XCTAssertEqual(items[6].block, .codeBlock(language: "swift", code: "// comment\nlet x = 42"))
        XCTAssertEqual(items[7].block, .divider)

        let tokens = DeckCodeTokenizer.tokenizeLine("let count = 42 // hi", language: "swift")
        XCTAssertTrue(tokens.contains(where: { $0.kind == .keyword && $0.text == "let" }))
        XCTAssertTrue(tokens.contains(where: { $0.kind == .number && $0.text == "42" }))
        XCTAssertTrue(tokens.contains(where: { $0.kind == .comment && $0.text == "// hi" }))
    }

    func testDiffParserParsesHunksLineNumbersAndMergesUntrackedFiles() {
        let diff = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 111..222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -10,3 +10,4 @@ struct App {
         let a = 1
        -let b = 2
        +let b = 3
        +let c = 4
        diff --git a/Sources/New.swift b/Sources/New.swift
        new file mode 100644
        --- /dev/null
        +++ b/Sources/New.swift
        @@ -0,0 +1,2 @@
        +import Foundation
        +struct New {}
        """

        let files: [DeckGitFileChange] = [
            DeckGitFileChange(status: "M", path: "Sources/App.swift"),
            DeckGitFileChange(status: "A", path: "Sources/New.swift"),
            DeckGitFileChange(status: "??", path: "README.md")
        ]

        let parsed = DeckDiffParser.parse(diff: diff, files: files)
        XCTAssertEqual(parsed.count, 3)

        XCTAssertEqual(parsed[0].path, "Sources/App.swift")
        XCTAssertEqual(parsed[0].status, "M")
        XCTAssertEqual(parsed[0].additions, 2)
        XCTAssertEqual(parsed[0].deletions, 1)
        let hunkLines = parsed[0].hunks[0].lines
        XCTAssertEqual(hunkLines[0].oldLineNumber, 10)
        XCTAssertEqual(hunkLines[0].newLineNumber, 10)
        XCTAssertEqual(hunkLines[1].kind, .deletion)
        XCTAssertEqual(hunkLines[1].oldLineNumber, 11)
        XCTAssertNil(hunkLines[1].newLineNumber)
        XCTAssertEqual(hunkLines[2].kind, .addition)
        XCTAssertNil(hunkLines[2].oldLineNumber)
        XCTAssertEqual(hunkLines[2].newLineNumber, 11)
        XCTAssertEqual(hunkLines[3].newLineNumber, 12)

        XCTAssertEqual(parsed[1].status, "A")
        XCTAssertEqual(parsed[1].additions, 2)

        XCTAssertEqual(parsed[2].path, "README.md")
        XCTAssertEqual(parsed[2].status, "?")

        let total = DeckDiffParser.totalStat(for: parsed)
        XCTAssertEqual(total, DeckDiffStat(additions: 4, deletions: 1))
    }

    /// Lines are split by bytes: "\r\n" is one Character, and a file with Windows line ends used to
    /// come out as a single line.
    func testDiffParserReadsAFileWithWindowsLineEnds() {
        let diff = "diff --git a/win.bat b/win.bat\nindex 1..2 100644\n--- a/win.bat\n+++ b/win.bat\n@@ -1,2 +1,2 @@\n echo one\r\n-echo two\r\n+echo three\r\n"
        let file = DeckDiffParser.parse(diff: diff)[0]
        XCTAssertEqual(file.path, "win.bat")
        XCTAssertEqual(file.hunks[0].lines.map(\.content), ["echo one", "echo two", "echo three"])
        XCTAssertEqual(file.stat, DeckDiffStat(additions: 1, deletions: 1))
    }

    /// In a hunk, "--- x" is the removed line "-- x" (SQL, Lua and Haskell comments) and "+++ x" the
    /// added line "++ x": not the names in the file's header.
    func testDiffParserKeepsLinesThatLookLikeAFilesHeader() {
        let diff = """
        diff --git a/query.sql b/query.sql
        index 1..2 100644
        --- a/query.sql
        +++ b/query.sql
        @@ -1,3 +1,3 @@
         select 1;
        --- the old comment
        +++ i;
         select 2;
        """
        let file = DeckDiffParser.parse(diff: diff)[0]
        XCTAssertEqual(file.path, "query.sql")
        XCTAssertEqual(file.hunks[0].lines.map(\.content), ["select 1;", "-- the old comment", "++ i;", "select 2;"])
        XCTAssertEqual(file.hunks[0].lines.map(\.kind), [.context, .deletion, .addition, .context])
        XCTAssertEqual(file.hunks[0].lines.last?.newLineNumber, 3)
    }

    func testPlainAndStyledScreensKeepTheSameLineBreaksWhenCleaned() {
        let plain = "\r\n已选择\r\n\n\n第二行\r\n"
        let styled = "\u{1b}[32m" + plain + "\u{1b}[0m"
        XCTAssertEqual(DeckTranscriptFallback.stripANSI(plain), "已选择\n\n第二行")
        XCTAssertEqual(DeckTranscriptFallback.stripANSI(styled), DeckTranscriptFallback.stripANSI(plain))
    }

    func testANSIParserPreservesSGRColorsAndStripsControlSequences() {
        let raw = "\u{1B}]0;title\u{07}\u{1B}[1;32mOK\u{1B}[0m \u{1B}[38;2;255;128;0mrgb\u{1B}[0m\u{1B}[2K"
        let runs = DeckANSIParser.parseRuns(raw)
        XCTAssertEqual(runs.map(\.text).joined(), "OK rgb")
        XCTAssertEqual(runs.first?.style.bold, true)
        XCTAssertEqual(runs.first?.style.foreground, .ansi16(2))
        XCTAssertTrue(runs.contains(where: { $0.text == "rgb" && $0.style.foreground == .rgb(255, 128, 0) }))
    }

    @MainActor
    func testComposerChipsDraftsAndFormatting() {
        let chipSingle = DeckContextChip(path: "Sources/A.swift", lineRange: 42...42)
        let chipRange = DeckContextChip(path: "Sources/B.swift", lineRange: 10...20)
        XCTAssertEqual(chipSingle.displayLabel, "@A.swift:L42")
        XCTAssertEqual(chipRange.displayLabel, "@B.swift:L10-L20")

        let formatted = formatDeckPromptWithChips(text: "Please check this", chips: [chipSingle, chipRange])
        XCTAssertEqual(formatted, "@Sources/A.swift:L42 @Sources/B.swift:L10-L20\nPlease check this")

        // Do not duplicate if already typed explicitly
        let noDup = formatDeckPromptWithChips(text: "Inspect @Sources/A.swift:L42 now", chips: [chipSingle])
        XCTAssertEqual(noDup, "Inspect @Sources/A.swift:L42 now")

        let store = DeckStore(autoStart: false)
        let k1 = DeckStore.threadKey(hostID: "h1", sessionID: "s1", windowID: "w1")
        let k2 = DeckStore.threadKey(hostID: "h1", sessionID: "s1", windowID: "w2")
        store.setDraftText("draft one", for: k1)
        store.setDraftText("draft two", for: k2)
        XCTAssertEqual(store.draftText(for: k1), "draft one")
        XCTAssertEqual(store.draftText(for: k2), "draft two")
    }

    func testAppServerParsersModelsThreadsTurnsApprovalsAndUserInput() {
        let modelsPayload: [String: Any] = [
            "data": [
                [
                    "id": "gpt-6.2-sol",
                    "model": "gpt-6.2-sol",
                    "displayName": "GPT-6.2-Sol",
                    "description": "Fast coding model",
                    "isDefault": true,
                    "hidden": false,
                    "defaultReasoningEffort": "medium",
                    "contextWindow": 256000,
                    "supportedReasoningEfforts": [
                        ["reasoningEffort": "low", "description": "Fast"],
                        ["reasoningEffort": "high", "description": "Deep"]
                    ],
                    "serviceTiers": [["id": "priority", "name": "Fast", "description": "2x speed, increased usage"]],
                    "additionalSpeedTiers": ["priority", "flex"],
                    "defaultServiceTier": "priority"
                ],
                [
                    "id": "hidden-beta",
                    "model": "hidden-beta",
                    "hidden": true
                ]
            ]
        ]
        let models = DeckAppServerClient.parseModels(from: modelsPayload)
        // Hidden models are kept, marked: the picker lists them under "Show more".
        XCTAssertEqual(models.map(\.model), ["gpt-6.2-sol", "hidden-beta"])
        XCTAssertEqual(models.map(\.hidden), [false, true])
        XCTAssertEqual(DeckStore.defaultModel(in: models)?.model, "gpt-6.2-sol")
        XCTAssertEqual(models[0].serviceTiers, [
            DeckServiceTier(id: "priority", name: "Fast", description: "2x speed, increased usage"),
            DeckServiceTier(id: "flex", name: "Flex")
        ])
        XCTAssertEqual(models[0].defaultServiceTier, "priority")
        XCTAssertTrue(models[0].offers(serviceTier: "priority"))
        XCTAssertTrue(models[0].offers(serviceTier: "default"))
        XCTAssertEqual(models[1].serviceTiers, [])
        XCTAssertFalse(models[1].offers(serviceTier: "priority"))
        XCTAssertEqual(models[0].displayName, "GPT-6.2-Sol")
        XCTAssertTrue(models[0].isDefault)
        XCTAssertEqual(models[0].supportedEfforts.map(\.effort), ["low", "high"])
        XCTAssertEqual(models[0].defaultEffort, "medium")
        XCTAssertEqual(DeckReasoningEffortOption(effort: "max").shortLabel, "Max")
        XCTAssertEqual(DeckReasoningEffortOption(effort: "ultra").shortLabel, "Ultra")
        XCTAssertEqual(DeckReasoningEffortOption(effort: "none").shortLabel, "None")

        let threadsPayload: [String: Any] = [
            "data": [
                [
                    "id": "thr-1",
                    "name": "",
                    "preview": "Fix relay reconnect bug\nSecond line ignored",
                    "cwd": "/Users/test/repos/Fugue",
                    "model": "gpt-6.2-sol",
                    "reasoningEffort": "high",
                    "gitInfo": ["branch": "main"],
                    "updatedAt": 1796193486,
                    "status": ["type": "active"]
                ]
            ]
        ]
        let summaries = DeckAppServerClient.parseThreadSummaries(from: threadsPayload, provider: .codex)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].displayTitle, "Fix relay reconnect bug")
        XCTAssertEqual(summaries[0].projectName, "Fugue")
        XCTAssertEqual(summaries[0].gitBranch, "main")
        XCTAssertTrue(summaries[0].isWorking)

        let rawTurns: [[String: Any]] = [
            [
                "id": "turn-1",
                "items": [
                    ["type": "userMessage", "id": "u1", "content": [["type": "text", "text": "Run tests"]]],
                    ["type": "reasoning", "id": "r1", "summary": ["Checking package"], "content": []],
                    ["type": "commandExecution", "id": "c1", "command": "swift test", "aggregatedOutput": "passed", "exitCode": 0, "durationMs": 420],
                    ["type": "fileChange", "id": "f1", "changes": [["path": "Sources/A.swift"]]],
                    ["type": "agentMessage", "id": "a1", "text": "All tests passed."]
                ]
            ]
        ]
        let parsedTurns = DeckAppServerClient.parseTurns(from: rawTurns)
        XCTAssertEqual(parsedTurns.count, 2)
        XCTAssertEqual(parsedTurns[0].kind, .user)
        XCTAssertEqual(parsedTurns[0].text, "Run tests")
        XCTAssertEqual(parsedTurns[1].kind, .assistant)
        XCTAssertEqual(parsedTurns[1].thinking, "Checking package")
        XCTAssertEqual(parsedTurns[1].tools.count, 2)
        XCTAssertEqual(parsedTurns[1].tools[0].exitCode, 0)
        XCTAssertEqual(parsedTurns[1].tools[0].output, "passed")
        XCTAssertEqual(parsedTurns[1].text, "All tests passed.")

        let approval = DeckAppServerClient.parseApprovalRequest(
            id: .string("req-9"),
            method: "item/commandExecution/requestApproval",
            params: [
                "threadId": "thr-1",
                "turnId": "turn-1",
                "itemId": "c1",
                "command": "rm -rf build",
                "reason": "Clean build dir"
            ],
            provider: .traex
        )
        XCTAssertEqual(approval?.rawRequestID, .string("req-9"))
        XCTAssertEqual(approval?.detailText, "rm -rf build")

        let askReq = DeckAppServerClient.parseUserInputRequest(
            id: .int(17),
            params: [
                "threadId": "thr-1",
                "turnId": "turn-1",
                "itemId": "q1",
                "questions": [
                    [
                        "id": "mode",
                        "header": "策略",
                        "question": "选择方案？",
                        "options": [["label": "A", "description": "稳妥"]]
                    ]
                ]
            ],
            provider: .codex
        )
        XCTAssertEqual(askReq?.questions.count, 1)
        XCTAssertEqual(askReq?.questions[0].options[0].label, "A")

        let usage = DeckAppServerClient.parseTokenUsage(from: [
            "tokenUsage": [
                "modelContextWindow": 200000,
                "last": ["totalTokens": 50000, "inputTokens": 40000, "outputTokens": 10000]
            ]
        ])
        XCTAssertEqual(usage?.percentLabel, "25%")
    }

    @MainActor
    func testComposerAgentAndModelSwitchingLogic() {
        // 1. Pure effort reconciliation & default model resolution
        let mWithEfforts = DeckAppServerModel(
            id: "m1",
            model: "m1",
            displayName: "M1",
            supportedEfforts: [DeckReasoningEffortOption(effort: "low"), DeckReasoningEffortOption(effort: "high")],
            defaultEffort: "low",
            isDefault: false
        )
        let mNoEfforts = DeckAppServerModel(
            id: "m2",
            model: "m2",
            displayName: "M2",
            supportedEfforts: [],
            defaultEffort: "high",
            isDefault: true
        )
        XCTAssertEqual(DeckStore.defaultModel(in: [mWithEfforts, mNoEfforts])?.id, "m2")
        XCTAssertEqual(DeckStore.reconciledEffort(current: "xhigh", for: mWithEfforts), "low")
        XCTAssertEqual(DeckStore.reconciledEffort(current: "HIGH", for: mWithEfforts), "high")
        XCTAssertNil(DeckStore.reconciledEffort(current: "high", for: mNoEfforts))

        // 2. Handoff prompt formatting preserves recent turns and ignores empty ones
        let handoff = DeckStore.buildHandoffPrompt(
            userText: "Continue in TRAE",
            sourceAgent: "Codex",
            sourceTitle: "RPC Fix",
            turns: [
                DeckTranscriptTurn(id: "u1", kind: .user, text: "Check rpc.rs"),
                DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Found frame bug.")
            ]
        )
        XCTAssertTrue(handoff.contains("[Context handoff from Codex: RPC Fix]"))
        XCTAssertTrue(handoff.contains("User: Check rpc.rs"))
        XCTAssertTrue(handoff.contains("Assistant: Found frame bug."))
        XCTAssertTrue(handoff.contains("[Current request]\nContinue in TRAE"))

        // 3. Draft mode switching preserves typed draft text, chips & cwd
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/developer/repos/t3code", agent: .codex)
        XCTAssertFalse(store.hasActiveThread)
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-sol")

        store.setDraftText("Check keepalive", for: store.activeComposerKey)
        store.attachContextChip(path: "Package.swift")
        store.switchComposerAgent(to: .trae)
        XCTAssertEqual(store.effectiveComposerAgent, .trae)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "Seed-Evolving")
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), "Check keepalive")
        XCTAssertEqual(store.activeContextChips.map(\.path), ["Package.swift"])
        XCTAssertEqual(store.effectiveComposerCwd, "/Users/developer/repos/t3code")

        // Switch to Claude in Draft and pick Opus model
        store.switchComposerAgent(to: .claude)
        XCTAssertFalse(store.effectiveComposerIsAppServer)
        store.selectComposerModel("opus")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")

        // 4. Same-agent model change on active App-Server thread updates in-place with effort reconciliation
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        store.selectComposerModel("gpt-6.2-max")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-max")
        XCTAssertNil(store.pendingAgentSwitch)

        // 5. Cross-agent switch on active non-empty thread stages Handoff Banner instead of creating ghost thread
        let codexCountBefore = store.appServerRuntime(for: .codex)?.threads.count ?? 0
        let traexCountBefore = store.appServerRuntime(for: .traex)?.threads.count ?? 0
        store.switchComposerAgent(to: .trae)
        XCTAssertNotNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.effectiveComposerAgent, .trae)
        XCTAssertEqual(store.effectiveComposerModels.first?.model, "Seed-Evolving")
        XCTAssertEqual(store.appServerRuntime(for: .codex)?.threads.count, codexCountBefore)
        XCTAssertEqual(store.appServerRuntime(for: .traex)?.threads.count, traexCountBefore)

        // Reverting back to native thread agent clears pending handoff
        store.switchComposerAgent(to: .codex)
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.effectiveComposerAgent, .codex)

        // 6. Handoff execution replaces the thread in its tab and clears the pending banner
        let codexTitleBefore = store.selectedAppServerThread?.displayTitle
        let codexTurnIDsBefore = store.activeTranscript?.turns.map(\.id) ?? []
        store.switchComposerAgent(to: .trae)
        store.setDraftText("Verify in TRAE", for: store.activeComposerKey)
        store.sendComposerMessage()
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.selectedAppServerThread?.provider, .traex)
        XCTAssertEqual(store.appServerRuntime(for: .traex)?.threads.count, traexCountBefore + 1)

        // The switch happens in the tab: the Codex row gives way to the TRAE thread, which keeps
        // the tab's name and shows the Codex conversation above its own turns.
        let codexKey = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "codex-demo-1")
        XCTAssertFalse(store.linkedAppServerThreadsForDeckSession.contains(where: { $0.id == codexKey }))
        XCTAssertEqual(store.selectedAppServerThread?.displayTitle, codexTitleBefore)
        XCTAssertTrue(store.carriedSegments(for: codexKey).isEmpty)
        let carried = store.activeCarriedSegments
        XCTAssertEqual(carried.count, 1)
        XCTAssertEqual(carried.first?.agentName, "Codex")
        XCTAssertEqual(carried.first?.nextAgentName, DeckAppServerProvider.traex.displayName)
        XCTAssertEqual(carried.first?.turns.map(\.id), codexTurnIDsBefore)
        XCTAssertFalse(codexTurnIDsBefore.isEmpty)
        // Carried turns must not collide with the ids of the live transcript below them.
        let liveIDs = Set(store.activeTranscript?.turns.map(\.id) ?? [])
        XCTAssertTrue(liveIDs.isDisjoint(with: carried.flatMap { $0.displayTurns.map(\.id) }))

        // A second switch in the same tab keeps both earlier conversations, oldest first.
        store.switchComposerAgent(to: .codex)
        store.setDraftText("Back to Codex", for: store.activeComposerKey)
        store.sendComposerMessage()
        XCTAssertEqual(store.selectedAppServerThread?.provider, .codex)
        XCTAssertEqual(store.activeCarriedSegments.map(\.agentName), ["Codex", DeckAppServerProvider.traex.displayName])
        XCTAssertEqual(store.selectedAppServerThread?.displayTitle, codexTitleBefore)

        // 7. Atomic T3 Code selectProviderModel & Favorites toggle
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        store.selectProviderModel(agent: .trae, modelID: "Seed-Evolving")
        XCTAssertNotNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.effectiveComposerAgent, .trae)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "Seed-Evolving")

        // Returning to native agent+model via picker clears pending handoff and applies picked model in one step
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-max")
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-max")

        // Favorites toggle round-trip
        let wasFav = store.isFavoriteModel(agent: .codex, modelID: "gpt-6.2-max")
        store.toggleFavoriteModel(agent: .codex, modelID: "gpt-6.2-max")
        XCTAssertNotEqual(store.isFavoriteModel(agent: .codex, modelID: "gpt-6.2-max"), wasFav)
        store.toggleFavoriteModel(agent: .codex, modelID: "gpt-6.2-max")

        // Switching to a Fugue thread then beginning a Draft must leave hasActiveThread == false (regression test)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        XCTAssertTrue(store.hasActiveThread)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/developer/repos/Fugue-server", agent: .trae)
        XCTAssertFalse(store.hasActiveThread)
        XCTAssertNil(store.selectedBlock)
        XCTAssertNil(store.selectedAppServerThread)
    }

    func testLiveCodexAndTraexAppServerHandshake() async throws {
        // Starts the real Codex/TRAE CLIs' app-servers with the user's own config: only when asked for.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_AGENT_CLIS"] == "1",
                          "Set FUGUE_DECK_LIVE_AGENT_CLIS=1 to start the real Codex/TRAE app-servers")
        var testedAny = false
        for provider in DeckAppServerProvider.allCases {
            guard let exe = provider.resolveExecutablePath() else { continue }
            testedAny = true
            let client = DeckAppServerClient(provider: provider, executablePath: exe)
            defer { client.stop() }
            try await client.startAndInitialize()
            // `model/list` must answer; its list may be empty: Codex lists no built-in models when
            // config.toml picks a custom `model_provider` (seen with codex-cli 0.175.0).
            let models = try await client.listModels()
            if models.isEmpty {
                print("\(provider.displayName) app-server lists no models (custom model_provider?)")
            }
            _ = try await client.listThreads(limit: 3)

            // The server is shared on a loopback port, so the CLI's terminal UI can attach to it.
            let remote = try XCTUnwrap(client.remoteURL, "\(provider.displayName) app-server should listen on a loopback WebSocket")
            XCTAssertTrue(remote.hasPrefix("ws://127.0.0.1:"))

            // Stopping the client must take the server down with it, not leave it holding the port.
            let port = try XCTUnwrap(Int(remote.replacingOccurrences(of: "ws://127.0.0.1:", with: "")))
            client.stop()
            XCTAssertNil(client.remoteURL)
            var released = false
            for _ in 0..<40 {
                let probe = Process()
                probe.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
                probe.arguments = ["-z", "127.0.0.1", "\(port)"]
                probe.standardOutput = FileHandle.nullDevice
                probe.standardError = FileHandle.nullDevice
                try probe.run()
                probe.waitUntilExit()
                if probe.terminationStatus != 0 { released = true; break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertTrue(released, "\(provider.displayName) app-server should stop listening once the client stops")
        }
        if !testedAny {
            throw XCTSkip("Neither codex nor traex binary found in PATH")
        }
    }

    @MainActor
    func testDeckViewsRenderAndOptionalAuditExport() async throws {
        let auditDir = ProcessInfo.processInfo.environment["FUGUE_DECK_AUDIT_DIR"]
        NSApplication.shared.setActivationPolicy(.accessory)

        func snapshot(_ view: AnyView, size: NSSize, isDark: Bool, filename: String?) {
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp.appearance = appearance

            let hosting = NSHostingView(rootView: view.preferredColorScheme(isDark ? .dark : .light))
            hosting.frame = NSRect(origin: .zero, size: size)

            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.appearance = appearance
            win.contentView = hosting
            win.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.14))
            hosting.layoutSubtreeIfNeeded()

            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                XCTFail("Failed to allocate bitmapImageRep for \(filename ?? "view")")
                return
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)

            if let auditDir, let filename,
               let png = rep.representation(using: .png, properties: [:]) {
                let url = URL(fileURLWithPath: auditDir).appendingPathComponent(filename)
                try? FileManager.default.createDirectory(atPath: auditDir, withIntermediateDirectories: true)
                try? png.write(to: url)
            }
        }

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()

        // 1. Dark Mode Full 3-Column Codex App-Server Studio
        store.isDarkMode = true
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "01-dark-codex.png"
        )

        // 2. Command Palette Open (Dark)
        store.commandPaletteOpen = true
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "02-command-palette.png"
        )
        store.commandPaletteOpen = false

        // 3. TRAE Ask-User Input + Inspector Files Tree (Dark)
        store.selectAppServerThread(provider: .traex, threadID: "traex-demo-1")
        store.inspectorTab = .files
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "03-trae-askuser-files.png"
        )

        // 4. Fugue Claude Thread + Bottom ANSI Terminal Drawer + Sidebar Collapsed (Light)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        store.bottomTerminalVisible = true
        store.sidebarVisible = false
        store.inspectorTab = .changes
        store.isDarkMode = false
        snapshot(
            AnyView(DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: false,
            filename: "04-light-terminal-collapsed.png"
        )

        // 5. Light Mode Full 3-Column Codex Studio
        store.sidebarVisible = true
        store.bottomTerminalVisible = false
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        snapshot(
            AnyView(DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: false,
            filename: "05-light-codex-full.png"
        )

        // 6. Hero Empty State + Inline Draft Composer (TRAE + Seed-Evolving + Directory Picker)
        let emptyStore = DeckStore(autoStart: false)
        emptyStore.isDarkMode = true
        snapshot(
            AnyView(DeckRootView(store: emptyStore, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: nil
        )

        store.isDarkMode = true
        store.beginDraft(
            hostID: DeckHostConfig.localMac.id,
            cwd: "/Users/developer/repos/Fugue-server",
            agent: .trae
        )
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "06-hero-empty.png"
        )

        // 7. New Thread Sheet & Cross-Agent Handoff Banner
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        snapshot(
            AnyView(NewThreadSheet(store: store, palette: .dark, targetHostID: DeckHostConfig.localMac.id, existingSessionID: nil, initialPreset: .codex)),
            size: NSSize(width: 484, height: 610),
            isDark: true,
            filename: "07-new-thread-sheet.png"
        )

        store.pendingApprovalByThread.removeValue(forKey: DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "codex-demo-1"))
        store.selectProviderModel(agent: .trae, modelID: "Seed-Evolving")
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "10-handoff-banner.png"
        )
        store.cancelPendingAgentSwitch()

        // 7b. Open T3 Code 3-Column Model Picker Popover (Dark & Light)
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        store.modelPickerOpen = true
        store.isDarkMode = true
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "11-t3-model-picker-open.png"
        )

        store.isDarkMode = false
        snapshot(
            AnyView(DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: false,
            filename: "12-t3-model-picker-light.png"
        )
        store.modelPickerOpen = false

        // 7b-2. Antigravity Orchestrator Planner + Executor Model Picker (Dark & Light)
        store.discoveredModelsByAgent[.agy] = DeckModelCatalog.parseAntigravityModels(output: """
        gemini-4-neon-low\tGemini 4 Neon (Low)
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
        gemini-4-carbon-low\tGemini 4 Carbon (Low)
        gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
        gemini-4-carbon-high\tGemini 4 Carbon (High)
        gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)
        gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)
        gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)
        gemini-4-hydrogen-xhigh\tGemini 4 Hydrogen (XHigh)
        gemini-pro-orchestrator-neon\tOrchestrator (Neon)
        gemini-pro-orchestrator\tOrchestrator (Carbon)
        gemini-pro-orchestrator-argon\tOrchestrator (Argon)
        claude-opus-5-5-low\tClaude Opus 5.5 (Low)
        claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)
        claude-opus-5-5-high\tClaude Opus 5.5 (High)
        claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)
        claude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)
        claude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)
        """)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/developer/repos/Fugue-server", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-pro-orchestrator-neon")
        store.selectAntigravityOrchestratorPlanner(modelID: "gemini-4-neon")
        store.selectAntigravityOrchestratorPlannerEffort("xhigh")
        store.selectAntigravityOrchestratorExecutor(modelID: "gemini-4-hydrogen")
        store.selectAntigravityOrchestratorExecutorEffort("high")
        store.isDarkMode = true
        snapshot(
            AnyView(
                VStack(alignment: .leading, spacing: 12) {
                    DeckModelPickerPopover(store: store, palette: .dark)
                    DeckModelPickerTrigger(store: store, palette: .dark)
                }
                .padding(20)
                .background(DeckPalette.dark.canvasBg)
            ),
            size: NSSize(width: 580, height: 430),
            isDark: true,
            filename: "16-agy-orchestrator-picker-dark.png"
        )
        store.isDarkMode = false
        snapshot(
            AnyView(
                VStack(alignment: .leading, spacing: 12) {
                    DeckModelPickerPopover(store: store, palette: .light)
                    DeckModelPickerTrigger(store: store, palette: .light)
                }
                .padding(20)
                .background(DeckPalette.light.canvasBg)
            ),
            size: NSSize(width: 580, height: 430),
            isDark: false,
            filename: "17-agy-orchestrator-picker-light.png"
        )
        store.activeDraft = nil

        // 7c. ADE New Session + Agent Picker (Official Agent Vector Icons)
        store.isDarkMode = true
        let newDemoSess = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/Users/developer/repos/Fugue-server")
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "13-new-session-agent-picker.png"
        )
        store.closePendingTab(id: newDemoSess.tab.id)

        // 8. Syntax-Colored Workspace File Preview
        store.isDarkMode = true
        store.inspectorTab = .files
        await store.openWorkspaceFile(relPath: "Package.swift")
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "08-files-preview.png"
        )

        // 8b. A clicked path opens the file in the Preview tab, at the line the link named.
        store.openPathInPreview("Sources/FugueDeck/Core/DeckPreview.swift:137")
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "08b-preview-text.png"
        )

        // 8c. A clicked image.
        let demoImage = FileManager.default.currentDirectoryPath + "/Tests/Regression/baselines/activity.png"
        if FileManager.default.fileExists(atPath: demoImage) {
            store.showPreview(.image(path: demoImage))
            snapshot(
                AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
                size: NSSize(width: 1380, height: 860),
                isDark: true,
                filename: "08c-preview-image.png"
            )
        }

        // 8d. A clicked web address.
        store.showPreview(.web(URL(string: "https://example.com")!))
        snapshot(
            AnyView(DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
            size: NSSize(width: 1380, height: 860),
            isDark: true,
            filename: "08d-preview-web.png"
        )
        store.closePreview()

        // 9. Live Real App-Server + Fugue Server Connected State (when audit export requested)
        if auditDir != nil {
            let liveStore = DeckStore(autoStart: true)
            defer { liveStore.shutdownAllTransports() }

            for _ in 0..<25 {
                let appDone = liveStore.appServerRuntimes
                    .filter(\.isAvailable)
                    .allSatisfy { !$0.isConnecting && ($0.isConnected || $0.errorMessage != nil) }
                let localDone = liveStore.hosts
                    .first(where: { $0.id == DeckHostConfig.localMac.id })
                    .map { !$0.isConnecting && ($0.isConnected || $0.errorMessage != nil) } ?? true
                let cliDone = !liveStore.isDiscoveringModels
                if appDone && localDone && cliDone {
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            if let codexRt = liveStore.appServerRuntimes.first(where: { $0.provider == .codex && $0.isConnected }),
               let targetThread = codexRt.threads.first(where: { !$0.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                ?? codexRt.threads.first {
                liveStore.selectAppServerThread(provider: .codex, threadID: targetThread.threadID)
                for _ in 0..<17 {
                    if liveStore.activeTranscript != nil && !liveStore.isRefreshingActiveThread {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            snapshot(
                AnyView(DeckRootView(store: liveStore, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
                size: NSSize(width: 1380, height: 860),
                isDark: true,
                filename: "09-live-real-codex.png"
            )

            // 10. Live Cursor (Grok Build) Discovered Models in Model Picker Popover
            let tempSess = liveStore.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/Users/developer/repos/Fugue-server")
            liveStore.selectProviderModel(agent: .cursor, modelID: "auto")
            liveStore.modelPickerOpen = true
            snapshot(
                AnyView(DeckRootView(store: liveStore, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})),
                size: NSSize(width: 1380, height: 860),
                isDark: true,
                filename: "14-live-cursor-model-picker.png"
            )
            liveStore.modelPickerOpen = false
            liveStore.closePendingTab(id: tempSess.tab.id)
        } else {
            XCTAssertTrue(store.isDemoShowcase)
        }
    }

    // MARK: - Terminal <-> Deck Linkage & Track A Tests

    @MainActor
    func testLocalTranscriptViewFollowsSelectionWithoutSubscribingToThePTY() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(MockLocalControlServer.serverFeatures + ["window_view.v1"])
        server.serverReplies["window.note_view"] = { _ in .success([:]) }
        let session = "session:" + UUID().uuidString
        server.seedSession(id: session, label: "Work", windows: ["one", "two"].map { name in
            .init(id: "window:" + name, label: name, blockID: "block:" + name, programName: "agy",
                  title: "Antigravity", cwd: "/tmp", statusState: nil)
        })
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let host = DeckHostConfig.localMac.id
        await store.connectHost(id: host)
        for id in ["window:one", "window:two"] {
            store.selectThread(hostID: host, sessionID: session, windowID: id)
            for _ in 0..<100 {
                if server.serverCalls("window.note_view").last?["window_id"] as? String == id { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(server.serverCalls("window.note_view").last?["window_id"] as? String, id)
        }
        store.beginDraft()
        for _ in 0..<100 {
            if server.serverCalls("window.note_view").last?["window_id"] == nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let calls = server.serverCalls("window.note_view")
        XCTAssertNil(calls.last?["window_id"])
        XCTAssertEqual(Set(calls.compactMap { $0["view_id"] as? String }).count, 1)
    }

    @MainActor
    func testLocalControlDiscoveryAndAgentFiltering() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }

        server.seedSession(
            id: "session:11111111-1111-1111-1111-111111111111",
            label: "Fugue",
            windows: [
                .init(id: "window:w-claude", label: "Fix Hover", blockID: "block:b-claude", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "working"),
                .init(id: "window:w-zsh", label: "zsh", blockID: "block:b-zsh", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil)
            ]
        )
        server.seedSession(
            id: "session:22222222-2222-2222-2222-222222222222",
            label: "Atlas",
            windows: [
                .init(id: "window:w-agy", label: "Review", blockID: "block:b-agy", programName: "agy", title: "Antigravity", cwd: "/tmp", statusState: "blocked")
            ]
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        let localHost = try XCTUnwrap(store.hosts.first(where: { $0.id == DeckHostConfig.localMac.id }))
        XCTAssertTrue(localHost.isConnected)
        XCTAssertTrue(store.isLinkedToFugueTerminal)
        XCTAssertEqual(localHost.sessions.count, 2)

        let fugueSess = try XCTUnwrap(localHost.sessions.first(where: { $0.label == "Fugue" }))
        XCTAssertEqual(fugueSess.windows.map(\.window_id), ["window:w-claude"], "Deck lists agents only: a plain zsh tab never shows")

        let atlasSess = try XCTUnwrap(localHost.sessions.first(where: { $0.label == "Atlas" }))
        let agyStatus = atlasSess.windows.first?.blocks.first?.statuses.values.first
        XCTAssertEqual(agyStatus?.state, 3, "String 'blocked' status record must map to waiting_for_user (3)")

        let claudeKey = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: fugueSess.session_id, windowID: "window:w-claude")
        XCTAssertEqual(store.threadActivityByKey[claudeKey], .working)
    }

    @MainActor
    func testDeckNewThreadsConsolidatedIntoSingleDeckTerminalSession() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }

        server.seedSession(
            id: "session:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            label: "ExistingWork",
            windows: [
                .init(id: "window:w-work", label: "WorkClaude", blockID: "block:b-work", programName: "claude", title: "Existing Claude", cwd: "/tmp", statusState: "idle")
            ]
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        await store.createThread(hostID: DeckHostConfig.localMac.id, agent: .claude, sessionLabel: "", cwd: "/tmp")
        await store.createThread(hostID: DeckHostConfig.localMac.id, agent: .agy, sessionLabel: "Second Agy", cwd: "/tmp")
        await store.createThread(hostID: DeckHostConfig.localMac.id, agent: .claude, sessionLabel: "Third Claude", cwd: "/tmp")

        let snapshot = server.snapshotSessions()
        XCTAssertEqual(DeckStore.deckTerminalSessionLabel, "Fugue Agents")
        let deckSessions = snapshot.filter { $0.label == "Fugue Agents" }
        XCTAssertEqual(deckSessions.count, 1, "Every thread Fugue Agents creates must live inside ONE Terminal 'Fugue Agents' session")
        XCTAssertEqual(snapshot.count, 2, "ExistingWork + Fugue Agents should be the only two sessions")

        let deckSess = try XCTUnwrap(deckSessions.first)
        XCTAssertEqual(deckSess.windows.count, 3, "Initial empty zsh window must be closed, leaving 3 agent tabs inside 'Fugue Agents'")
        XCTAssertEqual(deckSess.windows.map(\.label), ["Claude · tmp", "Second Agy", "Third Claude"])

        // Made once, on this Mac's server; the Terminal app is never asked.
        XCTAssertEqual(server.serverCalls().filter { $0.method == "session.create" }.count, 1)
        XCTAssertFalse(server.recordedOps.contains { ($0["op"] as? String) == "do" })
    }

    @MainActor
    func testLocalControlFocusRenameCloseAndSend() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }

        server.seedSession(
            id: "session:dddddddd-dddd-dddd-dddd-dddddddddddd",
            label: "Deck",
            windows: [
                .init(id: "window:w-1", label: "Initial Label", blockID: "block:b-1", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
            ],
            captureText: "> 你好\n● Read README.md\n准备就绪。"
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        store.selectThread(
            hostID: DeckHostConfig.localMac.id,
            sessionID: "session:dddddddd-dddd-dddd-dddd-dddddddddddd",
            windowID: "window:w-1"
        )
        XCTAssertTrue(store.canFocusInTerminal(blockID: "block:b-1"))
        await store.refreshActiveBlockDetails()
        XCTAssertTrue(store.activeRawTerminal.contains("准备就绪"))

        // Shown in the Terminal app through the server (`ui.reveal`), with an app running.
        store.terminalAppRunningOverride = { true }
        await store.focusInTerminal(blockID: "block:b-1")
        await store.renameWindow(
            hostID: DeckHostConfig.localMac.id,
            sessionID: "session:dddddddd-dddd-dddd-dddd-dddddddddddd",
            windowID: "window:w-1",
            newLabel: "Renamed Tab"
        )
        store.sendPrompt("run checks")
        store.sendRawInput("\u{03}")
        try? await Task.sleep(nanoseconds: 700_000_000)

        await store.closeWindow(hostID: DeckHostConfig.localMac.id, windowID: "window:w-1")

        let ops = server.recordedOps
        XCTAssertEqual(server.serverCalls().last { $0.method == "ui.reveal" }?.params["block_id"] as? String, "block:b-1")
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "focus" }), "the Terminal app is not asked")
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "window-rename" && ($0["text"] as? String) == "Renamed Tab" }))
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "send" && ($0["text"] as? String) == "run checks" }))
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "send-key" && ($0["text"] as? String) == "enter" }))
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "send-key" && ($0["text"] as? String) == "ctrl+c" }))
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "window-close" && ($0["window"] as? String) == "window:w-1" }))
    }

    /// Codex and TRAE take an Enter that follows typed text within 120 ms as part of a paste (a
    /// newline). Deck sent Enter 35 ms after the text, and TRAE only showed an empty line.
    @MainActor
    func testATerminalPromptsEnterComesWellAfterItsText() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee",
            label: "Work",
            windows: [
                .init(id: "window:w-t", label: "TRAE", blockID: "block:b-t", programName: "traex", title: "TRAE", cwd: "/tmp", statusState: "idle")
            ],
            captureText: "❯ Find and fix a bug in @filename\n  ? for shortcuts"
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee", windowID: "window:w-t")

        store.sendPrompt("Reply with exactly: PONG")
        try? await Task.sleep(nanoseconds: 120_000_000)
        var ops = server.recordedOps
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "send" && ($0["text"] as? String) == "Reply with exactly: PONG" }))
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "send-key" }), "Enter must not follow the text within the paste window")
        try? await Task.sleep(nanoseconds: 500_000_000)
        ops = server.recordedOps
        XCTAssertTrue(ops.contains(where: { ($0["op"] as? String) == "send-key" && ($0["text"] as? String) == "enter" }))
    }

    /// A terminal whose agent asks whether to trust the folder: Deck shows the question with the
    /// agent's own options, sends no prompt into it, and answers with the keys of the option picked.
    @MainActor
    func testATrustScreenIsShownAsACardAndHoldsThePrompt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:ffffffff-ffff-ffff-ffff-ffffffffffff",
            label: "Work",
            windows: [
                .init(id: "window:w-c", label: "Claude", blockID: "block:b-c", programName: "claude", title: "Claude", cwd: "/tmp", statusState: nil)
            ],
            captureText: DeckAgentInterstitialTests.claudeTrust
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:ffffffff-ffff-ffff-ffff-ffffffffffff", windowID: "window:w-c")
        await store.refreshActiveBlockDetails()

        let gate = try XCTUnwrap(store.activeTranscript?.interstitial)
        XCTAssertEqual(gate.kind, .folderTrust)
        XCTAssertNil(store.activeTranscript?.approval)
        XCTAssertEqual(gate.options.map(\.label), ["No, exit", "Yes, I trust this folder"])

        let key = try XCTUnwrap(store.activeThreadKey)
        store.draftsByThread[key] = "fix the tests"
        store.sendComposerMessage()
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.draftsByThread[key], "fix the tests", "the prompt stays in the input box")
        XCTAssertFalse(server.recordedOps.contains(where: { ($0["op"] as? String) == "send" || ($0["op"] as? String) == "send-key" }))

        store.chooseInterstitialOption(gate, index: 1)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let keys = server.recordedOps.filter { ($0["op"] as? String) == "send-key" }.compactMap { $0["text"] as? String }
        XCTAssertEqual(keys, ["down", "enter"])
    }

    /// Switching agents in an existing terminal tab must reuse that tab: same window, same sidebar
    /// row, the earlier conversation kept above the new agent's turns and saved to disk.
    @MainActor
    func testAgentSwitchReplacesAgentInTheSameTerminalTabAndKeepsTheRecord() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        server.seedSession(
            id: sessionID,
            label: "Fugue",
            windows: [
                .init(id: "window:w-1", label: "fix-login", blockID: "block:b-1", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
            ],
            captureText: "> 你好\n● Read README.md\n准备就绪。"
        )
        let historyURL = URL(fileURLWithPath: server.dir).appendingPathComponent("carried-history.json")

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.carriedHistoryStoreURL = historyURL
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()

        let key = try XCTUnwrap(store.activeThreadKey)
        let turnsBefore = try XCTUnwrap(store.activeTranscript?.turns)
        XCTAssertFalse(turnsBefore.isEmpty)
        XCTAssertEqual(store.currentThreadAgentPreset, .claude)

        store.switchComposerAgent(to: .agy)
        XCTAssertNotNil(store.pendingAgentSwitch)
        store.setDraftText("continue with agy", for: store.activeComposerKey)
        store.sendComposerMessage()

        // The switch runs asynchronously; the first prompt goes on agy's command line (`-i`).
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let switched = server.recordedOps.contains(where: { ($0["method"] as? String) == "session.new_split" })
                && server.recordedOps.contains(where: { ($0["method"] as? String) == "block.close" })
            if switched { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let ops = server.recordedOps
        let split = try XCTUnwrap(ops.first(where: { ($0["method"] as? String) == "session.new_split" }))
        let splitArgs = try XCTUnwrap(split["args"] as? [String: Any])
        XCTAssertEqual(splitArgs["anchor_id"] as? String, "block:b-1")
        let layoutBlock = try XCTUnwrap((splitArgs["layout"] as? [String: Any])?["block"] as? [String: Any])
        let command = try XCTUnwrap((layoutBlock["options"] as? [String: Any])?["command"] as? [String])
        XCTAssertEqual(Array(command.prefix(2)), ["/bin/zsh", "-lic"], "an interactive shell keeps the agent in the foreground group")
        let script = try XCTUnwrap(command.last)
        XCTAssertTrue(script.contains("; 'agy'"), "the new agent starts in the same tab: \(script)")
        // Its first prompt (the hand-over with the user's text) on its command line, after `-i`.
        XCTAssertTrue(script.contains("'-i' '") && script.contains("continue with agy"), "its first prompt on its command line: \(script)")
        XCTAssertTrue(script.hasSuffix("; exec /bin/zsh -l"), "a shell takes over when the agent exits, so the tab stays open")
        XCTAssertFalse(script.contains("exec 'agy'"), "exec would close the tab together with the agent")
        XCTAssertTrue(ops.contains(where: {
            ($0["method"] as? String) == "block.close" && (($0["args"] as? [String: Any])?["block_id"] as? String) == "block:b-1"
        }), "the previous agent's block is closed")
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "new" }), "no second tab may be created")
        XCTAssertFalse(ops.contains(where: { ($0["op"] as? String) == "window-close" }), "the tab itself must survive")

        // Terminal side: still one tab, same id and label, now running the new agent.
        let windows = server.snapshotSessions().flatMap(\.windows)
        XCTAssertEqual(windows.map(\.id), ["window:w-1"])
        XCTAssertEqual(windows.first?.label, "fix-login")
        XCTAssertEqual(windows.first?.programName, "agy")

        // Deck side: the same row is selected, and the first prompt is not typed as well.
        XCTAssertEqual(store.activeThreadKey, key)
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertFalse(server.recordedOps.contains(where: { ($0["op"] as? String) == "send" }), "\(server.recordedOps)")

        // The earlier conversation stays with the tab.
        let carried = store.carriedSegments(for: key)
        XCTAssertEqual(carried.count, 1)
        XCTAssertEqual(carried.first?.nextAgentName, DeckAgentPreset.agy.shortName)
        XCTAssertEqual(carried.first?.turns, turnsBefore)

        // And it survives a restart.
        let saveDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: historyURL.path), Date() < saveDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let reloaded = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { reloaded.shutdownAllTransports() }
        reloaded.carriedHistoryStoreURL = historyURL
        reloaded.loadCarriedHistory()
        XCTAssertEqual(reloaded.carriedSegments(for: key), carried)
    }

    /// The Terminal session Fugue Agents files its conversations in: "Fugue Agents", or "Deck"
    /// when Fugue Deck made it before the rename.
    func testTheAgentsSessionIsKnownByEitherName() {
        func session(_ label: String) -> DeckSessionSnapshot {
            DeckSessionSnapshot(session_id: "s", label: label, cwd: "/tmp", active_window_id: nil, revision: 1, windows: [])
        }
        XCTAssertTrue(session("Fugue Agents").isDeckManagedSession)
        XCTAssertTrue(session(" fugue agents ").isDeckManagedSession)
        XCTAssertTrue(session("Deck").isDeckManagedSession)
        XCTAssertFalse(session("Agents").isDeckManagedSession)
        XCTAssertFalse(session("Alpha").isDeckManagedSession)
    }

    /// A session named "Deck" (made by Fugue Deck before the rename) still takes the new
    /// conversations: no second session beside it.
    @MainActor
    func testNewThreadsGoToTheSessionFugueDeckMade() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:dddddddd-dddd-dddd-dddd-dddddddddddd",
            label: "Deck",
            windows: [
                .init(id: "window:w-old", label: "Old Claude", blockID: "block:b-old", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
            ]
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        await store.createThread(hostID: DeckHostConfig.localMac.id, agent: .claude, sessionLabel: "", cwd: "/tmp")

        let snapshot = server.snapshotSessions()
        XCTAssertEqual(snapshot.map(\.label), ["Deck"], "no 'Fugue Agents' session beside the old one")
        XCTAssertEqual(server.serverCalls().filter { $0.method == "session.create" }.count, 0)
        XCTAssertEqual(snapshot.first?.windows.count, 2)
    }

    /// The sidebar lists sessions in the order the Terminal shows them, not in the id order `list` returns.
    @MainActor
    func testSidebarSessionsFollowTheTerminalOrder() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let ids = ["session:aaaa", "session:bbbb", "session:cccc"]
        for (idx, id) in ids.enumerated() {
            server.seedSession(
                id: id,
                label: ["Alpha", "Deck", "Gamma"][idx],
                windows: [.init(id: "window:\(idx)", label: "tab", blockID: "block:\(idx)", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")]
            )
        }
        server.setDisplayOrder(["session:cccc", "session:aaaa", "session:bbbb"])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        let local = try XCTUnwrap(store.hosts.first(where: \.config.isLocal))
        // The local Fugue server, when one is running, contributes sessions of its own.
        let seeded = Set(ids)
        XCTAssertEqual(local.allSessions.filter { seeded.contains($0.session_id) }.map(\.label), ["Gamma", "Alpha", "Deck"])
        XCTAssertEqual(
            local.sessions.filter { seeded.contains($0.session_id) }.map(\.label),
            ["Gamma", "Alpha", "Deck"],
            "the Deck session gets no special place either"
        )
    }

    /// With `FUGUE_DECK_MENU_PROBE` set: right-clicks down the real sidebar, offscreen, and reads
    /// the menus SwiftUI shows (each closed at once), so the drawn menus are checked against the
    /// built ones: a row's or header's own menu where it has one, the background menu elsewhere.
    @MainActor
    func testSidebarContextMenusAsDrawn() async throws {
        guard ProcessInfo.processInfo.environment["FUGUE_DECK_MENU_PROBE"] != nil else { throw XCTSkip("FUGUE_DECK_MENU_PROBE not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setReportsMenuActions(true)
        let devbox = "6A1F0C8E-2B44-4E0B-9A57-0D7A1C2E3F40"
        let old = "9D4B3FB1-5E77-4B3E-AD8A-3AAD4F5B6C73"
        server.seedSession(id: "session:a", label: "alpha", windows: [
            .init(id: "window:a1", label: "one", blockID: "block:a1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle"),
            .init(id: "window:a2", label: "two", blockID: "block:a2", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle"),
        ])
        server.seedSession(
            id: "session:remote-1", label: "wispy-willow",
            windows: [.init(id: "window:w-dev", label: "dev", blockID: "block:b-dev", programName: "claude", title: "Claude Code", cwd: "/home/x", statusState: "idle")],
            hostID: devbox, hostName: "DevBox"
        )
        server.setRemoteHosts([(devbox, "DevBox", "connected"), (old, "Old", "disconnected")])
        server.setWebShellOn(true)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        // A selected tab: the background menu names its session.
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:a", windowID: "window:a1")

        let size = NSSize(width: 300, height: 600)
        let hosting = NSHostingView(rootView: DeckSidebarView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let settle = Date().addingTimeInterval(0.8)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }

        func titles(_ menu: NSMenu) -> [String] {
            menu.items.map { item in
                if item.isSeparatorItem { return "—" }
                if let sub = item.submenu { return item.title + " ▸ [" + titles(sub).joined(separator: ", ") + "]" }
                return item.title + (item.isEnabled ? "" : " (off)")
            }
        }
        var shown: [String]?
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu, menu.supermenu == nil else { return }
            MainActor.assumeIsolated { shown = titles(menu) }
            RunLoop.main.perform(inModes: [.eventTracking, .default, .modalPanel]) { menu.cancelTracking() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        var menus: [(y: CGFloat, items: [String])] = []
        var y: CGFloat = 50
        while y < size.height - 50 {
            shown = nil
            let point = NSPoint(x: 150, y: size.height - y)
            for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            if let shown, menus.last?.items != shown { menus.append((y, shown)) }
            y += 4
        }
        let report = menus.map { "y=\(Int($0.y)): " + $0.items.joined(separator: " | ") }.joined(separator: "\n")
        print("SIDEBAR MENUS\n" + report)
        if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] {
            try report.write(toFile: dir + "/sidebar-menus.txt", atomically: true, encoding: .utf8)
        }
        let firsts = menus.map { $0.items.first ?? "" }
        XCTAssertTrue(firsts.contains("新建会话于 此 Mac"), report)
        XCTAssertTrue(firsts.contains("在会话中新建标签页"), report)
        XCTAssertTrue(firsts.contains("重命名标签页…"), report)
        XCTAssertTrue(firsts.contains("新建会话于 DevBox"), report)
        XCTAssertTrue(firsts.contains("重新连接"), report)
        XCTAssertTrue(firsts.contains("新建标签页"), report)
        // Fugue's Copy Web Shell Link on a tab while Web Shell is on, and the session the
        // background menu's Rename / Close act on, named.
        XCTAssertTrue(menus.contains { $0.items.prefix(3) == ["重命名标签页…", "静音标签页", "复制 Web Shell 链接"] }, report)
        XCTAssertTrue(menus.contains { $0.items.contains("重命名会话「alpha」…") && $0.items.contains("关闭会话「alpha」") }, report)
    }

    /// Deck's sessions on this Mac are made on this Mac's fugue-server (`session.create`, its
    /// first window the agent's, the command wrapped as a Terminal tab runs it), never through the
    /// Terminal app: nothing asks the app to make, focus or rename anything.
    @MainActor
    func testNewSessionsOnThisMacUseTheServersSessionCreate() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:existing-1", label: "Fugue",
            windows: [.init(id: "window:w-1", label: "Claude", blockID: "block:b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")]
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        let created = store.createNewSession(hostID: DeckHostConfig.localMac.id, label: "feature-x", cwd: "/tmp")
        await store.launchAgentInPendingTab(tabID: created.tab.id, agent: .claude)
        let real = try XCTUnwrap(server.snapshotSessions().first { $0.label == "feature-x" })
        XCTAssertTrue(real.id.hasPrefix("session:created-"))
        XCTAssertEqual(real.windows.map(\.programName), ["claude"])
        XCTAssertEqual(store.selectedSessionID, real.id)
        let create = try XCTUnwrap(server.serverCalls().first { $0.method == "session.create" }?.params)
        XCTAssertEqual(create["label"] as? String, "feature-x")
        XCTAssertEqual(create["cwd"] as? String, "/tmp")
        let command = try XCTUnwrap(create["command"] as? [String])
        XCTAssertEqual(Array(command.prefix(2)), ["/bin/zsh", "-lic"], "wrapped: the user's PATH, a shell after the agent")
        XCTAssertTrue(command.last?.contains("'claude'") == true, command.joined(separator: " "))
        // The Terminal app is never asked to make, focus or rename anything.
        XCTAssertFalse(server.recordedOps.contains { ["do", "focus", "rename", "new"].contains($0["op"] as? String ?? "") })
        XCTAssertNil(store.toastMessage.flatMap { $0.contains("失败") ? $0 : nil })
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await condition()
    }

    /// The terminal tab of a Codex/TRAE thread runs the CLI's own UI attached to the server Deck uses.
    @MainActor
    func testLiveLinkedTabCommandAttachesTheTerminalUIToTheSharedAppServer() async throws {
        // Starts the real Codex/TRAE CLIs' app-servers with the user's own config: only when asked for.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_AGENT_CLIS"] == "1",
                          "Set FUGUE_DECK_LIVE_AGENT_CLIS=1 to start the real Codex/TRAE app-servers")
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        var testedAny = false
        for provider in DeckAppServerProvider.allCases where provider.resolveExecutablePath() != nil {
            await store.connectAppServer(provider: provider)
            guard store.appServerRuntime(for: provider)?.isConnected == true else { continue }
            testedAny = true

            let command = store.linkedTabCommand(provider: provider, threadID: "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0000")
            XCTAssertEqual(Array(command.prefix(2)), ["/bin/zsh", "-lic"], "interactive, so the CLI is the tab's foreground program")
            let script = try XCTUnwrap(command.last)
            XCTAssertTrue(script.contains("'--remote' 'ws://127.0.0.1:"), script)
            XCTAssertTrue(script.contains("'resume' '0199aaaa-bbbb-7ccc-8ddd-eeeeffff0000'"), script)
            XCTAssertTrue(script.hasSuffix("exec /bin/zsh -l"), "a shell remains when the UI exits")

            // The script must at least parse; a typo here would leave every thread tab broken.
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/zsh")
            check.arguments = ["-n", "-c", script]
            let err = Pipe()
            check.standardError = err
            try check.run()
            check.waitUntilExit()
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(check.terminationStatus, 0, "zsh rejects the script: \(message)")
        }
        if !testedAny {
            throw XCTSkip("Neither codex nor traex app-server is available")
        }
    }

    /// A Claude Code tab must resolve to its own session log whatever the project path looks like,
    /// and the summary Claude writes when it compacts its context is not part of the conversation.
    func testClaudeLogIsFoundForAnyProjectPathAndCompactionSummariesAreHidden() throws {
        // Claude replaces every character that is not an ASCII letter or digit.
        XCTAssertEqual(DeckLocalTrackAReader.encodeClaudeProjectDir("/Users/demo/repos/shop_monorepo"), "-Users-demo-repos-shop-monorepo")
        XCTAssertEqual(DeckLocalTrackAReader.encodeClaudeProjectDir("/Users/demo/My App.v2/a+b@c"), "-Users-demo-My-App-v2-a-b-c")
        XCTAssertEqual(DeckLocalTrackAReader.encodeClaudeProjectDir("/Users/demo/项目"), "-Users-demo---")
        XCTAssertEqual(DeckLocalTrackAReader.encodeClaudeProjectDir("/Users/demo/a😀b"), "-Users-demo-a--b")

        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/demo/repos/shop_monorepo"
        let sessionID = "56094620-e4d2-42ff-b188-730d94f9dc49"
        let projectDir = home.appendingPathComponent(".claude/projects/-Users-demo-repos-shop-monorepo")
        let sessionsDir = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try #"{"pid":4242,"sessionId":"\#(sessionID)","cwd":"\#(cwd)"}"#
            .write(to: sessionsDir.appendingPathComponent("4242.json"), atomically: true, encoding: .utf8)

        let records = [
            #"{"type":"user","message":{"role":"user","content":"port the MR"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Ported. CI is running."}]}}"#,
            #"{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto"}}"#,
            #"{"type":"user","isVisibleInTranscriptOnly":true,"isCompactSummary":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\n\nSummary:\n1. Primary Request and Intent: ..."}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"This session is being continued from a previous conversation that ran out of context. Summary without the marker."}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"CI finished: all green."}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"merge it"}}"#,
        ]
        let logURL = projectDir.appendingPathComponent("\(sessionID).jsonl")
        try records.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)

        let found = try XCTUnwrap(
            DeckLocalTrackAReader.findClaudeJSONLByPID(pids: [4242], homeDir: home.path),
            "a project path with an underscore must still lead to the session log"
        )
        XCTAssertEqual(found.resolvingSymlinksInPath().path, logURL.resolvingSymlinksInPath().path)

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: found))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .user])
        XCTAssertEqual(turns.first?.text, "port the MR")
        XCTAssertEqual(turns.last?.text, "merge it")
        // The reply before the compaction and the one after it read as one continuous answer.
        XCTAssertTrue(turns[1].text.contains("Ported. CI is running."))
        XCTAssertTrue(turns[1].text.contains("CI finished: all green."))
        XCTAssertFalse(turns.contains(where: { $0.text.contains("This session is being continued") }))

        // While a compaction runs, only the terminal shows it.
        XCTAssertTrue(DeckLocalTrackAReader.terminalShowsCompaction("● done\n\n✻ Compacting conversation… (12s · esc to interrupt)\n\n❯ \n  Opus 5.5 | xhigh"))
        XCTAssertFalse(DeckLocalTrackAReader.terminalShowsCompaction("● done\n❯ \n  Opus 5.5 | xhigh"))
        let scrolledAway = "✻ Compacting conversation…\n" + (0..<30).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertFalse(DeckLocalTrackAReader.terminalShowsCompaction(scrolledAway), "an old line far up the screen is not a compaction in progress")
    }

    /// Antigravity logs Gemini's thought summary (without its bold title) as `thinking`; in a step
    /// that says nothing else it is the step's narration, a remark that splits the calls, as
    /// Gemini's summaries are in Cursor. Beside the step's own words, or as Antigravity's
    /// stand-in, it stays a thought row.
    func testAntigravityGeminiThoughtsNarrateTheirSteps() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\n看一下构建\\n</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","thinking":"I'm thinking through how to approach this.","tool_calls":[{"name":"list_dir","args":{"DirectoryPath":"/w"}}]}
        {"type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","thinking":"Checking task status and comparing application builds for discrepancies in size.","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls build"}},{"name":"view_file","args":{"AbsolutePath":"/w/build.sh"}}]}
        {"type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","thinking":"Examining the build script for installation logic.","tool_calls":[{"name":"view_file","args":{"AbsolutePath":"/w/install.sh"}}]}
        {"type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","thinking":"Drafting the summary.","content":"构建产物一致。"}
        """.write(to: file, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: file))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant])
        XCTAssertEqual(turns[1].steps.map(\.kind), [.thinking, .tool, .commentary, .tool, .tool, .commentary, .tool, .thinking, .text])
        XCTAssertEqual(turns[1].steps[2].text, "Checking task status and comparing application builds for discrepancies in size.")
        let segments = DeckTurnSegment.segments(for: turns[1]).map { segment -> String in
            switch segment {
            case .commentary: return "says"
            case .work(_, let items): return "work:\(items.count)"
            case .text: return "answer"
            }
        }
        XCTAssertEqual(segments, ["work:2", "says", "work:2", "says", "work:2", "answer"])
    }

    func testLocalTrackAParsesRealAntigravityAndClaudeFormats() throws {
        // 1. Open file path hint detection
        let agyHintDB = DeckLocalTrackAReader.extractAgentSessionHint(
            programName: "agy",
            openPaths: ["/Users/demo/.gemini/antigravity-cli/conversations/9a99f8b8-af5d-4c83-8fd1-0a3d79d5d27f.db-wal"]
        )
        XCTAssertEqual(agyHintDB?.agent, "agy")
        XCTAssertEqual(agyHintDB?.sessionID, "9a99f8b8-af5d-4c83-8fd1-0a3d79d5d27f")
        XCTAssertEqual(agyHintDB?.dataDir, "/Users/demo/.gemini/antigravity-cli")

        let agyHintLock = DeckLocalTrackAReader.extractAgentSessionHint(
            programName: "agy",
            openPaths: ["/Users/demo/.gemini/antigravity-cli/presence/abc-123.lock"]
        )
        XCTAssertEqual(agyHintLock?.sessionID, "abc-123")

        let codexHint = DeckLocalTrackAReader.extractAgentSessionHint(
            programName: "codex",
            openPaths: ["/Users/demo/.codex/thread-writer-locks/12345678-1234-1234-1234-123456789012.lock"]
        )
        XCTAssertEqual(codexHint?.agent, "codex")
        XCTAssertEqual(codexHint?.sessionID, "12345678-1234-1234-1234-123456789012")

        // 2. Real Antigravity USER_INPUT + multi-step PLANNER_RESPONSE JSONL parsing
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tracka-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let agyFile = tempRoot.appendingPathComponent("transcript.jsonl")
        let agyContent = """
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\nCheck linkage design\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>\\nThe current local time is: 2026-12-03T10:36:24+08:00.\\n</ADDITIONAL_METADATA>"}
        {"type":"PLANNER_RESPONSE","thinking":"Inspecting LocalControl.swift","tool_calls":[{"name":"read_file","args":{"Path":"\\"Sources/Fugue/LocalControl.swift\\""}}]}
        {"type":"PLANNER_RESPONSE","content":"All socket ops are ready."}
        """
        try agyContent.write(to: agyFile, atomically: true, encoding: .utf8)

        let agyTurns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: agyFile))
        XCTAssertEqual(agyTurns.count, 2)
        XCTAssertEqual(agyTurns[0].kind, .user)
        XCTAssertEqual(agyTurns[0].text, "Check linkage design")
        XCTAssertEqual(agyTurns[1].kind, .assistant)
        XCTAssertEqual(agyTurns[1].thinking, "Inspecting LocalControl.swift")
        XCTAssertEqual(agyTurns[1].tools.count, 1)
        XCTAssertEqual(agyTurns[1].tools[0].name, "read_file")
        XCTAssertEqual(agyTurns[1].tools[0].detail, "Sources/Fugue/LocalControl.swift")
        XCTAssertEqual(agyTurns[1].text, "All socket ops are ready.")

        // 3. Claude JSONL discovery by aiTitle & turn parsing
        let homeDir = tempRoot.appendingPathComponent("home")
        let encoded = DeckLocalTrackAReader.encodeClaudeProjectDir("/Users/demo/proj")
        let claudeDir = homeDir.appendingPathComponent(".claude/projects/\(encoded)")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)

        let olderMatch = claudeDir.appendingPathComponent("sess-old.jsonl")
        let newerOther = claudeDir.appendingPathComponent("sess-new.jsonl")
        try """
        {"type":"user","message":{"content":"<local-command-caveat>ignore</local-command-caveat>"}}
        {"type":"user","message":{"content":"Refactor login flow"}}
        {"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Checking auth"},{"type":"tool_use","name":"Read","input":{"file_path":"Sources/Auth.swift"}}]}}
        {"type":"assistant","message":{"content":[{"type":"text","text":"Updated login middleware."}]}}
        {"type":"ai-title","aiTitle":"Refactor Login"}
        """.write(to: olderMatch, atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.03)
        try """
        {"type":"user","message":{"content":"Unrelated prompt"}}
        {"type":"ai-title","aiTitle":"Other Task"}
        """.write(to: newerOther, atomically: true, encoding: .utf8)

        let found = DeckLocalTrackAReader.findClaudeJSONL(cwd: "/Users/demo/proj", title: "✳ Refactor Login", homeDir: homeDir.path)
        XCTAssertEqual(found?.lastPathComponent, "sess-old.jsonl")

        let claudeTurns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: olderMatch))
        XCTAssertEqual(claudeTurns.count, 2)
        XCTAssertEqual(claudeTurns[0].text, "Refactor login flow")
        XCTAssertEqual(claudeTurns[1].thinking, "Checking auth")
        XCTAssertEqual(claudeTurns[1].tools.first?.detail, "Sources/Auth.swift")
        XCTAssertEqual(claudeTurns[1].text, "Updated login middleware.")
    }

    @MainActor
    func testAppServerLinkedTabDedupAndSync() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        let thread = DeckAppServerThreadSummary(
            provider: .codex,
            threadID: "12345678-aaaa-bbbb-cccc-123456789012",
            name: "Fix RPC",
            preview: "Fix RPC",
            cwd: "/tmp",
            model: "gpt-6.2-sol",
            updatedAt: Date().timeIntervalSince1970,
            statusType: "idle"
        )
        let historicalThread = DeckAppServerThreadSummary(
            provider: .codex,
            threadID: "99999999-aaaa-bbbb-cccc-123456789012",
            name: "Old Unlinked History",
            preview: "Old history",
            cwd: "/tmp",
            model: "gpt-6.2-sol",
            updatedAt: Date().timeIntervalSince1970 - 600,
            statusType: "idle"
        )
        store.appServerRuntimes = [
            DeckAppServerRuntime(
                provider: .codex,
                executablePath: "/usr/bin/true",
                isAvailable: true,
                isConnected: true,
                threads: [thread, historicalThread]
            )
        ]

        // Historical unlinked App-Server threads must NOT populate the Terminal-aligned session list
        XCTAssertTrue(store.linkedAppServerThreadsForDeckSession.isEmpty)
        XCTAssertFalse(store.allUnifiedThreads.contains(where: { $0.id == historicalThread.id }))

        let link1 = await store.ensureLinkedTerminalTabForAppServerThread(
            provider: .codex,
            threadID: thread.threadID,
            cwd: "/tmp",
            title: "Fix RPC"
        )
        let link2 = await store.ensureLinkedTerminalTabForAppServerThread(
            provider: .codex,
            threadID: thread.threadID,
            cwd: "/tmp",
            title: "Fix RPC"
        )
        XCTAssertNotNil(link1)
        XCTAssertEqual(link1, link2, "Linking the same App-Server thread twice must reuse its tab")

        let snapshot = server.snapshotSessions()
        XCTAssertEqual(snapshot.filter { $0.label == "Fugue Agents" }.count, 1)
        XCTAssertEqual(snapshot.first?.windows.count, 1)
        XCTAssertEqual(snapshot.first?.windows.first?.label, "Fix RPC")

        store.selectAppServerThread(provider: .codex, threadID: thread.threadID)
        XCTAssertTrue(store.activeThreadHasBottomTerminal)
        XCTAssertEqual(store.linkedAppServerThreadsForDeckSession.map(\.threadID), [thread.threadID])
        XCTAssertTrue(store.allUnifiedThreads.contains(where: { $0.id == thread.id }))
        XCTAssertFalse(store.allUnifiedThreads.contains(where: { $0.id == historicalThread.id }))

        store.terminalAppRunningOverride = { true }
        await store.focusInTerminal(blockID: link1?.blockID ?? "")
        XCTAssertEqual(server.serverCalls().last { $0.method == "ui.reveal" }?.params["block_id"] as? String, link1?.blockID)
        XCTAssertEqual(link1?.socketPath, deckThisMacServerLinkSocket, "the tab is on this Mac's server")
    }

    @MainActor
    func testADENewSessionNewTabLifecycleAndMaterialization() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:existing-1",
            label: "Fugue",
            windows: [
                .init(id: "w-1", label: "Claude", blockID: "b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")
            ]
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)

        // 1. Create a new ADE Session -> produces random valid slug + 1 active pending tab opening Agent Picker
        let created1 = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/tmp")
        XCTAssertTrue(DeckWorkspaceSlug.isValidDefault(created1.session.label))
        XCTAssertEqual(store.pendingSessions.count, 1)
        XCTAssertEqual(store.pendingTabs.count, 1)
        XCTAssertEqual(store.selectedPendingTabID, created1.tab.id)
        XCTAssertFalse(store.hasActiveThread)
        XCTAssertEqual(store.activeComposerKey, "pending-tab::\(created1.tab.id)")

        // Rename pending session in-place
        await store.renameSession(hostID: DeckHostConfig.localMac.id, sessionID: created1.session.id, newLabel: "feature-auth")
        XCTAssertEqual(store.pendingSessions.first(where: { $0.id == created1.session.id })?.label, "feature-auth")

        // Create a second pending tab inside the pending session and verify per-tab draft isolation
        let siblingTab = store.createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: created1.session.id, cwd: "/tmp")
        XCTAssertEqual(store.selectedPendingTabID, siblingTab.id)
        store.setDraftText("draft-two", for: store.activeComposerKey)
        store.selectPendingTab(id: created1.tab.id)
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), "")
        store.setDraftText("draft-one", for: store.activeComposerKey)

        // Close sibling tab and re-create a sibling tab before materialization
        store.closePendingTab(id: siblingTab.id)
        XCTAssertEqual(store.pendingTabs.count, 1)
        let siblingTab2 = store.createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: created1.session.id, cwd: "/tmp")
        store.selectPendingTab(id: created1.tab.id)

        // 2. Materializing first tab as Claude in pending session must create real session "feature-auth",
        //    close the initial blank zsh window, and migrate siblingTab2 to the real session_id.
        await store.launchAgentInPendingTab(tabID: created1.tab.id, agent: .claude)
        XCTAssertTrue(store.pendingSessions.isEmpty)
        XCTAssertNil(store.selectedPendingTabID)
        XCTAssertEqual(store.selectedWindow?.blocks.first?.program_name, "claude")

        let afterMat = server.snapshotSessions()
        let realCreatedSess = try XCTUnwrap(afterMat.first(where: { $0.label == "feature-auth" }))
        XCTAssertEqual(realCreatedSess.windows.count, 1, "Initial blank shell window must be closed")
        XCTAssertEqual(realCreatedSess.windows.first?.programName, "claude")
        XCTAssertEqual(siblingTab2.id, store.pendingTabs.first?.id)
        XCTAssertEqual(store.pendingTabs.first?.sessionID, realCreatedSess.id, "Remaining pending tabs migrate to materialized session_id")

        // 3. Create new Tab in an already-existing real session & materialize as Antigravity (agy)
        let newTabInExisting = store.createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: "session:existing-1", cwd: "/tmp")
        XCTAssertEqual(store.selectedPendingTabID, newTabInExisting.id)
        await store.launchAgentInPendingTab(tabID: newTabInExisting.id, agent: .agy)
        let existingAfter = server.snapshotSessions().first(where: { $0.id == "session:existing-1" })
        XCTAssertEqual(existingAfter?.windows.count, 2)
        XCTAssertTrue(existingAfter?.windows.contains(where: { $0.programName == "agy" }) ?? false)

        // 4. App-Server linked tab respects explicit targetSessionID
        store.appServerRuntimes = [
            DeckAppServerRuntime(
                provider: .codex,
                executablePath: "/usr/bin/true",
                isAvailable: true,
                isConnected: true,
                threads: [
                    DeckAppServerThreadSummary(
                        provider: .codex,
                        threadID: "codex-target-sess-1",
                        name: "Scoped Tab",
                        preview: "Scoped Tab",
                        cwd: "/tmp",
                        updatedAt: Date().timeIntervalSince1970,
                        statusType: "idle"
                    )
                ]
            )
        ]
        let link = await store.ensureLinkedTerminalTabForAppServerThread(
            provider: .codex,
            threadID: "codex-target-sess-1",
            cwd: "/tmp",
            title: "Scoped Tab",
            targetSessionID: realCreatedSess.id
        )
        XCTAssertEqual(link?.sessionID, realCreatedSess.id)
        XCTAssertEqual(
            store.linkedAppServerThreads(forSessionID: realCreatedSess.id, isDeckSession: false).map(\.threadID),
            ["codex-target-sess-1"]
        )

        // 5. Rename and close real session via LocalControl
        await store.renameSession(hostID: DeckHostConfig.localMac.id, sessionID: realCreatedSess.id, newLabel: "feature-auth-v2")
        XCTAssertEqual(server.snapshotSessions().first(where: { $0.id == realCreatedSess.id })?.label, "feature-auth-v2")

        await store.closeSession(hostID: DeckHostConfig.localMac.id, sessionID: realCreatedSess.id)
        XCTAssertFalse(server.snapshotSessions().contains(where: { $0.id == realCreatedSess.id }))
        XCTAssertFalse(store.pendingTabs.contains(where: { $0.sessionID == realCreatedSess.id }))
    }

    func testOfficialAgentIconsLoadFromBundleAndRender() throws {
        for brand in DeckAgentBrand.allCases {
            for isDark in [true, false] {
                let tileImg = DeckAgentIconRenderer.image(for: brand, style: .tile, size: 36, isDark: isDark)
                let glyphImg = DeckAgentIconRenderer.image(for: brand, style: .glyph, size: 16, isDark: isDark)
                XCTAssertNotNil(tileImg, "Expected bundled PDF tile icon for \(brand.rawValue) dark=\(isDark)")
                XCTAssertNotNil(glyphImg, "Expected bundled PDF glyph icon for \(brand.rawValue) dark=\(isDark)")
                XCTAssertGreaterThan(tileImg?.size.width ?? 0, 0)
                XCTAssertGreaterThan(glyphImg?.size.width ?? 0, 0)
            }
        }
        for isDark in [true, false] {
            let termTile = DeckAgentIconRenderer.terminalTileImage(size: 20, isDark: isDark)
            XCTAssertEqual(termTile.size.width, 20)
            XCTAssertEqual(termTile.size.height, 20)
        }
    }

    /// A Claude terminal tab shows the model its answers came from (Default, or a `/model`
    /// typed in the terminal, resolved), as the list names it, not "Default".
    func testAClaudeTabShowsTheModelItsAnswersCameFrom() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("claude-model-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        try [
            #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","model":"claude-sonnet-5-5","content":[{"type":"text","text":"Hello."}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"again"}}"#,
            #"{"type":"assistant","effort":"xhigh","message":{"role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"Hi again."}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"No response requested."}]}}"#,
        ].joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.last(where: { $0.model != nil })?.model, "claude-opus-5-5")
        XCTAssertEqual(turns.last(where: { $0.effort != nil })?.effort, "xhigh")

        let model = { (id: String, name: String) in
            DeckAppServerModel(id: id, model: id == "default" ? "" : id, displayName: name, description: "", supportedEfforts: [], isDefault: id == "default")
        }
        let catalog = [model("default", "Default (Opus 5.5)"), model("opus", "Opus 5.5"), model("sonnet", "Sonnet 5.5"),
                       model("claude-opus-5", "Opus 5")]
        XCTAssertEqual(DeckStore.claudeModelID(answering: turns, catalog: catalog), "opus")
        XCTAssertEqual(DeckStore.claudeModelID(answering: [DeckTranscriptTurn(id: "a", kind: .assistant, text: "")], catalog: catalog), nil)
        var older = turns
        older[older.count - 1].model = "claude-opus-5"
        XCTAssertEqual(DeckStore.claudeModelID(answering: older, catalog: catalog), "claude-opus-5")
        older[older.count - 1].model = "claude-opus-4-1"
        XCTAssertEqual(DeckStore.claudeModelID(answering: older, catalog: catalog), "claude-opus-4-1", "not the opus alias")
        XCTAssertEqual(DeckModelCatalog.claudeDisplayName(forModelID: "claude-opus-4-1"), "Opus 4.1")
        XCTAssertEqual(DeckModelCatalog.claudeDisplayName(forModelID: "claude-haiku-4-5-20251001"), "Haiku 4.5")
        XCTAssertEqual(DeckModelCatalog.claudeDisplayName(forModelID: "claude-opus-5-5[1m]"), "Opus 5.5")
    }

    func testModelCatalogParsersForAllSixAgents() throws {
        // 1. Claude stream-json list_models control_response
        let claudeOut = """
        {"type":"control_response","response":{"subtype":"success","request_id":"req_models_1","response":{"models":[{"value":"default","displayName":"Default (recommended)","description":"Opus 5.5 · Everyday","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},{"value":"claude-sonnet-5-5","displayName":"Sonnet 5.5","description":"Balanced","supportsEffort":true,"supportedEffortLevels":["low","medium","high"]}]}}}
        """
        let claudeModels = DeckModelCatalog.parseClaudeListModels(output: claudeOut)
        XCTAssertEqual(claudeModels.count, 2)
        XCTAssertEqual(claudeModels[0].id, "default")
        XCTAssertEqual(claudeModels[0].model, "")
        XCTAssertTrue(claudeModels[0].isDefault)
        XCTAssertEqual(claudeModels[0].supportedEfforts.map(\.effort), ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(claudeModels[1].model, "claude-sonnet-5-5")
        // Default says which model it stands for.
        XCTAssertEqual(claudeModels[0].displayName, "Default (Opus 5.5)")

        // 2. Codex debug models --bundled (filters visibility == hide)
        let codexJSON = """
        {"models":[{"slug":"gpt-6-astra","display_name":"GPT-6-Astra","description":"Frontier","default_reasoning_level":"high","visibility":"list","supported_reasoning_levels":[{"effort":"low","description":"Fast"},{"effort":"high","description":"Deep"},{"effort":"xhigh","description":"Extra"}]},{"slug":"secret-internal","display_name":"Secret","visibility":"hide"}]}
        """
        let codexModels = DeckModelCatalog.parseCodexBundledModels(data: Data(codexJSON.utf8))
        XCTAssertEqual(codexModels.map(\.model), ["gpt-6-astra"])
        XCTAssertEqual(codexModels.first?.supportedEfforts.map(\.effort), ["low", "high", "xhigh"])
        XCTAssertEqual(codexModels.first?.defaultEffort, "high")

        // 3. TRAE models --json (canonical `name`, `real_name` fallback display)
        let traeJSON = """
        [{"name":"Seed-Evolving","config_name":"Doubao-Seed-Evolving","description":"1000K context"},{"name":"GPT-6.2-Astra","real_name":"GPT 6.2 Astra","description":"Frontier"}]
        """
        let traeModels = DeckModelCatalog.parseTraexModels(data: Data(traeJSON.utf8))
        XCTAssertEqual(traeModels.map(\.model), ["Seed-Evolving", "GPT-6.2-Astra"])
        XCTAssertEqual(traeModels[1].displayName, "GPT 6.2 Astra")

        // 4. Antigravity `agy models` (groups variant suffixes, keeps Qwen Max intact, collapses Orchestrator rows)
        let agyOut = """
        Fetching available models...
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
        gemini-4-neon-low\tGemini 4 Neon (Low)
        qwen-max\tQwen Max
        gemini-pro-orchestrator-neon\tOrchestrator (Neon)
        gemini-pro-orchestrator\tOrchestrator (Carbon)
        gemini-pro-orchestrator-argon\tOrchestrator (Argon)
        """
        let agyModels = DeckModelCatalog.parseAntigravityModels(output: agyOut)
        XCTAssertEqual(agyModels.map(\.model), ["gemini-4-neon", "qwen-max", "gemini-pro-orchestrator-neon"])
        XCTAssertEqual(agyModels[0].displayName, "Gemini 4 Neon")
        XCTAssertEqual(agyModels[0].supportedEfforts.map(\.effort), ["low", "high", "xhigh"])
        XCTAssertEqual(agyModels[1].supportedEfforts.count, 0, "qwen-max must not be stripped into qwen + max")
        XCTAssertEqual(agyModels[2].displayName, "Orchestrator")
        XCTAssertTrue(DeckModelCatalog.isAntigravityOrchestratorModel("gemini-pro-orchestrator-neon"))
        XCTAssertTrue(DeckModelCatalog.antigravityAcceptsEffortFlag(forModel: "gemini-4-neon"))
        XCTAssertFalse(DeckModelCatalog.antigravityAcceptsEffortFlag(forModel: "gemini-pro-orchestrator"))
        XCTAssertFalse(DeckModelCatalog.antigravityAcceptsEffortFlag(forModel: "gemini-4-neon-high"))

        // 5. Cursor `cursor-agent models` (its CLI calls itself Grok Build; its list has Grok models)
        let cursorOut = "Available models\n\nauto - Auto (default)\ngrok-4.7-low-fast - Grok 4.7  Low Fast\u{200B}\u{200B}\ncomposer-2.5 - Composer 2.5\n"
        let cursorModels = DeckModelCatalog.parseCursorModels(output: cursorOut)
        XCTAssertEqual(cursorModels.map(\.model), ["auto", "grok-4.7-low-fast", "composer-2.5"])
        XCTAssertEqual(cursorModels[1].displayName, "Grok 4.7 Low Fast")
    }

    @MainActor
    func testDiscoveredModelsPopulatePickerAndCLILaunchArgs() throws {
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        store.loadDemoShowcase()

        store.discoveredModelsByAgent[.agy] = DeckModelCatalog.parseAntigravityModels(output: """
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-pro-orchestrator\tOrchestrator (Carbon)
        """)
        store.discoveredModelsByAgent[.cursor] = DeckModelCatalog.parseCursorModels(
            output: "Available models\n\nauto - Auto (default)\ngrok-4.7-low-fast - Grok 4.7 Low Fast\ncomposer-2.5 - Composer 2.5\n"
        )
        store.discoveredModelsByAgent[.claude] = DeckModelCatalog.parseClaudeListModels(output: """
        {"models":[{"value":"claude-opus-5-5","displayName":"Opus 5.5","supportedEffortLevels":["low","medium","high","xhigh"]}]}
        """)

        let agyItems = store.modelsForPicker(agent: .agy)
        XCTAssertEqual(agyItems.map(\.modelID), ["gemini-4-neon", "gemini-pro-orchestrator"])

        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-4-neon")
        store.selectComposerEffort("high")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-4-neon")
        XCTAssertEqual(store.effectiveComposerSupportedEfforts.map(\.effort), ["medium", "high"])
        XCTAssertEqual(store.effectiveComposerEffort, "high")

        let cursorItems = store.modelsForPicker(agent: .cursor)
        XCTAssertEqual(cursorItems.map(\.modelID), ["auto", "grok-4.7-low-fast", "composer-2.5"])

        store.selectProviderModel(agent: .cursor, modelID: "grok-4.7-low-fast")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "grok-4.7-low-fast")
        XCTAssertEqual(store.effectiveComposerSupportedEfforts.map(\.effort), [], "Cursor names effort in the model id")

        // CLI launch arg builder across all 6 agents
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .claude, modelID: "claude-opus-5-5", effort: "xhigh"),
            ["claude", "--model", "claude-opus-5-5", "--effort", "xhigh"]
        )
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .agy, modelID: "gemini-4-neon", effort: "high"),
            ["agy", "--model", "gemini-4-neon", "--effort", "high"]
        )
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .agy, modelID: "gemini-pro-orchestrator", effort: "high"),
            ["agy", "--model", "gemini-pro-orchestrator"]
        )
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .trae, modelID: "Seed-Evolving", effort: "high"),
            ["traex", "-c", "check_for_update_on_startup=false", "-m", "Seed-Evolving"]
        )
        // "Grok Build" is Cursor's CLI: it starts as `cursor-agent`, never `grok`.
        XCTAssertEqual(
            DeckModelCatalog.cliLaunchArguments(agent: .cursor, modelID: "grok-4.7-low-fast", effort: "xhigh"),
            ["cursor-agent", "--model", "grok-4.7-low-fast"]
        )
    }

    @MainActor
    func testAntigravityOrchestratorSettingsAndRoleSelection() throws {
        let fullAgyOutput = """
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        gemini-4-neon-low\tGemini 4 Neon (Low)
        gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
        gemini-4-carbon-high\tGemini 4 Carbon (High)
        gemini-4-carbon-low\tGemini 4 Carbon (Low)
        gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)
        gemini-4-hydrogen-xhigh\tGemini 4 Hydrogen (XHigh)
        gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)
        gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)
        gemini-pro-orchestrator-neon\tOrchestrator (Neon)
        gemini-pro-orchestrator\tOrchestrator (Carbon)
        gemini-pro-orchestrator-argon\tOrchestrator (Argon)
        claude-opus-5-5-low\tClaude Opus 5.5 (Low)
        claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)
        claude-opus-5-5-high\tClaude Opus 5.5 (High)
        claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)
        claude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)
        claude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)
        """
        let catalog = DeckModelCatalog.parseAntigravityModels(output: fullAgyOutput)

        // All Orchestrator variants collapse into one unified `Orchestrator` row
        let orchRows = catalog.filter { DeckModelCatalog.isAntigravityOrchestratorModel($0.model) }
        XCTAssertEqual(orchRows.count, 1)
        XCTAssertEqual(orchRows.first?.model, "gemini-pro-orchestrator-neon")
        XCTAssertEqual(orchRows.first?.displayName, "Orchestrator")

        // Official Planner & Executor candidate pools
        let planners = DeckModelCatalog.antigravityOrchestratorPlannerModels(from: catalog)
        let executors = DeckModelCatalog.antigravityOrchestratorExecutorModels(from: catalog)
        XCTAssertEqual(planners.map(\.model), ["gemini-4-neon", "gemini-4-carbon", "claude-opus-5-5"])
        XCTAssertEqual(executors.map(\.model), ["gemini-4-hydrogen", "gemini-4-neon", "claude-sonnet-5-5"])

        // Loading `~/.gemini/antigravity-cli/settings.json` format (display labels)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-deck-agy-orch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsFile = tempDir.appendingPathComponent("settings.json")
        let settingsPayload = """
        {
          "model": "Gemini 4 Neon (XHigh)",
          "orchestrator": {
            "planner": "Gemini 4 Neon (XHigh)",
            "executor": "Gemini 4 Hydrogen (Medium)"
          }
        }
        """
        try settingsPayload.write(to: settingsFile, atomically: true, encoding: .utf8)

        let loaded = DeckModelCatalog.loadAntigravityOrchestratorSettings(
            fromSettingsPath: settingsFile.path,
            catalog: catalog
        )
        XCTAssertEqual(loaded.plannerModelID, "gemini-4-neon")
        XCTAssertEqual(loaded.plannerEffort, "xhigh")
        XCTAssertEqual(loaded.executorModelID, "gemini-4-hydrogen")
        XCTAssertEqual(loaded.executorEffort, "medium")

        // Store state & automatic effort reconciliation when switching Planner Neon (xhigh) -> Carbon (max=high)
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        store.loadDemoShowcase()
        store.discoveredModelsByAgent[.agy] = catalog
        store.antigravityOrchestratorConfig = loaded

        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-pro-orchestrator-neon")
        XCTAssertTrue(store.isEffectiveComposerAntigravityOrchestrator)
        XCTAssertEqual(store.effectiveAntigravityOrchestratorConfig.plannerEffort, "xhigh")

        // Switch Planner to Carbon (no xhigh tier) -> falls back to `high` per agy v1.5.15
        store.selectAntigravityOrchestratorPlanner(modelID: "gemini-4-carbon")
        XCTAssertEqual(store.effectiveAntigravityOrchestratorConfig.plannerModelID, "gemini-4-carbon")
        XCTAssertEqual(store.effectiveAntigravityOrchestratorConfig.plannerEffort, "high")

        // Two-phase CLI args with Carbon Planner + Hydrogen Medium Executor (NO `--effort` flag!)
        let carbonArgs = DeckModelCatalog.cliLaunchArguments(
            agent: .agy,
            modelID: "gemini-pro-orchestrator-neon",
            effort: "high",
            antigravityOrchestrator: store.effectiveAntigravityOrchestratorConfig,
            antigravityCatalog: catalog
        )
        XCTAssertEqual(carbonArgs, [
            "agy",
            "--model", "gemini-pro-orchestrator",
            "--settings", "{\"orchestrator\":{\"executor\":\"Gemini 4 Hydrogen (Medium)\",\"planner\":\"Gemini 4 Carbon (High)\"}}"
        ])
        XCTAssertFalse(carbonArgs.contains("--effort"))

        // Two-phase CLI args with Claude Opus 5.5 High + Claude Sonnet 5.5 Low
        store.selectAntigravityOrchestratorPlanner(modelID: "claude-opus-5-5")
        store.selectAntigravityOrchestratorPlannerEffort("high")
        store.selectAntigravityOrchestratorExecutor(modelID: "claude-sonnet-5-5")
        store.selectAntigravityOrchestratorExecutorEffort("low")
        let claudePairArgs = DeckModelCatalog.cliLaunchArguments(
            agent: .agy,
            modelID: "gemini-pro-orchestrator-neon",
            effort: nil,
            antigravityOrchestrator: store.effectiveAntigravityOrchestratorConfig,
            antigravityCatalog: catalog
        )
        XCTAssertEqual(claudePairArgs, [
            "agy",
            "--model", "gemini-pro-orchestrator-neon",
            "--settings", "{\"orchestrator\":{\"executor\":\"Claude Sonnet 5.5 (Low)\",\"planner\":\"Claude Opus 5.5 (High)\"}}"
        ])

        // Same model + same effort (`agy v1.5.17`) -> runs single-agent directly while keeping `--settings`
        store.selectAntigravityOrchestratorPlanner(modelID: "gemini-4-neon")
        store.selectAntigravityOrchestratorPlannerEffort("xhigh")
        store.selectAntigravityOrchestratorExecutor(modelID: "gemini-4-neon")
        store.selectAntigravityOrchestratorExecutorEffort("xhigh")
        XCTAssertTrue(store.effectiveAntigravityOrchestratorConfig.isSingleAgentEquivalent)
        let singleAgentArgs = DeckModelCatalog.cliLaunchArguments(
            agent: .agy,
            modelID: "gemini-pro-orchestrator-neon",
            effort: nil,
            antigravityOrchestrator: store.effectiveAntigravityOrchestratorConfig,
            antigravityCatalog: catalog
        )
        XCTAssertEqual(singleAgentArgs, [
            "agy",
            "--model", "gemini-4-neon",
            "--effort", "xhigh",
            "--settings", "{\"orchestrator\":{\"executor\":\"Gemini 4 Neon (XHigh)\",\"planner\":\"Gemini 4 Neon (XHigh)\"}}"
        ])

        // Same model family + DIFFERENT efforts (`agy v1.5.17`) -> stays two-phase plan-and-execute!
        store.selectAntigravityOrchestratorExecutorEffort("low")
        XCTAssertFalse(store.effectiveAntigravityOrchestratorConfig.isSingleAgentEquivalent)
        let neonTwoPhaseArgs = DeckModelCatalog.cliLaunchArguments(
            agent: .agy,
            modelID: "gemini-pro-orchestrator-neon",
            effort: nil,
            antigravityOrchestrator: store.effectiveAntigravityOrchestratorConfig,
            antigravityCatalog: catalog
        )
        XCTAssertEqual(neonTwoPhaseArgs, [
            "agy",
            "--model", "gemini-pro-orchestrator-neon",
            "--settings", "{\"orchestrator\":{\"executor\":\"Gemini 4 Neon (Low)\",\"planner\":\"Gemini 4 Neon (XHigh)\"}}"
        ])
    }

    // MARK: - Conversation scroll memory

    private func scrollMemoryTranscript(turnCount: Int, lastText: String = "final answer") -> DeckStructuredTranscript {
        var turns: [DeckTranscriptTurn] = []
        for idx in 0..<turnCount {
            let isUser = idx % 2 == 0
            // Row heights vary a lot, as in real conversations, so the lazy stack's height
            // estimates for unrealized rows are wrong and a pixel offset alone is not enough.
            let lineCount = 1 + (idx * 7) % 23
            let body = (0..<lineCount).map { "turn \(idx) line \($0): the quick brown fox jumps over the lazy dog" }
                .joined(separator: "\n\n")
            turns.append(DeckTranscriptTurn(id: "t-\(idx)", kind: isUser ? .user : .assistant, text: body))
        }
        turns.append(DeckTranscriptTurn(id: "t-last", kind: .assistant, text: lastText))
        return DeckStructuredTranscript(
            agent_name: "Codex",
            activity: .idle,
            source: "app_server",
            source_path: nil,
            approval: nil,
            turns: turns,
            viewport_tail: ""
        )
    }

    func testTabSwitchScrollActionDefaultsToBottomUnlessUnchangedAndScrolledAway() {
        let base = scrollMemoryTranscript(turnCount: 4)
        let sig = DeckTranscriptContentSignature(transcript: base)

        XCTAssertEqual(DeckTranscriptContentSignature(transcript: nil), .empty)
        XCTAssertEqual(sig, DeckTranscriptContentSignature(transcript: base))

        // First visit: no bookmark, show the latest message.
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(bookmark: nil, currentSignature: sig),
            .scrollToBottom
        )
        // The tab was left at the bottom.
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(
                bookmark: DeckThreadScrollBookmark(isPinnedToBottom: true, offsetY: 900, contentSignature: sig),
                currentSignature: sig
            ),
            .scrollToBottom
        )
        // The tab was scrolled elsewhere and nothing changed since: return to the same turn.
        let away = DeckThreadScrollBookmark(
            isPinnedToBottom: false,
            offsetY: 240,
            anchorTurnID: "t-2",
            anchorOffset: 18,
            contentSignature: sig
        )
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(bookmark: away, currentSignature: sig),
            .restoreAnchor(turnID: "t-2", offset: 18, fallbackOffsetY: 240)
        )
        // Without a known turn the raw offset is the fallback.
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(
                bookmark: DeckThreadScrollBookmark(isPinnedToBottom: false, offsetY: 240, contentSignature: sig),
                currentSignature: sig
            ),
            .restoreOffset(240)
        )

        // Scrolled elsewhere, but a new turn arrived while away.
        var withNewTurn = base
        withNewTurn.turns.append(DeckTranscriptTurn(id: "t-new", kind: .user, text: "next"))
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(
                bookmark: away,
                currentSignature: DeckTranscriptContentSignature(transcript: withNewTurn)
            ),
            .scrollToBottom
        )

        // Scrolled elsewhere, but the last turn kept streaming text.
        let streamed = scrollMemoryTranscript(turnCount: 4, lastText: "final answer, continued")
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(
                bookmark: away,
                currentSignature: DeckTranscriptContentSignature(transcript: streamed)
            ),
            .scrollToBottom
        )

        // Scrolled elsewhere, but the last turn gained a thinking step and a tool call.
        var withSteps = base
        withSteps.turns[withSteps.turns.count - 1].steps = [
            DeckTimelineStep(id: "s1", kind: .thinking, text: "weighing options"),
            DeckTimelineStep(id: "s2", kind: .tool, tool: DeckToolSummary(name: "run_command", detail: "ls"))
        ]
        let stepsSig = DeckTranscriptContentSignature(transcript: withSteps)
        XCTAssertNotEqual(stepsSig, sig)
        XCTAssertEqual(
            DeckStore.resolveTabSwitchScrollAction(bookmark: away, currentSignature: stepsSig),
            .scrollToBottom
        )

        // The output of the running tool counts as an update too.
        var withToolOutput = withSteps
        withToolOutput.turns[withToolOutput.turns.count - 1].steps[1].tool?.output = "README.md"
        XCTAssertNotEqual(DeckTranscriptContentSignature(transcript: withToolOutput), stepsSig)
    }

    /// "显示其余 N 行" on a long diff at the end of the conversation: the rest opens below what
    /// is on screen, which stays where it was.
    @MainActor
    func testShowingTheRestOfADiffKeepsWhatIsOnScreenInPlace() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "diff-a")
        var tr = scrollMemoryTranscript(turnCount: 20)
        let content = (1...80).map { "let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let edit = DeckToolSummary(name: "Write", detail: "Sources/App/Values.swift", fileChanges: [
            DeckToolFileChange.added(path: "Sources/App/Values.swift", content: content)
        ])
        tr.turns[tr.turns.count - 1] = DeckTranscriptTurn(
            id: "t-last", kind: .assistant, text: "",
            steps: [DeckTimelineStep(id: "edit-1", kind: .tool, tool: edit)]
        )
        store.appServerTranscripts[key] = tr
        store.selectAppServerThread(provider: .codex, threadID: "diff-a")

        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        settleScrolling(in: hosting, minimum: 0.8)

        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        let doc = try XCTUnwrap(sv.documentView)
        func rowTopOnScreen() throws -> CGFloat {
            var anchors: [DeckTurnAnchorNSView] = []
            func collect(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(collect)
            }
            collect(doc)
            let anchor = try XCTUnwrap(anchors.first { $0.turnID == "t-last" })
            let rect = anchor.convert(anchor.bounds, to: doc)
            let visible = sv.contentView.documentVisibleRect
            return doc.isFlipped ? rect.minY - visible.minY : visible.maxY - rect.maxY
        }

        // The link is the only accent-coloured text near the bottom of the window. Accent blue
        // stands above both red and green: blue less red alone also caught the added lines' green
        // "+" signs, which read back as (0.01, 0.69, 0.36) in some displays' colour spaces, and the
        // click went to the middle of the diff.
        hosting.displayIfNeeded()
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        var xs: [Int] = [], ys: [Int] = []
        for y in (rep.pixelsHigh / 2)..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent - max(c.redComponent, c.greenComponent) > 0.3, c.alphaComponent > 0.5 { xs.append(x); ys.append(y) }
            }
        }
        XCTAssertGreaterThan(xs.count, 20, "the link is on screen")
        let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
        let px = CGFloat(xs.reduce(0, +)) / CGFloat(max(1, xs.count)) / scale
        let py = CGFloat(ys.reduce(0, +)) / CGFloat(max(1, ys.count)) / scale
        let point = hosting.convert(NSPoint(x: px, y: hosting.isFlipped ? py : hosting.bounds.height - py), to: nil)

        let topBefore = try rowTopOnScreen()
        let heightBefore = doc.bounds.height
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        settleScrolling(in: hosting, minimum: 0.6)
        XCTAssertGreaterThan(doc.bounds.height, heightBefore + 300, "the rest of the diff opened")
        XCTAssertEqual(try rowTopOnScreen(), topBefore, accuracy: 2, "what was on screen stayed where it was")
    }

    /// Opening a long thought at the end of the conversation: the text opens below the
    /// card's top, which stays where it was, instead of the view following the new bottom and
    /// sliding the text just opened away. Collapsing it again brings the card's top back.
    @MainActor
    func testExpandingALongThoughtKeepsItsTopWhereItWas() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "expand-a")
        var tr = scrollMemoryTranscript(turnCount: 20)
        let thought = (1...60).map { "thinking line \($0): weighing the options for the cache layout" }.joined(separator: "\n")
        tr.turns[tr.turns.count - 1] = DeckTranscriptTurn(
            id: "t-last", kind: .assistant, text: "",
            steps: [DeckTimelineStep(id: "think-1", kind: .thinking, text: thought)]
        )
        store.appServerTranscripts[key] = tr
        store.selectAppServerThread(provider: .codex, threadID: "expand-a")

        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light))
        hosting.frame = NSRect(origin: .zero, size: size)
        // SwiftUI only takes a click in a window that is on screen; this one is far outside every
        // display, so nothing the user sees changes.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        settleScrolling(in: hosting, minimum: 0.8)

        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        let doc = try XCTUnwrap(sv.documentView)
        /// Where the card's row starts, in points below the top of the viewport.
        func rowTopOnScreen() throws -> CGFloat {
            var anchors: [DeckTurnAnchorNSView] = []
            func collect(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(collect)
            }
            collect(doc)
            let anchor = try XCTUnwrap(anchors.first { $0.turnID == "t-last" })
            let rect = anchor.convert(anchor.bounds, to: doc)
            let visible = sv.contentView.documentVisibleRect
            return doc.isFlipped ? rect.minY - visible.minY : visible.maxY - rect.maxY
        }
        func distanceFromBottom() -> CGFloat {
            deckDistanceFromConversationEnd(sv)
        }
        /// Clicks the accent-coloured link in the right half of the window (收起).
        func clickLink() throws {
            hosting.displayIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            var xs: [Int] = [], ys: [Int] = []
            for y in 0..<rep.pixelsHigh {
                for x in (rep.pixelsWide / 2)..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.blueComponent - c.redComponent > 0.35, c.alphaComponent > 0.5 { xs.append(x); ys.append(y) }
                }
            }
            XCTAssertGreaterThan(xs.count, 20, "the link is on screen")
            guard !xs.isEmpty else { return }
            let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
            let px = CGFloat(xs.reduce(0, +)) / CGFloat(xs.count) / scale
            let pyTop = CGFloat(ys.reduce(0, +)) / CGFloat(ys.count) / scale
            let local = NSPoint(x: px, y: hosting.isFlipped ? pyTop : hosting.bounds.height - pyTop)
            let point = hosting.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// Clicks the thought's own line, the first line of its row.
        func clickThoughtLine() throws {
            var anchors: [DeckTurnAnchorNSView] = []
            func collect(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(collect)
            }
            collect(doc)
            let anchor = try XCTUnwrap(anchors.first { $0.turnID == "t-last" })
            let rect = anchor.convert(anchor.bounds, to: nil)
            let point = NSPoint(x: rect.midX, y: rect.maxY - 12)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        XCTAssertLessThan(distanceFromBottom(), 2, "pinned to the latest output")
        let topBefore = try rowTopOnScreen()
        let heightBefore = doc.bounds.height
        try clickThoughtLine()
        settleScrolling(in: hosting, minimum: 0.6)
        XCTAssertGreaterThan(doc.bounds.height, heightBefore + 300, "the thought opened")
        XCTAssertEqual(try rowTopOnScreen(), topBefore, accuracy: 2, "its top stayed where it was")
        XCTAssertGreaterThan(distanceFromBottom(), 300, "the view did not follow the new bottom")

        // Read down to its end, then collapse it: the card's top comes back into view.
        let visible = sv.contentView.documentVisibleRect
        let end = doc.bounds.height - visible.height
        sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? end : 0))
        sv.reflectScrolledClipView(sv.contentView)
        settleScrolling(in: hosting, minimum: 0.4)
        XCTAssertLessThan(try rowTopOnScreen(), -300, "scrolled well past the card's top")
        try clickLink()
        settleScrolling(in: hosting, minimum: 0.6)
        settleScrolling(in: hosting, minimum: 0.6)
        let topAfterCollapse = try rowTopOnScreen()
        XCTAssertGreaterThanOrEqual(topAfterCollapse, -2, "the card's top is back on screen")
        XCTAssertLessThan(topAfterCollapse, size.height, "the card's top is back on screen")
    }

    /// Turns that leave the reader's window stay on screen: an open conversation only grows.
    @MainActor
    func testTurnsLeavingTheReadWindowStayShown() {
        func transcript(_ ids: [String], path: String = "/log.jsonl") -> DeckStructuredTranscript {
            DeckStructuredTranscript(
                agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: path, approval: nil,
                turns: ids.map { DeckTranscriptTurn(id: $0, kind: .assistant, text: $0) }, viewport_tail: ""
            )
        }
        let shown = transcript(["t1", "t2", "t3", "t4"])
        let read = transcript(["t3", "t4", "t5"])
        XCTAssertEqual(DeckStore.keepingEarlierTurns(read, shown: shown).turns.map(\.id), ["t1", "t2", "t3", "t4", "t5"])
        XCTAssertEqual(DeckStore.keepingEarlierTurns(read, shown: nil).turns.map(\.id), ["t3", "t4", "t5"])
        // Another log (a new session after `/clear`) or no overlap: the new conversation alone.
        XCTAssertEqual(DeckStore.keepingEarlierTurns(transcript(["t3", "t5"], path: "/other.jsonl"), shown: shown).turns.map(\.id), ["t3", "t5"])
        XCTAssertEqual(DeckStore.keepingEarlierTurns(transcript(["n1", "n2"]), shown: shown).turns.map(\.id), ["n1", "n2"])
    }

    /// Returning to a terminal tab shows its conversation at once, as it was left, instead of
    /// nothing until the terminal and the agent's log have been read again.
    @MainActor
    func testReturningToATerminalTabShowsItsConversationAtOnce() throws {
        let store = DeckStore(autoStart: false)
        let localIdx = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        let windows = ["ret-w0", "ret-w1"].map { wid in
            let block = DeckBlockSnapshot(
                block_id: "ret-b-\(wid)", window_id: wid, session_id: "ret-s", title: wid, label: nil,
                program_name: "agy", cwd: "/tmp", cols: 120, rows: 36, pid: 5000, foreground_group: 5000,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckWindowSnapshot(window_id: wid, session_id: "ret-s", label: wid, focused_block_id: block.block_id, blocks: [block])
        }
        let session = DeckSessionSnapshot(session_id: "ret-s", label: "ret", cwd: "/tmp", active_window_id: "ret-w0", revision: 1, windows: windows)
        store.hosts[localIdx].sessions = [session]
        store.hosts[localIdx].allSessions = [session]
        let host = DeckHostConfig.localMac.id

        store.selectThread(hostID: host, sessionID: "ret-s", windowID: "ret-w0")
        let first = scrollMemoryTranscript(turnCount: 5, lastText: "LEFT AS IT WAS")
        store.activeTranscript = first
        store.selectThread(hostID: host, sessionID: "ret-s", windowID: "ret-w1")
        XCTAssertNil(store.activeTranscript, "a tab never seen before has nothing to show yet")
        store.activeTranscript = scrollMemoryTranscript(turnCount: 3)

        store.selectThread(hostID: host, sessionID: "ret-s", windowID: "ret-w0")
        XCTAssertEqual(store.activeTranscript, first)
        store.selectThread(hostID: host, sessionID: "ret-s", windowID: "ret-w1")
        XCTAssertEqual(store.activeTranscript?.turns.count, scrollMemoryTranscript(turnCount: 3).turns.count)
    }

    /// Switching tabs: the conversation shows at once, already at its latest message, and does not
    /// move after that; never first at the new scroll view's starting position and then jumping.
    /// (Since af64300 the list places the end in its layout pass, before the first frame, so the
    /// first frame is the conversation in place rather than the cover.)
    @MainActor
    func testASwitchedToConversationShowsOnlyOnceInPlace() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let keyA = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "reveal-a")
        let keyB = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "reveal-b")
        store.appServerTranscripts[keyA] = scrollMemoryTranscript(turnCount: 20)
        store.appServerTranscripts[keyB] = scrollMemoryTranscript(turnCount: 34, lastText: "LATEST in b")
        store.selectAppServerThread(provider: .codex, threadID: "reveal-a")
        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        settleScrolling(in: hosting, minimum: 0.8)

        /// Whether anything but the background is drawn.
        func showsContent() -> Bool {
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return false }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let background = rep.colorAt(x: 2, y: 2)
            for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 3) where rep.colorAt(x: x, y: y) != background { return true }
            }
            return false
        }
        XCTAssertTrue(showsContent())

        /// The conversation's list in the window (one list per conversation).
        func lists() -> [DeckConversationListView] {
            var found: [DeckConversationListView] = []
            func walk(_ view: NSView) {
                if let list = view as? DeckConversationListView { found.append(list) }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return found.filter { $0.window != nil }
        }
        /// B's last turn ("LATEST in b") is built and on screen.
        func showsEndOfB(_ list: DeckConversationListView) -> Bool {
            guard list.hasRow("t-33"), let last = list.frameOfBuiltRow("t-last") else { return false }
            return last.intersects(list.contentView.documentVisibleRect)
        }

        store.selectAppServerThread(provider: .codex, threadID: "reveal-b")
        hosting.layoutSubtreeIfNeeded()
        // The first frame drawn after the switch: the conversation, never a blank (0c3d188).
        XCTAssertTrue(showsContent(), "the first frame after the switch shows the conversation")
        let firstLists = lists()
        XCTAssertEqual(firstLists.count, 1, "only the switched-to conversation is in the window")
        let list = try XCTUnwrap(firstLists.first)
        XCTAssertTrue(list.hasRow("t-33"), "the list shows conversation b")
        // ... already at its latest message, not at a provisional position.
        XCTAssertTrue(showsEndOfB(list), "the first frame already shows b's latest message")
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "the first frame is at the end of b")
        XCTAssertGreaterThan(list.offsetFromTop, 100, "b is longer than the viewport, so the end is not the start")

        // Frame by frame until it settles: nothing drawn moves on screen. (The offset in the
        // document does: the rows above the screen, built after the first frame, take their own
        // heights in place of the ones guessed.)
        let view = list.contentView.bounds
        let drawn = list.builtRowIDs.filter { list.frameOfBuiltRow($0)?.intersects(view) == true }
        XCTAssertGreaterThan(drawn.count, 1)
        func places() -> [CGFloat] {
            drawn.map { id in list.frameOfBuiltRow(id).map { $0.minY - list.contentView.bounds.minY } ?? .infinity }
        }
        let first = places()
        var drift: CGFloat = 0
        func compare() {
            for (now, then) in zip(places(), first) { drift = max(drift, abs(now - then)) }
        }
        let end = Date().addingTimeInterval(0.6)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.016))
            hosting.layoutSubtreeIfNeeded()
            compare()
        }
        settleScrolling(in: hosting, minimum: 0.2)
        compare()
        XCTAssertLessThan(drift, 0.5, "no jump after the first frame")
        XCTAssertTrue(lists().first === list, "the same list is still shown")
        XCTAssertTrue(showsContent(), "still shown")
        XCTAssertTrue(showsEndOfB(list), "still at its latest message")
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "still at the end of b")
    }

    /// Scrolling up a few lines while the agent writes: the next output must not pull the
    /// reader back to the bottom, even though they are still within the "near the bottom" band.
    @MainActor
    func testScrollingUpAFewLinesWhileOutputArrivesIsNotPulledBack() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "bounce-a")
        store.appServerTranscripts[key] = scrollMemoryTranscript(turnCount: 30)
        store.selectAppServerThread(provider: .codex, threadID: "bounce-a")

        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        settleScrolling(in: hosting, minimum: 0.7)

        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        let doc = try XCTUnwrap(sv.documentView)
        func distanceFromBottom() -> CGFloat {
            deckDistanceFromConversationEnd(sv)
        }
        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
                hosting.layoutSubtreeIfNeeded()
            }
        }
        XCTAssertLessThan(distanceFromBottom(), 2, "starts at the latest output")

        // A trackpad scroll up by 30 pt: inside the 72 pt band that counts as "near the bottom".
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
        pump(0.05)
        for _ in 0..<3 {
            let visible = sv.contentView.documentVisibleRect
            sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? visible.minY - 10 : visible.minY + 10))
            sv.reflectScrolledClipView(sv.contentView)
            pump(0.03)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        pump(0.3)
        let readFrom = distanceFromBottom()
        XCTAssertEqual(readFrom, 30, accuracy: 3)

        // The agent writes more.
        store.appServerTranscripts[key] = scrollMemoryTranscript(turnCount: 30, lastText: "final answer\n\nand a few more lines\n\nof output")
        store.activeTranscript = store.appServerTranscripts[key]
        pump(1.0)
        XCTAssertGreaterThan(distanceFromBottom(), readFrom, "left where they scrolled to, the new output below them")

        // Scrolling back down to the end follows the output again.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
        pump(0.05)
        let end = doc.isFlipped ? doc.bounds.height - sv.contentView.documentVisibleRect.height : 0
        sv.contentView.scroll(to: NSPoint(x: 0, y: end))
        sv.reflectScrolledClipView(sv.contentView)
        pump(0.03)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        pump(0.3)
        store.appServerTranscripts[key] = scrollMemoryTranscript(turnCount: 30, lastText: "final answer\n\nand a few more lines\n\nof output\n\nand the end")
        store.activeTranscript = store.appServerTranscripts[key]
        pump(1.0)
        XCTAssertLessThan(distanceFromBottom(), 2, "back at the end, it follows again")
    }

    /// Dragging the edge of the Changes panel changes the conversation's width in small steps.
    /// Each re-wraps every row; the reader must stay on the same row, not be thrown to the top.
    @MainActor
    func testChangingTheColumnWidthKeepsTheReadersPlace() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "resize-a")
        store.appServerTranscripts[key] = scrollMemoryTranscript(turnCount: 40)
        store.selectAppServerThread(provider: .codex, threadID: "resize-a")

        var size = NSSize(width: 1000, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        settleScrolling(in: hosting, minimum: 0.7)

        func scrollView() throws -> NSScrollView {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv) }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        }
        func offsetFromTop() throws -> CGFloat {
            let sv = try scrollView()
            let doc = try XCTUnwrap(sv.documentView)
            let visible = sv.contentView.documentVisibleRect
            return doc.isFlipped ? visible.minY : doc.bounds.height - visible.maxY
        }
        func topRow() throws -> String {
            let sv = try scrollView()
            let doc = try XCTUnwrap(sv.documentView)
            let visible = sv.contentView.documentVisibleRect
            var anchors: [DeckTurnAnchorNSView] = []
            func walk(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(walk)
            }
            walk(doc)
            // The row under the viewport top, or when the top falls between two rows, the next one.
            var below: (id: String, top: CGFloat)?
            for anchor in anchors {
                let rect = anchor.convert(anchor.bounds, to: doc)
                let top = doc.isFlipped ? rect.minY - visible.minY : visible.maxY - rect.maxY
                if top <= 0 && top + rect.height > 0 { return anchor.turnID }
                if top > 0, top < (below?.top ?? .greatestFiniteMagnitude) { below = (anchor.turnID, top) }
            }
            return below?.id ?? ""
        }

        // Read somewhere in the middle, as a person scrolling up does.
        let sv = try scrollView()
        let doc = try XCTUnwrap(sv.documentView)
        let scrollable = max(0, doc.bounds.height - sv.contentView.documentVisibleRect.height)
        XCTAssertGreaterThan(scrollable, 2000, "the conversation must be long for this test")
        func scroll(toOffsetFromTop target: CGFloat) {
            let scrollable = max(0, doc.bounds.height - sv.contentView.documentVisibleRect.height)
            let clamped = max(0, min(scrollable, target))
            sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? clamped : scrollable - clamped))
            sv.reflectScrolledClipView(sv.contentView)
        }
        /// How far the viewport top is below the top of a row (negative: above it).
        func depth(into rowID: String) throws -> CGFloat? {
            var anchors: [DeckTurnAnchorNSView] = []
            func walk(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(walk)
            }
            walk(doc)
            guard let anchor = anchors.first(where: { $0.turnID == rowID }) else { return nil }
            let visible = sv.contentView.documentVisibleRect
            let rect = anchor.convert(anchor.bounds, to: doc)
            return doc.isFlipped ? visible.minY - rect.minY : rect.maxY - visible.maxY
        }
        // Narrow the column, then widen it again, a few points per frame.
        let scroller = try XCTUnwrap(sv.verticalScroller)
        func dragPanelEdge() throws -> CGFloat {
            var lowest = CGFloat.greatestFiniteMagnitude
            var scrollerShown: CGFloat = 0
            var widestOverflow: CGFloat = 0
            for (step, width) in (Array(stride(from: 1000, through: 560, by: -24)) + Array(stride(from: 560, through: 1000, by: 24))).enumerated() {
                size.width = CGFloat(width)
                hosting.setFrameSize(size)
                window.setContentSize(size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
                lowest = min(lowest, try offsetFromTop())
                if step > 0 { scrollerShown = max(scrollerShown, scroller.alphaValue) }
                widestOverflow = max(widestOverflow, sv.frame.width - CGFloat(width))
            }
            // The lazy stack's height estimate changes from frame to frame: the scroll bar sized
            // from it is hidden while the edge is dragged.
            XCTAssertEqual(scrollerShown, 0, "the scroll bar stays hidden while the width changes")
            XCTAssertLessThanOrEqual(widestOverflow, 0.5, "the conversation keeps to its column while the rows wait to re-wrap")
            settleScrolling(in: hosting, minimum: 1.0)
            XCTAssertEqual(scroller.alphaValue, 1, accuracy: 0.01, "the scroll bar is shown once it settles")
            return lowest
        }

        // The reader's place is a point of a row: which row's name is "at the top" flips on a
        // tenth of a point when the viewport top sits on the edge between two rows.
        for fraction in [0.4, 0.65] {
            // For a second after a drag Deck holds the reader's row against layout; a real scroll
            // ends that at once, the test's programmatic one does not.
            settleScrolling(in: hosting, minimum: 1.2)
            scroll(toOffsetFromTop: scrollable * fraction)
            settleScrolling(in: hosting, minimum: 0.4)
            let readingRow = try topRow()
            XCTAssertFalse(readingRow.isEmpty)
            let startDepth = try XCTUnwrap(try depth(into: readingRow))

            XCTAssertGreaterThan(try dragPanelEdge(), 200, "the viewport fell to the top while the width changed")
            let endDepth = try depth(into: readingRow)
            print("RESIZE drift at \(fraction): \(readingRow) start \(startDepth) end \(endDepth.map { "\($0)" } ?? "row not built")")
            XCTAssertEqual(try XCTUnwrap(endDepth, "the row being read is on screen"), startDepth, accuracy: 4, "at the same point of it")
        }
    }

    @MainActor
    func testConversationScrollsToLatestOnTabSwitchUnlessUnchangedAndScrolledAway() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()

        let keyA = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "scroll-a")
        let keyB = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "scroll-b")
        store.appServerTranscripts[keyA] = scrollMemoryTranscript(turnCount: 30)
        store.appServerTranscripts[keyB] = scrollMemoryTranscript(turnCount: 24)

        func select(_ threadID: String) {
            store.selectAppServerThread(provider: .codex, threadID: threadID)
        }
        var settleRoot: NSView?
        func pump(_ seconds: TimeInterval = 0.7) {
            settleScrolling(in: settleRoot, minimum: seconds)
        }

        select("scroll-a")

        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(
            rootView: DeckConversationView(store: store, palette: .dark)
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        settleRoot = hosting
        pump()

        func conversationScrollView() throws -> NSScrollView {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv) }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            let largest = found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            return try XCTUnwrap(largest, "conversation NSScrollView not found")
        }
        func metrics() throws -> (fromTop: CGFloat, fromBottom: CGFloat, scrollable: CGFloat) {
            let sv = try conversationScrollView()
            let doc = try XCTUnwrap(sv.documentView)
            let visible = sv.contentView.documentVisibleRect
            let scrollable = max(0, doc.bounds.height - visible.height)
            if doc.isFlipped {
                return (visible.minY, deckDistanceFromConversationEnd(sv), scrollable)
            }
            return (doc.bounds.height - visible.maxY, visible.minY, scrollable)
        }
        func userScroll(toOffsetFromTop offset: CGFloat) throws {
            let sv = try conversationScrollView()
            let doc = try XCTUnwrap(sv.documentView)
            let scrollable = max(0, doc.bounds.height - sv.contentView.documentVisibleRect.height)
            let clamped = max(0, min(scrollable, offset))
            sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? clamped : scrollable - clamped))
            sv.reflectScrolledClipView(sv.contentView)
            pump(0.15)
        }
        /// The turn under the viewport's top edge and how far the viewport top is below that turn's top.
        func topTurn() throws -> (turnID: String, offset: CGFloat) {
            let sv = try conversationScrollView()
            let doc = try XCTUnwrap(sv.documentView)
            let visible = sv.contentView.documentVisibleRect
            var anchors: [DeckTurnAnchorNSView] = []
            func walk(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(walk)
            }
            walk(doc)
            // As the bridge's saved position does: in the gap between two turns, the turn below it.
            var firstBelow: (turnID: String, top: CGFloat)?
            for anchor in anchors where anchor.window != nil {
                let rect = anchor.convert(anchor.bounds, to: doc)
                let top = doc.isFlipped ? rect.minY - visible.minY : visible.maxY - rect.maxY
                if top <= 0 && top + rect.height > 0 {
                    return (anchor.turnID, -top)
                }
                if top > 0 && top < visible.height && top < (firstBelow?.top ?? .greatestFiniteMagnitude) {
                    firstBelow = (anchor.turnID, top)
                }
            }
            if let firstBelow { return (firstBelow.turnID, -firstBelow.top) }
            XCTFail("no turn at the top of the viewport")
            return ("", 0)
        }
        func appendTurn(to key: String, id: String, makeActive: Bool) throws {
            var tr = try XCTUnwrap(store.appServerTranscripts[key])
            tr.turns.append(DeckTranscriptTurn(id: id, kind: .assistant, text: "fresh output \(id)\n\nmore\n\nand more"))
            store.appServerTranscripts[key] = tr
            if makeActive { store.activeTranscript = tr }
        }

        // 1. A first visit lands on the latest message.
        var m = try metrics()
        XCTAssertGreaterThan(m.scrollable, 600, "transcript must overflow the viewport for this test")
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "first visit should show the latest message")

        // 2. Scroll A away from the bottom, visit B (first visit: bottom), return to an unchanged A.
        try userScroll(toOffsetFromTop: m.scrollable * 0.45)
        XCTAssertEqual(store.scrollBookmark(for: keyA)?.isPinnedToBottom, false)
        let leftAt = try topTurn()
        XCTAssertEqual(store.scrollBookmark(for: keyA)?.anchorTurnID, leftAt.turnID)
        select("scroll-b")
        pump()
        m = try metrics()
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "a never-visited tab should show the latest message")

        select("scroll-a")
        pump()
        var back = try topTurn()
        XCTAssertEqual(back.turnID, leftAt.turnID, "an unchanged, scrolled-away tab returns to the same turn")
        XCTAssertEqual(back.offset, leftAt.offset, accuracy: 2, "and to the same place inside that turn")
        XCTAssertGreaterThan(try metrics().fromBottom, 200)

        // 3. A receives new output while B is on screen: returning shows the latest message.
        select("scroll-b")
        pump()
        try appendTurn(to: keyA, id: "bg-1", makeActive: false)
        select("scroll-a")
        pump()
        m = try metrics()
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "a tab that changed while away should show the latest message")

        // 4. Live output follows the bottom, also after the user scrolled away and came back down.
        try appendTurn(to: keyA, id: "live-1", makeActive: true)
        pump()
        m = try metrics()
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "live output should be followed while at the bottom")

        try userScroll(toOffsetFromTop: 200)
        try userScroll(toOffsetFromTop: .greatestFiniteMagnitude)
        try appendTurn(to: keyA, id: "live-2", makeActive: true)
        pump()
        m = try metrics()
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "following resumes once the user returns to the bottom")

        // 5. Live output does not move a reader who scrolled up, and the position survives a round trip.
        try userScroll(toOffsetFromTop: (try metrics()).scrollable * 0.6)
        let readingAt = try topTurn()
        try appendTurn(to: keyA, id: "live-3", makeActive: true)
        pump()
        back = try topTurn()
        XCTAssertEqual(back.turnID, readingAt.turnID, "live output must not move a reader who scrolled up")
        XCTAssertEqual(back.offset, readingAt.offset, accuracy: 2)

        select("scroll-b")
        pump()
        select("scroll-a")
        pump()
        back = try topTurn()
        XCTAssertEqual(back.turnID, readingAt.turnID, "output seen while reading does not reset the saved position")
        XCTAssertEqual(back.offset, readingAt.offset, accuracy: 2)

        // 6. Sending a prompt always jumps to the latest message.
        store.scrollToBottomTrigger &+= 1
        pump()
        m = try metrics()
        XCTAssertLessThanOrEqual(m.fromBottom, 2, "sending a prompt should show the latest message")
    }

    /// Switching between conversations whose rows differ wildly in height must never leave the
    /// viewport on empty space: the lazy stack's height estimate for the incoming conversation is
    /// far off until its rows are measured.
    @MainActor
    func testConversationShowsLatestTurnAfterSwitchingBetweenVeryDifferentConversations() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()

        func transcript(turnCount: Int, linesPerTurn: Int) -> DeckStructuredTranscript {
            let turns = (0..<turnCount).map { idx in
                DeckTranscriptTurn(
                    id: "t-\(idx)",
                    kind: idx % 2 == 0 ? .user : .assistant,
                    text: (0..<linesPerTurn).map { "turn \(idx) line \($0): lorem ipsum dolor sit amet" }
                        .joined(separator: "\n\n")
                )
            }
            return DeckStructuredTranscript(
                agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil,
                approval: nil, turns: turns, viewport_tail: ""
            )
        }
        let keyTall = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "blank-tall")
        let keyShort = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "blank-short")
        let keyTiny = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "blank-tiny")
        store.appServerTranscripts[keyTall] = transcript(turnCount: 40, linesPerTurn: 60)
        store.appServerTranscripts[keyShort] = transcript(turnCount: 160, linesPerTurn: 1)
        store.appServerTranscripts[keyTiny] = transcript(turnCount: 6, linesPerTurn: 2)

        var settleRoot: NSView?
        func pump(_ seconds: TimeInterval = 0.7) {
            settleScrolling(in: settleRoot, minimum: seconds)
        }
        store.selectAppServerThread(provider: .codex, threadID: "blank-tall")

        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(
            rootView: DeckConversationView(store: store, palette: .dark)
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        settleRoot = hosting
        pump()

        func latestTurnGap(_ lastTurnID: String) throws -> CGFloat? {
            var scrollViews: [NSScrollView] = []
            func walkScroll(_ view: NSView) {
                if let sv = view as? NSScrollView { scrollViews.append(sv) }
                view.subviews.forEach(walkScroll)
            }
            walkScroll(hosting)
            let sv = try XCTUnwrap(scrollViews.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            let doc = try XCTUnwrap(sv.documentView)
            let visible = sv.contentView.documentVisibleRect
            var anchors: [DeckTurnAnchorNSView] = []
            func walk(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView { anchors.append(anchor) }
                view.subviews.forEach(walk)
            }
            walk(doc)
            // A long turn is drawn as several rows, `<turn id>`, `<turn id>#1`, …; it ends with its last.
            let rows = anchors
                .filter { $0.turnID == lastTurnID || $0.turnID.hasPrefix(lastTurnID + "#") }
                .map { $0.convert($0.bounds, to: doc) }
            guard let rect = rows.max(by: { doc.isFlipped ? $0.maxY < $1.maxY : $0.minY > $1.minY }) else { return nil }
            return doc.isFlipped ? visible.maxY - rect.maxY : rect.minY - visible.minY
        }
        func assertShowsLatest(_ lastTurnID: String, _ label: String) throws {
            let gap = try latestTurnGap(lastTurnID)
            let value = try XCTUnwrap(gap, "\(label): the latest turn is not even built, the viewport is on empty space")
            // Row spacing (20) plus the bottom sentinel (23).
            XCTAssertEqual(value, 43, accuracy: 3, "\(label): the latest turn should sit just above the bottom inset")
        }

        try assertShowsLatest("t-39", "tall first visit")
        let order: [(String, String)] = [
            ("blank-short", "t-159"), ("blank-tall", "t-39"), ("blank-tiny", "t-5"),
            ("blank-tall", "t-39"), ("blank-short", "t-159"), ("blank-tiny", "t-5"), ("blank-short", "t-159")
        ]
        for (threadID, lastTurnID) in order {
            store.selectAppServerThread(provider: .codex, threadID: threadID)
            pump()
            try assertShowsLatest(lastTurnID, "switch to \(threadID)")
        }
    }

    func testChronologicalTimelinePreservesInterleavedThinkingToolsAndText() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("chrono-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 1. Claude Code PID registration lookup + space/dot project dir encoding + chronological steps
        let home = tempRoot.appendingPathComponent("home")
        let workCwd = "/Users/demo/Library/Application Support/MyApp.v2"
        let encoded = DeckLocalTrackAReader.encodeClaudeProjectDir(workCwd)
        XCTAssertEqual(encoded, "-Users-demo-Library-Application-Support-MyApp-v2")

        let pid: Int32 = 98765
        let sessDir = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        let projDir = home.appendingPathComponent(".claude/projects/\(encoded)", isDirectory: true)
        try FileManager.default.createDirectory(at: sessDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        try """
        {"pid":98765,"sessionId":"sess-chrono-1","cwd":"/Users/demo/Library/Application Support/MyApp.v2"}
        """.write(to: sessDir.appendingPathComponent("98765.json"), atomically: true, encoding: .utf8)

        let claudeFile = projDir.appendingPathComponent("sess-chrono-1.jsonl")
        try """
        {"type":"user","message":{"content":"排查构建失败原因"}}
        {"type":"assistant","message":{"content":[{"type":"thinking","thinking":"先查 Package.swift"},{"type":"text","text":"我先看一下项目配置。"},{"type":"tool_use","id":"tu-1","name":"Read","input":{"file_path":"Package.swift"}}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu-1","content":"swift-tools-version: 6.0"}]}}
        {"type":"assistant","message":{"content":[{"type":"thinking","thinking":"再跑一下单元测试"},{"type":"tool_use","id":"tu-2","name":"Bash","input":{"command":"swift test"}},{"type":"text","text":"构建问题已定位并验证通过。"}]}}
        """.write(to: claudeFile, atomically: true, encoding: .utf8)

        let foundClaudeURL = DeckLocalTrackAReader.findClaudeJSONLByPID(pids: [pid], homeDir: home.path)
        XCTAssertEqual(foundClaudeURL?.path, claudeFile.path)

        let claudeTurns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: claudeFile))
        XCTAssertEqual(claudeTurns.count, 2)
        XCTAssertEqual(claudeTurns[0].kind, .user)
        XCTAssertEqual(claudeTurns[0].text, "排查构建失败原因")

        let aSteps = claudeTurns[1].steps
        XCTAssertEqual(aSteps.map(\.kind), [.thinking, .commentary, .tool, .thinking, .tool, .text])
        XCTAssertEqual(aSteps[0].text, "先查 Package.swift")
        XCTAssertEqual(aSteps[1].text, "我先看一下项目配置。")
        XCTAssertEqual(aSteps[2].tool?.output, "swift-tools-version: 6.0")
        XCTAssertEqual(aSteps[3].text, "再跑一下单元测试")
        XCTAssertEqual(aSteps[4].tool?.name, "Bash")
        XCTAssertEqual(aSteps[5].text, "构建问题已定位并验证通过。")

        // 2. Antigravity reads transcript_full.jsonl over the compact transcript.jsonl beside it
        //    (which cuts long strings) & keeps interleaved order
        let agyLogs = tempRoot.appendingPathComponent("agy/brain/conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyLogs, withIntermediateDirectories: true)
        let compactURL = agyLogs.appendingPathComponent("transcript.jsonl")
        let fullURL = agyLogs.appendingPathComponent("transcript_full.jsonl")
        try """
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\nCUT COMPACT FILE\\n</USER_REQUEST>"}
        """.write(to: compactURL, atomically: true, encoding: .utf8)
        try """
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\n检查日志排序\\n</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","thinking":"阶段1思考","content":"先检查完整日志","tool_calls":[{"name":"read_file","args":{"Path":"transcript_full.jsonl","StartLine":1}}]}
        {"type":"PLANNER_RESPONSE","thinking":"阶段2思考","content":"全部顺序正常。"}
        """.write(to: fullURL, atomically: true, encoding: .utf8)

        let agyTurns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: compactURL))
        XCTAssertEqual(agyTurns.count, 2)
        XCTAssertEqual(agyTurns[0].text, "检查日志排序")
        XCTAssertEqual(agyTurns[1].steps.map(\.kind), [.thinking, .commentary, .tool, .thinking, .text])
        XCTAssertEqual(agyTurns[1].steps[2].tool?.detail, "transcript_full.jsonl")

        // 3. Modern Codex `item_completed` rollout JSONL (UserMessage, commentary, Reasoning, CommandExecution, final AgentMessage)
        let codexFile = tempRoot.appendingPathComponent("rollout-2026-12-03-01a23573-e035-786b-a359-60de778fd00b.jsonl")
        try """
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"查一下当前分支状态"}]}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Reasoning","id":"r1","summary_text":["检查 git status 与最近提交"]}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"m1","phase":"commentary","content":[{"type":"Text","text":"我先跑一条 git status。"}]}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"c1","command":["/bin/zsh","-lc","git status -sb"],"aggregated_output":"## main","exit_code":0,"duration_ms":42}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"m2","content":[{"type":"Text","text":"当前位于 main 分支。"}]}}}
        """.write(to: codexFile, atomically: true, encoding: .utf8)

        let codexTurns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: codexFile))
        XCTAssertEqual(codexTurns.count, 2)
        XCTAssertEqual(codexTurns[0].text, "查一下当前分支状态")
        XCTAssertEqual(codexTurns[1].steps.map(\.kind), [.thinking, .commentary, .tool, .text])
        XCTAssertEqual(codexTurns[1].steps[2].tool?.detail, "git status -sb")
        XCTAssertEqual(codexTurns[1].steps[2].tool?.exitCode, 0)

        // 4. App-Server `parseTurns` interleaved steps + legacy JSON decode compatibility (missing `steps`)
        let rawTurn: [[String: Any]] = [[
            "id": "turn-1",
            "items": [
                ["type": "userMessage", "content": [["type": "text", "text": "优化性能"]]],
                ["type": "reasoning", "id": "rs-1", "summary": ["分析热路径"]],
                ["type": "agentMessage", "id": "am-1", "text": "先测量耗时。"],
                ["type": "commandExecution", "id": "ce-1", "command": "swift test", "exitCode": 0],
                ["type": "agentMessage", "id": "am-2", "text": "优化完成。"]
            ]
        ]]
        let appTurns = DeckAppServerClient.parseTurns(from: rawTurn)
        XCTAssertEqual(appTurns.count, 2)
        XCTAssertEqual(appTurns[1].steps.map(\.kind), [.thinking, .commentary, .tool, .text])

        let legacyJSON = #"{"id":"old-1","kind":"assistant","text":"Done","thinking":"Think","tools":[{"name":"Bash","detail":"ls"}]}"#
        let decodedLegacy = try JSONDecoder().decode(DeckTranscriptTurn.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.steps.isEmpty)
        XCTAssertEqual(decodedLegacy.resolvedSteps.map(\.kind), [.thinking, .tool, .text])
    }
}

// MARK: - In-Process POSIX Mock LocalControlSocket Server (Never touches live Fugue.app)

/// Runs the main run loop until the largest scroll view under `root` has stopped moving and
/// resizing, so tests do not depend on how fast the machine lays views out.
@MainActor
private func settleScrolling(in root: NSView?, minimum: TimeInterval, timeout: TimeInterval = 6) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: minimum))
    guard let root else { return }
    func snapshot() -> [CGFloat] {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(root)
        guard let sv = found.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return [] }
        let visible = sv.contentView.documentVisibleRect
        return [visible.minY, visible.height, sv.documentView?.bounds.height ?? 0]
    }
    let deadline = Date(timeIntervalSinceNow: timeout)
    var last = snapshot()
    var stableSlices = 0
    while stableSlices < 6, Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let now = snapshot()
        stableSlices = now == last ? stableSlices + 1 : 0
        last = now
    }
}

final class MockLocalControlServer: @unchecked Sendable {
    struct WindowEntry {
        var id: String
        var label: String
        var blockID: String
        var programName: String
        var title: String
        var cwd: String
        var statusState: String?
        /// Fugue's Mute Tab (reported in `list` once `setReportsMenuActions(true)`).
        var muted = false
        /// The record's `seen` (fugue-server's, passed on by Fugue); nil leaves it out.
        var statusSeen: Bool? = nil
        /// The record's `app` when it is not the program's name (a remote host's terminal whose
        /// program Fugue does not name); nil reports `programName`.
        var statusApp: String? = nil
        /// The server's `activity` for the block, passed on verbatim (fugue-server's
        /// `BlockActivity` JSON); nil leaves it out, as Fugue does for an older server.
        var activity: [String: Any]? = nil
        /// The tab's rollup (`window_activity`); nil leaves it out.
        var windowActivity: [String: Any]? = nil
        /// The block's server's `features`, as Fugue lists them per block; nil leaves them out
        /// (a pane Fugue runs itself).
        var serverFeatures: [String]? = nil
    }

    struct SessionEntry {
        var id: String
        var label: String
        var windows: [WindowEntry]
        var captureText: String
        /// The remote host Fugue runs the session on (`host_id` / `host_name` in `list`).
        var hostID: String? = nil
        var hostName: String? = nil
        /// The session's server's `features`, when Fugue passes them on with the session.
        var features: [String]? = nil
    }

    /// This Mac's server's `features` at the top of `list` (nil: left out, as an older Fugue).
    private var listedFeatures: [String]?

    /// What `block.submit_prompt` says of the text after its Enter (`left_in_input`); nil: nothing,
    /// as a server before it.
    private var leavesPromptsInInput: Bool?

    /// What `block.agent_queue` says to a prompt for the agent's own queue.
    var queuesPrompts = false

    func setLeavesPromptsInInput(_ left: Bool?) {
        lock.lock()
        leavesPromptsInInput = left
        lock.unlock()
    }

    func setListedFeatures(_ features: [String]?) {
        lock.lock()
        listedFeatures = features
        lock.unlock()
    }

    /// The server's activity methods Fugue forwards (`mark_seen`, `prompt_sent`, …): what each
    /// answers, by method, given the block and its args (under the lock). Nil answers
    /// `{block_id, accepted: true}`; `activity` answers the window's `activity`.
    var activityReply: ((_ method: String, _ block: String, _ args: [String: Any]) -> [String: Any]?)?
    /// Whether Fugue forwards them (off: `method_not_found`, as an older Fugue).
    private var forwardsActivityMethods = true

    func setForwardsActivityMethods(_ value: Bool) {
        lock.lock()
        forwardsActivityMethods = value
        lock.unlock()
    }

    /// The activity methods called so far, in order: method, block, args.
    func activityCalls() -> [(method: String, block: String, args: [String: Any])] {
        lock.lock()
        defer { lock.unlock() }
        return recordedOps.compactMap { op in
            guard (op["op"] as? String) == "call", (op["method"] as? String) == "block.method",
                  let args = op["args"] as? [String: Any], let method = args["method"] as? String,
                  Self.activityMethods.contains(method) else { return nil }
            return (method, (args["block_id"] as? String) ?? "", (args["args"] as? [String: Any]) ?? [:])
        }
    }

    static let activityMethods: Set<String> = ["mark_seen", "acknowledge", "prompt_sent", "interrupted", "report_activity", "activity", "todos"]

    /// Sets a window's block `activity` (and rollup) as the server would publish it.
    func setActivity(windowID: String, _ activity: [String: Any]?, windowActivity: [String: Any]? = nil) {
        lock.lock()
        for sIdx in sessions.indices {
            if let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == windowID }) {
                sessions[sIdx].windows[wIdx].activity = activity
                sessions[sIdx].windows[wIdx].windowActivity = windowActivity
            }
        }
        lock.unlock()
    }

    fileprivate var _serverReplies: [String: ([String: Any]) -> Result<Any, ServerFailure>] = [:]
    fileprivate var _blockFields: [String: [String: Any]] = [:]

    /// Connections subscribed to `events`.
    private var eventFDs: Set<Int32> = []

    /// Writes one event line to every `events` subscriber, as Fugue's control stream does.
    func pushEvent(_ event: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: event) else { return }
        line.append(0x0A)
        lock.lock()
        let fds = eventFDs
        lock.unlock()
        for fd in fds {
            line.withUnsafeBytes { raw in
                if let base = raw.baseAddress { _ = Darwin.write(fd, base, line.count) }
            }
        }
        // This Mac's server sends the same change to its connections.
        pushServerTranslation(of: event)
    }

    /// Whether some connection is subscribed to `events` (Fugue's stream), or connected to the
    /// mock's fugue-server (which sends its events to every connection).
    var hasEventSubscriber: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !eventFDs.isEmpty || !serverConnFDs.isEmpty
    }

    /// What the remote host's server answers for a forwarded block method, by method name.
    private var forwardedReplies: [String: [String: Any]] = [:]
    /// Fugue's saved remote hosts (`remote_host.list`): id, name, state. Nil answers as a Fugue
    /// without the method.
    private var remoteHosts: [(id: String, name: String, state: String)]?

    func setRemoteHosts(_ hosts: [(id: String, name: String, state: String)]?) {
        lock.lock()
        remoteHosts = hosts
        lock.unlock()
    }

    /// Whether the mock answers `session.create` (a Fugue that has it) or `method_not_found`.
    private var supportsSessionCreate = false

    /// Whether the mock is a Fugue with the sidebar menus' actions: `muted` in `list`,
    /// `session.set_window_muted`, and `step` / `to_session_id` / `to` on the moves.
    private var reportsMenuActions = false

    func setReportsMenuActions(_ value: Bool) {
        lock.lock()
        reportsMenuActions = value
        lock.unlock()
    }

    /// Fugue's Web Shell is on: `list` reports `web_shell` on each window (with the menu actions)
    /// and `session.web_shell_link` answers a link for a block.
    private var webShellOn = false

    func setWebShellOn(_ value: Bool) {
        lock.lock()
        webShellOn = value
        lock.unlock()
    }

    /// Like Fugue, a new window first runs its shell (listed as `zsh`, no status) and only shows
    /// its agent once `startLaunchedAgents()` is called; off, it is the agent at once.
    private var agentsStartLater = false
    private var laterPrograms: [String: String] = [:]

    func setAgentsStartLater(_ value: Bool) {
        lock.lock()
        agentsStartLater = value
        lock.unlock()
    }

    /// The agents of the windows opened since `setAgentsStartLater(true)` start running.
    func startLaunchedAgents() {
        lock.lock()
        for (windowID, program) in laterPrograms {
            for sIdx in sessions.indices {
                if let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == windowID }) {
                    sessions[sIdx].windows[wIdx].programName = program
                    sessions[sIdx].windows[wIdx].statusState = "idle"
                }
            }
        }
        laterPrograms.removeAll()
        lock.unlock()
    }

    /// Under the lock: the program a new window shows now, `program` noted for later if agents start later.
    private func startingProgram(_ program: String, windowID: String) -> String {
        guard agentsStartLater, program != "zsh" else { return program }
        laterPrograms[windowID] = program
        return "zsh"
    }

    func setSupportsSessionCreate(_ value: Bool) {
        lock.lock()
        supportsSessionCreate = value
        lock.unlock()
    }

    // nil represents an ordinary CLI, not attached to a hosted thread.
    var hostedInterruptSucceeds: Bool?

    /// Called with the block and text of every `send`, under the lock: a test makes the screen
    /// react to keys with it (`setCaptureTextLocked`).
    var onSend: ((_ block: String, _ text: String) -> Void)?
    /// Called with the block and key name of every `send-key`, under the lock, as `onSend`.
    var onKey: ((_ block: String, _ key: String) -> Void)?

    /// What `capture` returns for the session holding `blockID`. Only from `onSend`, which runs
    /// under the lock.
    func setCaptureTextLocked(blockID: String, text: String) {
        if let idx = sessions.firstIndex(where: { $0.windows.contains(where: { $0.blockID == blockID }) }) {
            sessions[idx].captureText = text
        }
    }

    func setCaptureText(blockID: String, text: String) {
        lock.lock()
        setCaptureTextLocked(blockID: blockID, text: text)
        lock.unlock()
    }

    /// What `capture` returns for one block, over its session's text.
    private var blockCaptureText: [String: String] = [:]
    /// The screen a window opened from now on shows (its own, not its session's).
    private var newWindowCaptureText: String?

    func setBlockCaptureText(blockID: String, text: String) {
        lock.lock()
        blockCaptureText[blockID] = text
        lock.unlock()
    }

    func setNewWindowCaptureText(_ text: String?) {
        lock.lock()
        newWindowCaptureText = text
        lock.unlock()
    }

    func setForwardedReply(_ method: String, _ reply: [String: Any]) {
        lock.lock()
        forwardedReplies[method] = reply
        lock.unlock()
    }

    let dir: String
    let socketPath: String
    private let listenFD: Int32
    /// The mock's fugue-server for this Mac: the binary protocol on `server.sock` in `dir`, which
    /// a store made with `localControlDirectory: dir` connects to. It serves the sessions without
    /// a `hostID` (this Mac's); the JSON socket above is the Terminal app's, which Deck asks only
    /// for its remote hosts' sessions.
    let serverSocketPath: String
    fileprivate let serverListenFD: Int32
    fileprivate var serverConnFDs: Set<Int32> = []
    fileprivate let serverWriteLock = NSLock()
    fileprivate var serverEventSeq: UInt64 = 0
    /// The screen with styles `block.format` `vt` returns, per block.
    fileprivate var vtScreens: [String: String] = [:]
    /// Whether the server lists `agent_meta.v1` and windows' `muted` (contract C1).
    fileprivate var serverAgentMeta = false
    /// Per block: the agent (C1 `agent`) and conversation title (`agent_title`) the server reports.
    fileprivate var serverAgents: [String: (agent: String?, title: String?)] = [:]
    fileprivate let lock = NSLock()
    private var stopped = false
    fileprivate var sessions: [SessionEntry] = []
    fileprivate var seq = 0
    fileprivate(set) var recordedOps: [[String: Any]] = []
    /// Called with what `send` (its text) and `send-key` (Enter as "\r") put into a terminal, in
    /// order: a test's fake terminal behind the mock.
    var inputHook: (@Sendable (String) -> Void)?
    /// The order the Terminal displays sessions in, as `session.list` reports it. `list` stays in seed order.
    private var displayOrder: [String]?

    func setDisplayOrder(_ sessionIDs: [String]) {
        lock.lock()
        displayOrder = sessionIDs
        lock.unlock()
    }

    init() throws {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        self.dir = "/tmp/fd-\(shortID)"
        self.socketPath = "\(dir)/mock.sock"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let manifest: [String: Any] = [
            "pid": Int(getpid()),
            "socket": socketPath,
            "protocol": 1
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        try manifestData.write(to: URL(fileURLWithPath: "\(dir)/\(getpid()).json"))

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "MockLocalControl", code: Int(errno)) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<utf8.count { buf[i] = UInt8(bitPattern: utf8[i]) }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockLocalControl", code: Int(errno))
        }
        self.listenFD = fd
        self.serverSocketPath = "\(dir)/server.sock"
        self.serverListenFD = try Self.listenUnix(path: "\(dir)/server.sock")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serverAcceptLoop()
        }
    }

    func seedSession(id: String, label: String, windows: [WindowEntry], captureText: String = "", hostID: String? = nil, hostName: String? = nil) {
        lock.lock()
        sessions.append(SessionEntry(id: id, label: label, windows: windows, captureText: captureText, hostID: hostID, hostName: hostName))
        lock.unlock()
    }

    func replaceSessions(_ next: [SessionEntry]) {
        lock.lock()
        sessions = next
        lock.unlock()
    }

    func snapshotSessions() -> [SessionEntry] {
        lock.lock()
        let copy = sessions
        lock.unlock()
        return copy
    }

    func stop() {
        lock.lock()
        stopped = true
        let conns = serverConnFDs
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        Darwin.shutdown(serverListenFD, SHUT_RDWR)
        Darwin.close(serverListenFD)
        for fd in conns { Darwin.shutdown(fd, SHUT_RDWR) }
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func isStopped() -> Bool {
        lock.lock()
        let v = stopped
        lock.unlock()
        return v
    }

    private func acceptLoop() {
        while !isStopped() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 200)
            if ready <= 0 { continue }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { continue }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer {
            lock.lock()
            eventFDs.remove(fd)
            lock.unlock()
            Darwin.close(fd)
        }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !isStopped() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 200)
            if ready == 0 { continue }
            if ready < 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buf.append(chunk, count: n)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.prefix(upTo: nl)
                buf.removeSubrange(...nl)
                guard let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                let (resp, keepOpen) = dispatch(req)
                if var out = try? JSONSerialization.data(withJSONObject: resp) {
                    out.append(0x0A)
                    out.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            _ = Darwin.write(fd, base, out.count)
                        }
                    }
                }
                if !keepOpen { return }
                if (req["op"] as? String) == "events" {
                    lock.lock()
                    eventFDs.insert(fd)
                    lock.unlock()
                }
            }
        }
    }

    /// Fugue's tab and session moves and Mute Tab, as the app applies them (called under `lock`).
    private func menuAction(_ method: String, _ args: [String: Any]) -> [String: Any] {
        func fail(_ message: String) -> [String: Any] { ["ok": false, "error": message] }
        if method == "session.move" {
            let sid = (args["session_id"] as? String) ?? ""
            guard let index = sessions.firstIndex(where: { $0.id == sid }), let step = args["step"] as? Int else {
                return fail("bad_request: session")
            }
            let target = index + step
            let moved = sessions.indices.contains(target)
            if moved { sessions.swapAt(index, target) }
            return ["ok": true, "protocol": 1, "result": ["session_id": sid, "index": (moved ? target : index) + 1, "moved": moved]]
        }
        let wid = (args["window_id"] as? String) ?? ""
        guard let sIdx = sessions.firstIndex(where: { $0.windows.contains { $0.id == wid } }),
              let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == wid }) else {
            return fail("not_found: window " + wid)
        }
        if method == "session.set_window_muted" {
            sessions[sIdx].windows[wIdx].muted = (args["muted"] as? Bool) ?? false
            return ["ok": true, "protocol": 1, "result": ["window_id": wid, "muted": sessions[sIdx].windows[wIdx].muted]]
        }
        if let step = args["step"] as? Int {
            let target = wIdx + step
            let moved = sessions[sIdx].windows.indices.contains(target)
            if moved { sessions[sIdx].windows.swapAt(wIdx, target) }
            return ["ok": true, "protocol": 1, "result": ["window_id": wid, "index": (moved ? target : wIdx) + 1, "moved": moved]]
        }
        let destination: Int
        if let to = args["to_session_id"] as? String, let index = sessions.firstIndex(where: { $0.id == to }) {
            destination = index
        } else if args["to"] as? String == "new_session" || args["to"] as? String == "new_window" {
            guard sessions[sIdx].windows.count > 1 else { return fail("conflict: the session's only window") }
            seq += 1
            sessions.append(SessionEntry(id: "session:moved-\(seq)", label: "moved-\(seq)", windows: [], captureText: "",
                                         hostID: sessions[sIdx].hostID, hostName: sessions[sIdx].hostName))
            destination = sessions.count - 1
        } else {
            return fail("bad_request: destination")
        }
        let window = sessions[sIdx].windows.remove(at: wIdx)
        sessions[destination].windows.append(window)
        let landed = sessions[destination].id
        if sessions[sIdx].windows.isEmpty { sessions.remove(at: sIdx) }
        return ["ok": true, "protocol": 1, "result": ["window_id": wid, "session_id": landed, "index": 1]]
    }

    fileprivate func dispatch(_ req: [String: Any]) -> ([String: Any], Bool) {
        lock.lock()
        defer { lock.unlock() }
        recordedOps.append(req)
        let op = (req["op"] as? String) ?? ""
        if let inputHook, let text = req["text"] as? String {
            if op == "send" { inputHook(text) }
            if op == "send-key" { inputHook(text == "enter" ? "\r" : text) }
        }

        switch op {
        case "version":
            return (["ok": true, "protocol": 1, "app_pid": Int(getpid()), "version": "0.1.0", "build": 424], false)

        case "events":
            return (["ok": true, "protocol": 1, "scope": "all"], true)

        case "list":
            let sessPayloads: [[String: Any]] = sessions.map { sess in
                let winPayloads: [[String: Any]] = sess.windows.map { w in
                    var payload: [String: Any] = [
                        "window_id": w.id,
                        "session_id": sess.id,
                        "label": w.label,
                        "focused_block_id": w.blockID,
                        "blocks": [
                            {
                                var block: [String: Any] = [
                                    "block_id": w.blockID,
                                    "window_id": w.id,
                                    "session_id": sess.id,
                                    "title": w.title,
                                    "cwd": w.cwd,
                                    "starting": false,
                                    "exited": NSNull()
                                ]
                                if let activity = w.activity { block["activity"] = activity }
                                if let features = w.serverFeatures { block["server_features"] = features }
                                return block
                            }()
                        ]
                    ]
                    if let windowActivity = w.windowActivity { payload["window_activity"] = windowActivity }
                    if reportsMenuActions {
                        payload["muted"] = w.muted
                        payload["web_shell"] = webShellOn
                    }
                    return payload
                }
                var payload: [String: Any] = [
                    "session_id": sess.id,
                    "label": sess.label,
                    "active_window_id": sess.windows.first?.id ?? "",
                    "windows": winPayloads
                ]
                if let hostID = sess.hostID {
                    payload["host_id"] = hostID
                    payload["host_name"] = sess.hostName ?? ""
                }
                if let features = sess.features { payload["features"] = features }
                return payload
            }
            var listed: [String: Any] = ["ok": true, "protocol": 1, "sessions": sessPayloads]
            if let listedFeatures { listed["features"] = listedFeatures }
            return (listed, false)

        case "call":
            let args = (req["args"] as? [String: Any]) ?? [:]
            if let callMethod = req["method"] as? String, callMethod == "deck.snapshot" {
                // As the app answers it: every session (Deck keeps only its remote hosts'), each
                // block with its program and status records, and the saved remote hosts.
                let rows: [[String: Any]] = sessions.map { sess in
                    let windows: [[String: Any]] = sess.windows.map { w in
                        var records: [String: Any] = [:]
                        if let st = w.statusState {
                            var record: [String: Any] = ["state": st, "app": w.statusApp ?? w.programName]
                            if let seen = w.statusSeen { record["seen"] = seen }
                            records[""] = record
                        }
                        var block: [String: Any] = [
                            "block_id": w.blockID, "window_id": w.id, "session_id": sess.id, "title": w.title, "cwd": w.cwd,
                            "starting": false, "exited": NSNull(), "pid": Int(getpid()), "program_name": w.programName,
                            "statuses": records,
                        ]
                        if let activity = w.activity { block["activity"] = activity }
                        if let features = w.serverFeatures { block["server_features"] = features }
                        var window: [String: Any] = [
                            "window_id": w.id, "session_id": sess.id, "label": w.label, "focused_block_id": w.blockID,
                            "blocks": [block],
                        ]
                        if let windowActivity = w.windowActivity { window["window_activity"] = windowActivity }
                        if reportsMenuActions {
                            window["muted"] = w.muted
                            window["web_shell"] = webShellOn
                        }
                        return window
                    }
                    var row: [String: Any] = ["session_id": sess.id, "label": sess.label,
                                              "active_window_id": sess.windows.first?.id ?? "", "windows": windows]
                    if let hostID = sess.hostID {
                        row["host_id"] = hostID
                        row["host_name"] = sess.hostName ?? ""
                    }
                    if let features = sess.features { row["features"] = features }
                    return row
                }
                var result: [String: Any] = ["sessions": rows]
                if let hosts = remoteHosts {
                    result["remote_hosts"] = hosts.map {
                        ["host_id": $0.id, "name": $0.name, "state": $0.state, "status": $0.state == "disconnected" ? "Connection refused" : ""]
                    }
                }
                return (["ok": true, "protocol": 1, "result": result], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "session.destroy" {
                let innerID = (args["session_id"] as? String) ?? ""
                sessions.removeAll(where: { $0.id == innerID })
                return (["ok": true, "protocol": 1, "result": ["session_id": innerID]], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "session.list", let displayOrder {
                let labels = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.label) })
                let rows: [[String: Any]] = displayOrder.map { ["session_id": $0, "label": labels[$0] ?? ""] }
                return (["ok": true, "protocol": 1, "result": ["sessions": rows]], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "session.new_split" {
                // The mock keeps one block per window: the new block takes the window over, as it
                // does in the app once the old block is closed.
                let anchor = (args["anchor_id"] as? String) ?? ""
                let layout = (args["layout"] as? [String: Any])?["block"] as? [String: Any]
                let options = (layout?["options"] as? [String: Any]) ?? [:]
                // A remote host's shell is given the command as typed input.
                let joined = ((options["command"] as? [String]) ?? []).joined(separator: " ")
                    + ((options["initial_input"] as? String) ?? "")
                let prog: String = {
                    if joined.contains("'claude'") || joined.hasPrefix("claude") { return "claude" }
                    if joined.contains("'agy'") || joined.hasPrefix("agy") { return "agy" }
                    if joined.contains("'cursor-agent'") || joined.hasPrefix("cursor-agent") { return "cursor-agent" }
                    return "zsh"
                }()
                for sIdx in sessions.indices {
                    if let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.blockID == anchor }) {
                        seq += 1
                        let newBID = "block:split-\(seq)"
                        sessions[sIdx].windows[wIdx].blockID = newBID
                        sessions[sIdx].windows[wIdx].programName = prog
                        sessions[sIdx].windows[wIdx].statusState = prog == "zsh" ? nil : "idle"
                        if let cwd = options["cwd"] as? String { sessions[sIdx].windows[wIdx].cwd = cwd }
                        return (["ok": true, "protocol": 1, "result": ["anchor_block_id": anchor, "block_ids": [newBID]]], false)
                    }
                }
                return (["ok": false, "error": "not_found: block \(anchor)"], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "session.create" {
                guard supportsSessionCreate else {
                    return (["ok": false, "error": "method_not_found: session.create"], false)
                }
                let hostID = args["host_id"] as? String
                let host = hostID.flatMap { id in remoteHosts?.first { $0.id == id } }
                if hostID != nil, host == nil {
                    return (["ok": false, "error": "not_found: no saved remote host " + (hostID ?? "")], false)
                }
                seq += 1
                let sid = hostID == nil ? "session:created-\(seq)" : "session:host-created-\(seq)"
                let wid = "window:created-\(seq)"
                let label = (args["label"] as? String) ?? "Untitled-\(seq)"
                let cwd = (args["cwd"] as? String) ?? (hostID == nil ? "/tmp" : "/home/x")
                // Like Fugue: the new session opens with a shell window.
                sessions.append(SessionEntry(
                    id: sid, label: label,
                    windows: [.init(id: wid, label: "zsh", blockID: "block:created-\(seq)", programName: "zsh", title: "zsh", cwd: cwd, statusState: nil)],
                    captureText: "", hostID: hostID, hostName: host?.name
                ))
                var result: [String: Any] = [
                    "session_id": sid, "label": label, "active_window_id": wid,
                    "windows": [["window_id": wid, "session_id": sid, "label": ""]]
                ]
                if let hostID { result["host_id"] = hostID; result["host_name"] = host?.name ?? "" }
                return (["ok": true, "protocol": 1, "result": result], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "session.new_window" {
                let sid = (args["session_id"] as? String) ?? ""
                let options = (((args["layout"] as? [String: Any])?["block"] as? [String: Any])?["options"] as? [String: Any]) ?? [:]
                let typed = ((options["initial_input"] as? String) ?? "") + ((options["command"] as? [String]) ?? []).joined(separator: " ")
                // The program the host runs once the typed command starts.
                let agentProg = ["codex", "claude", "agy"].first { typed.contains($0) } ?? "zsh"
                guard let idx = sessions.firstIndex(where: { $0.id == sid }) else {
                    return (["ok": false, "error": "session_not_found: " + sid], false)
                }
                seq += 1
                let wid = "window:nw-\(seq)"
                let prog = startingProgram(agentProg, windowID: wid)
                let bid = "block:nw-\(seq)"
                if let newWindowCaptureText { blockCaptureText[bid] = newWindowCaptureText }
                let label = (args["window_label"] as? String) ?? ""
                sessions[idx].windows.append(.init(
                    id: wid, label: label, blockID: bid, programName: prog, title: label,
                    cwd: (options["cwd"] as? String) ?? "/home/x", statusState: prog == "zsh" ? nil : "idle"
                ))
                return (["ok": true, "protocol": 1, "result": ["window_id": wid, "block_ids": [bid]]], false)
            }
            if reportsMenuActions, let callMethod = req["method"] as? String,
               ["session.set_window_muted", "session.move_window", "session.move"].contains(callMethod) {
                return (menuAction(callMethod, args), false)
            }
            if reportsMenuActions, req["method"] as? String == "session.web_shell_link" {
                let block = (args["block_id"] as? String) ?? ""
                guard webShellOn else { return (["ok": false, "error": "conflict: Web Shell is off"], false) }
                guard sessions.contains(where: { $0.windows.contains { $0.blockID == block } }) else {
                    return (["ok": false, "error": "not_found: block " + block], false)
                }
                return (["ok": true, "protocol": 1, "result": ["block_id": block, "url": "http://127.0.0.1:7681/t/token?pane=" + block]], false)
            }
            if let callMethod = req["method"] as? String,
               ["remote_host.disconnect", "remote_host.remove", "remote_host.edit"].contains(callMethod), remoteHosts != nil {
                let hostID = (args["host_id"] as? String) ?? ""
                guard let index = remoteHosts?.firstIndex(where: { $0.id == hostID }) else {
                    return (["ok": false, "error": "not_found: no saved remote host " + hostID], false)
                }
                if callMethod == "remote_host.disconnect" { remoteHosts?[index].state = "disconnected" }
                if callMethod == "remote_host.remove" { remoteHosts?.remove(at: index) }
                return (["ok": true, "protocol": 1, "result": ["host_id": hostID]], false)
            }
            if let callMethod = req["method"] as? String, callMethod.hasPrefix("remote_host.") {
                guard let hosts = remoteHosts else {
                    return (["ok": false, "error": "method_not_found: " + callMethod], false)
                }
                func row(_ h: (id: String, name: String, state: String)) -> [String: Any] {
                    ["host_id": h.id, "name": h.name, "state": h.state, "status": h.state == "disconnected" ? "Connection refused" : ""]
                }
                if callMethod == "remote_host.list" {
                    return (["ok": true, "protocol": 1, "result": ["hosts": hosts.map(row)]], false)
                }
                let hostID = (args["host_id"] as? String) ?? ""
                guard let index = hosts.firstIndex(where: { $0.id == hostID }) else {
                    return (["ok": false, "error": "not_found: no saved remote host " + hostID], false)
                }
                // The host connects; a new session shows up on it with a shell window, as Fugue makes it.
                remoteHosts?[index].state = "connected"
                if callMethod == "remote_host.new_session" {
                    seq += 1
                    sessions.append(SessionEntry(
                        id: "session:host-new-\(seq)", label: "new-on-\(hosts[index].name)",
                        windows: [.init(id: "window:host-new-\(seq)", label: "bash", blockID: "block:host-new-\(seq)", programName: "bash",
                                        title: "bash", cwd: "/home/x", statusState: nil)],
                        captureText: "", hostID: hostID, hostName: hosts[index].name
                    ))
                }
                return (["ok": true, "protocol": 1, "result": row(remoteHosts![index])], false)
            }
            if let callMethod = req["method"] as? String, callMethod == "block.close" {
                return (["ok": true, "protocol": 1, "result": ["block_id": (args["block_id"] as? String) ?? ""]], false)
            }
            let blkMethod = (args["method"] as? String) ?? ""
            let bid = (args["block_id"] as? String) ?? ""
            let foundWin = sessions.flatMap(\.windows).first(where: { $0.blockID == bid })
            if ["transcript", "git_status", "list_files", "read_file", "turn_image"].contains(blkMethod) {
                // As Fugue does: only a remote host's terminal has a server to ask.
                let onHost = sessions.first(where: { $0.windows.contains { $0.blockID == bid } })?.hostID != nil
                guard onHost, let reply = forwardedReplies[blkMethod] else {
                    return (["ok": false, "error": "conflict: this terminal runs in Fugue itself; no fugue-server hosts it"], false)
                }
                return (["ok": true, "protocol": 1, "result": reply], false)
            }
            if Self.activityMethods.contains(blkMethod) {
                guard forwardsActivityMethods else {
                    return (["ok": false, "error": "method_not_found: block." + blkMethod], false)
                }
                let blockArgs = (args["args"] as? [String: Any]) ?? [:]
                if let reply = activityReply?(blkMethod, bid, blockArgs) {
                    return (["ok": true, "protocol": 1, "result": reply], false)
                }
                if blkMethod == "activity" {
                    return (["ok": true, "protocol": 1, "result": ["block_id": bid, "activity": foundWin?.activity ?? NSNull()]], false)
                }
                return (["ok": true, "protocol": 1, "result": ["block_id": bid, "accepted": true, "changed": true]], false)
            }
            if blkMethod == "process" {
                return ([
                    "ok": true,
                    "protocol": 1,
                    "result": [
                        "block_id": bid,
                        "pid": Int(getpid()),
                        "exit_code": NSNull(),
                        "foreground": [
                            "name": foundWin?.programName ?? "zsh",
                            "cwd": foundWin?.cwd ?? "/tmp"
                        ]
                    ] as [String: Any]
                ], false)
            }
            if blkMethod == "program_status" {
                var records: [String: Any] = [:]
                if let st = foundWin?.statusState {
                    var record: [String: Any] = ["state": st, "app": foundWin?.statusApp ?? foundWin?.programName ?? ""]
                    if let seen = foundWin?.statusSeen { record["seen"] = seen }
                    records[""] = record
                }
                return (["ok": true, "protocol": 1, "result": ["block_id": bid, "records": records]], false)
            }
            return (["ok": true, "protocol": 1, "result": [:]], false)

        case "capture":
            let bid = (req["block"] as? String) ?? ""
            let txt = blockCaptureText[bid]
                ?? sessions.first(where: { $0.windows.contains(where: { $0.blockID == bid }) })?.captureText ?? ""
            return (["ok": true, "protocol": 1, "block_id": bid, "text": txt, "truncated": false], false)

        case "do":
            if (req["action"] as? String) == "session.new" {
                seq += 1
                let sid = "session:new-\(seq)"
                let wid = "window:init-\(seq)"
                let bid = "block:init-\(seq)"
                sessions.append(SessionEntry(
                    id: sid,
                    label: "Untitled-\(seq)",
                    windows: [.init(id: wid, label: "zsh", blockID: bid, programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil)],
                    captureText: ""
                ))
            }
            return (["ok": true, "protocol": 1, "handled": true], false)

        case "rename":
            let sid = (req["session"] as? String) ?? ""
            let txt = (req["text"] as? String) ?? ""
            if let idx = sessions.firstIndex(where: { $0.id == sid }) {
                sessions[idx].label = txt
            }
            return (["ok": true, "protocol": 1, "session_id": sid, "label": txt], false)

        case "new":
            let sid = (req["session"] as? String) ?? ""
            let label = (req["label"] as? String) ?? ""
            let cwd = (req["cwd"] as? String) ?? "/tmp"
            let cmd = (req["command"] as? [String]) ?? []
            let joined = cmd.joined(separator: " ")
            let agentProg: String = {
                if joined.contains("claude") { return "claude" }
                if joined.contains("agy") { return "agy" }
                return "zsh"
            }()
            seq += 1
            let wid = "window:tab-\(seq)"
            let bid = "block:tab-\(seq)"
            let prog = startingProgram(agentProg, windowID: wid)
            if let newWindowCaptureText { blockCaptureText[bid] = newWindowCaptureText }
            if let idx = sessions.firstIndex(where: { $0.id == sid }) {
                sessions[idx].windows.append(.init(id: wid, label: label, blockID: bid, programName: prog, title: label, cwd: cwd, statusState: prog == "zsh" ? nil : "idle"))
            }
            return (["ok": true, "protocol": 1, "block_id": bid, "window_id": wid, "session_id": sid], false)

        case "window-rename":
            let wid = (req["window"] as? String) ?? ""
            let txt = (req["text"] as? String) ?? ""
            for sIdx in sessions.indices {
                if let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == wid }) {
                    sessions[sIdx].windows[wIdx].label = txt
                }
            }
            return (["ok": true, "protocol": 1, "window_id": wid, "label": txt], false)

        case "window-close":
            let wid = (req["window"] as? String) ?? ""
            for sIdx in sessions.indices {
                sessions[sIdx].windows.removeAll(where: { $0.id == wid })
            }
            sessions.removeAll(where: { $0.windows.isEmpty })
            return (["ok": true, "protocol": 1, "window_id": wid], false)

        case "focus", "send", "send-key":
            if op == "send" { onSend?((req["block"] as? String) ?? "", (req["text"] as? String) ?? "") }
            if op == "send-key" { onKey?((req["block"] as? String) ?? "", (req["text"] as? String) ?? "") }
            return (["ok": true, "protocol": 1, "block_id": (req["block"] as? String) ?? ""], false)

        default:
            return (["ok": false, "error": "Unsupported op \(op)"], false)
        }
    }
}

// MARK: - The mock's fugue-server (this Mac's)

extension MockLocalControlServer {
    static let serverFeatures = [
        "activity.v1", "activity.prompt_sent", "activity.report", "activity.ack", "activity.interrupt",
        "activity.restored", "activity.agent_hook", "activity.todos", "ui_reveal.v1",
    ]

    fileprivate static func listenUnix(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "MockLocalControl", code: Int(errno)) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<utf8.count { buf[i] = UInt8(bitPattern: utf8[i]) }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockLocalControl", code: Int(errno))
        }
        return fd
    }

    /// The server names agents and keeps windows' mute (`agent_meta.v1`); `agents` per block.
    func setServerAgentMeta(_ on: Bool, agents: [String: (agent: String?, title: String?)] = [:]) {
        lock.lock()
        serverAgentMeta = on
        serverAgents = agents
        lock.unlock()
    }

    func setVTScreen(blockID: String, _ vt: String) {
        lock.lock()
        vtScreens[blockID] = vt
        lock.unlock()
    }

    /// The server RPCs called so far (`method`, `params`), in order.
    func serverCalls() -> [(method: String, params: [String: Any])] {
        lock.lock()
        defer { lock.unlock() }
        return recordedOps.compactMap { op in
            guard let method = op["server_rpc"] as? String else { return nil }
            return (method, (op["params"] as? [String: Any]) ?? [:])
        }
    }

    /// Sends one server event to every connection, as fugue-server does.
    func pushServerEvent(_ name: String, blockID: String? = nil, payload: [String: Any] = [:]) {
        lock.lock()
        serverEventSeq += 1
        var event: [String: Any] = ["seq": serverEventSeq, "event": name, "payload": payload]
        if let blockID { event["block_id"] = blockID }
        let fds = serverConnFDs
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        for fd in fds { writeFrame(fd: fd, kind: 0x82, stream: 0, payload: data) }
    }

    /// What a Fugue event line pushed with `pushEvent` is on the server: its activity change
    /// (with the block Fugue names, which is the server's in the mock), else a change of the
    /// session.
    fileprivate func pushServerTranslation(of line: [String: Any]) {
        var found: (blockID: String?, payload: [String: Any])?
        func walk(_ value: Any, depth: Int) {
            guard found == nil, depth < 6 else { return }
            if let dict = value as? [String: Any] {
                let named = ["type", "name", "event"].contains { key in
                    (dict[key] as? String).map { $0 == "activity_changed" || $0 == "block.activity_changed" } == true
                }
                if named, var payload = dict["payload"] as? [String: Any] {
                    let outer = dict["block_id"] as? String
                    if let outer, !outer.isEmpty { payload["block_id"] = outer }
                    found = (payload["block_id"] as? String, payload)
                    return
                }
                for child in dict.values { walk(child, depth: depth + 1) }
            } else if let list = value as? [Any] {
                for child in list { walk(child, depth: depth + 1) }
            }
        }
        walk(line, depth: 0)
        if let found {
            pushServerEvent("block.activity_changed", blockID: found.blockID, payload: found.payload)
        } else {
            pushServerEvent("session.changed")
        }
    }

    fileprivate func serverAcceptLoop() {
        while !isStoppedForServer() {
            var pfd = pollfd(fd: serverListenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 200)
            if ready <= 0 { continue }
            let clientFD = Darwin.accept(serverListenFD, nil, nil)
            if clientFD < 0 { continue }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            serverConnFDs.insert(clientFD)
            lock.unlock()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.serverHandleClient(fd: clientFD)
            }
        }
    }

    private func isStoppedForServer() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    fileprivate func writeFrame(fd: Int32, kind: UInt8, stream: UInt32, payload: Data) {
        var out = Data([1, kind, 0, 0])
        var s = stream.littleEndian
        var l = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
        out.append(payload)
        serverWriteLock.lock()
        defer { serverWriteLock.unlock() }
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = Darwin.write(fd, base.advanced(by: sent), out.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 200)
            if ready == 0 {
                if isStoppedForServer() { return nil }
                continue
            }
            if ready < 0 { return nil }
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: got), count - got) }
            if n <= 0 { return nil }
            got += n
        }
        return Data(buf)
    }

    private func serverHandleClient(fd: Int32) {
        defer {
            lock.lock()
            serverConnFDs.remove(fd)
            lock.unlock()
            Darwin.close(fd)
        }
        var streams: [UInt32: String] = [:]
        while let header = readExact(fd: fd, count: 12) {
            let kind = header[1]
            let stream = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
            let len = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) })
            guard let body = len > 0 ? readExact(fd: fd, count: len) : Data() else { return }
            switch kind {
            case 0x01: // rpc request
                guard let req = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                      let id = req["id"] as? String, let method = req["method"] as? String else { continue }
                let params = (req["params"] as? [String: Any]) ?? [:]
                var reply: [String: Any] = ["id": id]
                switch serverRPC(method, params) {
                case .success(let result):
                    reply["ok"] = true
                    reply["result"] = result
                case .failure(let error):
                    reply["ok"] = false
                    reply["error"] = error.message
                    if let data = error.data { reply["error_data"] = data }
                }
                if let data = try? JSONSerialization.data(withJSONObject: reply) {
                    writeFrame(fd: fd, kind: 0x81, stream: 0, payload: data)
                }
            case 0x04: // subscribe: the screen as the snapshot
                let sub = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                let blockID = (sub?["block_id"] as? String) ?? ""
                streams[stream] = blockID
                let screen: String = {
                    let (resp, _) = dispatchRecording(["op": "capture", "block": blockID], record: false)
                    return (resp["text"] as? String) ?? ""
                }()
                writeFrame(fd: fd, kind: 0x83, stream: stream, payload: Data())
                writeFrame(fd: fd, kind: 0x84, stream: stream, payload: Data(screen.utf8))
                writeFrame(fd: fd, kind: 0x85, stream: stream, payload: Data())
            case 0x02: // typed into a subscribed block
                if let blockID = streams[stream] {
                    _ = serverRPC("block.write", ["block_id": blockID, "data": String(decoding: body, as: UTF8.self)])
                }
            case 0x05:
                streams.removeValue(forKey: stream)
            default:
                continue
            }
        }
    }

    struct ServerFailure: Error {
        var message: String
        /// `error_data` beside the text.
        var data: [String: Any]?
    }

    /// What a test's server answers for a method the mock does not have, by method.
    var serverReplies: [String: ([String: Any]) -> Result<Any, ServerFailure>] {
        get { lock.withLock { _serverReplies } }
        set { lock.withLock { _serverReplies = newValue } }
    }

    /// More of a block's fields in `server.state` (`agent_command`, `own_account`), by block.
    var blockFields: [String: [String: Any]] {
        get { lock.withLock { _blockFields } }
        set { lock.withLock { _blockFields = newValue } }
    }

    /// The requests the mock got for `method`, in order.
    func serverCalls(_ method: String) -> [[String: Any]] {
        lock.withLock { recordedOps.compactMap { $0["server_rpc"] as? String == method ? $0["params"] as? [String: Any] : nil } }
    }

    /// Opens a window running `program` in a session, or in a new one, as `agent.launch` answers it.
    func openAgentWindow(_ params: [String: Any], program: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        seq += 1
        let target = (params["target"] as? [String: Any]) ?? [:]
        let sid = (target["session_id"] as? String) ?? (params["session_id"] as? String) ?? "session:launched-\(seq)"
        let wid = "window:launched-\(seq)", bid = "block:launched-\(seq)"
        let window = WindowEntry(id: wid, label: (params["label"] as? String) ?? "", blockID: bid, programName: program,
                                 title: program, cwd: (params["cwd"] as? String) ?? "/tmp", statusState: "idle")
        if let index = sessions.firstIndex(where: { $0.id == sid }) {
            sessions[index].windows.append(window)
        } else {
            sessions.append(SessionEntry(id: sid, label: (params["session_label"] as? String) ?? sid, windows: [window], captureText: ""))
        }
        return ["block_id": bid, "window_id": wid, "session_id": sid]
    }

    /// Records a call the mock answers itself, as `server_rpc` (and, for the assertions written
    /// against Fugue's socket, nothing else).
    private func recordServerCall(_ method: String, _ params: [String: Any]) {
        lock.lock()
        recordedOps.append(["server_rpc": method, "params": params])
        lock.unlock()
    }

    /// `dispatch` with the op recorded or not (a screen read for a subscription is not an op).
    fileprivate func dispatchRecording(_ req: [String: Any], record: Bool) -> ([String: Any], Bool) {
        let before: Int = { lock.lock(); defer { lock.unlock() }; return recordedOps.count }()
        let out = dispatch(req)
        if !record {
            lock.lock()
            if recordedOps.count > before { recordedOps.remove(at: before) }
            lock.unlock()
        }
        return out
    }

    /// Fugue's op reply as a server result: an error, or the reply without `ok` / `protocol`.
    private func legacy(_ req: [String: Any]) -> Result<Any, ServerFailure> {
        // Recorded as Fugue's op, marked as having reached the server.
        var tagged = req
        tagged["via_server"] = true
        let (resp, _) = dispatch(tagged)
        guard (resp["ok"] as? Bool) == true else {
            return .failure(ServerFailure(message: (resp["error"] as? String) ?? "failed"))
        }
        var out = resp
        out.removeValue(forKey: "ok")
        out.removeValue(forKey: "protocol")
        return .success(out)
    }

    private func legacyResult(_ req: [String: Any]) -> Result<Any, ServerFailure> {
        legacy(req).map { (($0 as? [String: Any])?["result"]) ?? [String: Any]() }
    }

    static let keyNames = ["\r": "enter", "\u{03}": "ctrl+c", "\u{04}": "ctrl+d", "\u{1b}": "escape",
                           "\t": "tab", "\u{1b}[A": "up", "\u{1b}[B": "down", "\u{7f}": "backspace"]

    fileprivate func serverRPC(_ method: String, _ params: [String: Any]) -> Result<Any, ServerFailure> {
        let blockID = (params["block_id"] as? String) ?? ""
        if let reply = serverReplies[method] {
            recordServerCall(method, params)
            return reply(params)
        }
        switch method {
        case "server.version":
            recordServerCall(method, params)
            lock.lock()
            var features = listedFeatures ?? Self.serverFeatures
            if serverAgentMeta { features.append("agent_meta.v1") }
            lock.unlock()
            return .success(["protocol": 1, "server_pid": Int(getpid()), "version": "0.1.0", "features": features])
        case "server.state":
            return .success(serverState())
        case "session.list":
            return .success(["sessions": (serverState()["sessions"] as? [Any]) ?? []])
        case "block.write":
            if params["interrupt"] != nil { recordServerCall(method, params) }
            let text = (params["data"] as? String) ?? (params["text"] as? String) ?? ""
            if let key = Self.keyNames[text] {
                return legacy(["op": "send-key", "block": blockID, "text": key]).map { _ in ["written": text.utf8.count] }
            }
            return legacy(["op": "send", "block": blockID, "text": text]).map { _ in ["written": text.utf8.count] }
        case "app_server.status":
            let blocks = hostedInterruptSucceeds == nil ? [] : [["block_id": "block:one", "provider": "codex", "phase": "working"]]
            return .success(["blocks": blocks])
        case "app_server.interrupt":
            recordServerCall(method, params)
            guard hostedInterruptSucceeds == true else { return .failure(ServerFailure(message: "no turn runs")) }
            return .success(["block_id": blockID, "thread_id": "t", "turn_id": "live"])
        case "app_server.prompt":
            recordServerCall(method, params)
            return .success(["block_id": blockID, "thread_id": "mock", "mode": "steer"])
        case "block.agent_queue":
            recordServerCall(method, params)
            return .success((params["op"] as? String) == "add" ? ["queued": queuesPrompts] : [:])
        case "block.submit_prompt":
            // A server listing `block.submit_prompt` types the text and presses Enter itself.
            recordServerCall(method, params)
            lock.lock()
            let left = leavesPromptsInInput
            lock.unlock()
            return .success(["submitted": true, "shown": true].merging(left.map { ["left_in_input": $0] } ?? [:]) { $1 })
        case "block.capture", "block.format":
            if (params["format"] as? String) == "vt" {
                recordServerCall(method, params)
                lock.lock()
                let vt = vtScreens[blockID] ?? ""
                lock.unlock()
                return .success(["output": vt])
            }
            return legacy(["op": "capture", "block": blockID]).map { ["output": ($0 as? [String: Any])?["text"] ?? ""] }
        case "block.inspect":
            recordServerCall(method, params)
            lock.lock()
            let win = sessions.flatMap(\.windows).first { $0.blockID == blockID }
            lock.unlock()
            guard let win else { return .failure(ServerFailure(message: "block not found: " + blockID)) }
            return .success(["block_id": blockID, "window_id": win.id, "program_name": win.programName, "cwd": win.cwd])
        case "window.new":
            var req: [String: Any] = ["op": "new", "session": (params["session_id"] as? String) ?? "",
                                      "focus": (params["focus"] as? Bool) ?? true]
            if let label = params["label"] as? String { req["label"] = label }
            if let cwd = params["cwd"] as? String { req["cwd"] = cwd }
            if let command = params["command"] as? [String] { req["command"] = command }
            return legacy(req)
        case "session.create":
            recordServerCall(method, params)
            lock.lock()
            seq += 1
            let n = seq
            let sid = "session:created-\(n)", wid = "window:created-\(n)", bid = "block:created-\(n)"
            let label = (params["label"] as? String) ?? "Untitled-\(n)"
            let cwd = (params["cwd"] as? String) ?? "/tmp"
            let joined = ((params["command"] as? [String]) ?? []).joined(separator: " ")
            // Like Fugue's windows: the agent shows once `startLaunchedAgents()` when agents start later.
            let prog = startingProgram(["claude", "codex", "agy", "cursor-agent"].first { joined.contains($0) } ?? "zsh", windowID: wid)
            if let newWindowCaptureText { blockCaptureText[bid] = newWindowCaptureText }
            sessions.append(SessionEntry(
                id: sid, label: label,
                windows: [.init(id: wid, label: "", blockID: bid, programName: prog, title: prog, cwd: cwd, statusState: prog == "zsh" ? nil : "idle")],
                captureText: ""
            ))
            recordedOps.append(["op": "call", "method": "session.create", "args": params, "via_server": true])
            lock.unlock()
            return .success(["session_id": sid, "label": label, "cwd": cwd, "active_window_id": wid, "revision": 0,
                             "windows": [["window_id": wid, "session_id": sid, "label": "", "focused_block_id": bid,
                                          "blocks": [["block_id": bid, "window_id": wid, "session_id": sid]]]]])
        case "block.split":
            var options: [String: Any] = [:]
            if let command = params["command"] as? [String] { options["command"] = command }
            if let cwd = params["cwd"] as? String { options["cwd"] = cwd }
            return legacyResult(["op": "call", "method": "session.new_split", "args": [
                "anchor_id": blockID, "direction": (params["direction"] as? String) ?? "right",
                "focus": (params["focus"] as? Bool) ?? true, "layout": ["block": ["options": options]],
            ] as [String: Any]]).map { result in
                ["block_id": ((result as? [String: Any])?["block_ids"] as? [String])?.first ?? ""]
            }
        case "block.close":
            return legacyResult(["op": "call", "method": "block.close", "args": ["block_id": blockID]])
        case "window.close":
            return legacy(["op": "window-close", "window": (params["window_id"] as? String) ?? ""])
        case "window.rename":
            return legacy(["op": "window-rename", "window": (params["window_id"] as? String) ?? "", "text": (params["label"] as? String) ?? ""])
        case "session.set_label":
            return legacy(["op": "rename", "session": (params["session_id"] as? String) ?? "", "text": (params["label"] as? String) ?? ""])
        case "session.destroy":
            return legacyResult(["op": "call", "method": "session.destroy", "args": ["session_id": (params["session_id"] as? String) ?? ""]])
        case "block.mark_seen", "block.prompt_sent", "block.acknowledge", "block.interrupted", "block.report_activity",
             "block.activity", "block.todos":
            var args = params
            args.removeValue(forKey: "block_id")
            return legacyResult(["op": "call", "method": "block.method", "args": [
                "block_id": blockID, "method": String(method.dropFirst("block.".count)), "args": args,
            ] as [String: Any]])
        case "block.transcript", "block.git_status", "block.list_files", "block.read_file", "block.turn_image":
            recordServerCall(method, params)
            lock.lock()
            let reply = forwardedReplies[String(method.dropFirst("block.".count))]
            lock.unlock()
            return reply.map { .success($0) } ?? .failure(ServerFailure(message: "no reply set for " + method))
        case "agent.status":
            recordServerCall(method, params)
            lock.lock()
            let reply = forwardedReplies[method]
            lock.unlock()
            return reply.map { .success($0) } ?? .failure(ServerFailure(message: "method_not_found: " + method))
        case "window.set_muted":
            recordServerCall(method, params)
            lock.lock()
            defer { lock.unlock() }
            guard serverAgentMeta else { return .failure(ServerFailure(message: "method_not_found: " + method)) }
            let wid = (params["window_id"] as? String) ?? ""
            for sIdx in sessions.indices {
                if let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == wid }) {
                    sessions[sIdx].windows[wIdx].muted = (params["muted"] as? Bool) ?? false
                    return .success(["window_id": wid, "muted": sessions[sIdx].windows[wIdx].muted])
                }
            }
            return .failure(ServerFailure(message: "window not found: " + wid))
        case "webshell.status":
            recordServerCall(method, params)
            lock.lock()
            let on = webShellOn
            lock.unlock()
            var status: [String: Any] = ["enabled": on, "has_token": on]
            if on { status["url"] = "http://127.0.0.1:7681/t/token" + (blockID.isEmpty ? "" : "?pane=" + blockID) }
            return .success(status)
        case "session.reorder_windows":
            recordServerCall(method, params)
            lock.lock()
            defer { lock.unlock() }
            let sid = (params["session_id"] as? String) ?? ""
            let ids = (params["window_ids"] as? [String]) ?? []
            guard let idx = sessions.firstIndex(where: { $0.id == sid }) else { return .failure(ServerFailure(message: "session not found")) }
            sessions[idx].windows.sort { (ids.firstIndex(of: $0.id) ?? Int.max) < (ids.firstIndex(of: $1.id) ?? Int.max) }
            return .success(["session_id": sid, "window_ids": sessions[idx].windows.map(\.id)])
        case "session.reorder":
            recordServerCall(method, params)
            lock.lock()
            defer { lock.unlock() }
            let ids = (params["session_ids"] as? [String]) ?? []
            sessions.sort { (ids.firstIndex(of: $0.id) ?? Int.max) < (ids.firstIndex(of: $1.id) ?? Int.max) }
            displayOrder = nil
            return .success(["session_ids": sessions.map(\.id)])
        case "window.move":
            recordServerCall(method, params)
            lock.lock()
            defer { lock.unlock() }
            let wid = (params["window_id"] as? String) ?? ""
            let to = (params["to_session_id"] as? String) ?? ""
            guard let sIdx = sessions.firstIndex(where: { $0.windows.contains { $0.id == wid } }),
                  let wIdx = sessions[sIdx].windows.firstIndex(where: { $0.id == wid }) else {
                return .failure(ServerFailure(message: "window not found: " + wid))
            }
            if (params["create"] as? Bool) == true {
                sessions.append(SessionEntry(id: to, label: (params["label"] as? String) ?? "moved", windows: [], captureText: ""))
            }
            guard let dIdx = sessions.firstIndex(where: { $0.id == to }) else { return .failure(ServerFailure(message: "session not found: " + to)) }
            let window = sessions[sIdx].windows.remove(at: wIdx)
            sessions[dIdx].windows.append(window)
            if sessions[sIdx].windows.isEmpty { sessions.remove(at: sIdx) }
            return .success(["session_id": to])
        case "ui.reveal":
            recordServerCall(method, params)
            lock.lock()
            let known = sessions.contains { $0.windows.contains { $0.blockID == blockID } }
            lock.unlock()
            return known ? .success(["block_id": blockID]) : .failure(ServerFailure(message: "block not found: " + blockID))
        case "control":
            return legacy((params["request"] as? [String: Any]) ?? [:])
        default:
            recordServerCall(method, params)
            return .failure(ServerFailure(message: "method_not_found: " + method))
        }
    }

    /// `server.state`: this Mac's sessions (no `hostID`), as fugue-server lists them.
    func serverState() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var ordered = sessions.filter { $0.hostID == nil }
        if let order = displayOrder {
            ordered.sort { (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max) }
        }
        let rows: [[String: Any]] = ordered.map { sess in
            let windows: [[String: Any]] = sess.windows.map { w in
                var statuses: [String: Any] = [:]
                if let st = w.statusState {
                    var record: [String: Any] = ["state": st, "app": w.statusApp ?? w.programName]
                    if let seen = w.statusSeen { record["seen"] = seen }
                    let parsed = DeckProgramStatus.parse(id: "", record: record)
                    var row: [String: Any] = ["id": "", "state": parsed.state, "kind": parsed.kind, "progress": parsed.progress,
                                              "app": parsed.app, "message": parsed.message, "title": parsed.title,
                                              "updated_at_ms": parsed.updated_at_ms]
                    if let seen = parsed.seen { row["seen"] = seen }
                    statuses[""] = row
                }
                var block: [String: Any] = [
                    "block_id": w.blockID, "window_id": w.id, "session_id": sess.id, "title": w.title,
                    "program_name": w.programName, "cwd": w.cwd, "cols": 120, "rows": 36, "pid": Int(getpid()),
                    "foreground_group": Int(getpid()), "starting": false, "output_seq": 0, "statuses": statuses,
                ]
                if let activity = w.activity { block["activity"] = activity }
                block.merge(_blockFields[w.blockID] ?? [:]) { $1 }
                if serverAgentMeta, let meta = serverAgents[w.blockID] {
                    if let agent = meta.agent { block["agent"] = agent }
                    if let title = meta.title { block["agent_title"] = title }
                }
                var window: [String: Any] = [
                    "window_id": w.id, "session_id": sess.id, "label": w.label, "focused_block_id": w.blockID,
                    "blocks": [block],
                ]
                if let windowActivity = w.windowActivity { window["activity"] = windowActivity }
                if serverAgentMeta { window["muted"] = w.muted }
                return window
            }
            return ["session_id": sess.id, "label": sess.label, "cwd": sess.windows.first?.cwd ?? "",
                    "active_window_id": sess.windows.first?.id ?? "", "revision": 0, "windows": windows]
        }
        return ["protocol": 1, "server_pid": Int(getpid()), "version": "0.1.0", "sessions": rows]
    }
}
