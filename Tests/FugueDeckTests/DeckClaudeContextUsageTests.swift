import Foundation
import XCTest
@testable import FugueDeck

/// Claude Code's context meter comes from its log: Codex reports usage, Claude Code only logs it.
final class DeckClaudeContextUsageTests: XCTestCase {
    private func log(_ lines: [[String: Any]]) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "claude-usage-\(UUID().uuidString).jsonl")
        let text = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func reply(_ model: String, input: Int, created: Int, cached: Int, output: Int, side: Bool = false) -> [String: Any] {
        ["type": "assistant", "isSidechain": side, "message": ["model": model, "usage": [
            "input_tokens": input, "cache_creation_input_tokens": created,
            "cache_read_input_tokens": cached, "output_tokens": output]]]
    }

    func testTheNewestMainReplyGivesTheContext() throws {
        let url = try log([
            reply("claude-sonnet-4-5", input: 1, created: 100, cached: 900, output: 50),
            reply("claude-sonnet-4-5", input: 2, created: 3_000, cached: 40_000, output: 1_000),
            reply("claude-haiku-4-5", input: 5, created: 5, cached: 5, output: 5, side: true),
            ["type": "user", "message": ["content": "next"]],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let usage = try XCTUnwrap(DeckLocalTrackAReader.claudeContextUsage(at: url))
        XCTAssertEqual(usage.usedTokens, 44_002)
        XCTAssertEqual(usage.maxTokens, 200_000)
        XCTAssertEqual(usage.cachedInputTokens, 40_000)
    }

    func testTheWindowFollowsTheModel() {
        XCTAssertEqual(DeckLocalTrackAReader.claudeContextWindow(model: "claude-opus-5-5", used: 10), 1_000_000)
        XCTAssertEqual(DeckLocalTrackAReader.claudeContextWindow(model: "claude-sonnet-4-5[1m]", used: 10), 1_000_000)
        XCTAssertEqual(DeckLocalTrackAReader.claudeContextWindow(model: "claude-sonnet-4-5", used: 250_000), 1_000_000)
        XCTAssertEqual(DeckLocalTrackAReader.claudeContextWindow(model: "claude-haiku-4-5", used: 10), 200_000)
    }

    func testALogWithoutRepliesHasNoMeter() throws {
        let url = try log([["type": "user", "message": ["content": "hi"]]])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(DeckLocalTrackAReader.claudeContextUsage(at: url))
    }

    func testProgressiveTailScanFindsUsagePast64KiBAndInvalidatesCacheOnAppend() throws {
        let padding = String(repeating: "x", count: 80_000)
        let url = try log([
            reply("claude-sonnet-4-5", input: 10, created: 20, cached: 30, output: 40),
            ["type": "user", "message": ["content": padding]],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try XCTUnwrap(DeckLocalTrackAReader.claudeContextUsage(at: url))
        XCTAssertEqual(first.usedTokens, 100)
        // Cached hit returns identical snapshot.
        XCTAssertEqual(DeckLocalTrackAReader.claudeContextUsage(at: url)?.usedTokens, 100)
        // Appending a newer reply invalidates the stat-based cache immediately.
        let extra = try JSONSerialization.data(withJSONObject: reply("claude-sonnet-4-5", input: 500, created: 0, cached: 0, output: 50))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        handle.write(extra)
        handle.write(Data("\n".utf8))
        try handle.close()
        let second = try XCTUnwrap(DeckLocalTrackAReader.claudeContextUsage(at: url))
        XCTAssertEqual(second.usedTokens, 550)
    }
}

/// The other agents' meters: Codex / TRAE rollout logs, agy planner steps.
final class DeckAgentContextUsageTests: XCTestCase {
    private func file(_ lines: [[String: Any]]) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "usage-\(UUID().uuidString).jsonl")
        let text = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testCodexAndTraeUseTheNewestTokenCountAndItsWindow() throws {
        func count(_ total: Int) -> [String: Any] {
            ["type": "event_msg", "payload": ["type": "token_count", "info": [
                "last_token_usage": ["input_tokens": total - 100, "cached_input_tokens": 50, "output_tokens": 100, "total_tokens": total],
                "model_context_window": 258_400]]]
        }
        let url = try file([count(1_000), count(97_831), ["type": "event_msg", "payload": ["type": "token_count", "info": NSNull()]]])
        defer { try? FileManager.default.removeItem(at: url) }
        let usage = try XCTUnwrap(DeckLocalTrackAReader.codexContextUsage(at: url))
        XCTAssertEqual(usage.usedTokens, 97_831)
        XCTAssertEqual(usage.maxTokens, 258_400)
    }

    func testAgyUsesTheNewestPlannerStep() throws {
        let url = try file([
            ["type": "PLANNER_RESPONSE", "model": "gemini-4-neon-high", "input_tokens": 10, "output_tokens": 1],
            ["type": "PLANNER_RESPONSE", "model": "gemini-4-neon-high", "input_tokens": 3_414, "output_tokens": 74, "cache_read_tokens": 18_000],
            ["type": "USER_INPUT"],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let usage = try XCTUnwrap(DeckLocalTrackAReader.antigravityContextUsage(at: url))
        XCTAssertEqual(usage.usedTokens, 21_414, "what it was given: new input and cache, not its answer")
        XCTAssertEqual(usage.maxTokens, 1_000_000)
    }

    func testAModelWithoutAKnownWindowShowsTokensOnly() {
        XCTAssertNil(DeckLocalTrackAReader.contextWindow(forModel: "gpt-oss-120b", used: 10))
        XCTAssertEqual(DeckLocalTrackAReader.contextWindow(forModel: "claude-opus-5-5-high", used: 10), 1_000_000)
    }
}
