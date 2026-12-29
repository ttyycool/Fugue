import Darwin
import Foundation
import XCTest
@testable import FugueDeck

/// Logs whose ends Deck follows: Claude Code logs with questions, usage and screenshots, Cursor
/// chats with questions and goals (`DeckLogTailScanTests`, `DeckLogFollowCostTests`).
enum DeckFollowedLogFixtures {
    /// A Claude Code log (the incremental-log fixture's records) with AskUserQuestion calls (some
    /// answered, some by a reply split over records of the same message, some in side chains),
    /// replies with usage, and screenshots large enough to be cut out of the window's count.
    static func claudeLines(count: Int, seed: UInt64) -> [Data] {
        var rng = SeededGenerator(seed: seed)
        var lines: [Data] = []
        var base = DeckAgentLogFixtures.claudeLog(records: count, seed: seed)[...]
        var serial = 0
        var openQuestion: String?
        let png = "iVBORw0KGgo" + String(repeating: "QUJDRA", count: 2_000)
        while lines.count < count {
            serial += 1
            switch Int.random(in: 0..<20, using: &rng) {
            case 0, 1:
                let id = "toolu_q\(serial)"
                openQuestion = id
                let message: [String: Any] = ["id": "msg_\(serial / 2)", "role": "assistant", "model": "claude-opus-4-5", "content": [
                    ["type": "tool_use", "id": id, "name": "AskUserQuestion", "input": ["questions": [
                        ["question": "Which one \(serial)?", "header": "Pick", "multiSelect": serial % 2 == 0,
                         "options": [["label": "A", "description": "first"], ["label": "B"]]]]]]]]
                lines.append(DeckAgentLogFixtures.line(["type": "assistant", "message": message, "isSidechain": serial % 11 == 0]))
            case 2:
                // Another record of the same reply (same id), or a new reply.
                lines.append(DeckAgentLogFixtures.line(["type": "assistant", "message": [
                    "id": "msg_\((serial - Int.random(in: 0...1, using: &rng)) / 2)", "role": "assistant",
                    "content": [["type": "text", "text": "More \(serial)"]]]]))
            case 3:
                if let id = openQuestion, Bool.random(using: &rng) {
                    lines.append(DeckAgentLogFixtures.line(["type": "user", "message": ["role": "user", "content": [
                        ["type": "tool_result", "tool_use_id": id, "content": "User answered"]]]]))
                    openQuestion = nil
                } else {
                    lines.append(DeckAgentLogFixtures.line(["type": "user", "isMeta": true, "message": ["role": "user", "content": "meta \(serial)"]]))
                }
            case 4, 5:
                let model = ["claude-opus-4-5", "claude-sonnet-4-5", "<synthetic>"][Int.random(in: 0..<3, using: &rng)]
                lines.append(DeckAgentLogFixtures.line(["type": "assistant", "isSidechain": serial % 13 == 0, "message": [
                    "id": "msg_u\(serial)", "role": "assistant", "model": model,
                    "content": [["type": "text", "text": "Done \(serial)"]],
                    "usage": ["input_tokens": 10 + serial, "cache_creation_input_tokens": serial % 7, "cache_read_input_tokens": 1_000 * serial,
                              "output_tokens": serial % 300]]]))
            case 6:
                lines.append(DeckAgentLogFixtures.line(["type": "user", "message": ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": "toolu_img\(serial)", "content": [
                        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": png]]]]]]]))
            default:
                if let next = base.popFirst() { lines.append(next) }
            }
        }
        return lines
    }

    static func cursorMessages(count: Int, seed: UInt64) -> [[String: Any]] {
        var rng = SeededGenerator(seed: seed)
        var messages = DeckAgentLogFixtures.cursorMessages(count: count, seed: seed)
        var serial = 0
        for index in stride(from: 5, to: messages.count, by: 1) where Int.random(in: 0..<6, using: &rng) == 0 {
            serial += 1
            switch Int.random(in: 0..<6, using: &rng) {
            case 0:
                messages[index] = ["role": "assistant", "content": [["type": "tool-call", "toolCallId": "ask-\(serial)", "toolName": "AskQuestion",
                    "args": ["title": "T\(serial)", "questions": [["prompt": "Q\(serial)?", "options": [["label": "yes"], ["label": "no"]]]]]]]]
            case 1:
                messages[index] = ["role": "tool", "content": [["type": "tool-result", "toolCallId": "ask-\(serial - 1)", "result": "yes"]]]
            case 2:
                messages[index] = ["role": "user", "content": [["type": "text", "text": "<user_query>\n/goal ship \(serial)\n</user_query>"]]]
            case 3:
                messages[index] = ["role": "assistant", "content": [["type": "tool-call", "toolCallId": "g\(serial)", "toolName": "CreateGoal",
                                                                     "args": serial % 2 == 0 ? ["objective": "Goal \(serial)"] : [:]]]]
            case 4:
                messages[index] = ["role": "assistant", "content": [["type": "tool-call", "toolCallId": "u\(serial)", "toolName": "CallDynamicTool",
                    "args": ["toolName": "UpdateGoal", "arguments": ["status": ["paused", "complete", "active", "cleared"][serial % 4]]]]]]
            default:
                messages[index] = ["role": "user", "content": [["type": "text", "text": "<user_query>\nnext \(serial)\n</user_query>"]]]
            }
        }
        return messages
    }

}

/// What following a log's end costs each time its agent writes: the pending Claude Code
/// question, the context meters, Cursor's question and goal. `FUGUE_DECK_LOG_COST_REPORT=<file>`
/// appends the numbers.
final class DeckLogFollowCostTests: XCTestCase {
    private typealias Reader = DeckLocalTrackAReader

    private func scratchFile(_ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-follow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    // MARK: Cost

    private static func report(_ line: String) {
        print("[deck-log-cost] \(line)")
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_LOG_COST_REPORT"], !path.isEmpty else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data((line + "\n").utf8))
        }
    }

    private static func threadCPU() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1_000_000
    }

    /// After a first read, 30 rounds of appending a turn and reading again: CPU of this thread,
    /// allocations of every thread.
    private func measure(_ name: String, url: URL, append: (Int) throws -> Void, read: () -> Void) throws {
        read()
        var cpu: [Double] = []
        var allocations = 0, bytes = 0
        let rounds = 30
        for round in 0..<rounds {
            try append(round)
            let (used, count) = DeckAllocationCounter.measure { () -> Double in
                let start = Self.threadCPU()
                read()
                return Self.threadCPU() - start
            }
            cpu.append(used)
            allocations += count.allocations
            bytes += count.bytes
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        Self.report(String(format: "%@ log=%.1fMB n=%d cpu_median=%.2fms cpu_mean=%.2fms allocs_per_read=%.0f bytes_per_read=%.0f",
                           name, Double(size) / 1_048_576, rounds, cpu.sorted()[rounds / 2], cpu.reduce(0, +) / Double(rounds),
                           Double(allocations) / Double(rounds), Double(bytes) / Double(rounds)))
    }

    /// The pending question and the context meter of a 3 MB Claude Code log, a Codex rollout's
    /// meter and Cursor's question and goal, each read after every appended turn.
    func testCostOfFollowingALogsEnd() throws {
        let claude = try scratchFile("claude.jsonl")
        try DeckFollowedLogFixtures.claudeLines(count: 9_000, seed: 21).reduce(Data(), +).write(to: claude)
        let handle = try FileHandle(forWritingTo: claude)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let turn: (Int) throws -> Void = { round in
            try handle.write(contentsOf: DeckFollowedLogFixtures.claudeLines(count: 40, seed: 1_000 + UInt64(round)).reduce(Data(), +))
        }
        try measure("claude-question", url: claude, append: turn) { _ = Reader.claudePendingQuestion(at: claude) }
        try measure("claude-context", url: claude, append: turn) { _ = Reader.claudeContextUsage(at: claude) }

        let codex = try scratchFile("rollout.jsonl")
        try DeckAgentLogFixtures.codexLog(records: 30_000, seed: 11, itemsFrom: 0).reduce(Data(), +).write(to: codex)
        let codexHandle = try FileHandle(forWritingTo: codex)
        defer { try? codexHandle.close() }
        try codexHandle.seekToEnd()
        try measure("codex-context", url: codex, append: { round in
            var data = DeckAgentLogFixtures.codexLog(records: 30, seed: 3_000 + UInt64(round), itemsFrom: 0).reduce(Data(), +)
            if round % 3 == 0 {
                data.append(DeckAgentLogFixtures.line(["type": "event_msg", "payload": ["type": "token_count", "info": [
                    "model_context_window": 272_000, "last_token_usage": ["input_tokens": 1_000 + round, "output_tokens": 50, "total_tokens": 1_050 + round]]]]))
            }
            try codexHandle.write(contentsOf: data)
        }, read: { _ = Reader.codexContextUsage(at: codex) })

        let store = try scratchFile("store.db")
        var messages = DeckFollowedLogFixtures.cursorMessages(count: 1_500, seed: 13)
        try DeckAgentLogFixtures.writeCursorStore(messages, at: store)
        try measure("cursor-facts", url: store, append: { round in
            messages.append(["role": "assistant", "content": [["type": "text", "text": "step \(round)"]]])
            messages.append(["role": "user", "content": [["type": "text", "text": "<user_query>\nnext \(round)\n</user_query>"]]])
            try DeckAgentLogFixtures.writeCursorStore(messages, at: store)
        }, read: { _ = Reader.cursorStoreRead(at: store).facts })
    }
}
