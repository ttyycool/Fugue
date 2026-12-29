import Foundation
import XCTest
@testable import FugueDeck

/// Claude Code's AskUserQuestion in a terminal tab: found in its log, shown as a card, answered
/// by typing into Claude's picker.
final class DeckClaudeQuestionTests: XCTestCase {
    /// As Claude Code 2.1.337 logs it (one record per block of the reply, sharing its id).
    static let thinking = #"{"type":"assistant","isSidechain":false,"uuid":"a1","message":{"id":"msg_2","role":"assistant","content":[{"type":"thinking","thinking":"ask"}]}}"#
    static let ask = #"{"type":"assistant","isSidechain":false,"uuid":"a2","message":{"id":"msg_2","role":"assistant","content":[{"type":"tool_use","id":"toolu_ask","name":"AskUserQuestion","input":{"questions":[{"header":"DB","question":"Pick a database?","multiSelect":false,"options":[{"label":"SQLite","description":"file based"},{"label":"Postgres","description":"server"},{"label":"MySQL","description":"classic"}]},{"header":"Features","question":"Pick features?","multiSelect":true,"options":[{"label":"Auth","description":"login"},{"label":"Search","description":"find"},{"label":"Audit"}]}]},"caller":{"type":"direct"}}]}}"#
    static let answered = #"{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"Your questions have been answered: \"Pick a database?\"=\"Postgres\", \"Pick features?\"=\"Auth, Audit\". You can now continue with these answers in mind.","tool_use_id":"toolu_ask"}]},"toolUseResult":{"answers":{"Pick a database?":"Postgres"}}}"#

    func pending(_ lines: [String]) -> DeckClaudePendingQuestion? {
        DeckClaudeQuestion.pendingQuestion(inLogLines: lines)
    }

    // MARK: Detection

    func testAQuestionWithoutAResultIsPending() throws {
        let lines = [
            #"{"type":"user","message":{"role":"user","content":"set it up"}}"#,
            Self.thinking,
            Self.ask,
            #"{"type":"last-prompt","lastPrompt":"set it up"}"#,
            #"{"type":"attachment","attachment":{"type":"hook_success"}}"#,
        ]
        let q = try XCTUnwrap(pending(lines))
        XCTAssertEqual(q.tool_use_id, "toolu_ask")
        XCTAssertEqual(q.questions.map(\.header), ["DB", "Features"])
        XCTAssertEqual(q.questions[0].question, "Pick a database?")
        XCTAssertEqual(q.questions[0].options.map(\.label), ["SQLite", "Postgres", "MySQL"])
        XCTAssertEqual(q.questions[0].options[0].description, "file based")
        XCTAssertFalse(q.questions[0].multi_select)
        XCTAssertTrue(q.questions[1].multi_select)
        XCTAssertEqual(q.questions[1].options[2].description, "")

        // Results of other calls in the same reply leave it waiting.
        let other = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_read","content":"ok"}]}}"#
        XCTAssertNotNil(pending([Self.ask, other]))
    }

