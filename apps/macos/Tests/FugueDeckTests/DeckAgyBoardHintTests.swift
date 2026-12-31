import XCTest
@testable import FugueDeck

/// agy's swarm tools return a hint about its terminal UI ("Run /swarm board (default shortcut
/// alt+s) to open the live board."), and Gemini often copies it into its reply. Fugue Agents has
/// no such board: the line is left out of the reply, the rest of the reply is kept.
final class DeckAgyBoardHintTests: XCTestCase {
    func testAReplyDropsTheSwarmBoardHintAgyCopiesIntoIt() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        {"type":"USER_INPUT","content":"<USER_REQUEST>\\n进度如何\\n</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","content":"第 3 步已经完成。\\n\\nRun /swarm board (default shortcut alt+s) to open the live board.\\n"}
        """.write(to: file, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: file))
        XCTAssertEqual(turns.last?.steps.last?.text, "第 3 步已经完成。")
    }

    func testOnlyTheHintLineGoes() {
        XCTAssertEqual(DeckLocalTrackAReader.antigravityReplyText("Run /swarm board (default shortcut alt+s) to open the live board."), "")
        let mention = "The swarm board shows 3 workers; run /swarm board to see them."
        XCTAssertEqual(DeckLocalTrackAReader.antigravityReplyText(mention), mention)
        XCTAssertEqual(DeckLocalTrackAReader.antigravityReplyText("  Line one\nLine two\n"), "Line one\nLine two")
    }
}
