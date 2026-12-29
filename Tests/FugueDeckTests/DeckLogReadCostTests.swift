import Darwin
import Foundation
import XCTest
@testable import FugueDeck

/// What reading an agent's log costs each time its agent writes: a working tab's log grows by a
/// turn, and Deck reads it again for the conversation. CPU (this thread), allocations (every
/// thread) and time from the append to the new turn in the result, for Claude Code logs of 3 MB
/// and 48 MB, a Codex rollout, Antigravity's log and a Cursor chat.
///
/// `FUGUE_DECK_LOG_COST_REPORT=<file>` appends the numbers. The 3 MB and 48 MB Claude logs are
/// `$TMPDIR/deck-tab-switch-fixtures-v1` (0c3d188's), written when missing.
final class DeckLogReadCostTests: XCTestCase {
    private typealias Reader = DeckLocalTrackAReader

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

    private static var rounds: Int { Int(ProcessInfo.processInfo.environment["FUGUE_DECK_LOG_COST_ROUNDS"] ?? "") ?? 30 }

    private static func threadCPU() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1_000_000
    }

    private func scratchDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-log-cost-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func fixture(_ name: String, bytes: Int) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-tab-switch-fixtures-v1")
        let url = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try DeckClaudeLogFixture.write(to: url, bytes: bytes)
        }
        return url
    }

    /// One turn of a working Claude Code tab: a prompt, three tool calls with their output, an
    /// answer (about 20 KB, as the fixtures' turns).
    private func claudeTurn(_ n: Int, parent: inout String) -> Data {
        var data = Data()
        func record(_ object: [String: Any]) {
            var obj = object
            let uuid = "append-\(n)-\(data.count)"
            obj["uuid"] = uuid
            obj["parentUuid"] = parent
            obj["sessionId"] = "fixture-session"
            parent = uuid
            data.append(DeckAgentLogFixtures.line(obj))
        }
        let filler = String(repeating: "the quick brown fox jumps over the lazy dog ", count: 130)
        record(["type": "user", "message": ["role": "user", "content": "Appended prompt \(n)"]])
        for tool in 0..<3 {
            let id = "toolu_append_\(n)_\(tool)"
            record(["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "text", "text": "Step \(tool)"], ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "make \(n)"]]]]])
            record(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": filler]]],
                    "toolUseResult": ["stdout": filler, "stderr": ""]])
        }
        record(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "APPENDED-MARK-\(n)"]]]])
        return data
    }

    private struct Samples {
        var cpu: [Double] = []
        var wall: [Double] = []
        var allocations = 0
        var bytes = 0
        func line(_ name: String, size: Int) -> String {
            func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
            let n = Double(max(cpu.count, 1))
            return String(format: "%@ log=%.1fMB n=%d cpu_median=%.2fms cpu_mean=%.2fms latency_median=%.2fms latency_max=%.2fms allocs_per_read=%.0f bytes_per_read=%.0f",
                          name, Double(size) / 1_048_576, cpu.count, median(cpu), cpu.reduce(0, +) / n, median(wall), wall.max() ?? 0,
                          Double(allocations) / n, Double(bytes) / n)
        }
    }

    /// Appends `append(round)` to `url` and reads it with `read`, `rounds` times, after a first
    /// read; `shows` tells the result has the appended turn.
    private func measure(_ name: String, url: URL, append: (Int) throws -> Void, read: () -> DeckParsedLog?,
                         shows: (DeckParsedLog?, Int) -> Bool) throws {
        // The first read (a tab opened): the whole window.
        let firstStart = Self.threadCPU()
        _ = read()
        Self.report(String(format: "%@ first_read_cpu=%.2fms", name, Self.threadCPU() - firstStart))
        var samples = Samples()
        for round in 0..<Self.rounds {
            try append(round)
            let (result, count) = DeckAllocationCounter.measure { () -> (DeckParsedLog?, Double, Double) in
                let cpu = Self.threadCPU()
                let start = Date()
                let log = read()
                return (log, Date().timeIntervalSince(start) * 1000, Self.threadCPU() - cpu)
            }
            XCTAssertTrue(shows(result.0, round), "\(name): round \(round)'s turn is not in the result")
            samples.wall.append(result.1)
            samples.cpu.append(result.2)
            samples.allocations += count.allocations
            samples.bytes += count.bytes
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        Self.report(samples.line(name, size: size))
    }

    private func claudeCost(fixture name: String, bytes: Int) throws {
        let source = try fixture(name, bytes: bytes)
        let url = try scratchDir().appendingPathComponent("log.jsonl")
        try FileManager.default.copyItem(at: source, to: url)
        var parent = "fixture-tail"
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try measure("claude-\(name)", url: url, append: { round in
            try handle.write(contentsOf: claudeTurn(round, parent: &parent))
        }, read: { Reader.parseClaudeLog(at: url) }, shows: { log, round in
            log?.turns.last?.text.contains("APPENDED-MARK-\(round)") == true
                || log?.turns.last?.steps.contains { $0.text?.contains("APPENDED-MARK-\(round)") == true } == true
        })
    }

    func testClaude3MBLogReadAfterEachTurn() throws {
        try claudeCost(fixture: "claude-3mb.jsonl", bytes: 3 * 1024 * 1024)
    }

    func testClaude48MBLogReadAfterEachTurn() throws {
        try claudeCost(fixture: "claude-48mb.jsonl", bytes: 48 * 1024 * 1024)
    }

    func testCodexRolloutReadAfterEachTurn() throws {
        let url = try scratchDir().appendingPathComponent("rollout.jsonl")
        let lines = DeckAgentLogFixtures.codexLog(records: 30_000, seed: 11, itemsFrom: 0)
        try lines.reduce(Data(), +).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try measure("codex", url: url, append: { round in
            var data = Data()
            for record in DeckAgentLogFixtures.codexLog(records: 30, seed: 1_000 + UInt64(round), itemsFrom: 0) { data.append(record) }
            data.append(DeckAgentLogFixtures.line(["type": "event_msg", "payload": ["type": "item_completed", "item": [
                "type": "AgentMessage", "id": "mark-\(round)", "content": [["type": "text", "text": "APPENDED-MARK-\(round)"]]]]]))
            try handle.write(contentsOf: data)
        }, read: { Reader.parseCodexLog(at: url) }, shows: { log, round in
            log?.turns.last?.steps.contains { $0.text?.contains("APPENDED-MARK-\(round)") == true } == true
        })
    }

    func testAntigravityLogReadAfterEachTurn() throws {
        let url = try scratchDir().appendingPathComponent("transcript.jsonl")
        try DeckAgentLogFixtures.antigravityLog(records: 30_000, seed: 12).reduce(Data(), +).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try measure("agy", url: url, append: { round in
            var data = DeckAgentLogFixtures.antigravityLog(records: 30, seed: 2_000 + UInt64(round)).reduce(Data(), +)
            data.append(DeckAgentLogFixtures.line(["type": "USER_INPUT", "content": "<USER_REQUEST>APPENDED-MARK-\(round)</USER_REQUEST>"]))
            try handle.write(contentsOf: data)
        }, read: { Reader.parseAntigravityLog(at: url) }, shows: { log, round in
            log?.turns.last?.text.contains("APPENDED-MARK-\(round)") == true
        })
    }

    func testCursorChatReadAfterEachTurn() throws {
        let url = try scratchDir().appendingPathComponent("store.db")
        var messages = DeckAgentLogFixtures.cursorMessages(count: 1_500, seed: 13)
        try DeckAgentLogFixtures.writeCursorStore(messages, at: url)
        try measure("cursor", url: url, append: { round in
            messages.append(["role": "assistant", "content": [["type": "text", "text": "step \(round)"]]])
            messages.append(["role": "user", "content": [["type": "text", "text": "<user_query>\nAPPENDED-MARK-\(round)\n</user_query>"]]])
            try DeckAgentLogFixtures.writeCursorStore(messages, at: url)
        }, read: { Reader.cursorStoreRead(at: url).log }, shows: { log, round in
            log?.turns.last?.text.contains("APPENDED-MARK-\(round)") == true
        })
    }
}