    func testAnAnsweredCancelledOrPassedQuestionIsNotPending() {
        XCTAssertNil(pending([Self.ask, Self.answered]))
        let rejected = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_ask","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]}}"#
        XCTAssertNil(pending([Self.ask, rejected]), "Esc in the picker")
        // No result was logged, yet the conversation went on.
        XCTAssertNil(pending([Self.ask, #"{"type":"user","message":{"content":"never mind"}}"#]))
        XCTAssertNil(pending([Self.ask, #"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#]))
        XCTAssertNil(pending([Self.ask, #"{"type":"assistant","message":{"id":"msg_3","content":[{"type":"text","text":"Going on."}]}}"#]))
        // A later question replaces an earlier one.
        let second = Self.ask.replacingOccurrences(of: "toolu_ask", with: "toolu_ask2").replacingOccurrences(of: "msg_2", with: "msg_4")
        XCTAssertEqual(pending([Self.ask, Self.answered, second])?.tool_use_id, "toolu_ask2")
        // A subagent's question is not the terminal's.
        XCTAssertNil(pending([Self.ask.replacingOccurrences(of: #""isSidechain":false"#, with: #""isSidechain":true"#)]))
        XCTAssertNil(pending([]))
    }

    /// The tab's Claude Code, for the reader: a pid no process has (macOS pids stay below 99999)
    /// and the environment read from it, without `CLAUDE_CONFIG_DIR`. Its config folder is then
    /// `<home>/.claude`, which keeps no `sessions/` registry (a Claude Code from before it), so the
    /// project's newest log is its conversation.
    static let claudePID: Int32 = 99_999
    static func claudeEnvironment(_ pid: Int32) -> [String: String]? { pid == claudePID ? [:] : nil }

    func testALocalClaudeTabCarriesItsPendingQuestion() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-ask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/demo/repos/ask"
        let projectDir = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let log = projectDir.appendingPathComponent("s.jsonl")
        try [#"{"type":"user","message":{"role":"user","content":"set it up"}}"#, Self.thinking, Self.ask]
            .joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let block = DeckBlockSnapshot(
            block_id: "block:1", window_id: "window:1", session_id: "session:1", title: "Claude Code", label: nil,
            program_name: "claude", cwd: cwd, cols: 120, rows: 40, pid: Self.claudePID, foreground_group: Self.claudePID,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )

        let waiting = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home.path,
                                                              processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertEqual(waiting.source, "track_a_claude")
        XCTAssertEqual(waiting.pending_question?.tool_use_id, "toolu_ask")
        XCTAssertEqual(waiting.activity, .waiting_for_user)
        XCTAssertEqual(DeckLocalTrackAReader.claudePendingQuestion(at: log)?.tool_use_id, "toolu_ask")

        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        handle.write(Data(("\n" + Self.answered).utf8))
        try handle.close()
        let done = DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "", homeDir: home.path,
                                                           processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertNil(done.pending_question)
    }

    // MARK: Wire format

    func testTranscriptDecodesWithAndWithoutThePendingQuestion() throws {
        let old = #"{"agent_name":"Claude Code","activity":"idle","source":"track_a_claude","turns":[],"viewport_tail":""}"#
        XCTAssertNil(try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(old.utf8)).pending_question)

        // As fugue-server writes it (`dual_track.rs`).
        let new = #"{"agent_name":"Claude Code","activity":"waiting_for_user","source":"track_a_claude","turns":[],"viewport_tail":"","pending_question":{"tool_use_id":"toolu_ask","questions":[{"question":"Pick a database?","header":"DB","options":[{"label":"SQLite","description":"file based"},{"label":"Postgres","description":""}],"multi_select":false},{"question":"Free?","header":"","options":[],"multi_select":true}]}}"#
        let decoded = try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(new.utf8))
        let q = try XCTUnwrap(decoded.pending_question)
        XCTAssertEqual(q.tool_use_id, "toolu_ask")
        XCTAssertEqual(q.questions[0].options.map(\.label), ["SQLite", "Postgres"])
        XCTAssertTrue(q.questions[1].multi_select)

        // A question without header, description or multi_select still reads.
        let sparse = #"{"tool_use_id":"t","questions":[{"question":"Q?","options":[{"label":"A"}]}]}"#
        let s = try JSONDecoder().decode(DeckClaudePendingQuestion.self, from: Data(sparse.utf8))
        XCTAssertEqual(s.questions[0].header, "")
        XCTAssertEqual(s.questions[0].options[0].description, "")
        XCTAssertFalse(s.questions[0].multi_select)
        XCTAssertEqual(try JSONDecoder().decode(DeckClaudePendingQuestion.self, from: JSONEncoder().encode(q)), q)
    }

    // MARK: Keys

    static let db = DeckClaudePendingQuestion.Question(
        question: "Pick a database?", header: "DB",
        options: [.init(label: "SQLite"), .init(label: "Postgres"), .init(label: "MySQL")]
    )
    static let features = DeckClaudePendingQuestion.Question(
        question: "Pick features?", header: "Features",
        options: [.init(label: "Auth"), .init(label: "Search"), .init(label: "Audit")], multi_select: true
    )

    func actions(_ questions: [DeckClaudePendingQuestion.Question], _ selected: [[Int]], _ custom: [String?] = []) -> [DeckClaudePickerAction] {
        DeckClaudeQuestion.pickerActions(
            for: DeckClaudePendingQuestion(tool_use_id: "t", questions: questions),
            answer: DeckClaudeQuestionAnswer(selected: selected, custom: custom)
        )
    }

    func testOneSingleChoiceQuestionIsDownsAndEnterWithNoReview() {
        XCTAssertEqual(actions([Self.db], [[1]]), [.key("down"), .key("enter")])
        XCTAssertEqual(actions([Self.db], [[0]]), [.key("enter")])
        // Own text: on "Type something." (row N), typed, Enter.
        XCTAssertEqual(actions([Self.db], [[]], ["H2 database"]),
                       [.key("down"), .key("down"), .key("down"), .text("H2 database"), .key("enter")])
        // Own text wins over an option, and goes in on one line.
        XCTAssertEqual(actions([Self.db], [[2]], ["a\nb "]),
                       [.key("down"), .key("down"), .key("down"), .text("a b"), .key("enter")])
    }

    func testAMultiSelectQuestionTogglesWithSpaceThenSubmits() {
        // Space on each, Down to "Submit" (row N + 1), Enter; a review only if Claude shows one
        // (2.1.337 does, 2.1.340 sends the answer from "Submit").
        XCTAssertEqual(actions([Self.features], [[2, 0]]), [
            .key("space"), .key("down"), .key("down"), .key("space"), .key("down"), .key("down"), .key("enter"),
            .enterIfScreenShows(["Review your answers", "Submit answers"]),
        ])
        // Typing on "Type something" checks it: no Enter there (it would uncheck it).
        XCTAssertEqual(actions([Self.features], [[1]], ["Billing"]), [
            .key("down"), .key("space"), .key("down"), .key("down"), .text("Billing"), .key("down"), .key("enter"),
            .enterIfScreenShows(["Review your answers", "Submit answers"]),
        ])
        // Own text alone.
        XCTAssertEqual(actions([Self.features], [[]], ["Billing"]), [
            .key("down"), .key("down"), .key("down"), .text("Billing"), .key("down"), .key("enter"),
            .enterIfScreenShows(["Review your answers", "Submit answers"]),
        ])
    }

    /// The branch's (a81283c) two-question case, as Claude Code 2.1.337 takes it.
    func testTwoQuestionsAnswerEachThenSubmitTheReview() {
        XCTAssertEqual(actions([Self.db, Self.features], [[1], [0, 2]]), [
            .key("down"), .key("enter"),
            .waitForScreen(["Pickfeatures?"]),
            .key("space"), .key("down"), .key("down"), .key("space"), .key("down"), .key("down"), .key("enter"),
            .waitForScreen(["Review your answers", "Submit answers"]), .key("enter"),
        ])
        XCTAssertEqual(actions([Self.db, Self.db], [[], [0]], ["DuckDB", nil]), [
            .key("down"), .key("down"), .key("down"), .text("DuckDB"), .key("enter"),
            .waitForScreen(["Pickadatabase?"]),
            .key("enter"),
            .waitForScreen(["Review your answers", "Submit answers"]), .key("enter"),
        ])
    }

    func testAnAnswerIsCompleteOnlyWithSomethingForEveryQuestion() {
        let q = DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.db, Self.features])
        XCTAssertFalse(DeckClaudeQuestionAnswer(selected: [[1], []]).isComplete(for: q))
        XCTAssertFalse(DeckClaudeQuestionAnswer(selected: [[1], [9]]).isComplete(for: q), "no such option")
        XCTAssertFalse(DeckClaudeQuestionAnswer(selected: [[1], []], custom: [nil, "  "]).isComplete(for: q))
        XCTAssertTrue(DeckClaudeQuestionAnswer(selected: [[1], []], custom: [nil, "Billing"]).isComplete(for: q))
        XCTAssertTrue(DeckClaudeQuestionAnswer(selected: [[1], [0]]).isComplete(for: q))
    }

    // MARK: Typing it in

    /// Claude Code 2.1.337's picker, as the terminal shows it.
    static let pickerScreen = """
    ❯ set it up
    ────────────────────────────────────────────────
    ←  ☐ DB  ☐ Features  ✔ Submit  →

    Pick a database?

    ❯ 1. SQLite
         file based
      2. Postgres
         server
      3. MySQL
         classic
      4. Type something.
    ────────────────────────────────────────────────
      5. Chat about this

    Enter to select · Tab/Arrow keys to navigate · Esc to cancel
    """

    final class FakeTerminal: @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [String] = []
        var screen: String
        init(screen: String) { self.screen = screen }
        var sent: [String] { lock.lock(); defer { lock.unlock() }; return _sent }
        func record(_ s: String) { lock.lock(); _sent.append(s); lock.unlock() }
        var driver: DeckStore.ClaudeTerminalDriver {
            DeckStore.ClaudeTerminalDriver(
                key: { [self] in record("key:" + $0) },
                raw: { [self] in record("raw:" + $0) },
                screen: { [self] in screen }
            )
        }
    }

    static let question = DeckClaudePendingQuestion(tool_use_id: "toolu_ask", questions: [db])

    func testDeliveryTypesTheKeysIntoAReadyPicker() async throws {
        let terminal = FakeTerminal(screen: Self.pickerScreen)
        try await DeckClaudeQuestion.deliver(
            DeckClaudeQuestionAnswer(selected: [[2]]), to: Self.question, driver: terminal.driver,
            stillPending: { true }, pause: { _ in }
        )
        XCTAssertEqual(terminal.sent, ["key:down", "key:down", "key:enter"])

        let multi = FakeTerminal(screen: Self.pickerScreen)
        try await DeckClaudeQuestion.deliver(
            DeckClaudeQuestionAnswer(selected: [[1], [0]], custom: [nil, "Billing"]),
            to: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.db, Self.features]), driver: multi.driver,
            stillPending: { true }, pause: { _ in }
        )
        XCTAssertEqual(multi.sent, ["key:down", "key:enter", "raw: ", "key:down", "key:down", "key:down", "raw:Billing", "key:down", "key:enter", "key:enter"])
    }

    func testNothingIsTypedForAQuestionAnsweredInTheTerminal() async {
        let terminal = FakeTerminal(screen: Self.pickerScreen)
        do {
            try await DeckClaudeQuestion.deliver(
                DeckClaudeQuestionAnswer(selected: [[1]]), to: Self.question, driver: terminal.driver,
                stillPending: { false }, pause: { _ in }
            )
            XCTFail("answered twice")
        } catch {
            XCTAssertEqual(error as? DeckClaudeQuestion.DeliveryFailure, .alreadyAnswered)
        }
        XCTAssertTrue(terminal.sent.isEmpty)
    }

    func testNothingIsTypedUnlessThePickerShowsThatQuestionFromItsStart() async {
        let moved = Self.pickerScreen
            .replacingOccurrences(of: "❯ 1. SQLite", with: "  1. SQLite")
            .replacingOccurrences(of: "  2. Postgres", with: "❯ 2. Postgres")
        let elsewhere = Self.pickerScreen.replacingOccurrences(of: "Pick a database?", with: "Pick a color?")
        let gone = "⏺ Answered Claude's questions:\n  ⎿  · Pick a database? → MySQL\n\n❯ \n"
        for screen in [moved, elsewhere, gone] {
            let terminal = FakeTerminal(screen: screen)
            do {
                try await DeckClaudeQuestion.deliver(
                    DeckClaudeQuestionAnswer(selected: [[1]]), to: Self.question, driver: terminal.driver,
                    stillPending: { true }, pause: { _ in }
                )
                XCTFail("typed into \(screen)")
            } catch {
                XCTAssertEqual(error as? DeckClaudeQuestion.DeliveryFailure, .pickerNotShown)
            }
            XCTAssertTrue(terminal.sent.isEmpty)
        }
        // A long question wrapped by the terminal is still recognised.
        let long = DeckClaudePendingQuestion(tool_use_id: "t", questions: [.init(
            question: "帧率预测需要把安装包上传到 filesdemos.example.com，你希望怎么处理？", options: [.init(label: "继续重试")]
        )])
        let wrapped = "帧率预测需要把安装包上传到 fil\nesdemos.example.com，你希望怎么处理？\n\n❯ 1. 继续重试\n  2. Type something.\n\nEnter to select · ↑/↓ to\nnavigate · Esc to cancel"
        XCTAssertTrue(DeckClaudeQuestion.pickerIsReady(wrapped, for: long))
    }
}

/// Answers the question a real Claude Code asks right now, through the same keys and checks
/// Deck uses, and reads the answer back from its log. Skipped unless one of:
/// - `FUGUE_DECK_LIVE_ASK_TMUX` (`<tmux socket name>:<target>`) and `FUGUE_DECK_LIVE_ASK_LOG`
///   (that Claude Code's session log): keys through tmux, the question from the log;
/// - `FUGUE_DECK_LIVE_ASK_SERVER` (`<block id>`): through this Mac's fugue-server, as Deck does
///   for a host it reaches itself (`pending_question` from `block.transcript`, `block.write`).
/// Start Claude Code in a terminal of your own and have it ask anything: each multi-select
/// question gets its first and last option ticked plus "Billing", each single-choice one its
/// second option, or "DuckDB" when it has one option.
final class DeckClaudeQuestionLiveTests: XCTestCase {
    func testAnswerInTheRealClaudePicker() async throws {
        let env = ProcessInfo.processInfo.environment
        let driver: DeckStore.ClaudeTerminalDriver
        let pending: @Sendable () -> DeckClaudePendingQuestion?
        var logPath = env["FUGUE_DECK_LIVE_ASK_LOG"]
        var serverRefresh: (@Sendable () async -> DeckClaudePendingQuestion?)?
        if let block = env["FUGUE_DECK_LIVE_ASK_SERVER"] {
            // fugue-server on this Mac, as Deck talks to a host it reaches itself: the question
            // is the server's `pending_question`, the keys go in with `block.write`.
            let client = DeckServerClient(host: .localMac)
            try await client.connect()
            let sequences = ["escape": "\u{1b}", "up": "\u{1b}[A", "down": "\u{1b}[B", "enter": "\r"]
            driver = DeckStore.ClaudeTerminalDriver(
                key: { try await client.writeBlock(blockID: block, text: sequences[$0] ?? $0) },
                raw: { try await client.writeBlock(blockID: block, text: $0) },
                screen: { DeckTranscriptFallback.stripANSI((try? await client.captureBlockPlain(blockID: block)) ?? "") }
            )
            let box = PendingBox()
            pending = { box.value }
            let refresh: @Sendable () async -> DeckClaudePendingQuestion? = {
                let q = (try? await client.fetchTranscript(blockID: block))?.pending_question
                box.value = q
                return q
            }
            _ = await refresh()
            if logPath == nil { logPath = (try? await client.fetchTranscript(blockID: block))?.source_path }
            serverRefresh = refresh
        } else if let target = env["FUGUE_DECK_LIVE_ASK_TMUX"], let path = logPath, let colon = target.firstIndex(of: ":") {
            let socket = String(target[..<colon])
            let pane = String(target[target.index(after: colon)...])
            @Sendable func tmux(_ args: [String]) -> String {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/tmux")
                p.arguments = ["-L", socket] + args
                let out = Pipe()
                p.standardOutput = out
                try? p.run()
                p.waitUntilExit()
                return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            }
            let names = ["down": "Down", "enter": "Enter", "escape": "Escape", "up": "Up"]
            driver = DeckStore.ClaudeTerminalDriver(
                key: { _ = tmux(["send-keys", "-t", pane, names[$0] ?? $0]) },
                raw: { _ = tmux(["send-keys", "-t", pane, "-l", $0]) },
                screen: { tmux(["capture-pane", "-p", "-t", pane]) }
            )
            let log = URL(fileURLWithPath: path)
            pending = { DeckLocalTrackAReader.claudePendingQuestion(at: log) }
        } else {
            throw XCTSkip("FUGUE_DECK_LIVE_ASK_FUGUE or FUGUE_DECK_LIVE_ASK_TMUX + _LOG not set")
        }
        let question = try XCTUnwrap(pending(), "Claude Code is not asking anything")
        var selected: [[Int]] = []
        var custom: [String?] = []
        var expected: [String] = []
        for q in question.questions {
            if q.multi_select {
                let picks = Array(Set([0, q.options.count - 1])).sorted()
                selected.append(picks)
                custom.append("Billing")
                expected.append((picks.map { q.options[$0].label } + ["Billing"]).joined(separator: ", "))
            } else if q.options.count > 1 {
                selected.append([1])
                custom.append(nil)
                expected.append(q.options[1].label)
            } else {
                selected.append([])
                custom.append("DuckDB")
                expected.append("DuckDB")
            }
        }
        let id = question.tool_use_id
        try await DeckClaudeQuestion.deliver(
            DeckClaudeQuestionAnswer(selected: selected, custom: custom), to: question, driver: driver,
            stillPending: { (await serverRefresh?() ?? pending())?.tool_use_id == id }
        )
        let log = URL(fileURLWithPath: try XCTUnwrap(logPath, "no log to read the answer from"))
        var result = ""
        for _ in 0..<50 where pending() != nil || result.isEmpty {
            try await Task.sleep(nanoseconds: 200_000_000)
            _ = await serverRefresh?()
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            result = text.split(separator: "\n").last { $0.contains(id) && $0.contains("tool_result") }.map(String.init) ?? ""
        }
        XCTAssertNil(pending(), "the question is still pending: the card would stay")
        for (q, answer) in zip(question.questions, expected) {
            let line = #"\"\#(q.question)\"=\"\#(answer)\""#
            XCTAssertTrue(result.contains(line) || result.contains(line.replacingOccurrences(of: "\"", with: "\\\"")),
                          "\(line) not in \(result)")
        }
    }
}

private final class PendingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: DeckClaudePendingQuestion?
    var value: DeckClaudePendingQuestion? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}
