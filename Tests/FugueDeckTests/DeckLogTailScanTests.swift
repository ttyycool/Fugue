import Darwin
import Foundation
import XCTest
@testable import FugueDeck

/// The scans that follow a log's end read only what was appended (`DeckClaudeTailScans`,
/// `DeckUsageScans`, Cursor's `CursorChatMemory` facts): whatever was appended, in whatever
/// pieces, they give what a scan of the whole window gives. Plus what each read costs, before
/// and after (`FUGUE_DECK_LOG_COST_REPORT=<file>`).
final class DeckLogTailScanTests: XCTestCase {
    private typealias Reader = DeckLocalTrackAReader

    override func setUp() {
        super.setUp()
        DeckClaudeTailScans.shared.forget()
        DeckUsageScans.shared.forget()
        Reader.cursorChatMemory.forget()
    }

    private func scratchFile(_ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    // MARK: Logs with questions, usage and images

    /// Writes `lines` in random pieces (cut anywhere), checking after many pieces.
    @discardableResult
    private func appendInPieces(_ lines: [Data], to url: URL, maxPiece: Int, seed: UInt64,
                                check: (Int) -> Void) throws -> Int {
        var rng = SeededGenerator(seed: seed)
        let all = lines.reduce(Data(), +)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var written = 0
        var checks = 0
        while written < all.count {
            let piece = min(all.count - written, Int.random(in: 1...maxPiece, using: &rng))
            try handle.write(contentsOf: all.subdata(in: written..<(written + piece)))
            written += piece
            guard piece > maxPiece / 3 || written == all.count || Int.random(in: 0..<3, using: &rng) == 0 else { continue }
            check(written)
            checks += 1
        }
        return checks
    }

    /// What the scan read before: the window's lines read whole.
    private func expectedTail(_ url: URL) -> DeckClaudeTailScans.Result {
        let lines = Reader.readTail(at: url, maxBytes: DeckClaudeTailScans.windowBytes, before: nil, quantum: nil).records.map(\.line)
        return DeckClaudeTailScans.Result(question: DeckClaudeQuestion.pendingQuestion(inLogLines: lines), lines: lines)
    }

    func testTheClaudeQuestionAndLinesFollowAppendedPiecesAsAWholeScanGivesThem() throws {
        var questions = 0
        for (seed, window) in [(UInt64(1), 24 * 1024), (2, 48 * 1024), (3, 512 * 1024)] {
            let url = try scratchFile("claude-\(seed).jsonl")
            let lines = DeckFollowedLogFixtures.claudeLines(count: window > 100_000 ? 4_000 : 1_500, seed: seed)
            try DeckClaudeTailScans.$windowOverride.withValue(window) {
                var withLines = false
                try appendInPieces(lines, to: url, maxPiece: window / 4, seed: seed) { written in
                    withLines.toggle()
                    let read = DeckClaudeTailScans.shared.read(url, lines: withLines)
                    let expected = expectedTail(url)
                    XCTAssertEqual(read.question, expected.question, "seed \(seed), after \(written) bytes")
                    if withLines { XCTAssertEqual(read.lines, expected.lines, "seed \(seed), after \(written) bytes") }
                    if expected.question != nil { questions += 1 }
                }
            }
        }
        let stats = DeckClaudeTailScans.shared.stats
        print("[deck-tail] claude question: \(stats.appended) appended, \(stats.whole) whole, \(stats.unchanged) unchanged; \(questions) checks with a question pending")
        XCTAssertGreaterThan(stats.appended, stats.whole * 4, "most reads take only what was appended")
        XCTAssertGreaterThan(questions, 20)
    }

    /// A test match: a main-conversation reply's usage, as Claude Code's meter reads it.
    private static func usage(_ line: Substring) -> DeckTokenUsageSnapshot? {
        guard line.contains("\"usage\""),
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
              let message = obj["message"] as? [String: Any], let usage = message["usage"] as? [String: Any],
              message["model"] as? String != "<synthetic>" else { return nil }
        let input = usage["input_tokens"] as? Int ?? 0
        let output = usage["output_tokens"] as? Int ?? 0
        return DeckTokenUsageSnapshot(usedTokens: input + output, maxTokens: nil, inputTokens: input, cachedInputTokens: 0, outputTokens: output)
    }

    /// The newest matching line starting after `size - span` (any, when the log is shorter),
    /// a line still being written included: what `scanTailProgressively` finds.
    private static func expectedUsage(_ url: URL, span: Int) -> DeckTokenUsageSnapshot? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let windowStart = data.count > span ? data.count - span : 0
        var lineStart = 0
        var lines: [(Int, Range<Int>)] = []
        for (i, byte) in data.enumerated() where byte == 0x0A {
            if i > lineStart { lines.append((lineStart, lineStart..<i)) }
            lineStart = i + 1
        }
        if lineStart < data.count { lines.append((lineStart, lineStart..<data.count)) }
        for (offset, range) in lines.reversed() where windowStart == 0 || offset > windowStart {
            if let found = usage(String(decoding: data.subdata(in: range), as: UTF8.self)[...]) { return found }
        }
        return nil
    }

