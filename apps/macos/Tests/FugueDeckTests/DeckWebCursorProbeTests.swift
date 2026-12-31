import Foundation
import XCTest
@testable import FugueDeck

/// Fugue Agents' reading of Cursor chats, for the server's port of it (`deck_log_cursor.rs`): with
/// `FUGUE_DECK_PARITY_CURSOR_STORES` (`store.db` paths, comma-separated) set, each chat's end as
/// Deck encodes it is written beside its store as `<store>.deck.json`, and, when the chat has
/// earlier turns, the page before the end as `<store>.deck-earlier.json` (`before`, `turns`,
/// `earlier_offset`). The server's test `stores_read_as_deck_reads_them` compares with these.
/// Skipped otherwise.
@MainActor
final class DeckWebCursorProbeTests: XCTestCase {
    private struct Page: Encodable {
        let before: Int
        let turns: [DeckTranscriptTurn]
        let earlier_offset: Int?
    }

    func testWriteDecksCursorReading() throws {
        guard let stores = ProcessInfo.processInfo.environment["FUGUE_DECK_PARITY_CURSOR_STORES"] else {
            throw XCTSkip("FUGUE_DECK_PARITY_CURSOR_STORES not set")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for store in stores.split(separator: ",").map(String.init) {
            let url = URL(fileURLWithPath: store)
            let earlierFile = URL(fileURLWithPath: store + ".deck-earlier.json")
            try? FileManager.default.removeItem(at: earlierFile)
            let log = try XCTUnwrap(DeckLocalTrackAReader.parseCursorLog(at: url), "no turns in \(store)")
            try encoder.encode(log.turns).write(to: URL(fileURLWithPath: store + ".deck.json"))
            if let before = log.earlierOffset {
                let page = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: "track_a_cursor", path: store, before: before))
                try encoder.encode(Page(before: before, turns: page.turns, earlier_offset: page.earlierOffset))
                    .write(to: earlierFile)
            }
        }
    }
}
