import CryptoKit
import Foundation
import XCTest
@testable import FugueDeck

/// The agents' logs are read once and then only as far as they grew (`DeckIncrementalLogs`,
/// Cursor's `CursorChatMemory`). Whatever was appended, in whatever pieces, the result must be
/// the one a parse of the whole log gives.
final class DeckIncrementalLogTests: XCTestCase {
    private typealias Reader = DeckLocalTrackAReader

    override func setUp() {
        super.setUp()
        DeckIncrementalLogs.shared.forget()
        Reader.cursorChatMemory.forget()
    }

    private func scratchFile(_ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-inc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    private static func line(_ object: [String: Any]) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    // MARK: Appending in pieces

    /// Writes `lines` to `url` in random pieces (cut anywhere, inside lines too), reading after
    /// each piece, and compares the incremental read with a parse of the whole window.
    private func appendInPieces(_ lines: [Data], to url: URL, maxPiece: Int, seed: UInt64, file: StaticString = #filePath, line: UInt = #line,
                                read: (URL) -> DeckParsedLog?, whole: (URL) -> DeckParsedLog?) throws -> Int {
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
            // Not after every piece of a large log: often enough to cover every kind of change.
            guard piece > maxPiece / 3 || written == all.count || Int.random(in: 0..<4, using: &rng) == 0 else { continue }
            let incremental = read(url)
            let expected = whole(url)
            checks += 1
            if incremental != expected {
                XCTFail("after \(written) of \(all.count) bytes: incremental \(incremental?.turns.count ?? -1) turns, whole \(expected?.turns.count ?? -1)",
                        file: file, line: line)
                if let a = incremental?.turns, let b = expected?.turns {
                    for (x, y) in zip(a, b) where x != y {
                        XCTFail("first difference:\n\(x)\nvs\n\(y)", file: file, line: line)
                        break
                    }
                }
                return checks
            }
        }
        return checks
    }

    /// Small windows, so the window's start moves many times over a few hundred KB.
    private func withSmallWindow<T>(_ body: () throws -> T) rethrows -> T {
        try Reader.$endWindowOverride.withValue((bytes: 48 * 1024, quantum: 16 * 1024), operation: body)
    }

    func testClaudeLogReadIncrementallyEqualsAWholeParse() throws {
        for seed in UInt64(1)...4 {
            let url = try scratchFile("claude-\(seed).jsonl")
            let lines = DeckAgentLogFixtures.claudeLog(records: 1_500, seed: seed)
            let checks = try withSmallWindow {
                try appendInPieces(lines, to: url, maxPiece: 2_000, seed: seed,
                                   read: { Reader.parseClaudeLog(at: $0) },
                                   whole: { Reader.foldWhole(Reader.ClaudeLogFold(url: $0, sideChain: false), window: Reader.readLogWindow(at: $0, before: nil)) })
            }
            XCTAssertGreaterThan(checks, 50)
        }
        let stats = DeckIncrementalLogs.shared.stats
        print("[deck-inc] claude reads: \(stats)")
        XCTAssertGreaterThan(stats.appended, stats.whole * 3, "most reads only fold what was appended")
    }

    func testClaudeSubagentLogReadIncrementallyEqualsAWholeParse() throws {
        let url = try scratchFile("agent-1.jsonl")
        let checks = try withSmallWindow {
            try appendInPieces(DeckAgentLogFixtures.claudeLog(records: 600, seed: 9), to: url, maxPiece: 3_000, seed: 9,
                               read: { url in Reader.parseClaudeSubagentTranscript(at: url).map { DeckParsedLog(turns: $0, earlierOffset: nil) } },
                               whole: { url in Reader.foldWhole(Reader.ClaudeLogFold(url: url, sideChain: true),
                                                                window: Reader.readLogWindow(at: url, before: nil)).map { DeckParsedLog(turns: $0.turns, earlierOffset: nil) } })
        }
        XCTAssertGreaterThan(checks, 20)
    }

