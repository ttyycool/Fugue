import Foundation
import XCTest
@testable import FugueDeck

/// Claude Code's `/goal` text and met state from its session log (`DeckClaudeGoal`,
/// `DeckClaudeGoalScans`), refined by the live screen line, and what reading it costs.
/// Fixtures are synthetic records shaped as Claude Code writes them.
final class DeckClaudeGoalTests: XCTestCase {
    private let activeScreen = "  ⎿  Goal active (12m 30s)\n> \n"
    private let pausedScreen = "  Goal paused (4m 10s)\n> \n"
    private let plainScreen = "> \n  ? for shortcuts\n"

    private func scratchFile(_ name: String = "147fae9f-0000-4000-8000-00000000goal.jsonl") throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-claude-goal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    // MARK: Records

    private static func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func prompt(_ text: String) -> String {
        json(["type": "user", "isSidechain": false, "message": ["role": "user", "content": text], "uuid": UUID().uuidString])
    }

    private static func goalCommand(_ args: String) -> String {
        prompt("<command-message>goal</command-message>\n<command-name>/goal</command-name>\n<command-args>\(args)</command-args>")
    }

    private static func sentinel(_ condition: String) -> String {
        json(["type": "attachment", "isSidechain": false,
              "attachment": ["type": "goal_status", "condition": condition, "met": false, "sentinel": true]])
    }

    private static func checkIn(_ condition: String, reason: String = "Two tests still fail.") -> String {
        json(["type": "goal_status", "condition": condition, "met": false, "reason": reason])
    }

    private static func met(_ condition: String) -> String {
        json(["type": "goal_status", "condition": condition, "met": true, "reason": "All tests pass.",
              "durationMs": 754_000, "iterations": 6, "tokens": 412_000])
    }

    private static func reply(_ text: String) -> String {
        json(["type": "assistant", "isSidechain": false,
              "message": ["role": "assistant", "model": "claude-opus-5-5", "content": [["type": "text", "text": text]]]])
    }

    /// About `bytes` of ordinary conversation lines.
    private static func filler(bytes: Int, seed: Int = 0) -> String {
        var lines: [String] = []
        var total = 0
        var i = seed
        while total < bytes {
            let line = i % 2 == 0
                ? prompt("Step \(i): keep going with the refactor of module \(i % 17).")
                : reply("Done with step \(i). " + String(repeating: "Edited files and ran checks. ", count: 30))
            lines.append(line)
            total += line.utf8.count + 1
            i += 1
        }
        return lines.joined(separator: "\n")
    }

