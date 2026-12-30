import XCTest
@testable import FugueDeck

/// What a refresh of a long conversation compares (`DeckTurnSegmentCache`).
@MainActor
final class DeckTurnSegmentCacheTests: XCTestCase {
    /// A turn as a log read anew gives it: equal to the last one, in storage of its own.
    private func turn(_ output: String = "通过") -> DeckTranscriptTurn {
        let tool = DeckToolSummary(name: "Bash", detail: "./check", output: String(repeating: output, count: 400))
        return DeckTranscriptTurn(id: "a1", kind: .assistant, text: "好了", tools: [tool], steps: [DeckTimelineStep(id: "s1", kind: .tool, tool: tool)])
    }

    private func storage(_ turn: DeckTranscriptTurn) -> UnsafePointer<DeckToolSummary>? {
        turn.tools.withUnsafeBufferPointer(\.baseAddress)
    }

    /// The log is read again every few seconds and the conversation refreshed many times a second:
    /// each read is compared in full once, then is the one kept, which costs nothing to compare.
    func testTheTurnLastShownIsTheOneKept() throws {
        let cache = DeckTurnSegmentCache()
        let first = turn(), again = turn()
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(storage(first), storage(again), "two reads of the log")

        _ = DeckConversationRow.rows(for: [first], lastTurnIsWorking: false, cache: cache)
        XCTAssertEqual(storage(try XCTUnwrap(cache.entries["a1"]).turn), storage(first))
        let segments = try XCTUnwrap(cache.entries["a1"]).segments

        _ = DeckConversationRow.rows(for: [again], lastTurnIsWorking: false, cache: cache)
        let kept = try XCTUnwrap(cache.entries["a1"])
        XCTAssertEqual(storage(kept.turn), storage(again))
        XCTAssertEqual(kept.segments.map(\.id), segments.map(\.id), "its rows stay as they are")
    }

    func testAChangedTurnIsCutAnew() throws {
        let cache = DeckTurnSegmentCache()
        _ = DeckConversationRow.rows(for: [turn()], lastTurnIsWorking: false, cache: cache)
        let changed = turn("失败")
        _ = DeckConversationRow.rows(for: [changed], lastTurnIsWorking: false, cache: cache)
        XCTAssertEqual(try XCTUnwrap(cache.entries["a1"]).turn, changed)
    }
}
