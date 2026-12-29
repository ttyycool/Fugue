import AppKit
import SwiftUI
import Vision
import XCTest
@testable import FugueDeck

/// "加载更早的记录": the reader reads the end of an agent's log (4 MiB, its latest 80 turns), and
/// a long conversation's start is read on request, a page at a time, back to the log's start.
final class DeckLoadEarlierReaderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-earlier-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Chinese text of about `bytes` bytes (3 per character) with an ASCII prefix of varying
    /// length, so the reader's 1 MiB chunks and its pages fall inside characters.
    private func filler(_ n: Int, bytes: Int) -> String {
        String(repeating: "x", count: n % 3) + String(repeating: "长对话的中间部分", count: max(1, bytes / 24))
    }

    /// Reads the log's end, then pages back until the start. Checks every page ends where a
    /// line starts and goes back. Returns the turns in order.
    private func readWhole(source: String, url: URL, tail: DeckParsedLog?, file: StaticString = #filePath, line: UInt = #line) throws -> (turns: [DeckTranscriptTurn], pages: Int) {
        let bytes = try Data(contentsOf: url)
        var log = try XCTUnwrap(tail, file: file, line: line)
        var turns = log.turns
        var pages = 0
        while let before = log.earlierOffset {
            XCTAssertTrue(before == 0 || bytes[before - 1] == 0x0A, "page ends at \(before), not where a line starts", file: file, line: line)
            XCTAssertEqual(turns.first?.logOffset, before, "the first turn shown starts where reading back starts", file: file, line: line)
            let page = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: source, path: url.path, before: before), file: file, line: line)
            if let next = page.earlierOffset { XCTAssertLessThan(next, before, "a page goes back", file: file, line: line) }
            for turn in page.turns { XCTAssertLessThan(turn.logOffset ?? .max, before, "a page's turns start before it ends", file: file, line: line) }
            turns = page.turns + turns
            log = page
            pages += 1
            XCTAssertLessThan(pages, 50, "paging ends", file: file, line: line)
            if pages >= 50 { break }
        }
        XCTAssertEqual(Set(turns.map(\.id)).count, turns.count, "turn ids are unique across pages", file: file, line: line)
        for turn in turns {
            let texts = [turn.text] + turn.steps.compactMap(\.text) + turn.steps.compactMap { $0.tool?.output }
            XCTAssertFalse(texts.contains { $0.contains("\u{FFFD}") }, "no character cut at a chunk edge", file: file, line: line)
        }
        return (turns, pages)
    }

    /// A Claude Code log of about 9 MB: 140 prompts, each answered with text and a tool call,
    /// with one answer of 400 tool calls (about 1.6 MB) where the log's end starts reading.
    private func claudeLog(prompts: Int = 140, longAnswerAt: Int = 100, longAnswerBytes: Int = 2000, resumedHeader: Bool = false) throws -> (url: URL, toolCalls: Int) {
        var lines: [String] = []
        var parent: String?
        func add(_ record: [String: Any]) {
            var record = record
            let uuid = UUID().uuidString
            record["uuid"] = uuid
            if let parent { record["parentUuid"] = parent }
            lines.append(json(record))
            parent = uuid
        }
        if resumedHeader {
            // A resumed session's file opens with the summary of the one it continues.
            lines.append(json(["type": "summary", "summary": "之前的会话", "leafUuid": UUID().uuidString]))
            lines.append(json(["type": "system", "subtype": "compact_boundary", "content": "Conversation compacted",
                               "logicalParentUuid": UUID().uuidString, "uuid": UUID().uuidString]))
        }
        var tools = 0
        for i in 0..<prompts {
            add(["type": "user", "message": ["role": "user", "content": i == 0 ? "review一下 第一个问题" : "第\(i)个问题 PROMPT\(i)"]])
            let calls = i == longAnswerAt ? 400 : 1
            for c in 0..<calls {
                let id = "tool-\(i)-\(c)"
                add(["type": "assistant", "message": ["role": "assistant", "model": "claude-opus-5-5", "content": [
                    ["type": "text", "text": "回答\(i)-\(c) " + filler(i + c, bytes: i == longAnswerAt ? longAnswerBytes : 20_000)],
                    ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "echo \(id)"]],
                ]]])
                add(["type": "user", "message": ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": id, "content": "输出\(id) " + filler(c, bytes: i == longAnswerAt ? longAnswerBytes : 30_000)],
                ]]])
                tools += 1
            }
            add(["type": "assistant", "message": ["role": "assistant", "model": "claude-opus-5-5", "content": [
                ["type": "text", "text": "完成\(i)"],
            ]]])
        }
        let url = scratch.appendingPathComponent("claude-\(UUID().uuidString).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return (url, tools)
    }

    func testAClaudeLogLongerThanTheWindowIsReadBackToItsFirstPrompt() throws {
        let (url, toolCalls) = try claudeLog()
        let tail = DeckLocalTrackAReader.parseClaudeLog(at: url)
        XCTAssertNotNil(tail?.earlierOffset, "the log's end is not its start")
        XCTAssertFalse(tail?.turns.contains { $0.text.hasPrefix("review一下") } ?? true)
        let whole = try readWhole(source: "track_a_claude", url: url, tail: tail)
        XCTAssertGreaterThan(whole.pages, 1, "more than one page")
        let prompts = whole.turns.filter { $0.kind == .user }.map(\.text)
        XCTAssertEqual(prompts.first, "review一下 第一个问题")
        XCTAssertEqual(prompts, ["review一下 第一个问题"] + (1..<140).map { "第\($0)个问题 PROMPT\($0)" }, "every prompt once, in order")
        // Every tool call once with its output, also those of the answer split between pages.
        let tools = whole.turns.flatMap(\.steps).compactMap(\.tool)
        XCTAssertEqual(tools.count, toolCalls)
        XCTAssertEqual(Set(tools.map(\.detail)).count, toolCalls)
        let withoutOutput = tools.filter { $0.output == nil }
        XCTAssertLessThanOrEqual(withoutOutput.count, whole.pages, "at most a call per page edge lacks its output")
    }

    /// The window starts inside the long answer: it shows that answer's end (the "head"), and
    /// the page before it its start, under ids of their own.
    func testAnAnswerCutByTheWindowIsCompletedByThePageBeforeIt() throws {
        let (url, _) = try claudeLog(prompts: 30, longAnswerAt: 25, longAnswerBytes: 6000)
        let tail = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url))
        XCTAssertEqual(tail.turns.first?.id, "claude-a-head")
        let page = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: "track_a_claude", path: url.path, before: try XCTUnwrap(tail.earlierOffset)))
        let split = try XCTUnwrap(page.turns.last)
        XCTAssertEqual(split.kind, .assistant)
        let ids = (split.steps + tail.turns[0].steps).compactMap(\.itemID).filter { $0.hasPrefix("tool-25-") }
        XCTAssertEqual(ids, (0..<400).map { "tool-25-\($0)" }, "the answer's calls, each once, in order")
        XCTAssertTrue(page.turns.contains { $0.text == "第25个问题 PROMPT25" })
    }

    /// A resumed session's log (a summary and a compaction first): read back to its first prompt.
    func testAResumedClaudeLogIsReadBackToItsStart() throws {
        let (url, _) = try claudeLog(prompts: 120, longAnswerAt: -1, resumedHeader: true)
        let whole = try readWhole(source: "track_a_claude", url: url, tail: DeckLocalTrackAReader.parseClaudeLog(at: url))
        XCTAssertEqual(whole.turns.filter { $0.kind == .user }.first?.text, "review一下 第一个问题")
        XCTAssertEqual(whole.turns.filter { $0.kind == .user }.count, 120)
    }

    /// Fewer bytes than the window but more turns than the reader returns: the turns left out
    /// are the earlier ones, from the log's start.
    func testTurnsLeftOutOfAShortLogAreEarlierTurnsToo() throws {
        let (url, _) = try claudeLog(prompts: 60, longAnswerAt: -1)
        // Shorten every answer: a log of a few hundred KB, 180 turns.
        let small = scratch.appendingPathComponent("small.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "长对话的中间部分", with: "")
        try text.write(to: small, atomically: true, encoding: .utf8)
        let tail = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: small))
        XCTAssertEqual(tail.turns.count, DeckLocalTrackAReader.maxReturnedTurns)
        XCTAssertNotNil(tail.earlierOffset)
        let whole = try readWhole(source: "track_a_claude", url: small, tail: tail)
        XCTAssertEqual(whole.pages, 1)
        XCTAssertEqual(whole.turns.filter { $0.kind == .user }.count, 60)
    }

    /// A log the window holds whole: nothing earlier.
    func testALogReadWholeHasNothingEarlier() throws {
        let url = scratch.appendingPathComponent("short.jsonl")
        try (json(["type": "user", "message": ["content": "hello"]]) + "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)).earlierOffset)
    }

    func testACodexRolloutIsReadBackToItsStart() throws {
        var lines: [String] = []
        for i in 0..<150 {
            lines.append(json(["type": "event_msg", "payload": ["type": "user_message", "message": "问题\(i) PROMPT\(i)"]]))
            lines.append(json(["type": "event_msg", "payload": ["type": "agent_message", "message": "回答\(i) " + filler(i, bytes: 50_000)]]))
        }
        let url = scratch.appendingPathComponent("rollout.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let tail = DeckLocalTrackAReader.parseCodexLog(at: url)
        XCTAssertNotNil(tail?.earlierOffset)
        let whole = try readWhole(source: "track_a_codex", url: url, tail: tail)
        XCTAssertGreaterThan(whole.pages, 0)
        XCTAssertEqual(whole.turns.filter { $0.kind == .user }.map(\.text), (0..<150).map { "问题\($0) PROMPT\($0)" })
        XCTAssertEqual(whole.turns.filter { $0.kind == .assistant }.count, 150)
    }

    func testAnAntigravityLogIsReadBackToItsStart() throws {
        let dir = scratch.appendingPathComponent("brain/s/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        for i in 0..<120 {
            lines.append(json(["type": "USER_INPUT", "content": "<USER_REQUEST>请求\(i) PROMPT\(i)</USER_REQUEST>"]))
            lines.append(json(["type": "PLANNER_RESPONSE", "content": "回答\(i) " + filler(i, bytes: 60_000)]))
        }
        let url = dir.appendingPathComponent("transcript.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let tail = DeckLocalTrackAReader.parseAntigravityLog(at: url)
        XCTAssertNotNil(tail?.earlierOffset)
        let whole = try readWhole(source: "track_a_antigravity", url: url, tail: tail)
        XCTAssertEqual(whole.turns.filter { $0.kind == .user }.map(\.text), (0..<120).map { "请求\($0) PROMPT\($0)" })
    }

    /// Cursor's store is read whole; the turns the reader leaves out come at once.
    func testACursorChatLongerThanTheReaderReturnsGivesTheRestAtOnce() throws {
        var messages: [[String: Any]] = []
        for i in 0..<60 {
            messages.append(["role": "user", "content": [["type": "text", "text": "<user_query>\n问题\(i)\n</user_query>"]]])
            messages.append(["role": "assistant", "content": [["type": "text", "text": "回答\(i)"]]])
        }
        let url = try DeckCursorTranscriptTests.store(messages)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let tail = try XCTUnwrap(DeckLocalTrackAReader.parseCursorLog(at: url))
        XCTAssertEqual(tail.turns.count, DeckLocalTrackAReader.maxReturnedTurns)
        let before = try XCTUnwrap(tail.earlierOffset)
        let page = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: "track_a_cursor", path: url.path, before: before))
        XCTAssertNil(page.earlierOffset)
        let all = page.turns + tail.turns
        XCTAssertEqual(all.filter { $0.kind == .user }.map(\.text), (0..<60).map { "问题\($0)" })
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }

    func testSourcesWithoutALogOfTheirOwnHaveNoPages() {
        XCTAssertNil(DeckLocalTrackAReader.earlierTurns(source: "track_b_terminal", path: "/tmp/x", before: 10))
        XCTAssertNil(DeckLocalTrackAReader.earlierTurns(source: "app_server_codex", path: "/tmp/x", before: 10))
        XCTAssertNil(DeckLocalTrackAReader.earlierTurns(source: "track_a_claude", path: "", before: 10))
    }

    /// The user's own long conversation, read only, when it is on this Mac
    /// (`FUGUE_DECK_REAL_LONG_LOG`): paging back reaches its first prompt.
    func testARealLongLogReachesItsFirstPrompt() throws {
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_REAL_LONG_LOG"] else { throw XCTSkip("FUGUE_DECK_REAL_LONG_LOG not set") }
        let url = URL(fileURLWithPath: path)
        let tail = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url))
        let firstPrompt = ProcessInfo.processInfo.environment["FUGUE_DECK_REAL_FIRST_PROMPT"] ?? "review一下"
        XCTAssertFalse(tail.turns.contains { $0.kind == .user && $0.text.hasPrefix(firstPrompt) }, "the end alone lacks the first prompt")
        var log = tail
        var turns = tail.turns
        var pages = 0
        while let before = log.earlierOffset, pages < 40 {
            log = try XCTUnwrap(DeckLocalTrackAReader.earlierTurns(source: "track_a_claude", path: path, before: before))
            turns = log.turns + turns
            pages += 1
        }
        let first = turns.first { $0.kind == .user }
        print("real log: \(tail.turns.count) turns at the end, \(pages) page(s), \(turns.count) turns in all; first prompt: \(first?.text.prefix(60) ?? "-")")
        XCTAssertTrue(first?.text.hasPrefix(firstPrompt) == true)
        XCTAssertEqual(Set(turns.map(\.id)).count, turns.count)
    }
}