    func testCodexRolloutReadIncrementallyEqualsAWholeParse() throws {
        for seed in UInt64(1)...4 {
            let url = try scratchFile("rollout-\(seed).jsonl")
            // Item events start partway: everything read before reads differently from then on.
            let lines = DeckAgentLogFixtures.codexLog(records: 1_500, seed: seed, itemsFrom: seed == 1 ? 0 : 300 * Int(seed))
            let checks = try withSmallWindow {
                try appendInPieces(lines, to: url, maxPiece: 1_500, seed: seed,
                                   read: { Reader.parseCodexLog(at: $0) },
                                   whole: { Reader.foldWhole(Reader.CodexLogFold(url: $0), window: Reader.readLogWindow(at: $0, before: nil)) })
            }
            XCTAssertGreaterThan(checks, 50)
        }
        let stats = DeckIncrementalLogs.shared.stats
        print("[deck-inc] codex reads: \(stats)")
        XCTAssertGreaterThan(stats.refolded, 0, "an item reporting a shown call folds again from a checkpoint")
        XCTAssertGreaterThan(stats.appended + stats.refolded, stats.whole * 3)
    }

    func testAntigravityLogReadIncrementallyEqualsAWholeParse() throws {
        for seed in UInt64(1)...3 {
            let url = try scratchFile("transcript.jsonl")
            let checks = try withSmallWindow {
                try appendInPieces(DeckAgentLogFixtures.antigravityLog(records: 1_200, seed: seed), to: url, maxPiece: 1_500, seed: seed,
                                   read: { Reader.parseAntigravityLog(at: $0) },
                                   whole: { Reader.foldWhole(Reader.AntigravityLogFold(), window: Reader.readLogWindow(at: $0, before: nil)) })
            }
            XCTAssertGreaterThan(checks, 50)
        }
    }

    /// The usual window (4 MB, moving in 1 MB steps) over a 3 MB Claude log grown to 6 MB.
    func testAFullSizeClaudeLogReadIncrementallyEqualsAWholeParse() throws {
        let url = try scratchFile("big.jsonl")
        let lines = DeckAgentLogFixtures.claudeLog(records: 9_000, seed: 77)
        let checks = try appendInPieces(lines, to: url, maxPiece: 40_000, seed: 77,
                                        read: { Reader.parseClaudeLog(at: $0) },
                                        whole: { Reader.foldWhole(Reader.ClaudeLogFold(url: $0, sideChain: false), window: Reader.readLogWindow(at: $0, before: nil)) })
        XCTAssertGreaterThan(checks, 50)
    }

    // MARK: Replaced, truncated, rewritten

