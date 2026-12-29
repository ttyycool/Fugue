import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A conversation opens with the end of its agent's log (`readingQuickly`), and the usual read of
/// the log then takes its place. The rows on screen are the same ones, not built again, and
/// nothing that belongs to a row (its height, the reader's place, what is open or selected in it)
/// ends up on another one.
@MainActor
final class DeckWholeReadKeepsRowsTests: XCTestCase {
    private enum Agent: CaseIterable { case claude, codex, antigravity }

    // MARK: Logs

    /// A log as the agent writes it: two short turns, then a long one of `steps` steps (a remark,
    /// one or more calls and their results, now and then a thought) and its answer.
    private func writeLog(_ agent: Agent, steps: Int, tallStep: Int? = nil) throws -> URL {
        var lines: [[String: Any]] = []
        func user(_ text: String) {
            switch agent {
            case .claude: lines.append(["type": "user", "message": ["role": "user", "content": text]])
            case .codex: lines.append(["type": "event_msg", "timestamp": "t", "payload": ["type": "user_message", "message": text]])
            case .antigravity: lines.append(["type": "USER_INPUT", "content": "<USER_REQUEST>\(text)</USER_REQUEST>"])
            }
        }
        func says(_ text: String) {
            switch agent {
            case .claude: lines.append(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
            case .codex: lines.append(["type": "event_msg", "timestamp": "t", "payload": ["type": "agent_message", "message": text]])
            case .antigravity: lines.append(["type": "PLANNER_RESPONSE", "content": text])
            }
        }
        func step(_ n: Int, remark: String?, thought: String?) {
            let output = "output \(n)\n" + String(repeating: "the quick brown fox ", count: 20 + (n * 7) % 30)
            switch agent {
            case .claude:
                var content: [[String: Any]] = []
                if let thought { content.append(["type": "thinking", "thinking": thought]) }
                if let remark { content.append(["type": "text", "text": remark]) }
                content.append(["type": "tool_use", "id": "toolu_\(n)", "name": "Bash", "input": ["command": "make part-\(n)"]])
                lines.append(["type": "assistant", "message": ["role": "assistant", "content": content]])
                lines.append(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_\(n)", "content": output]]]])
            case .codex:
                if let thought { lines.append(["type": "event_msg", "timestamp": "t", "payload": ["type": "agent_reasoning", "text": thought]]) }
                if let remark { says(remark) }
                lines.append(["type": "response_item", "timestamp": "t", "payload": [
                    "type": "function_call", "name": "exec_command", "call_id": "call_\(n)", "arguments": "{\"cmd\":\"make part-\(n)\"}",
                ]])
                lines.append(["type": "response_item", "timestamp": "t", "payload": ["type": "function_call_output", "call_id": "call_\(n)", "output": output]])
            case .antigravity:
                var record: [String: Any] = ["type": "PLANNER_RESPONSE", "content": remark ?? "",
                                             "tool_calls": [["name": "run_command", "args": ["CommandLine": "make part-\(n)"]]]]
                if let thought { record["thinking"] = thought }
                lines.append(record)
                lines.append(["type": "GENERIC", "status": "DONE", "content": "Exit code: 0\nOutput:\n\(output)"])
            }
        }
        for turn in 0..<2 {
            user("Prompt \(turn): what is in module \(turn)?")
            step(1_000 + turn, remark: "Looking at module \(turn).", thought: nil)
            says("Module \(turn) holds the parser.")
        }
        user("Prompt 2: now build every part.")
        for n in 0..<steps {
            // Runs of one to three calls between the remarks.
            var remark = n % 6 == 2 || n % 6 == 3 || n % 6 == 5 ? nil : "Step \(n): on to the next part."
            if n == tallStep { remark = (0..<60).map { "Step \(n), line \($0): what this part needs before it builds." }.joined(separator: "\n\n") }
            step(n, remark: remark, thought: n % 9 == 4 ? "Part \(n) may need the flags of part \(n - 1)." : nil)
        }
        says("Every part builds now.\n\nThe flags were missing from the last ones.")
        var data = Data()
        for line in lines { data.append(DeckAgentLogFixtures.line(line)) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("deck-whole-read-\(UUID().uuidString).jsonl")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The usual read of the log, or, with `end`, a quick one of its last `end` bytes.
    private func read(_ agent: Agent, _ url: URL, end: Int? = nil) throws -> DeckStructuredTranscript {
        let parse = { () -> DeckParsedLog? in
            switch agent {
            case .claude: return DeckLocalTrackAReader.parseClaudeLog(at: url)
            case .codex: return DeckLocalTrackAReader.parseCodexLog(at: url)
            case .antigravity: return DeckLocalTrackAReader.parseAntigravityLog(at: url)
            }
        }
        let log = try XCTUnwrap(end.map { DeckLocalTrackAReader.$quickTailBytes.withValue($0, operation: parse) } ?? parse())
        var transcript = DeckStructuredTranscript(
            agent_name: "Agent", activity: .idle, source: "track_a_\(agent)", source_path: url.path,
            approval: nil, turns: log.turns, viewport_tail: ""
        )
        transcript.earlier_offset = log.earlierOffset
        return transcript
    }

    private func rows(_ turns: [DeckTranscriptTurn], working: Bool = false) -> [DeckConversationRow] {
        DeckConversationRow.rows(for: turns, lastTurnIsWorking: working)
    }

    // MARK: The same rows

    /// Wherever the quick read starts, in a long turn or between two, its rows are the last ones
    /// of the whole read, by id and by what they show; all but the first, when that is the rest of
    /// a turn whose beginning was not read.
    func testTheRowsOfALogsEndAreTheLastRowsOfTheWholeRead() throws {
        for agent in Agent.allCases {
            let url = try writeLog(agent, steps: 40)
            let whole = try read(agent, url)
            XCTAssertNil(whole.earlier_offset, "\(agent): read from its start")
            let all = rows(whole.turns)
            XCTAssertEqual(Set(all.map(\.id)).count, all.count, "\(agent): every row has an id of its own")
            XCTAssertGreaterThan(all.count, 20, "\(agent)")
            let size = try Data(contentsOf: url).count
            var cutInTheLongTurn = 0
            for bytes in stride(from: 700, to: size, by: 331) {
                let end = try read(agent, url, end: bytes)
                let shown = rows(end.turns)
                let what = "\(agent), the last \(bytes) bytes"
                let first = try XCTUnwrap(shown.first, what)
                if DeckLocalTrackAReader.isTruncatedHeadTurn(first.turnID) {
                    cutInTheLongTurn += 1
                    XCTAssertFalse(all.contains { $0.id == first.id || $0.turnID == first.turnID }, "\(what): the rest of a turn is no turn of the whole read")
                } else {
                    XCTAssertTrue(all.contains { $0.id == first.id && $0.showsTheSame(as: first) }, what)
                }
                let last = all.suffix(shown.count - 1)
                XCTAssertEqual(shown.dropFirst().map(\.id), last.map(\.id), what)
                XCTAssertTrue(zip(shown.dropFirst(), last).allSatisfy { $0.showsTheSame(as: $1) }, "\(what): and they show the same")
            }
            XCTAssertGreaterThan(cutInTheLongTurn, 20, "\(agent)")
        }
    }

    /// Two reads that both start inside a turn, the same one here: what is left of it is not the
    /// same turn under one name. The usual read's keeps the name it always had.
    func testTheTurnsTwoReadsStartInHaveNamesOfTheirOwn() throws {
        for (agent, usual) in [(Agent.claude, "claude-a-head"), (.codex, "codex-a-head"), (.antigravity, "agy-a-head")] {
            let url = try writeLog(agent, steps: 60)
            let whole = try DeckLocalTrackAReader.$endWindowOverride.withValue((bytes: 20_000, quantum: 1_000)) { try read(agent, url) }
            let end = try read(agent, url, end: 8_000), shorter = try read(agent, url, end: 4_000)
            XCTAssertEqual(whole.turns.map(\.kind), [.assistant], "\(agent): both reads are inside the long turn")
            XCTAssertEqual(end.turns.map(\.kind), [.assistant], "\(agent)")
            XCTAssertEqual(whole.turns[0].id, usual)
            XCTAssertEqual(Set([whole, end, shorter].map { $0.turns[0].id }).count, 3, "\(agent)")
            for read in [whole, end, shorter] { XCTAssertTrue(DeckLocalTrackAReader.isTruncatedHeadTurn(read.turns[0].id), "\(agent)") }
            let first = try XCTUnwrap(whole.turns[0].logOffset), later = try XCTUnwrap(end.turns[0].logOffset)
            XCTAssertLessThan(first, later)

            // The longer one takes the shorter one's place, also with turns after it.
            for next in [[], [DeckTranscriptTurn(id: "next-u", kind: .user, text: "And now?")]] {
                var read = whole, shown = end
                read.turns += next
                shown.turns += next
                let merged = DeckStore.keepingEarlierTurns(read, shown: shown)
                XCTAssertEqual(merged.turns, read.turns, "\(agent): all that was read of the turn")
                XCTAssertEqual(merged.earlier_offset, read.earlier_offset, "\(agent)")
            }
        }
    }

    /// A step added to a turn at work changes the turn's last row, or adds one: the rows before
    /// it are as they were.
    func testAStepAtTheEndLeavesTheRowsBeforeItAsTheyWere() throws {
        for logged in [true, false] {
            let steps = try read(.claude, writeLog(.claude, steps: 40)).turns.last?.steps ?? []
            XCTAssertGreaterThan(steps.count, 60)
            var before: [DeckConversationRow] = []
            for count in 1..<steps.count {
                var turn = DeckTranscriptTurn(id: "claude-a-7", kind: .assistant, text: "", steps: Array(steps.prefix(count)))
                turn.logOffset = logged ? 7 : nil
                let now = rows([turn], working: true)
                XCTAssertEqual(Set(now.map(\.id)).count, now.count)
                XCTAssertEqual(now.first?.id, turn.id, "a saved position that names the turn finds its start")
                XCTAssertTrue(now.allSatisfy { $0.turnID == turn.id })
                XCTAssertGreaterThanOrEqual(now.count, before.count)
                for (old, new) in zip(before.dropLast(), now) {
                    XCTAssertEqual(old.id, new.id)
                    XCTAssertTrue(old.showsTheSame(as: new), "\(count) steps: \(old.id)")
                }
                before = now
            }
            XCTAssertGreaterThan(before.count, 10)
        }
    }

    // MARK: On screen

    @MainActor private struct Shown {
        let store: DeckStore
        let key: String
        let window: NSWindow
        let list: DeckConversationListView

        var selection: DeckMessageSelection { list.selectionHost.selection! }

        /// Built rows in the document (on screen and around it), by id.
        var hosts: [String: DeckConversationListView.RowHost] {
            var out: [String: DeckConversationListView.RowHost] = [:]
            for case let host as DeckConversationListView.RowHost in list.document.subviews { out[host.rowID] = host }
            return out
        }

        /// Where the built rows are on screen, from the viewport's top.
        var places: [String: CGFloat] { hosts.mapValues { $0.frame.minY - list.contentView.bounds.minY } }

        func settle(_ seconds: TimeInterval = 0.3) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }

        /// The conversation read again, as a refresh hands it over.
        func update(_ read: DeckStructuredTranscript) {
            let merged = DeckStore.keepingEarlierTurns(read, shown: store.activeTranscript)
            store.appServerTranscripts[key] = merged
            store.activeTranscript = merged
            settle()
        }

        func scroll(to y: CGFloat) {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
            list.contentView.scroll(to: NSPoint(x: 0, y: y))
            list.reflectScrolledClipView(list.contentView)
            settle(0.05)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list)
            settle(0.05)
        }

        /// The rows as drawn, from `top` points below the viewport's top down.
        func picture(from top: CGFloat = 0) throws -> Data {
            var rect = list.bounds
            rect.size.height -= top
            if list.isFlipped { rect.origin.y += top }
            let rep = try XCTUnwrap(list.bitmapImageRepForCachingDisplay(in: rect))
            list.cacheDisplay(in: rect, to: rep)
            return try XCTUnwrap(rep.tiffRepresentation)
        }
    }

    private func show(_ transcript: DeckStructuredTranscript) throws -> Shown {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "whole-read")
        store.appServerTranscripts[key] = transcript
        store.selectAppServerThread(provider: .codex, threadID: "whole-read")
        store.activeTranscript = transcript
        let size = NSSize(width: 800, height: 500)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        var found: DeckConversationListView?
        func walk(_ view: NSView) {
            if let list = view as? DeckConversationListView { found = list }
            view.subviews.forEach(walk)
        }
        hosting.layoutSubtreeIfNeeded()
        walk(hosting)
        let list = try XCTUnwrap(found)
        list.hasVerticalScroller = false
        let shown = Shown(store: store, key: key, window: window, list: list)
        shown.settle(1)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "opened at its end")
        return shown
    }