/// The store's side: earlier turns loaded stay through refreshes, a refresh that starts inside a
/// turn keeps the turn shown, and turns of the past deliver no waiting prompt.
@MainActor
final class DeckLoadEarlierStoreTests: XCTestCase {
    private func turn(_ id: String, _ kind: DeckTurnKind = .assistant, offset: Int) -> DeckTranscriptTurn {
        var turn = DeckTranscriptTurn(id: id, kind: kind, text: id)
        turn.logOffset = offset
        return turn
    }

    private func transcript(_ turns: [DeckTranscriptTurn], earlier: Int?, loaded: Bool? = nil) -> DeckStructuredTranscript {
        var t = DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: "/log.jsonl",
                                         approval: nil, turns: turns, viewport_tail: "")
        t.earlier_offset = earlier
        t.earlier_loaded = loaded
        return t
    }

    func testLoadedTurnsAllStayAndTheOffsetFollowsTheFirst() {
        let old = (0..<500).map { turn("t\($0)", offset: $0 * 10) }
        let shown = transcript(old, earlier: nil, loaded: true)
        let read = transcript(Array(old.suffix(80)) + [turn("t500", offset: 5000)], earlier: 4200)
        let merged = DeckStore.keepingEarlierTurns(read, shown: shown)
        XCTAssertEqual(merged.turns.count, 501, "turns asked for are all kept")
        XCTAssertNil(merged.earlier_offset, "still shown from the start")
        XCTAssertEqual(merged.earlier_loaded, true)

        // Not asked for: at most `maxKeptTurns`, and the offset of the first one kept.
        let grown = DeckStore.keepingEarlierTurns(read, shown: transcript(old, earlier: nil))
        XCTAssertEqual(grown.turns.count, DeckStore.maxKeptTurns)
        XCTAssertEqual(grown.earlier_offset, grown.turns.first?.logOffset)
        XCTAssertNotNil(grown.earlier_offset, "turns dropped from the top are earlier turns")
    }

    /// The log's end starts inside a turn the conversation shows whole (it was read earlier, or
    /// loaded): that turn stays, the turns from the next one on are the read's.
    func testAReadStartingInsideAShownTurnKeepsIt() {
        let whole = DeckTranscriptTurn(id: "claude-a-11", kind: .assistant, text: "whole", steps: [
            DeckTimelineStep(id: "s1", kind: .text, text: "one"), DeckTimelineStep(id: "s2", kind: .text, text: "two"),
        ])
        let shown = transcript([turn("claude-u-1", .user, offset: 1), whole, turn("claude-u-30", .user, offset: 30)], earlier: nil, loaded: true)
        let read = transcript([turn("claude-a-head", offset: 20), turn("claude-u-30", .user, offset: 30), turn("claude-a-41", offset: 40)], earlier: 20)
        let merged = DeckStore.keepingEarlierTurns(read, shown: shown)
        XCTAssertEqual(merged.turns.map(\.id), ["claude-u-1", "claude-a-11", "claude-u-30", "claude-a-41"])
        XCTAssertEqual(merged.turns[1].steps.count, 2)
        XCTAssertNil(merged.earlier_offset)

        // The head shown is the read's (nothing earlier loaded): it stays, as before.
        let headShown = transcript([turn("claude-a-head", offset: 20), turn("claude-u-30", .user, offset: 30)], earlier: 20)
        XCTAssertEqual(DeckStore.keepingEarlierTurns(read, shown: headShown).turns.map(\.id), ["claude-a-head", "claude-u-30", "claude-a-41"])
    }

    private func store(with shown: DeckStructuredTranscript) throws -> (DeckStore, String) {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "earlier")
        store.appServerTranscripts[key] = shown
        store.selectAppServerThread(provider: .codex, threadID: "earlier")
        store.activeTranscript = shown
        return (store, try XCTUnwrap(store.activeThreadKey))
    }

    /// A real log: load earlier twice and more, a refresh reading the log's end again (with a
    /// new turn) keeps them all, and the refresh reads no more than the end.
    func testEarlierTurnsSurviveRefreshes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-earlier-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.jsonl")
        var lines: [String] = []
        for i in 0..<200 {
            lines.append(#"{"type":"user","message":{"content":"PROMPT\#(i)"}}"#)
            lines.append(#"{"type":"assistant","message":{"content":[{"type":"text","text":"ANSWER\#(i) \#(String(repeating: "长", count: 20_000))"}]}}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        func read() throws -> DeckStructuredTranscript {
            let log = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url))
            var t = DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: url.path,
                                             approval: nil, turns: log.turns, viewport_tail: "")
            t.earlier_offset = log.earlierOffset
            return t
        }
        let (store, _) = try store(with: try read())
        XCTAssertTrue(store.activeConversationHasEarlierTurns)
        let firstRead = try XCTUnwrap(store.activeTranscript).turns.count
        var clicks = 0
        while store.activeConversationHasEarlierTurns, clicks < 20 {
            await store.loadEarlierTurns()
            clicks += 1
        }
        XCTAssertGreaterThan(clicks, 1)
        let loaded = try XCTUnwrap(store.activeTranscript)
        XCTAssertEqual(loaded.turns.first?.text, "PROMPT0", "the conversation's start")
        XCTAssertEqual(loaded.turns.count, 400)
        XCTAssertGreaterThan(loaded.turns.count, firstRead)

        // The agent goes on; the periodic refresh reads the log's end again.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"type":"user","message":{"content":"PROMPT200"}}"# + "\n").utf8))
        try handle.close()
        let again = try read()
        XCTAssertLessThanOrEqual(again.turns.count, DeckLocalTrackAReader.maxReturnedTurns, "the refresh reads the end only")
        let refreshed = DeckStore.keepingEarlierTurns(again, shown: store.activeTranscript)
        XCTAssertEqual(refreshed.turns.count, 401)
        XCTAssertEqual(refreshed.turns.first?.text, "PROMPT0")
        XCTAssertEqual(refreshed.turns.last?.text, "PROMPT200")
        XCTAssertNil(refreshed.earlier_offset)
        store.activeTranscript = refreshed
        XCTAssertFalse(store.activeConversationHasEarlierTurns)
    }

    /// A prompt waiting for the agent is not taken as delivered by an old prompt loaded above.
    func testLoadedTurnsDeliverNoWaitingPrompt() async throws {
        let shown = transcript([turn("claude-u-900", .user, offset: 900), turn("claude-a-901", offset: 900)], earlier: 900)
        let (store, key) = try store(with: shown)
        store.earlierTurnsLoader = { _, _, before in
            XCTAssertEqual(before, 900)
            var old = DeckTranscriptTurn(id: "claude-u-10", kind: .user, text: "run the tests")
            old.logOffset = 10
            return DeckParsedLog(turns: [old], earlierOffset: nil)
        }
        store.pendingPromptsByThread[key] = [DeckPendingPrompt(
            id: "deck-pending-q-1", text: "run the tests", sentAt: Date(), knownTurnIDs: ["claude-u-900"], ahead: 0
        )]
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).count, 1)
        await store.loadEarlierTurns()
        XCTAssertEqual(store.activeTranscript?.turns.map(\.id), ["claude-u-10", "claude-u-900", "claude-a-901"])
        XCTAssertFalse(store.activeConversationHasEarlierTurns)
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.id), ["deck-pending-q-1"],
                       "still waiting: the old prompt with the same text is not its delivery")
    }

    /// A page whose turns arrive after the conversation moved on (another log) is dropped.
    func testAPageForAConversationNoLongerShownIsDropped() async throws {
        let shown = transcript([turn("claude-u-900", .user, offset: 900)], earlier: 900)
        let (store, _) = try store(with: shown)
        store.earlierTurnsLoader = { _, _, _ in
            Thread.sleep(forTimeInterval: 0.2)
            return DeckParsedLog(turns: [DeckTranscriptTurn(id: "claude-u-1", kind: .user, text: "old")], earlierOffset: nil)
        }
        let load = Task { await store.loadEarlierTurns() }
        try await Task.sleep(nanoseconds: 50_000_000)
        var other = shown
        other.source_path = "/other.jsonl"
        store.activeTranscript = other
        await load.value
        XCTAssertEqual(store.activeTranscript?.turns.map(\.id), ["claude-u-900"])
    }

    /// A remote host's conversation (its server reads the log) has no "加载更早的记录".
    func testNoEarlierTurnsForConversationsNotOnThisMac() throws {
        var t = transcript([turn("x", offset: 5)], earlier: 5)
        let (store, _) = try store(with: t)
        XCTAssertTrue(store.activeConversationHasEarlierTurns)
        t.source = "track_b_terminal"
        store.activeTranscript = t
        XCTAssertFalse(store.activeConversationHasEarlierTurns)
        t.source = "track_a_claude"
        t.earlier_offset = nil
        store.activeTranscript = t
        XCTAssertFalse(store.activeConversationHasEarlierTurns)
    }
}