    func testAReplacedTruncatedOrRewrittenLogIsReadWhole() throws {
        let url = try scratchFile("claude.jsonl")
        let whole = { Reader.foldWhole(Reader.ClaudeLogFold(url: url, sideChain: false), window: Reader.readLogWindow(at: url, before: nil)) }
        let first = DeckAgentLogFixtures.claudeLog(records: 300, seed: 5).reduce(Data(), +)
        let second = DeckAgentLogFixtures.claudeLog(records: 400, seed: 6).reduce(Data(), +)
        try withSmallWindow {
            try first.write(to: url)
            XCTAssertEqual(Reader.parseClaudeLog(at: url), whole())
            // Another file in its place (`/clear` writes a new one; a rotation renames).
            let other = url.deletingLastPathComponent().appendingPathComponent("other.jsonl")
            try second.write(to: other)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: other)
            XCTAssertEqual(Reader.parseClaudeLog(at: url), whole())
            // Truncated to less than was read.
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(second.count / 3))
            try handle.close()
            XCTAssertEqual(Reader.parseClaudeLog(at: url), whole())
            // Rewritten in place, longer than before, same file.
            let rewrite = try FileHandle(forWritingTo: url)
            try rewrite.seek(toOffset: 0)
            try rewrite.write(contentsOf: first + first.prefix(5_000))
            try rewrite.close()
            XCTAssertEqual(Reader.parseClaudeLog(at: url), whole())
            // Gone.
            try FileManager.default.removeItem(at: url)
            XCTAssertNil(Reader.parseClaudeLog(at: url))
        }
    }

    // MARK: How many are kept

    private func answerLog(_ name: String, answer: String) throws -> URL {
        let url = try scratchFile(name)
        try (Self.line(["type": "user", "message": ["content": "Prompt of \(name)"]])
            + Self.line(["type": "assistant", "message": ["content": [["type": "text", "text": answer]]]])).write(to: url)
        return url
    }

    private func read(_ url: URL, in logs: DeckIncrementalLogs) -> DeckParsedLog? {
        logs.log(Reader.ClaudeLogFold(url: url, sideChain: false), key: url.path, url: url)
    }

    /// As many logs as a day has agent tabs are all kept: read again, none is parsed again.
    func testTheLogsOfADaysTabsAreAllKept() throws {
        let logs = DeckIncrementalLogs()
        let urls = try (0..<40).map { try answerLog("day-\($0).jsonl", answer: "Answer \($0)") }
        let first = urls.map { read($0, in: logs) }
        XCTAssertEqual(logs.stats, .init(whole: 40))
        XCTAssertEqual(urls.map { read($0, in: logs) }, first)
        XCTAssertEqual(logs.stats, .init(unchanged: 40, whole: 40))
    }

    /// Past what the kept logs may take, the ones read longest ago go, but never the last twelve.
    func testTheLogsReadLongestAgoGoWhenTheKeptOnesTakeTooMuch() throws {
        let text = 100_000
        let urls = try (0..<24).map { try answerLog("large-\($0).jsonl", answer: String(repeating: "x", count: text)) }
        let one = DeckIncrementalLogs()
        _ = read(urls[0], in: one)
        let bytes = one.kept.bytes
        XCTAssertGreaterThan(bytes, text)
        XCTAssertLessThan(bytes, text * 5, "about what its text takes, held as a line, a step and a turn")

        let logs = DeckIncrementalLogs(keptBytes: bytes * 16 + bytes / 2)
        for url in urls {
            _ = read(url, in: logs)
            // The first one is the shown tab's: read on every refresh.
            _ = read(urls[0], in: logs)
        }
        XCTAssertEqual(logs.kept.logs, 16)
        XCTAssertLessThanOrEqual(logs.kept.bytes, bytes * 16 + bytes / 2)
        var before = logs.stats
        for url in [urls[0]] + urls.suffix(15) { _ = read(url, in: logs) }
        XCTAssertEqual(logs.stats.unchanged - before.unchanged, 16, "the last ones read stay")
        before = logs.stats
        _ = read(urls[1], in: logs)
        XCTAssertEqual(logs.stats.whole - before.whole, 1, "the oldest went")
        XCTAssertEqual(logs.kept.logs, 16)

        let none = DeckIncrementalLogs(keptBytes: 0)
        for url in urls { _ = read(url, in: none) }
        XCTAssertEqual(none.kept.logs, DeckIncrementalLogs.alwaysKept)
        before = none.stats
        for url in urls.suffix(12) { _ = read(url, in: none) }
        XCTAssertEqual(none.stats.unchanged - before.unchanged, 12)
    }

    /// A log counts for what it takes now, not for what it took when it was first read.
    func testALogThatGrowsCountsForMore() throws {
        let logs = DeckIncrementalLogs()
        let url = try answerLog("growing.jsonl", answer: "short")
        _ = read(url, in: logs)
        let before = logs.kept.bytes
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Self.line(["type": "assistant", "message": ["content": [["type": "text", "text": String(repeating: "y", count: 200_000)]]]]))
        _ = read(url, in: logs)
        XCTAssertEqual(logs.stats, .init(appended: 1, whole: 1))
        XCTAssertGreaterThan(logs.kept.bytes - before, 200_000)
    }

    // MARK: Cursor

    func testCursorChatReadIncrementallyEqualsAWholeParse() throws {
        let url = try scratchFile("store.db")
        let messages = DeckAgentLogFixtures.cursorMessages(count: 400, seed: 3)
        var rng = SeededGenerator(seed: 3)
        var shown = 2
        var checks = 0
        var wholeFolds = 0
        while shown < messages.count {
            shown = min(messages.count, shown + Int.random(in: 1...12, using: &rng))
            var listed = Array(messages.prefix(shown))
            // Now and then Cursor summarises: earlier messages replaced by one.
            if shown % 7 == 0, listed.count > 30 {
                listed.replaceSubrange(1..<20, with: [["role": "user", "content": "<user_info>summary of \(shown)</user_info>"]])
            }
            try DeckAgentLogFixtures.writeCursorStore(listed, at: url)
            wholeFolds += listed.count
            let read = Reader.cursorStoreRead(at: url).log
            let all = Reader.cursorTurns(from: listed, blobIDs: Reader.cursorMessageRecords(at: url)?.map(\.id), storePath: url.path, limit: nil) ?? []
            let kept = Array(all.suffix(Reader.maxReturnedTurns))
            let expected = all.isEmpty ? nil : DeckParsedLog(turns: kept, earlierOffset: kept.count < all.count ? kept[0].logOffset : nil)
            XCTAssertEqual(read, expected, "after \(shown) messages")
            checks += 1
        }
        XCTAssertGreaterThan(checks, 30)
        // Folded again only after a summary changed earlier messages: a fraction of folding every
        // message on every read.
        print("[deck-inc] cursor: \(Reader.cursorChatMemory.messagesFolded) messages folded, \(wholeFolds) when read whole, \(Reader.cursorChatMemory.blobsRead) blobs read")
        XCTAssertLessThan(Reader.cursorChatMemory.messagesFolded, wholeFolds / 3, "messages already folded are not folded again")
    }

    // MARK: Real logs (opt-in)

    /// `FUGUE_DECK_REAL_LOGS=1`: this Mac's largest Claude Code logs and Codex rollouts, copied
    /// (read only) into a scratch file a piece at a time, read incrementally and whole after each.
    func testRealLogsReadIncrementallyEqualAWholeParse() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_DECK_REAL_LOGS"] == "1" else { throw XCTSkip("opt-in: FUGUE_DECK_REAL_LOGS=1") }
        let home = FileManager.default.homeDirectoryForCurrentUser
        func largest(in dir: URL, suffix: String, count: Int) -> [URL] {
            let found = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?
                .compactMap { $0 as? URL }.filter { $0.lastPathComponent.hasSuffix(suffix) } ?? []
            return found.sorted {
                ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }.prefix(count).map { $0 }
        }
        let limit = Int(ProcessInfo.processInfo.environment["FUGUE_DECK_REAL_LOG_COUNT"] ?? "") ?? 3
        var cases: [(URL, Bool)] = largest(in: home.appendingPathComponent(".claude/projects"), suffix: ".jsonl", count: limit).map { ($0, true) }
        cases += largest(in: home.appendingPathComponent(".codex/sessions"), suffix: ".jsonl", count: limit).map { ($0, false) }
        for (source, isClaude) in cases {
            let data = try Data(contentsOf: source, options: .mappedIfSafe)
            // The last 12 MB, so the window moves several times as it is copied.
            let start = data.count > 12_000_000 ? (data[(data.count - 12_000_000)...].firstIndex(of: 0x0A).map { $0 + 1 } ?? 0) : 0
            let lines = [Data(data[start...])]
            let url = try scratchFile(isClaude ? "real.jsonl" : "rollout-real.jsonl")
            let checks = try appendInPieces(lines, to: url, maxPiece: 300_000, seed: 5,
                                            read: { isClaude ? Reader.parseClaudeLog(at: $0) : Reader.parseCodexLog(at: $0) },
                                            whole: { url in isClaude
                                                ? Reader.foldWhole(Reader.ClaudeLogFold(url: url, sideChain: false), window: Reader.readLogWindow(at: url, before: nil))
                                                : Reader.foldWhole(Reader.CodexLogFold(url: url), window: Reader.readLogWindow(at: url, before: nil)) })
            print("[deck-inc] real \(isClaude ? "claude" : "codex") log of \(data.count - start) bytes: \(checks) checks")
        }
        print("[deck-inc] real reads: \(DeckIncrementalLogs.shared.stats)")
    }
}