    /// Every built row has the height of what it shows, and they follow each other.
    private func assertLaidOut(_ shown: Shown, _ what: String, rows count: Int = 3, file: StaticString = #filePath, line: UInt = #line) {
        let rows = shown.hosts.values.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertGreaterThanOrEqual(rows.count, count, what, file: file, line: line)
        for row in rows {
            XCTAssertEqual(row.frame.height, row.intrinsicContentSize.height, accuracy: 0.26, "\(what): \(row.rowID) at its own height", file: file, line: line)
        }
        for (a, b) in zip(rows, rows.dropFirst()) {
            XCTAssertLessThanOrEqual(a.frame.maxY, b.frame.minY + 0.26, "\(what): \(b.rowID) under \(a.rowID)", file: file, line: line)
            XCTAssertLessThanOrEqual(b.frame.minY - a.frame.maxY, 20.26, "\(what): nothing missing between \(a.rowID) and \(b.rowID)", file: file, line: line)
        }
    }

    /// At the end, where a conversation opens: the same views show the same pixels, and none of
    /// the rows is measured again.
    func testTheRowsOnScreenAreNotBuiltAgainWhenTheRestIsRead() throws {
        let url = try writeLog(.claude, steps: 80)
        let end = try read(.claude, url, end: 45_000), whole = try read(.claude, url)
        XCTAssertTrue(DeckLocalTrackAReader.isTruncatedHeadTurn(end.turns[0].id), "the quick read starts inside the long turn")
        let shown = try show(end), list = shown.list
        let before = shown.hosts, picture = try shown.picture(), rowCount = list.items.count
        XCTAssertNil(before[end.turns[0].id], "the row that was cut is far above")
        XCTAssertGreaterThan(before.count, 8)
        let measured = list.rowMeasurements, updates = list.itemUpdates

        shown.update(whole)
        XCTAssertGreaterThan(list.items.count, rowCount + 10, "the rest came in above")
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5)
        let after = shown.hosts
        for (id, host) in before { XCTAssertTrue(after[id] === host, "\(id) is the view it was") }
        // The end (the working strip's place) is made anew each time the conversation is.
        XCTAssertLessThanOrEqual(list.rowMeasurements - measured, list.itemUpdates - updates, "no row was measured again")
        XCTAssertEqual(try shown.picture(), picture, "nothing on screen changed")
        assertLaidOut(shown, "the rest read")
    }

    /// A reader at the start of what was read first: the row that was cut there gives way to the
    /// turn's own rows, and what they were reading stays where it is.
    func testAReaderAtTheCutStaysInPlaceWhenTheRestIsRead() throws {
        let url = try writeLog(.claude, steps: 80)
        for bytes in [20_000, 20_700, 21_400] {
            let end = try read(.claude, url, end: bytes), whole = try read(.claude, url)
            let shown = try show(end), list = shown.list
            shown.scroll(to: 0)
            shown.settle(0.2)
            let cut = end.turns[0].id
            let before = shown.places.filter { $0.key != cut && $0.key != "conversation-earlier" && $0.value < 500 }
            XCTAssertNotNil(shown.places[cut], "\(bytes): the row that was cut is on screen")
            XCTAssertGreaterThan(before.count, 3, "\(bytes)")
            let second = try XCTUnwrap(before.values.min())
            let picture = try shown.picture(from: second)

            shown.update(whole)
            XCTAssertNil(shown.places[cut], "\(bytes): it is gone")
            XCTAssertGreaterThan(list.offsetFromTop, 1_000, "\(bytes): the rest of the turn is above")
            for (id, place) in before {
                XCTAssertEqual(try XCTUnwrap(shown.places[id], "\(bytes): \(id)"), place, accuracy: 0.5, "\(bytes): \(id) stays where it is on screen")
            }
            XCTAssertEqual(try shown.picture(from: second), picture, "\(bytes): and looks the same")
            assertLaidOut(shown, "\(bytes)")
        }
    }

    /// The row that was cut fills the screen: no row on screen stays, and the same lines are
    /// still at the same place.
    func testAReaderInATallRowThatWasCutStaysInPlace() throws {
        let url = try writeLog(.claude, steps: 60, tallStep: 42)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        let tall = try XCTUnwrap(lines.firstIndex { $0.contains("Step 42, line 0") })
        // From the call right before the tall remark, or from the remark itself.
        for first in [tall - 2, tall] {
            // A few bytes of the line before `first`: from that one on, the lines are whole.
            let bytes = lines[first...].reduce(0) { $0 + $1.utf8.count + 1 }
            let end = try read(.claude, url, end: bytes + 4), whole = try read(.claude, url)
            let shown = try show(end)
            let cut = end.turns[0].id
            let row = first == tall ? cut : try XCTUnwrap(shown.list.items.dropFirst().first { $0.id != cut && $0.id != "conversation-earlier" }).id
            shown.scroll(to: 0)
            shown.settle(0.2)
            let top = try XCTUnwrap(shown.list.topOfRow(row))
            shown.scroll(to: top + 600)
            shown.settle(0.2)
            let onScreen = shown.places.filter { $0.value < 500 && $0.value + (shown.hosts[$0.key]?.frame.height ?? 0) > 0 }
            XCTAssertEqual(Set(onScreen.keys), [row], "the tall row alone is on screen")
            let picture = try shown.picture()

            shown.update(whole)
            XCTAssertEqual(try shown.picture(), picture, "the same lines at the same place")
            assertLaidOut(shown, "tall", rows: 1)
        }
    }

    /// A call opened in the log's end is open when the rest is read, and no other one is.
    func testWhatIsOpenStaysOpenWhenTheRestIsRead() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("the rows' parts are found by the selection, macOS 15") }
        let url = try writeLog(.claude, steps: 80)
        let shown = try show(read(.claude, url, end: 45_000)), list = shown.list
        // The first line of the calls in the third row from the end.
        let id = try XCTUnwrap(list.items.suffix(4).first).id
        let closed = try XCTUnwrap(shown.hosts[id]).frame.height
        let calls = try XCTUnwrap(shown.selection.barriers.first { $0.key.hasPrefix(id + "|") && $0.value.isLive }).value.frame
        let point = list.document.convert(NSPoint(x: calls.minX + 34, y: calls.minY + 12), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            shown.window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: shown.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            shown.settle(0.02)
        }
        shown.settle(DeckConversationListView.growthDuration + 0.8)
        let host = try XCTUnwrap(shown.hosts[id]), open = host.frame.height
        XCTAssertGreaterThan(open, closed + 20, "the call's output is open")
        let heights = shown.hosts.mapValues(\.frame.height), places = shown.places, picture = try shown.picture()

        shown.update(try read(.claude, url))
        XCTAssertTrue(shown.hosts[id] === host)
        for (row, height) in heights where shown.hosts[row] != nil {
            XCTAssertEqual(try XCTUnwrap(shown.hosts[row]).frame.height, height, accuracy: 0.01, "\(row): open or closed as it was")
        }
        XCTAssertEqual(try XCTUnwrap(shown.places[id]), try XCTUnwrap(places[id]), accuracy: 0.5)
        XCTAssertEqual(try shown.picture(), picture)
        assertLaidOut(shown, "open")
    }

    /// A selection stays on its text. The rows that come in above belong to the same message as
    /// the ones that stayed: Select All takes them all, in reading order, and only them.
    func testASelectionStaysOnItsTextWhenTheRestIsRead() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("cross-paragraph selection needs macOS 15") }
        let url = try writeLog(.claude, steps: 80)
        let end = try read(.claude, url, end: 30_000)
        let shown = try show(end), selection = shown.selection
        func step(_ n: Int) throws -> DeckMessageTextEntry {
            try XCTUnwrap(selection.liveEntries.first { $0.text.hasPrefix("Step \(n):") }, "step \(n) is on screen")
        }
        let from = try step(76), to = try step(78)
        selection.select(anchor: .init(key: from.key, offset: 5), focus: .init(key: to.key, offset: 7))
        let text = try XCTUnwrap(selection.selectedText())
        XCTAssertTrue(text.hasPrefix("76: on to the next part.") && text.hasSuffix("Step 78"), text)

        shown.update(try read(.claude, url))
        XCTAssertEqual(selection.selectedText(), text, "the same text is selected")
        XCTAssertEqual(from.mark?.range.location, 5)

        // Up through the turn, past where the first read started, so that its rows are built.
        for _ in 0..<14 { shown.scroll(to: max(0, shown.list.offsetFromTop - 350)) }
        selection.selectMessage()
        let message = try XCTUnwrap(selection.selectedText())
        let numbers = message.components(separatedBy: "\n\n").compactMap { part in
            part.hasPrefix("Step ") ? Int(part.dropFirst(5).prefix { $0.isNumber }) : nil
        }
        XCTAssertEqual(numbers, numbers.sorted(), "in reading order")
        XCTAssertGreaterThan(numbers.count, 25)
        XCTAssertEqual(numbers.last, 79)
        let firstShown = try XCTUnwrap(end.turns[0].steps.first { $0.text?.hasPrefix("Step ") == true }?.text)
        XCTAssertLessThan(try XCTUnwrap(numbers.first), try XCTUnwrap(Int(firstShown.dropFirst(5).prefix { $0.isNumber })) - 5,
                          "with the rows that came in above")
        XCTAssertTrue(message.hasSuffix("The flags were missing from the last ones."), "to the turn's last line")
        XCTAssertFalse(message.contains("Module"), "and nothing of the turns before it")
    }

    /// What is selected in the row that was cut goes with that row, wherever the rest of the
    /// selection is.
    func testASelectionInTheRowThatWasCutGoesWithIt() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("cross-paragraph selection needs macOS 15") }
        let url = try writeLog(.claude, steps: 80)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        let first = try XCTUnwrap(lines.firstIndex { $0.contains("Step 60: on to") })
        let end = try read(.claude, url, end: lines[first...].reduce(0) { $0 + $1.utf8.count } - 10)
        let shown = try show(end), selection = shown.selection
        shown.scroll(to: 0)
        shown.settle(0.2)
        let cut = try XCTUnwrap(selection.liveEntries.first { $0.text.hasPrefix("Step 60:") })
        XCTAssertEqual(cut.row, end.turns[0].id, "in the row that was cut")
        let stays = try XCTUnwrap(selection.liveEntries.first { $0.text.hasPrefix("Step 64:") })
        selection.select(anchor: .init(key: cut.key, offset: 0), focus: .init(key: stays.key, offset: 6))
        XCTAssertTrue(selection.hasSelection)
        XCTAssertNotNil(stays.mark)

        shown.update(try read(.claude, url))
        XCTAssertFalse(selection.hasSelection)
        XCTAssertNil(stays.mark, "nothing is left highlighted")
        XCTAssertNil(selection.anchor)
    }
}
