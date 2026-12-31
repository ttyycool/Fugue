import XCTest
@testable import FugueDeck

/// Claude Code waiting on background subagents ("✻ Waiting for 8 background agents to finish"),
/// working beside them, or done while they run, told apart from plain working; and a subagent's
/// own log found and read. Records and log lines are shortened, anonymised copies of what Claude
/// Code 2.1.337 reported and wrote on this Mac on 2026-12-07.
final class DeckBackgroundWorkTests: XCTestCase {
    // MARK: Fixtures

    private func status(_ id: String, _ state: String, msg: String = "", title: String = "", at: Int64 = 0) -> DeckProgramStatus {
        DeckProgramStatus.parse(
            id: id,
            record: ["app": "claude-code", "state": state, "msg": msg, "title": title, "updated_at_ms": NSNumber(value: at)]
        )
    }

    private func block(_ statuses: [String: DeckProgramStatus], cwd: String = "/tmp", pid: Int32 = 1) -> DeckBlockSnapshot {
        DeckBlockSnapshot(
            block_id: "block:bg", window_id: "window:bg", session_id: "session:bg", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: cwd, cols: 120, rows: 40, pid: pid, foreground_group: pid,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
    }

    /// `fugue block call program_status` on the tab of a session that started subagents and
    /// ended its reply ("Waiting for 2 background agents to finish" on its screen): the main
    /// record has no message, each subagent ("a…") and shell ("b…") a record of its own.
    private var waitingRecords: [String: DeckProgramStatus] {
        [
            "": status("", "working"),
            "a1c264860f0c4b966": status("a1c264860f0c4b966", "working", title: "Install plan and pairing QR", at: 20),
            "a04b8b6ac2e4becff": status("a04b8b6ac2e4becff", "working", title: "Deck background-wait states", at: 10),
            "b5226ewwf": status("b5226ewwf", "working", title: "cd /tmp/wt && swift build --build-tests", at: 30),
        ]
    }

    /// The main log around the subagents' launch: the Agent call, its "async_launched" result,
    /// the reply that ends the turn, `turn_duration` (with `pendingBackgroundAgentCount`), then
    /// bookkeeping Claude Code goes on writing.
    static let launchCall = #"{"parentUuid":"p1","isSidechain":false,"message":{"model":"claude-opus-5-5","id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_agent","name":"Agent","input":{"description":"Deck background-wait states","subagent_type":"general-purpose","run_in_background":"true","prompt":"Look into it."}}],"stop_reason":"tool_use"},"type":"assistant","uuid":"u1","timestamp":"2026-12-07T08:14:29.000Z"}"#
    static let launchResult = #"{"parentUuid":"u1","isSidechain":false,"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_agent","type":"tool_result","content":[{"type":"text","text":"Async agent launched successfully.\nagentId: a04b8b6ac2e4becff"}]}]},"uuid":"u2","timestamp":"2026-12-07T08:14:30.054Z","toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"a04b8b6ac2e4becff","description":"Deck background-wait states"}}"#
    static let reply = #"{"parentUuid":"u2","isSidechain":false,"message":{"model":"claude-opus-5-5","id":"msg_2","type":"message","role":"assistant","content":[{"type":"text","text":"Two subagents are working on it in the background."}],"stop_reason":"end_turn"},"type":"assistant","uuid":"u3","timestamp":"2026-12-07T08:14:55.000Z"}"#
    static let stopHooks = #"{"parentUuid":"u3","isSidechain":false,"type":"system","subtype":"stop_hook_summary","hookCount":1,"uuid":"u4"}"#
    static let turnDuration = #"{"parentUuid":"u4","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":44774,"messageCount":2258,"pendingBackgroundAgentCount":2,"uuid":"u5","isMeta":false}"#
    static let bookkeeping = [
        #"{"type":"data-flow-records","v":1,"records":[{"response_id":"msg_3","listed":["msg_2"]}]}"#,
        #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-07T08:18:22.000Z","content":"<task-notification>\n<task-id>b5226ewwf</task-id>\n<status>completed</status>\n</task-notification>"}"#,
        #"{"type":"ai-title","title":"Deck issues"}"#,
    ]
    /// A record of a subagent, as older Claude Code versions wrote them into the main log.
    static let sidechain = #"{"parentUuid":null,"isSidechain":true,"agentId":"a04b8b6ac2e4becff","type":"user","message":{"role":"user","content":"Look into it."},"uuid":"s1"}"#
    /// A background task's report, delivered to the main conversation: a new turn starts.
    static let notification = #"{"parentUuid":"u5","isSidechain":false,"type":"user","message":{"role":"user","content":"<task-notification>\n<task-id>a04b8b6ac2e4becff</task-id>\n<status>completed</status>\n</task-notification>"},"uuid":"u6"}"#

    /// The subagent's own log, `<session>/subagents/agent-<id>.jsonl`: every record on the side
    /// chain, with its agent id.
    static let subagentLog = [
        #"{"parentUuid":null,"isSidechain":true,"promptId":"p","agentId":"a04b8b6ac2e4becff","type":"user","message":{"role":"user","content":"Find where the background state is decided and make Deck show it apart from working."},"uuid":"s1","timestamp":"2026-12-07T08:14:30.100Z"}"#,
        #"{"parentUuid":"s1","isSidechain":true,"agentId":"a04b8b6ac2e4becff","message":{"model":"claude-opus-5-5","id":"msg_s1","type":"message","role":"assistant","content":[{"type":"text","text":"Reading how the status is decided."},{"type":"tool_use","id":"toolu_grep","name":"Bash","input":{"command":"grep -rn statusActivity Sources","description":"Find the status rule"}}],"stop_reason":"tool_use"},"type":"assistant","uuid":"s2","timestamp":"2026-12-07T08:14:40.000Z"}"#,
        #"{"parentUuid":"s2","isSidechain":true,"agentId":"a04b8b6ac2e4becff","type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_grep","type":"tool_result","content":"Sources/DeckModels.swift:101: public var statusActivity"}]},"uuid":"s3","timestamp":"2026-12-07T08:14:41.000Z","toolUseResult":{"stdout":"Sources/DeckModels.swift:101: public var statusActivity","stderr":"","interrupted":false}}"#,
        #"{"parentUuid":"s3","isSidechain":true,"agentId":"a04b8b6ac2e4becff","message":{"model":"claude-opus-5-5","id":"msg_s2","type":"message","role":"assistant","content":[{"type":"text","text":"Found it: the rule is in DeckModels.swift."}],"stop_reason":"end_turn"},"type":"assistant","uuid":"s4","timestamp":"2026-12-07T08:15:00.000Z"}"#,
    ]
    static let subagentMeta = #"{"agentType":"general-purpose","isBuiltIn":true,"description":"Deck background-wait states","toolUseId":"toolu_agent","spawnDepth":1,"requestShape":"background","model":"claude-opus-5-5"}"#

    /// The bottom of the tab's screen while it waits (the background panel closed).
    static let waitingScreen = """
      Two subagents are working on it in the background.

    ✻ Waiting for 2 background agents to finish

    ─────────────────────────────────────────────────────────────
    ❯
    ─────────────────────────────────────────────────────────────
      ⏵⏵ auto mode on · 1 shell · 2 agents · ↓ to manage
    """

    // MARK: Program status

    func testWaitingOnSubagentsIsToldApartFromWorking() throws {
        let tab = block(waitingRecords)
        // Still "working" to everything that asks: the turn goes on once the subagents report.
        XCTAssertEqual(tab.statusActivity, .working)
        let work = try XCTUnwrap(tab.backgroundWork)
        XCTAssertEqual(work.phase, .waitingForAgents)
        XCTAssertTrue(work.replacesWorking)
        XCTAssertEqual(work.tasks.map(\.id), ["a04b8b6ac2e4becff", "a1c264860f0c4b966", "b5226ewwf"], "subagents first, oldest first")
        XCTAssertEqual(work.agentCount, 2)
        XCTAssertEqual(work.shellCount, 1)
        XCTAssertEqual(work.summary, "等待 2 个后台 agent 完成（另有 1 个后台任务）")
        XCTAssertTrue(work.tasks[0].isOpenableAgent)
        XCTAssertFalse(work.tasks[2].isOpenableAgent)
        // The row shows the working dots, and says what they stand for.
        XCTAssertEqual(work.rowNote, work.summary)
        XCTAssertTrue(DeckSidebarThreadRowView.showsWorkingDots(activity: tab.statusActivity ?? .idle, backgroundNote: work.rowNote))
    }

    func testWorkingBesideSubagentsStaysWorking() throws {
        var records = waitingRecords
        records[""] = status("", "working", msg: "Reading the Lark comment reference")
        let work = try XCTUnwrap(block(records).backgroundWork)
        XCTAssertEqual(work.phase, .alongside)
        XCTAssertFalse(work.replacesWorking)
        XCTAssertNil(work.rowNote, "the agent itself works: plain working dots")
        XCTAssertEqual(work.summary, "后台 2 个 agent、1 个 shell 运行中")

        // A shell beside the work, and nothing of its own reported yet: plain working.
        let shellOnly = block(["": status("", "working"), "bqi5xuk3r": status("bqi5xuk3r", "working", title: "sleep 90")])
        XCTAssertEqual(shellOnly.backgroundWork?.phase, .alongside)
        // Nothing beside it.
        XCTAssertNil(block(["": status("", "working", msg: "Thinking")]).backgroundWork)
    }

    func testATurnOverWithSubagentsRunningIsNotWorking() throws {
        var records = waitingRecords
        records[""] = status("", "working", msg: "3 background tasks still running")
        let tab = block(records)
        XCTAssertEqual(tab.statusActivity, .idle)
        let work = try XCTUnwrap(tab.backgroundWork)
        XCTAssertEqual(work.phase, .turnEnded)
        XCTAssertEqual(work.summary, "本轮已结束 · 后台 2 个 agent、1 个 shell 运行中")
        XCTAssertEqual(work.rowNote, work.summary)
        // Not working to Deck's state, yet the row keeps the working dots.
        XCTAssertTrue(DeckSidebarThreadRowView.showsWorkingDots(activity: .idle, backgroundNote: work.rowNote))

        // Only the count known.
        let countOnly = try XCTUnwrap(block(["": status("", "working", msg: "2 background agents still running")]).backgroundWork)
        XCTAssertEqual(countOnly.phase, .turnEnded)
        XCTAssertEqual(countOnly.tasks.map(\.kind), [.agent])
        XCTAssertFalse(countOnly.tasks[0].isOpenableAgent, "no id, nothing to open")
        let shells = try XCTUnwrap(block(["": status("", "working", msg: "1 shell still running")]).backgroundWork)
        XCTAssertEqual(shells.tasks.map(\.kind), [.shell])
        XCTAssertTrue(DeckSidebarThreadRowView.showsWorkingDots(activity: .idle, backgroundNote: shells.rowNote))
        XCTAssertFalse(DeckSidebarThreadRowView.showsWorkingDots(activity: .idle, backgroundNote: nil))

        // Finished, idle, or another agent's records: nothing.
        XCTAssertNil(block(["": status("", "idle")]).backgroundWork)
        XCTAssertNil(block([:]).backgroundWork)
    }

    // MARK: The agent's own turn, from its log and its screen

    func testTheLogSaysWhetherTheOwnTurnIsOver() {
        let over = [Self.launchCall, Self.launchResult, Self.reply, Self.stopHooks, Self.turnDuration] + Self.bookkeeping
        XCTAssertEqual(DeckBackgroundWork.claudeTurnOver(inLogLines: over), true)
        XCTAssertEqual(DeckBackgroundWork.claudeTurnOver(inLogLines: over + [Self.sidechain]), true, "a subagent's record is not the turn")
        XCTAssertEqual(DeckBackgroundWork.claudeTurnOver(inLogLines: [Self.launchCall]), false, "a call under way")
        XCTAssertEqual(DeckBackgroundWork.claudeTurnOver(inLogLines: [Self.launchCall, Self.launchResult]), false)
        XCTAssertEqual(DeckBackgroundWork.claudeTurnOver(inLogLines: over + [Self.notification]), false, "a report starts a new turn")
        XCTAssertNil(DeckBackgroundWork.claudeTurnOver(inLogLines: Self.bookkeeping))
    }

    func testTheScreenSaysWhenItWaitsOnSubagents() {
        XCTAssertTrue(DeckBackgroundWork.screenSaysWaitingForAgents(Self.waitingScreen))
        XCTAssertTrue(DeckBackgroundWork.screenSaysWaitingForAgents("✢ Waiting for 1 background agent to finish"))
        XCTAssertTrue(DeckBackgroundWork.screenSaysWaitingForAgents("  · Waiting for 1 background agent and 2 dynamic workflows to finish"))
        // The phrase quoted in the conversation is not the spinner.
        XCTAssertFalse(DeckBackgroundWork.screenSaysWaitingForAgents("  Issue: \"Waiting for 1 background agent to finish\", or a shell"))
        XCTAssertFalse(DeckBackgroundWork.screenSaysWaitingForAgents("✻ Waiting for permission"))
        XCTAssertFalse(DeckBackgroundWork.screenSaysWaitingForAgents("✻ Thinking… (esc to interrupt)"))
    }

    func testTheLogAndScreenRefineWhatTheStatusSays() throws {
        let waiting = try XCTUnwrap(block(waitingRecords).backgroundWork)
        XCTAssertEqual(waiting.refined(ownTurnOver: nil).phase, .waitingForAgents)
        XCTAssertEqual(waiting.refined(ownTurnOver: true).phase, .waitingForAgents)
        XCTAssertEqual(waiting.refined(ownTurnOver: false).phase, .alongside, "a new turn started, no label yet")

        var records = waitingRecords
        records[""] = status("", "working", msg: "Fixing line break in commit message")
        let alongside = try XCTUnwrap(block(records).backgroundWork)
        XCTAssertEqual(alongside.refined(ownTurnOver: true).phase, .waitingForAgents, "a stale label after the reply")
        XCTAssertEqual(alongside.refined(ownTurnOver: false).phase, .alongside)

        XCTAssertEqual(DeckBackgroundWork.claudeOwnTurnOver(logLines: [Self.launchCall], screen: Self.waitingScreen), true, "the screen first")
        XCTAssertEqual(DeckBackgroundWork.claudeOwnTurnOver(logLines: [Self.launchCall], screen: ""), false)
    }

    /// The reader puts the log's and screen's answer on the transcript of a Claude tab with
    /// subagents running, and the store shows it.
    /// The tab's Claude Code, for the reader: a pid no process has (macOS pids stay below 99999)
    /// and the environment read from it, without `CLAUDE_CONFIG_DIR`. Its config folder is then
    /// `<home>/.claude`, which keeps no `sessions/` registry (a Claude Code from before it), so the
    /// project's newest log is its conversation.
    static let claudePID: Int32 = 99_999
    static func claudeEnvironment(_ pid: Int32) -> [String: String]? { pid == claudePID ? [:] : nil }

    func testAClaudeTabWaitingOnSubagentsEndToEnd() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-bg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/demo/repos/bg"
        let projectDir = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let log = projectDir.appendingPathComponent("147fae9f-0000-4000-8000-000000000001.jsonl")
        let prompt = #"{"type":"user","isSidechain":false,"message":{"role":"user","content":"Fix the issues in the background."},"uuid":"u0"}"#
        try ([prompt, Self.launchCall, Self.launchResult, Self.reply, Self.stopHooks, Self.turnDuration] + Self.bookkeeping)
            .joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let tab = block(waitingRecords, cwd: cwd, pid: Self.claudePID)

        let read = DeckLocalTrackAReader.extractTranscript(block: tab, capturedPlain: "", homeDir: home.path,
                                                           processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertEqual(read.source, "track_a_claude")
        XCTAssertEqual(read.own_turn_over, true)
        XCTAssertEqual(read.activity, .working)
        // The Agent call's row knows where the subagent logs.
        let agentCall = read.turns.flatMap(\.resolvedSteps).compactMap(\.tool).first { $0.name == "Agent" }
        XCTAssertTrue(agentCall?.subagentLog?.hasSuffix("/-Users-demo-repos-bg/147fae9f-0000-4000-8000-000000000001/subagents/agent-a04b8b6ac2e4becff.jsonl") == true,
                      agentCall?.subagentLog ?? "no log")

        // Without subagents running, nothing is said about the turn.
        let plain = DeckLocalTrackAReader.extractTranscript(block: block(["": status("", "working", msg: "Thinking")], cwd: cwd, pid: Self.claudePID),
                                                            capturedPlain: "", homeDir: home.path, processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertNil(plain.own_turn_over)

        // A report arrives and a new turn starts: working, not waiting.
        try ([prompt, Self.launchCall, Self.launchResult, Self.reply, Self.turnDuration, Self.notification])
            .joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let resumed = DeckLocalTrackAReader.extractTranscript(block: tab, capturedPlain: "", homeDir: home.path,
                                                              processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertEqual(resumed.own_turn_over, false)
        XCTAssertEqual(tab.backgroundWork?.refined(ownTurnOver: resumed.own_turn_over).phase, .alongside)
    }

    func testTranscriptDecodesWithAndWithoutTheTurnFlag() throws {
        let old = #"{"agent_name":"Claude Code","activity":"working","source":"track_a_claude","turns":[],"viewport_tail":""}"#
        XCTAssertNil(try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(old.utf8)).own_turn_over)
        let new = #"{"agent_name":"Claude Code","activity":"working","source":"track_a_claude","turns":[],"viewport_tail":"","own_turn_over":true}"#
        XCTAssertEqual(try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(new.utf8)).own_turn_over, true)
    }

    // MARK: Subagents' logs

    func testASubagentsLogIsFoundBesideTheSessionsLog() {
        XCTAssertEqual(
            DeckSubagentRef.logPath(sessionLogPath: "/h/.claude/projects/-x/147f.jsonl", agentID: "a04b8b6ac2e4becff"),
            "/h/.claude/projects/-x/147f/subagents/agent-a04b8b6ac2e4becff.jsonl"
        )
        // A subagent's own subagents log in the same folder.
        XCTAssertEqual(
            DeckSubagentRef.logPath(sessionLogPath: "/h/.claude/projects/-x/147f/subagents/agent-a1.jsonl", agentID: "a2"),
            "/h/.claude/projects/-x/147f/subagents/agent-a2.jsonl"
        )
        XCTAssertNil(DeckSubagentRef.logPath(sessionLogPath: "/h/x.jsonl", agentID: "../etc"))
        XCTAssertNil(DeckSubagentRef.logPath(sessionLogPath: "/h/x.jsonl", agentID: ""))
        XCTAssertEqual(DeckSubagentRef.agentID(fromLogPath: "/h/147f/subagents/agent-a04b8b6ac2e4becff.jsonl"), "a04b8b6ac2e4becff")
    }

    func testASubagentsLogAndMetaRead() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-sub-\(UUID().uuidString)/subagents")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("agent-a04b8b6ac2e4becff.jsonl")
        try Self.subagentLog.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        try Self.subagentMeta.write(to: dir.appendingPathComponent("agent-a04b8b6ac2e4becff.meta.json"), atomically: true, encoding: .utf8)

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: log))
        XCTAssertEqual(turns.first?.kind, .user)
        XCTAssertTrue(turns.first?.text.hasPrefix("Find where the background state") == true)
        let tools = turns.flatMap(\.resolvedSteps).compactMap(\.tool)
        XCTAssertEqual(tools.map(\.name), ["Bash"])
        XCTAssertTrue(turns.contains { $0.kind == .assistant && $0.text.contains("Found it") })

        let meta = try XCTUnwrap(DeckSubagentMeta.load(logPath: log.path))
        XCTAssertEqual(meta, DeckSubagentMeta(agentType: "general-purpose", description: "Deck background-wait states", model: "claude-opus-5-5", finished: false, parentAgentID: nil, spawnDepth: 1))
        let finished = Self.subagentMeta.replacingOccurrences(of: "}", with: #","finished":true}"#)
        XCTAssertEqual(DeckSubagentMeta.parse(Data(finished.utf8))?.finished, true)
    }

    // MARK: Store

    @MainActor
    func testTheStoreOpensARunningSubagentOfTheSelectedTab() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let sessionLog = home.appendingPathComponent("s1.jsonl")
        let subagents = home.appendingPathComponent("s1/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try "".write(to: sessionLog, atomically: true, encoding: .utf8)
        try Self.subagentLog.joined(separator: "\n").write(to: subagents.appendingPathComponent("agent-a04b8b6ac2e4becff.jsonl"), atomically: true, encoding: .utf8)

        let store = DeckStore(autoStart: false)
        let tab = block(waitingRecords)
        let window = DeckWindowSnapshot(window_id: "window:bg", session_id: "session:bg", label: "bg", focused_block_id: tab.block_id, blocks: [tab])
        let session = DeckSessionSnapshot(session_id: "session:bg", label: "", cwd: "/tmp", active_window_id: window.window_id, revision: 0, windows: [window])
        let localIdx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[localIdx].sessions = [session]
        store.hosts[localIdx].allSessions = [session]
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = session.session_id
        store.selectedWindowID = window.window_id
        var transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                                  source_path: sessionLog.path, approval: nil, turns: [], viewport_tail: "")
        transcript.own_turn_over = false
        store.activeTranscript = transcript

        // The log shows a new turn: working beside the subagents, in the strip and the sidebar.
        XCTAssertEqual(store.activeBackgroundWork?.phase, .alongside)
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.backgroundWork(forThreadKey: key, block: tab)?.phase, .alongside)
        XCTAssertEqual(store.backgroundWork(forThreadKey: "another", block: tab)?.phase, .waitingForAgents, "other tabs: their records alone")
        transcript.own_turn_over = true
        store.activeTranscript = transcript
        XCTAssertEqual(store.activeBackgroundWork?.phase, .waitingForAgents)

        let work = try XCTUnwrap(store.activeBackgroundWork)
        XCTAssertNotNil(store.subagentLogPath(agentID: "a04b8b6ac2e4becff"))
        XCTAssertNil(store.subagentLogPath(agentID: "a1c264860f0c4b966"), "no log on this Mac: nothing to open")
        store.openSubagent(work.tasks[0])
        XCTAssertEqual(store.openedSubagent?.agentID, "a04b8b6ac2e4becff")
        XCTAssertEqual(store.openedSubagent?.title, "Deck background-wait states")
        XCTAssertTrue(store.isSubagentRunning(agentID: "a04b8b6ac2e4becff"))
        store.openedSubagent = nil
        store.openSubagent(work.tasks[1])
        XCTAssertNil(store.openedSubagent)
    }

    /// With `FUGUE_DECK_LIVE_BG=<dir>` holding `status.json` (`fugue block call program_status`),
    /// `screen.txt` (`fugue capture`) and `log` (the path of the tab's Claude log): what Deck
    /// makes of a live tab. Read-only; skipped otherwise.
    func testProbeALiveTab() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_BG"] else { throw XCTSkip("FUGUE_DECK_LIVE_BG not set") }
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/status.json"))) as? [String: Any])
        let records = try XCTUnwrap(raw["records"] as? [String: [String: Any]])
        var statuses: [String: DeckProgramStatus] = [:]
        for (id, record) in records { statuses[id] = DeckProgramStatus.parse(id: id, record: record) }
        let screen = try String(contentsOfFile: dir + "/screen.txt", encoding: .utf8)
        let logPath = try String(contentsOfFile: dir + "/log", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = block(statuses)
        let lines = try String(contentsOfFile: logPath, encoding: .utf8).split(separator: "\n").suffix(4000).map(String.init)
        let ownTurnOver = DeckBackgroundWork.claudeOwnTurnOver(logLines: lines, screen: screen)
        let work = tab.backgroundWork?.refined(ownTurnOver: ownTurnOver)
        print("PROBE activity:", tab.statusActivity.map { "\($0)" } ?? "nil",
              "log turn over:", DeckBackgroundWork.claudeTurnOver(inLogLines: lines).map { "\($0)" } ?? "nil",
              "screen waiting:", DeckBackgroundWork.screenSaysWaitingForAgents(screen))
        print("PROBE phase:", work?.phase.rawValue ?? "none", "|", work?.summary ?? "")
        for task in work?.tasks ?? [] {
            let path = DeckSubagentRef.logPath(sessionLogPath: logPath, agentID: task.id)
            let exists = path.map { FileManager.default.fileExists(atPath: $0) } ?? false
            print("PROBE task:", task.kind.rawValue, task.id, task.title, task.kind == .agent ? "log on disk: \(exists)" : "")
            if task.kind == .agent, exists, let path {
                let turns = DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: URL(fileURLWithPath: path)) ?? []
                let meta = DeckSubagentMeta.load(logPath: path)
                print("PROBE   turns:", turns.count, "tools:", turns.flatMap(\.resolvedSteps).filter { $0.kind == .tool }.count,
                      "meta:", meta.map { "\($0.agentType) \($0.model) finished=\($0.finished)" } ?? "none")
            }
        }
    }
}