    private func write(_ lines: [String], to url: URL) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    func testRecordShapes() {
        XCTAssertEqual(DeckClaudeGoal.record(inLine: Data(Self.sentinel("Ship it").utf8)),
                       .goal(DeckGoalState(objective: "Ship it", status: .active)))
        XCTAssertEqual(DeckClaudeGoal.record(inLine: Data(Self.checkIn("Ship it").utf8)),
                       .goal(DeckGoalState(objective: "Ship it", status: .active)))
        XCTAssertEqual(DeckClaudeGoal.record(inLine: Data(Self.met("Ship it").utf8)),
                       .goal(DeckGoalState(objective: "Ship it", status: .complete)))
        XCTAssertEqual(DeckClaudeGoal.record(inLine: Data(Self.goalCommand("Ship it").utf8)),
                       .goal(DeckGoalState(objective: "Ship it", status: .active)))
        XCTAssertEqual(DeckClaudeGoal.record(inLine: Data(Self.goalCommand("clear").utf8)), .cleared)
        // `/goal` alone only shows the goal.
        XCTAssertNil(DeckClaudeGoal.record(inLine: Data(Self.goalCommand("").utf8)))
        // Text quoting the records is not one.
        XCTAssertNil(DeckClaudeGoal.record(inLine: Data(Self.reply(#"It writes {"type":"goal_status","condition":"x"}"#).utf8)))
        XCTAssertNil(DeckClaudeGoal.record(inLine: Data(Self.prompt("It logs <command-name>/goal</command-name> <command-args>x</command-args>").utf8)))
        // Another command.
        XCTAssertNil(DeckClaudeGoal.record(inLine: Data(Self.prompt("<command-name>/model</command-name>\n<command-args>opus</command-args>").utf8)))
        // A subagent's record.
        XCTAssertNil(DeckClaudeGoal.record(inLine: Data(Self.json(["type": "goal_status", "condition": "x", "met": false, "isSidechain": true]).utf8)))
    }

    // MARK: Set, check-in, met

    func testSetCheckInAndMetFollowTheLog() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        let goal = "All tests in Tests/Auth pass"
        try write([Self.filler(bytes: 20_000), Self.goalCommand(goal), Self.sentinel(goal), Self.reply("Working on it.")], to: url)

        let set = DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)
        XCTAssertEqual(set, DeckGoalState(objective: goal, status: .active, duration_label: "12m 30s"))

        // The screen decides active vs paused.
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: pausedScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .paused, duration_label: "4m 10s"))

        try append(Self.checkIn(goal) + "\n" + Self.reply("Fixed one more.") + "\n", to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, goal)

        // A record still being written counts once it is whole.
        let metLine = Self.met(goal)
        let cut = metLine.index(metLine.startIndex, offsetBy: 30)
        try append(String(metLine[..<cut]), to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.status, .active)
        try append(String(metLine[cut...]) + "\n", to: url)

        // Met: complete, and it stays once the screen line is gone, as Cursor's does.
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: plainScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .complete))
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: "", scans: scans)?.status, .complete)

        // A new goal replaces it.
        try append(Self.goalCommand("Lint is clean") + "\n" + Self.sentinel("Lint is clean") + "\n", to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, "Lint is clean")
        XCTAssertEqual(scans.stats.whole, 1, "only the first read scans the log")
    }

    // MARK: Met before Deck first read the log

    /// Claude Code's line once a goal is met (`Goal achieved`, in its binary since 2.1.3xx).
    private let achievedScreen = "  ⎿  Goal achieved\n> \n"

    /// A goal set and met while Deck never read the log (Deck started afterwards, or the goal
    /// line came and went between reads): the `Goal achieved` line has the log read, and the
    /// completed card shows the met record's condition, and keeps it once the line is gone.
    func testAGoalMetBeforeTheFirstReadShowsItsCondition() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        let goal = "Every Deck goal card names its goal"
        try write([Self.filler(bytes: 30_000), Self.goalCommand(goal), Self.sentinel(goal), Self.checkIn(goal),
                   Self.filler(bytes: 30_000, seed: 1), Self.met(goal), Self.reply("Done.")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: achievedScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .complete))
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: plainScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .complete), "the card already shows it: the log is still followed")
        XCTAssertEqual(scans.stats.whole, 1)
    }

    /// The line says achieved while the newest record is a check-in (the met record not yet
    /// written): complete, with the condition.
    func testTheAchievedLineCompletesTheLoggedGoal() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.goalCommand("Ship"), Self.sentinel("Ship"), Self.checkIn("Ship")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: achievedScreen, scans: scans),
                       DeckGoalState(objective: "Ship", status: .complete))
    }

    /// `Goal achieved` left on screen after `/goal clear`: no goal, so no card with no text.
    func testAnAchievedLineAfterAClearShowsNoCard() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.goalCommand("Ship"), Self.sentinel("Ship"), Self.met("Ship"), Self.goalCommand("clear")], to: url)
        XCTAssertNil(DeckGoalParser.claudeGoal(logPath: url.path, screen: achievedScreen, scans: scans))
    }

    // MARK: A goal set long before the end

    func testGoalSetLongBeforeTheEndOfALargeLog() throws {
        let url = try scratchFile()
        let goal = "Migrate every view to the new palette"
        // Lines longer than a chunk too, and text quoting goal records, after the goal.
        let longLine = Self.reply(String(repeating: "x", count: 200_000))
        let decoys = [Self.reply(#"The log has {"type":"goal_status","condition":"decoy","met":true}"#),
                      Self.prompt("Explain <command-name>/goal</command-name><command-args>decoy</command-args>")]
        try write([Self.filler(bytes: 50_000), Self.goalCommand(goal), Self.sentinel(goal), Self.checkIn(goal),
                   Self.filler(bytes: 3_000_000, seed: 1), longLine] + decoys + [Self.filler(bytes: 3_000_000, seed: 2)], to: url)

        let scans = DeckClaudeGoalScans()
        let state = DeckClaudeGoalScans.$chunkOverride.withValue(64 * 1024) {
            DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)
        }
        XCTAssertEqual(state?.objective, goal)
        XCTAssertEqual(state?.status, .active)
    }

    // MARK: The /goal fallback

    func testSlashGoalCommandIsTheFallback() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.filler(bytes: 5_000), Self.goalCommand("Docs build without warnings"), Self.reply("On it.")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective,
                       "Docs build without warnings")

        // `/goal` alone shows the goal and changes nothing.
        try append(Self.goalCommand("") + "\n", to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective,
                       "Docs build without warnings")

        // `/goal clear`: no text known, the screen line (if any) still shows.
        try append(Self.goalCommand("clear") + "\n", to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, "")
        XCTAssertNil(DeckGoalParser.claudeGoal(logPath: url.path, screen: plainScreen, scans: scans))
    }

    // MARK: The screen line ends the goal

    func testScreenWithoutTheLineEndsAnActiveGoal() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.goalCommand("Ship"), Self.sentinel("Ship"), Self.checkIn("Ship")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, "Ship")
        XCTAssertNil(DeckGoalParser.claudeGoal(logPath: url.path, screen: plainScreen, scans: scans))
    }

    /// A screen with no goal line never makes Deck scan a log it has not read yet.
    func testNoGoalOnScreenReadsNothing() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.goalCommand("Ship"), Self.sentinel("Ship"), Self.filler(bytes: 100_000)], to: url)
        XCTAssertNil(DeckGoalParser.claudeGoal(logPath: url.path, screen: plainScreen, scans: scans))
        XCTAssertNil(DeckGoalParser.claudeGoal(logPath: url.path, screen: "", scans: scans))
        XCTAssertEqual(scans.stats, DeckClaudeGoalScans.Stats())
    }

    func testARewrittenLogIsScannedAgain() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans()
        try write([Self.filler(bytes: 10_000), Self.sentinel("First")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, "First")
        try write([Self.sentinel("Second")], to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, "Second")
        XCTAssertEqual(scans.stats.whole, 2)
    }

    // MARK: Cost

    /// A big log read twice: the second read reads nothing; an append reads only what was appended.
    func testABigLogIsScannedOnce() throws {
        let url = try scratchFile()
        let goal = "Every endpoint has a contract test"
        try write([Self.sentinel(goal), Self.filler(bytes: 32 << 20)], to: url)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let scans = DeckClaudeGoalScans()

        let firstStart = Date()
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, goal)
        let firstTime = Date().timeIntervalSince(firstStart)
        let afterFirst = scans.stats
        XCTAssertEqual(afterFirst.whole, 1)
        XCTAssertGreaterThanOrEqual(afterFirst.bytesRead, size - 1024)

        let secondStart = Date()
        for _ in 0..<50 {
            XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, goal)
        }
        let secondTime = Date().timeIntervalSince(secondStart) / 50
        XCTAssertEqual(scans.stats.whole, 1, "an unchanged log is not scanned again")
        XCTAssertEqual(scans.stats.unchanged, 50)
        XCTAssertEqual(scans.stats.bytesRead, afterFirst.bytesRead, "an unchanged log is not read")

        let added = Self.reply("One more step.") + "\n" + Self.checkIn(goal, reason: "One endpoint left.") + "\n"
        try append(added, to: url)
        XCTAssertEqual(DeckGoalParser.claudeGoal(logPath: url.path, screen: activeScreen, scans: scans)?.objective, goal)
        XCTAssertEqual(scans.stats.whole, 1)
        XCTAssertEqual(scans.stats.appended, 1)
        XCTAssertEqual(scans.stats.bytesRead - afterFirst.bytesRead, added.utf8.count, "only the appended bytes are read")
        print(String(format: "DeckClaudeGoalTests: %d MB log, first read %.1f ms, unchanged read %.3f ms",
                     size >> 20, firstTime * 1000, secondTime * 1000))
    }

    // MARK: End to end

    /// The reader puts the log's goal text on a Claude Code tab's transcript.
    /// The tab's Claude Code, for the reader: a pid no process has (macOS pids stay below 99999)
    /// and the environment read from it, without `CLAUDE_CONFIG_DIR`. Its config folder is then
    /// `<home>/.claude`, which keeps no `sessions/` registry (a Claude Code from before it), so the
    /// project's newest log is its conversation.
    static let claudePID: Int32 = 99_999
    static func claudeEnvironment(_ pid: Int32) -> [String: String]? { pid == claudePID ? [:] : nil }

    func testTheReaderPutsTheGoalTextOnAClaudeTranscript() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-goal-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/demo/repos/goal"
        let projectDir = home.appendingPathComponent(".claude/projects/\(DeckLocalTrackAReader.encodeClaudeProjectDir(cwd))")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let log = projectDir.appendingPathComponent("147fae9f-0000-4000-8000-0000000000aa.jsonl")
        let goal = "The release checklist is done"
        try write([Self.prompt("Hello"), Self.reply("Hi."), Self.goalCommand(goal), Self.sentinel(goal), Self.reply("Starting.")], to: log)
        let status = DeckProgramStatus.parse(
            id: "", record: ["app": "claude-code", "state": "working", "msg": "", "title": "", "updated_at_ms": NSNumber(value: 0)]
        )
        let tab = DeckBlockSnapshot(
            block_id: "block:goal", window_id: "window:goal", session_id: "session:goal", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: cwd, cols: 120, rows: 40, pid: Self.claudePID, foreground_group: Self.claudePID,
            starting: false, exited: nil, output_seq: 1, statuses: ["": status]
        )
        let read = DeckLocalTrackAReader.extractTranscript(block: tab, capturedPlain: activeScreen, homeDir: home.path,
                                                           processEnvironment: Self.claudeEnvironment).transcript
        XCTAssertEqual(read.source, "track_a_claude")
        XCTAssertEqual(read.goal_state, DeckGoalState(objective: goal, status: .active, duration_label: "12m 30s"))
    }
}