/// Clicking "加载更早的记录" puts the earlier turns above what is on screen, which does not move;
/// and how the button looks, light and dark (`FUGUE_DECK_RENDER_DIR`).
@MainActor
final class DeckLoadEarlierViewTests: XCTestCase {
    private let size = NSSize(width: 900, height: 700)

    private func settle(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func turns(_ prefix: String, count: Int, from offset: Int) -> [DeckTranscriptTurn] {
        (0..<count).map { idx in
            // No zeros: OCR reads them as the letter O.
            let body = (0..<(2 + idx % 3)).map { "\(prefix)\(idx + 1) part \($0 + 1): the quick brown fox jumps over the lazy dog" }
                .joined(separator: "\n\n")
            var turn = DeckTranscriptTurn(id: "\(prefix.lowercased())-\(idx)", kind: idx % 2 == 0 ? .user : .assistant, text: body)
            turn.logOffset = offset + idx
            return turn
        }
    }

    private func makeStore(palette: DeckPalette) throws -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "earlier-view")
        var transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude",
                                                  source_path: "/tmp/deck-earlier-view.jsonl", approval: nil,
                                                  turns: turns("QSHOWN", count: 14, from: 1000), viewport_tail: "")
        transcript.earlier_offset = 1000
        store.appServerTranscripts[key] = transcript
        store.selectAppServerThread(provider: .codex, threadID: "earlier-view")
        store.activeTranscript = transcript
        let page = turns("QEARLY", count: 9, from: 0)
        store.earlierTurnsLoader = { _, _, before in
            before == 1000 ? DeckParsedLog(turns: page, earlierOffset: nil) : nil
        }
        return store
    }

    private func host(_ store: DeckStore, palette: DeckPalette, dark: Bool) -> (NSWindow, NSView, NSScrollView?) {
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: palette))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        settle(1.5)
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        return (window, hosting, found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
    }

    private func lines(_ view: NSView) -> [(text: String, frame: CGRect)] {
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let image = rep.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let bounds = view.bounds
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return (text, CGRect(x: box.minX * bounds.width, y: (1 - box.maxY) * bounds.height,
                                 width: box.width * bounds.width, height: box.height * bounds.height))
        }
    }

    private func top(of marker: String, in found: [(text: String, frame: CGRect)]) -> CGFloat? {
        found.first { $0.text.replacingOccurrences(of: " ", with: "").contains(marker) }?.frame.minY
    }

    private func scrollToTop(_ sv: NSScrollView) {
        let doc = sv.documentView
        let y: CGFloat = doc?.isFlipped == false ? max(0, (doc?.bounds.height ?? 0) - sv.contentView.bounds.height) : 0
        sv.contentView.scroll(to: NSPoint(x: 0, y: y))
        sv.reflectScrolledClipView(sv.contentView)
    }

    func testLoadingEarlierTurnsKeepsWhatIsOnScreenInPlace() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = try makeStore(palette: .light)
        let (window, hosting, scrollView) = host(store, palette: .light, dark: false)
        defer { window.orderOut(nil); window.contentView = nil }
        let sv = try XCTUnwrap(scrollView)
        // At the conversation's top: the button, then the first turn shown.
        for _ in 0..<4 { scrollToTop(sv); settle(0.4) }
        let before = lines(hosting)
        let firstBefore = try XCTUnwrap(top(of: "QSHOWN1part1", in: before), "the first turn shown is on screen")
        let thirdBefore = try XCTUnwrap(top(of: "QSHOWN3part1", in: before))
        XCTAssertNil(top(of: "QEARLY", in: before))

        // Click the button: 22 pt of padding, then its 26 pt.
        let point = hosting.convert(NSPoint(x: size.width / 2, y: hosting.isFlipped ? 35 : size.height - 35), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let deadline = Date().addingTimeInterval(3)
        while store.activeTranscript?.turns.first?.id != "qearly-0", Date() < deadline { settle(0.05) }
        XCTAssertEqual(store.activeTranscript?.turns.count, 23, "the earlier turns are in")
        XCTAssertFalse(store.activeConversationHasEarlierTurns, "the start is reached: the button goes")
        for moment in [0.3, 0.8] {
            settle(moment)
            let now = lines(hosting)
            XCTAssertEqual(try XCTUnwrap(top(of: "QSHOWN1part1", in: now), "the first turn shown is still on screen (\(moment) s)"),
                           firstBefore, accuracy: 1.5, "loading earlier moved the conversation (after \(moment) s)")
            XCTAssertEqual(try XCTUnwrap(top(of: "QSHOWN3part1", in: now)), thirdBefore, accuracy: 1.5)
        }
        // Above it now: the earlier turns, from the conversation's start.
        for _ in 0..<6 { scrollToTop(sv); settle(0.3) }
        let above = lines(hosting)
        XCTAssertNotNil(top(of: "QEARLY1part1", in: above), "the conversation's start is above")
    }

    /// Saves the top of a conversation with the button, light and dark.
    func testRenderTheButton() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let store = try makeStore(palette: palette)
            let (window, hosting, scrollView) = host(store, palette: palette, dark: dark)
            defer { window.orderOut(nil); window.contentView = nil }
            if let sv = scrollView { for _ in 0..<4 { scrollToTop(sv); settle(0.3) } }
            hosting.displayIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "load-earlier-dark.png" : "load-earlier-light.png"))
            // The button alone, as SwiftUI draws it (`cacheDisplay` adds slivers beside any
            // stroked capsule), and while it loads: the same place, a still glyph.
            for loading in [false, true] {
                let renderer = ImageRenderer(content: DeckEarlierTurnsButton(loading: loading, palette: palette, action: {})
                    .frame(width: 300).padding(12).background(palette.canvasBg)
                    .environment(\.colorScheme, dark ? .dark : .light))
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage)
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("load-earlier-button\(loading ? "-loading" : "")-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
