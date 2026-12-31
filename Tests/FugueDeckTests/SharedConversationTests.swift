import FugueTestDefaults
import XCTest
@testable import FugueDeck

/// The conversations under `shared/fixtures/conversations`: each folder holds an agent's log and
/// `deck.json`, what is read from it. The server's readers read the same ones (`shared_tests` of
/// `fugue-conversations`' `deck_log`), so the two cannot part unnoticed.
///
/// `FUGUE_WRITE_CONVERSATIONS=1` writes `deck.json` as this reader has it: look at the change, then
/// run the server's test.
final class SharedConversationTests: XCTestCase {
    func testEverySharedConversationReadsTheSameHere() throws {
        let files = FileManager.default
        let writing = ProcessInfo.processInfo.environment["FUGUE_WRITE_CONVERSATIONS"] == "1"
        let root = SharedFiles.url("fixtures/conversations")
        var count = 0
        for agent in try files.contentsOfDirectory(atPath: root.path).filter({ !$0.hasPrefix(".") }).sorted() {
            for name in try files.contentsOfDirectory(atPath: root.appendingPathComponent(agent).path).filter({ !$0.hasPrefix(".") }).sorted() {
                let folder = root.appendingPathComponent("\(agent)/\(name)")
                // A copy: reading Cursor's database leaves files beside it.
                let copy = files.temporaryDirectory.appendingPathComponent("fugue-shared-conversation-\(UUID().uuidString)")
                try files.copyItem(at: folder, to: copy)
                defer { try? files.removeItem(at: copy) }
                let log = try XCTUnwrap(try files.contentsOfDirectory(atPath: copy.path).first { $0.hasSuffix(".jsonl") || $0.hasSuffix(".db") }, "\(agent)/\(name)")
                let read = try Self.reading(agent, copy.appendingPathComponent(log)).replacingOccurrences(of: copy.path + "/", with: "$DIR/") + "\n"
                let expected = folder.appendingPathComponent("deck.json")
                if writing { try read.write(to: expected, atomically: true, encoding: .utf8) }
                let shared = try String(contentsOf: expected, encoding: .utf8)
                XCTAssertEqual(read, shared, "\(agent)/\(name)\(Self.difference(read, shared))")
                count += 1
            }
        }
        XCTAssertGreaterThan(count, 20)
    }

    /// What Deck reads from `log`, as the server sends it.
    private static func reading(_ agent: String, _ log: URL) throws -> String {
        let read: DeckParsedLog?
        switch agent {
        case "claude": read = DeckLocalTrackAReader.parseClaudeLog(at: log)
        case "claude-sub": read = DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: log).map { DeckParsedLog(turns: $0, earlierOffset: nil) }
        case "codex": read = DeckLocalTrackAReader.parseCodexLog(at: log)
        case "agy": read = DeckLocalTrackAReader.parseAntigravityLog(at: log)
        case "cursor": read = DeckLocalTrackAReader.parseCursorLog(at: log)
        default: throw XCTSkip("no reader for \(agent)")
        }
        let log = try XCTUnwrap(read)
        var turns = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(log.turns)) as? [[String: Any]])
        for (index, turn) in log.turns.enumerated() { turns[index]["at"] = turn.logOffset }
        let conversation: [String: Any] = [
            "turns": turns,
            "earlier_offset": log.earlierOffset.map { $0 as Any } ?? NSNull(),
            "side_chat": try log.sideChat.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull(),
        ]
        let data = try JSONSerialization.data(withJSONObject: conversation, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// The first line two readings differ in.
    private static func difference(_ read: String, _ shared: String) -> String {
        let (a, b) = (read.components(separatedBy: "\n"), shared.components(separatedBy: "\n"))
        guard let line = zip(a, b).enumerated().first(where: { $1.0 != $1.1 }) else { return "" }
        return " line \(line.offset + 1): read \(line.element.0), expected \(line.element.1)"
    }
}
