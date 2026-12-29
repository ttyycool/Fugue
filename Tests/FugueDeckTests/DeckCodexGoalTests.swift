import Foundation
import XCTest
@testable import FugueDeck

/// Codex's and TRAE's `/goal` text and status from the rollout's `thread_goal_updated` events
/// (`DeckCodexGoal`), refined by the live screen line. Fixtures are synthetic records shaped as
/// Codex 0.177 writes them.
final class DeckCodexGoalTests: XCTestCase {
    private let pursuingScreen = "  Pursuing goal (1m 2s)\n› \n"
    private let achievedScreen = "  Goal achieved (5m 10s)\n› \n"
    private let pausedScreen = "  Goal paused (/goal resume)\n› \n"
    private let plainScreen = "› Ask Codex to do anything\n"

    private func scratchFile() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-codex-goal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("rollout-2026-12-14T10-00-00-01a26f78-0000-7000-8000-000000000001.jsonl")
    }

    private static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func goalUpdated(_ objective: String, status: String) -> String {
        json(["timestamp": "2026-12-14T10:00:00.000Z", "type": "event_msg",
              "payload": ["type": "thread_goal_updated", "threadId": "01a26f78-0000-7000-8000-000000000001",
                          "goal": ["threadId": "01a26f78-0000-7000-8000-000000000001", "objective": objective, "status": status,
                                   "tokensUsed": 0, "timeUsedSeconds": 0, "createdAt": 1_797_167_810, "updatedAt": 1_797_167_810]]])
    }

    private static func message(_ text: String) -> String {
        json(["timestamp": "2026-12-14T10:00:01.000Z", "type": "response_item",
              "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]])
    }

    private func append(_ lines: [String], to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    func testRecordShapes() {
        XCTAssertEqual(DeckCodexGoal.record(inLine: Data(Self.goalUpdated("Ship", status: "active").utf8)),
                       .goal(DeckGoalState(objective: "Ship", status: .active)))
        XCTAssertEqual(DeckCodexGoal.record(inLine: Data(Self.goalUpdated("Ship", status: "complete").utf8)),
                       .goal(DeckGoalState(objective: "Ship", status: .complete)))
        for status in ["paused", "budgetLimited", "usageLimited", "blocked"] {
            XCTAssertEqual(DeckCodexGoal.record(inLine: Data(Self.goalUpdated("Ship", status: status).utf8)),
                           .goal(DeckGoalState(objective: "Ship", status: .paused)), status)
        }
        XCTAssertNil(DeckCodexGoal.record(inLine: Data(Self.message(#"It logs "thread_goal_updated" events"#).utf8)))
    }

    /// Set, achieved, and kept once the line is gone; the rollout is not read while the screen
    /// shows no goal line and Deck never read it.
    func testSetAndAchievedFollowTheRollout() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans(newestRecord: { DeckCodexGoal.newestRecord(in: $0, range: $1) })
        let goal = "Codex goal cards name their goal"
        try append([Self.message("Hello"), Self.goalUpdated(goal, status: "active"), Self.message("Working.")], to: url)

        XCTAssertNil(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: plainScreen, scans: scans))
        XCTAssertEqual(scans.stats, DeckClaudeGoalScans.Stats(), "no goal line, nothing read")

        XCTAssertEqual(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: pursuingScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .active, duration_label: "1m 2s"))
        XCTAssertEqual(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: pausedScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .paused))

        try append([Self.message("All done."), Self.goalUpdated(goal, status: "complete")], to: url)
        XCTAssertEqual(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: achievedScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .complete, duration_label: "5m 10s"))
        XCTAssertEqual(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: plainScreen, scans: scans),
                       DeckGoalState(objective: goal, status: .complete))
        XCTAssertEqual(scans.stats.whole, 1, "only the first read scans the rollout")
    }

    /// Achieved before Deck first read the rollout: the `Goal achieved` line has it read.
    func testAGoalAchievedBeforeTheFirstReadShowsItsObjective() throws {
        let url = try scratchFile()
        let scans = DeckClaudeGoalScans(newestRecord: { DeckCodexGoal.newestRecord(in: $0, range: $1) })
        try append([Self.goalUpdated("Ship it", status: "active")] + (0..<200).map { Self.message("Step \($0)") }
                   + [Self.goalUpdated("Ship it", status: "complete")], to: url)
        XCTAssertEqual(DeckGoalParser.codexGoal(rolloutPath: url.path, screen: achievedScreen, scans: scans)?.objective, "Ship it")
    }
}