    func testTheContextMeterFollowsAppendedPiecesAsAWholeScanGivesIt() throws {
        var found = 0
        for (seed, span) in [(UInt64(4), 16 * 1024), (5, 64 * 1024)] {
            let url = try scratchFile("usage-\(seed).jsonl")
            try DeckUsageScans.$spanOverride.withValue(span) {
                try appendInPieces(DeckFollowedLogFixtures.claudeLines(count: 1_500, seed: seed), to: url, maxPiece: span / 3, seed: seed) { written in
                    let read = DeckUsageScans.shared.usage(parser: "t", url: url, match: Self.usage)
                    let expected = Self.expectedUsage(url, span: span)
                    XCTAssertEqual(read, expected, "seed \(seed), span \(span), after \(written) bytes")
                    if expected != nil { found += 1 }
                }
            }
        }
        // The real span, against `scanTailProgressively` itself (64 KB, 256 KB, 2 MB windows).
        let url = try scratchFile("usage-real.jsonl")
        try appendInPieces(DeckFollowedLogFixtures.claudeLines(count: 9_000, seed: 6), to: url, maxPiece: 200_000, seed: 6) { written in
            let read = DeckUsageScans.shared.usage(parser: "t", url: url, match: Self.usage)
            XCTAssertEqual(read, Reader.scanTailProgressively(of: url, match: Self.usage), "after \(written) bytes")
        }
        print("[deck-tail] usage: \(DeckUsageScans.shared.appendedReads) appended, \(DeckUsageScans.shared.wholeScans) whole; \(found) checks found a meter")
        XCTAssertGreaterThan(DeckUsageScans.shared.appendedReads, DeckUsageScans.shared.wholeScans * 4)
        XCTAssertGreaterThan(found, 20)
    }

    /// A log replaced, truncated, rewritten in place or deleted is scanned whole again.
    func testAReplacedTruncatedOrRewrittenLogIsScannedWhole() throws {
        let url = try scratchFile("log.jsonl")
        let lines = DeckFollowedLogFixtures.claudeLines(count: 600, seed: 7)
        func check(_ what: String) {
            XCTAssertEqual(DeckClaudeTailScans.shared.read(url, lines: true), expectedTail(url), what)
            XCTAssertEqual(DeckUsageScans.shared.usage(parser: "t", url: url, match: Self.usage),
                           Reader.scanTailProgressively(of: url, match: Self.usage), what)
        }
        try lines.prefix(400).reduce(Data(), +).write(to: url)
        check("first")
        // Rewritten in place: same length, other bytes before where it was read to.
        var data = try Data(contentsOf: url)
        let tail = lines.prefix(400).suffix(40).reduce(Data(), +)
        data.replaceSubrange((data.count - tail.count)..<data.count, with: lines.suffix(40).reduce(Data(), +).prefix(tail.count))
        try data.write(to: url)
        check("rewritten")
        // Truncated.
        try lines.prefix(200).reduce(Data(), +).write(to: url)
        check("truncated")
        // Replaced by another file (another inode), longer.
        let other = url.deletingLastPathComponent().appendingPathComponent("other.jsonl")
        try lines.reduce(Data(), +).write(to: other)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: other)
        check("replaced")
        try FileManager.default.removeItem(at: url)
        check("deleted")
    }

    // MARK: Cursor

    /// A Cursor message id (32 bytes of its root) reads as `String(format: "%02x")` per byte gave it.
    func testCursorIDsAreTheHexTheyWere() {
        var rng = SeededGenerator(seed: 9)
        for _ in 0..<500 {
            let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) }
            XCTAssertEqual(Reader.lowercaseHex(bytes[...]), bytes.map { String(format: "%02x", $0) }.joined())
        }
        XCTAssertEqual(Reader.lowercaseHex([0, 15, 16, 255][...]), "000f10ff")
    }

    func testCursorQuestionAndGoalFollowAddedMessagesAsAWholeScanGivesThem() throws {
        let url = try scratchFile("store.db")
        let messages = DeckFollowedLogFixtures.cursorMessages(count: 500, seed: 8)
        var rng = SeededGenerator(seed: 8)
        var shown = 2
        var checks = 0, questions = 0, goals = 0, wholeFolds = 0
        // The memory is shared with other tests: count only this test's folds.
        let foldedBefore = Reader.cursorChatMemory.messagesFolded
        while shown < messages.count {
            shown = min(messages.count, shown + Int.random(in: 1...6, using: &rng))
            var listed = Array(messages.prefix(shown))
            if shown % 9 == 0, listed.count > 30 {
                listed.replaceSubrange(1..<20, with: [["role": "user", "content": "<user_info>summary of \(shown)</user_info>"]])
            }
            try DeckAgentLogFixtures.writeCursorStore(listed, at: url)
            wholeFolds += listed.count
            let facts = Reader.cursorStoreRead(at: url).facts
            let question = DeckCursorQuestion.pendingQuestion(inCursorMessages: listed)
            let goal = DeckGoalParser.goal(inCursorMessages: listed)
            XCTAssertEqual(facts.question, question, "after \(shown) messages")
            XCTAssertEqual(facts.goal, goal, "after \(shown) messages")
            if question != nil { questions += 1 }
            if goal != nil { goals += 1 }
            checks += 1
        }
        print("[deck-tail] cursor: \(checks) checks, \(questions) with a question, \(goals) with a goal; \(Reader.cursorChatMemory.messagesFolded - foldedBefore) messages folded, \(wholeFolds) when read whole")
        XCTAssertGreaterThan(questions, 5)
        XCTAssertGreaterThan(goals, 20)
        XCTAssertLessThan(Reader.cursorChatMemory.messagesFolded - foldedBefore, wholeFolds / 3)
    }
}
