import XCTest
@testable import FugueDeck

/// Fugue Agents' reading of Antigravity (`agy`) transcripts, for the server's port of it
/// (`server/crates/fugue-conversations/src/deck_log_agy.rs`). With `FUGUE_DECK_PARITY_AGY_LOGS` (paths,
/// comma-separated) set, each log's end as Deck reads it is written beside it as `<log>.deck.json`
/// (its turns as Deck encodes them), and, when the log has more before that end, the page before it
/// as `<log>.deck-earlier.json` (`before`: where the end starts, its `turns` and `earlier_offset`).
/// The server's test `deck_log::agy::tests::transcripts_read_as_deck_reads_them` compares with them.
/// Skipped otherwise.
@MainActor
final class DeckWebAntigravityProbeTests: XCTestCase {
    private struct Page: Encodable {
        let before: Int
        let turns: [DeckTranscriptTurn]
        let earlier_offset: Int?
    }

    func testWriteDecksAntigravityReading() throws {
        guard let logs = ProcessInfo.processInfo.environment["FUGUE_DECK_PARITY_AGY_LOGS"] else {
            throw XCTSkip("FUGUE_DECK_PARITY_AGY_LOGS not set")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for log in logs.split(separator: ",").map(String.init) where !log.isEmpty {
            let url = URL(fileURLWithPath: log)
            let end = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityLog(at: url), "no turns in \(log)")
            try encoder.encode(end.turns).write(to: URL(fileURLWithPath: log + ".deck.json"))
            let earlierURL = URL(fileURLWithPath: log + ".deck-earlier.json")
            try? FileManager.default.removeItem(at: earlierURL)
            if let before = end.earlierOffset {
                let page = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: "track_a_antigravity", path: log, before: before))
                try encoder.encode(Page(before: before, turns: page.turns, earlier_offset: page.earlierOffset)).write(to: earlierURL)
            }
        }
    }
}
