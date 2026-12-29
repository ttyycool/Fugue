import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A tab switch shows the conversation at once, placed at its latest message, and never an empty
/// viewport (user report on build 485: white for seconds after a switch or a prompt sent; the
/// arrow button scrolled for a long time). The conversations are read from Claude Code logs of
/// 3 MB and 48 MB written for the test, as a terminal tab's are.
///
/// The view runs in a window at (-30000, -30000) ordered front, so SwiftUI lays out and draws as
/// in the app. Timings come from the scroll trace (`DeckScrollTrace.testObserver`).
@MainActor
final class DeckTabSwitchRevealTests: XCTestCase {
    private final class TraceLog {
        var events: [(at: CFAbsoluteTime, text: String)] = []
        func first(_ prefix: String, after start: CFAbsoluteTime) -> CFAbsoluteTime? {
            events.first { $0.at >= start && $0.text.hasPrefix(prefix) }?.at
        }
        func count(_ prefix: String, after start: CFAbsoluteTime) -> Int {
            events.filter { $0.at >= start && $0.text.hasPrefix(prefix) }.count
        }
    }

    private static var warmedUp = false

    private static var fixtureDir: URL = {
        // One copy for every run (51 MB), written again only when missing.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-tab-switch-fixtures-v1")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// A Claude Code log of `megabytes` MB, written once per test run.
    static func fixtureLog(megabytes: Int) throws -> URL {
        let url = fixtureDir.appendingPathComponent("claude-\(megabytes)mb.jsonl")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size < megabytes * 1024 * 1024 {
            try DeckClaudeLogFixture.write(to: url, bytes: megabytes * 1024 * 1024)
        }
        return url
    }

    static func transcript(_ log: DeckParsedLog, path: URL) -> DeckStructuredTranscript {
        var transcript = DeckStructuredTranscript(
            agent_name: "Claude", activity: .idle, source: "track_a_claude", source_path: path.path,
            approval: nil, turns: log.turns, viewport_tail: ""
        )
        transcript.earlier_offset = log.earlierOffset
        return transcript
    }

    /// Turns of very different heights (a line, a long answer, a code block), as real
    /// conversations have: the lazy stack's estimates of unbuilt rows are far off.
    static func variedTranscript(turns count: Int) -> DeckStructuredTranscript {
        let turns = (0..<count).map { idx -> DeckTranscriptTurn in
            let lines = [1, 2, 60, 3, 1, 140, 8, 1, 25, 2][idx % 10] * (1 + (idx / 10) % 3)
            let body: String
            if idx % 7 == 3 {
                body = "```swift\n" + (0..<lines).map { "let value\($0) = compute(\($0)) // turn \(idx)" }.joined(separator: "\n") + "\n```"
            } else {
                body = (0..<lines).map { "turn \(idx) line \($0): the quick brown fox jumps over the lazy dog" }.joined(separator: "\n\n")
            }
            return DeckTranscriptTurn(id: "v-\(idx)", kind: idx % 2 == 0 ? .user : .assistant, text: body)
        }
        return DeckStructuredTranscript(agent_name: "Claude", activity: .idle, source: "app_server", source_path: nil,
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    private final class Window: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    @MainActor private struct Harness {
        let store: DeckStore
        let hosting: NSView
        let window: NSWindow
        let trace: TraceLog

        func pump() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }

        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { pump() }
        }

        /// The conversation's scroll view: the outermost one (code blocks have their own inside).
        var scrollView: NSScrollView? {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView {
                    found.append(sv)
                    return
                }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }

        /// From the viewport's bottom to the end of the conversation (`deckDistanceFromConversationEnd`).
        var distanceFromBottom: CGFloat {
            scrollView.map(deckDistanceFromConversationEnd) ?? .infinity
        }

        /// Ids of the rows built and at least partly inside the viewport.
        var rowsOnScreen: [String] {
            guard let sv = scrollView, let doc = sv.documentView else { return [] }
            let visible = sv.contentView.documentVisibleRect
            var out: [String] = []
            func walk(_ view: NSView) {
                if let anchor = view as? DeckTurnAnchorNSView, anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor,
                   anchor.convert(anchor.bounds, to: doc).intersects(visible) {
                    out.append(anchor.turnID)
                }
                view.subviews.forEach(walk)
            }
            walk(doc)
            return out
        }

        func scrollToTop() {
            guard let sv = scrollView, let doc = sv.documentView else { return }
            let y: CGFloat = doc.isFlipped ? 0 : max(0, doc.bounds.height - sv.contentView.bounds.height)
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
            pump(0.05)
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            pump(0.05)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        }
    }

    private func makeHarness(first: DeckStructuredTranscript) -> Harness {
        NSApplication.shared.setActivationPolicy(.accessory)
        let trace = TraceLog()
        DeckScrollTrace.testObserver = { text in trace.events.append((CFAbsoluteTimeGetCurrent(), text)) }
        addTeardownBlock { @MainActor in DeckScrollTrace.testObserver = nil }
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "switch-from")] = first
        store.selectAppServerThread(provider: .codex, threadID: "switch-from")
        let size = NSSize(width: 1000, height: 800)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = Window(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        let h = Harness(store: store, hosting: hosting, window: window, trace: trace)
        h.pump(1.0)
        // The process's first switch pays for SwiftUI's own first use (300 ms here): not a cost
        // of the switch measured.
        if !Self.warmedUp {
            Self.warmedUp = true
            store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "warm-up")] = first
            store.selectAppServerThread(provider: .codex, threadID: "warm-up")
            h.pump(0.8)
            store.selectAppServerThread(provider: .codex, threadID: "switch-from")
            h.pump(0.8)
        }
        if ProcessInfo.processInfo.environment["FUGUE_DECK_TABSWITCH_DUMP"] != nil, let start = trace.events.first?.at {
            for event in trace.events {
                print(String(format: "INITTRACE %7.1f %@", (event.at - start) * 1000, event.text))
            }
        }
        return h
    }

    private struct SwitchResult {
        var revealMs: Double?
        var settledMs: Double?
        var blankFramesAfterReveal = 0
        /// Frames after the reveal not at the end of the conversation (a jump the reader sees).
        var offEndFramesAfterReveal = 0
        var emptyViewportRecoveries = 0
        var revealFallback = false
        /// The loading line was shown by the fallback before the transcript came.
        var revealedLoading = false
        var distanceAtReveal: CGFloat = .infinity
        var rowsAtReveal = 0
        var description: String {
            String(format: "reveal %@ ms, settled %@ ms, at reveal %d rows on screen %.0f pt from the end, blank frames %d, frames off the end %d, empty-viewport recoveries %d%@",
                   revealMs.map { String(format: "%.0f", $0) } ?? "never",
                   settledMs.map { String(format: "%.0f", $0) } ?? "never",
                   rowsAtReveal, distanceAtReveal, blankFramesAfterReveal, offEndFramesAfterReveal, emptyViewportRecoveries,
                   revealFallback ? ", by the fallback" : "")
        }
    }

    /// Switches to `threadID`, whose transcript comes `after` seconds later (nil: it is there at
    /// once, as a tab visited before or read ahead), and follows the reveal.
    private func switchAndWatch(_ h: Harness, to threadID: String, transcript: DeckStructuredTranscript, after delay: TimeInterval?) -> SwitchResult {
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: threadID)
        if delay == nil { h.store.appServerTranscripts[key] = transcript }
        let start = CFAbsoluteTimeGetCurrent()
        h.store.selectAppServerThread(provider: .codex, threadID: threadID)
        var result = SwitchResult()
        var delivered = delay == nil
        var revealed = false
        while CFAbsoluteTimeGetCurrent() - start < 4 {
            if !delivered, let delay, CFAbsoluteTimeGetCurrent() - start >= delay {
                h.store.appServerTranscripts[key] = transcript
                h.store.activeTranscript = transcript
                delivered = true
            }
            h.pump()
            // Past the fallback's limit the loading line shows; what counts is the conversation
            // shown once it came (covered again, then revealed).
            if revealed, h.trace.count("cover again", after: start) > 0, result.revealMs.map({ $0 < (delay ?? 0) * 1000 }) == true {
                revealed = false
                result.revealedLoading = true
            }
            if !revealed, let at = h.trace.events.last(where: { $0.at >= start && $0.text.hasPrefix("reveal ") })?.at,
               !result.revealedLoading || (at - start) >= (delay ?? 0) {
                revealed = true
                result.revealMs = (at - start) * 1000
                result.rowsAtReveal = h.rowsOnScreen.count
                result.distanceAtReveal = h.distanceFromBottom
            } else if revealed, h.store.activeTranscript != nil {
                // (Before the transcript came, the loading line shows.)
                if h.rowsOnScreen.isEmpty { result.blankFramesAfterReveal += 1 }
                if h.distanceFromBottom > 2 { result.offEndFramesAfterReveal += 1 }
            }
            if result.settledMs == nil, let at = h.trace.first("settled", after: start) ?? h.trace.first("scrollAction finish scrollToBottom attempt", after: start).flatMap({ at in
                h.trace.events.first { $0.at >= start && $0.text.contains("reached true") }?.at
            }) {
                result.settledMs = (at - start) * 1000
            }
        }
        dumpTrace(h, since: start)
        result.emptyViewportRecoveries = h.trace.count("emptyViewport", after: start)
        result.revealFallback = h.trace.count("reveal fallback", after: start + (result.revealedLoading ? (delay ?? 0) : 0)) > 0
        return result
    }

    private func report(_ name: String, _ result: SwitchResult) {
        report(name, result.description)
    }

    private func report(_ name: String, _ text: String) {
        let line = "TABSWITCH \(name): \(text)"
        print(line)
        if let path = ProcessInfo.processInfo.environment["FUGUE_DECK_TABSWITCH_REPORT"],
           let handle = FileHandle(forWritingAtPath: path) ?? {
               FileManager.default.createFile(atPath: path, contents: nil)
               return FileHandle(forWritingAtPath: path)
           }() {
            _ = try? handle.seekToEnd()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
    }

    private func parsed(megabytes: Int) throws -> (DeckStructuredTranscript, Double) {
        let url = try Self.fixtureLog(megabytes: megabytes)
        let start = CFAbsoluteTimeGetCurrent()
        let log = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url))
        return (Self.transcript(log, path: url), (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    private func assertRevealedInPlace(_ result: SwitchResult, within ms: Double, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let reveal = result.revealMs ?? .infinity
        XCTAssertLessThan(reveal, ms, "\(name): revealed within \(ms) ms", file: file, line: line)
        XCTAssertFalse(result.revealFallback, "\(name): revealed placed, not by the fallback", file: file, line: line)
        XCTAssertGreaterThan(result.rowsAtReveal, 0, "\(name): rows on screen when revealed", file: file, line: line)
        XCTAssertLessThan(result.distanceAtReveal, 2, "\(name): at the latest message when revealed", file: file, line: line)
        XCTAssertEqual(result.blankFramesAfterReveal, 0, "\(name): no empty viewport after the reveal", file: file, line: line)
        XCTAssertEqual(result.offEndFramesAfterReveal, 0, "\(name): stays at the latest message after the reveal", file: file, line: line)
    }

    /// Opt-in: switches to real logs (`FUGUE_DECK_TABSWITCH_REAL_LOGS`), in the store and read after.
    func testRealLogSwitches() throws {
        guard let paths = ProcessInfo.processInfo.environment["FUGUE_DECK_TABSWITCH_REAL_LOGS"] else {
            throw XCTSkip("set FUGUE_DECK_TABSWITCH_REAL_LOGS")
        }
        let small = try parsed(megabytes: 3).0
        for (index, path) in paths.split(separator: ":").map(String.init).enumerated() {
            let url = URL(fileURLWithPath: path)
            guard let log = DeckLocalTrackAReader.parseClaudeLog(at: url) else { continue }
            let target = Self.transcript(log, path: url)
            for delay in [nil, 0.25] as [TimeInterval?] {
                let h = makeHarness(first: small)
                let result = switchAndWatch(h, to: "real-\(index)-\(delay ?? 0)", transcript: target, after: delay)
                report("real \(url.lastPathComponent.prefix(8)) (\(target.turns.count) turns) \(delay == nil ? "in the store" : "after 250 ms")", result)
            }
        }
    }

    /// Follows the conversation frame by frame for `seconds`: frames with no row on screen, and
    /// the distinct positions passed through.
    private func watchFrames(_ h: Harness, seconds: TimeInterval, until done: (() -> Bool)? = nil) -> (blank: Int, positions: [CGFloat], doneMs: Double?) {
        let start = CFAbsoluteTimeGetCurrent()
        var blank = 0
        var positions: [CGFloat] = []
        var doneMs: Double?
        while CFAbsoluteTimeGetCurrent() - start < seconds {
            h.pump()
            // Held under the picture of the frame before (a jump to the end): that is what shows.
            if h.scrollView?.subviews.contains(where: { $0 is DeckJumpCoverView }) == true { continue }
            if h.rowsOnScreen.isEmpty {
                blank += 1
                h.trace.events.append((CFAbsoluteTimeGetCurrent(), "BLANK frame \(h.distanceFromBottom) pt from the end"))
            }
            if let sv = h.scrollView {
                let y = sv.contentView.documentVisibleRect.minY.rounded()
                if positions.last != y { positions.append(y) }
            }
            if doneMs == nil, let done, done() { doneMs = (CFAbsoluteTimeGetCurrent() - start) * 1000 }
        }
        return (blank, positions, doneMs)
    }

    /// The conversations the scroll tests run on: a long Claude Code conversation, and long runs of
    /// very uneven rows, where the lazy stack's estimates are furthest off.
    private func scrollCases() throws -> [(name: String, transcript: DeckStructuredTranscript)] {
        [("48 MB log", try parsed(megabytes: 48).0), ("120 uneven turns", Self.variedTranscript(turns: 120)),
         ("400 uneven turns", Self.variedTranscript(turns: 400))]
    }

    private func dumpTrace(_ h: Harness, since start: CFAbsoluteTime) {
        guard ProcessInfo.processInfo.environment["FUGUE_DECK_TABSWITCH_DUMP"] != nil else { return }
        for event in h.trace.events where event.at >= start {
            print(String(format: "TRACE %7.1f %@", (event.at - start) * 1000, event.text))
        }
    }

    /// The arrow button from the top of a long conversation: at the end in one visible step (the
    /// frame before is held while the end is placed), never over an empty viewport.
    func testTheArrowButtonJumpsToTheEndInOneStep() throws {
        for (name, target) in try scrollCases() {
            let h = makeHarness(first: target)
            h.pump(0.5)
            XCTAssertLessThan(h.distanceFromBottom, 2, "\(name): placed at the end first")
            h.scrollToTop()
            h.pump(0.6)
            XCTAssertGreaterThan(h.distanceFromBottom, 5_000, "\(name): scrolled to the top")
            let start = CFAbsoluteTimeGetCurrent()
            h.store.scrollToBottomTrigger &+= 1
            let watched = watchFrames(h, seconds: 1.5) { h.distanceFromBottom < 2 && !h.rowsOnScreen.isEmpty }
            dumpTrace(h, since: start)
            report("arrow button, \(name)", "at the end after \(watched.doneMs.map { String(format: "%.0f ms", $0) } ?? "never"), positions shown \(watched.positions.count), blank frames \(watched.blank)")
            XCTAssertLessThan(h.distanceFromBottom, 2, "\(name): at the end")
            XCTAssertFalse(h.rowsOnScreen.isEmpty, "\(name): rows on screen")
            XCTAssertEqual(watched.blank, 0, "\(name): no empty viewport on the way")
            XCTAssertEqual(watched.positions.count, 1, "\(name): one jump, not a scroll: \(watched.positions)")
            // Held under the picture of the frame before until placed: 70–150 ms, longer (up to
            // about half a second) for 400 rows as uneven as these.
            XCTAssertLessThan(watched.doneMs ?? .infinity, name.contains("400") ? 900 : 300, "\(name): at the end in time")
        }
    }

    /// Sending a prompt at the end of a long conversation: its row, the working strip, then the
    /// agent's log with the prompt and a growing answer. Never an empty viewport. Before the fix,
    /// with uneven rows, `scrollTo` put the viewport 300 pt past the last built row on every pass
    /// (150 frames without a row, until the agent's next output).
    func testSendingAPromptNeverBlanksTheConversation() throws {
        for (name, target) in try scrollCases() {
            let h = makeHarness(first: target)
            h.pump(0.5)
            let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "switch-from")
            XCTAssertLessThan(h.distanceFromBottom, 2, "\(name): at the end first")
            var blank = 0
            let start = CFAbsoluteTimeGetCurrent()
            // As `sendPrompt` does for a terminal tab.
            h.store.pendingPromptsByThread[key] = [DeckPendingPrompt(
                id: "deck-pending-send", text: "and now make the tab switch instant", sentAt: Date(),
                knownTurnIDs: Set(target.turns.filter { $0.kind == .user }.map(\.id)), ahead: 0
            )]
            h.store.threadActivityByKey[key] = .working
            h.store.scrollToBottomTrigger &+= 1
            blank += watchFrames(h, seconds: 0.8).blank
            XCTAssertLessThan(h.distanceFromBottom, 2, "\(name): the prompt and the strip at the end")
            // The agent's log has the prompt; the answer starts and grows.
            var growing = target
            growing.activity = .working
            growing.turns.append(DeckTranscriptTurn(id: "claude-u-new", kind: .user, text: "and now make the tab switch instant"))
            growing.turns.append(DeckTranscriptTurn(id: "claude-a-new", kind: .assistant, text: "Looking into it."))
            h.store.appServerTranscripts[key] = growing
            h.store.activeTranscript = growing
            blank += watchFrames(h, seconds: 0.6).blank
            for step in 0..<6 {
                growing.turns[growing.turns.count - 1].text += "\n\nStep \(step): " + String(repeating: "reading the scroll bridge and the lazy stack ", count: 12)
                h.store.appServerTranscripts[key] = growing
                h.store.activeTranscript = growing
                blank += watchFrames(h, seconds: 0.3).blank
            }
            dumpTrace(h, since: start)
            report("send prompt, \(name)", "blank frames \(blank), \(Int(h.distanceFromBottom)) pt from the end")
            XCTAssertEqual(blank, 0, "\(name): no frame without a row on screen")
            XCTAssertLessThan(h.distanceFromBottom, 2, "\(name): following the answer")
        }
    }

    /// Earlier turns arriving above (the usual read after the quick one) while the reader is
    /// further up: the row they read stays where it is.
    func testEarlierTurnsComingInAboveKeepTheReaderInPlace() throws {
        let url = try Self.fixtureLog(megabytes: 48)
        let quick = Self.transcript(try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
        let full = Self.transcript(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)), path: url)
        let h = makeHarness(first: quick)
        guard let sv = h.scrollView, let doc = sv.documentView else { return XCTFail("no scroll view") }
        // The reader scrolls up a little more than a screen.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
        h.pump(0.05)
        let up = max(0, sv.contentView.documentVisibleRect.minY - 1_000)
        sv.contentView.scroll(to: NSPoint(x: 0, y: up))
        sv.reflectScrolledClipView(sv.contentView)
        h.pump(0.05)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        h.pump(0.6)
        func topRow() -> (id: String, offset: CGFloat)? {
            let visible = sv.contentView.documentVisibleRect
            var best: (String, CGFloat)?
            func walk(_ view: NSView) {
                if let a = view as? DeckTurnAnchorNSView, a.window != nil, !a.isHiddenOrHasHiddenAncestor {
                    let r = a.convert(a.bounds, to: doc)
                    if r.minY <= visible.minY && r.maxY > visible.minY { best = (a.turnID, visible.minY - r.minY) }
                }
                view.subviews.forEach(walk)
            }
            walk(doc)
            return best.map { ($0.0, $0.1) }
        }
        let before = try XCTUnwrap(topRow())
        XCTAssertGreaterThan(h.distanceFromBottom, 500, "away from the end")

        h.store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "switch-from")] = full
        let delivered = CFAbsoluteTimeGetCurrent()
        h.store.activeTranscript = full
        h.pump(0.8)
        let after = try XCTUnwrap(topRow())
        dumpTrace(h, since: delivered)
        XCTAssertEqual(after.id, before.id, "the same row at the top")
        XCTAssertEqual(after.offset, before.offset, accuracy: 2, "at the same place")
        XCTAssertFalse(h.rowsOnScreen.isEmpty)
    }

    /// A tab whose conversation is in the store already (visited before, or read ahead): shown
    /// placed at its latest message within 250 ms, all of it SwiftUI building and measuring the
    /// rows at the end (150–190 ms here for 80 turns), never by the fallback, never off the end.
    func testSwitchingToALargeConversationShowsItPlacedAtOnce() throws {
        let small = try parsed(megabytes: 3).0
        var cases = [(name: String, transcript: DeckStructuredTranscript)]()
        for mb in [3, 48] { cases.append(("\(mb) MB log", try parsed(megabytes: mb).0)) }
        cases.append(("400 uneven turns", Self.variedTranscript(turns: 400)))
        for (name, target) in cases {
            let h = makeHarness(first: small)
            let result = switchAndWatch(h, to: "switch-\(name)", transcript: target, after: nil)
            report("switch, \(name) (\(target.turns.count) turns) in the store", result)
            assertRevealedInPlace(result, within: name.contains("uneven") ? 450 : 250, "\(name) in the store")
        }
    }

    /// A tab never opened and not read ahead: the end of its log is read first (a few ms) and
    /// shown, the usual read follows and brings the earlier turns above, out of sight.
    func testSwitchingShowsTheEndOfTheLogFirstAndTheRestComesInUnseen() throws {
        let small = try parsed(megabytes: 3).0
        for mb in [3, 48] {
            let url = try Self.fixtureLog(megabytes: mb)
            let quick = Self.transcript(try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
            let full = Self.transcript(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)), path: url)
            let h = makeHarness(first: small)
            let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "quick-\(mb)")
            let start = CFAbsoluteTimeGetCurrent()
            h.store.selectAppServerThread(provider: .codex, threadID: "quick-\(mb)")
            // The quick read lands after 20 ms, the usual one after 300 ms.
            var phase = 0
            var revealMs: Double?
            var blank = 0
            var offEnd = 0
            while CFAbsoluteTimeGetCurrent() - start < 2 {
                let elapsed = CFAbsoluteTimeGetCurrent() - start
                if phase == 0, elapsed >= 0.02 {
                    h.store.activeTranscript = quick
                    phase = 1
                } else if phase == 1, elapsed >= 0.3 {
                    h.store.appServerTranscripts[key] = full
                    h.store.activeTranscript = full
                    phase = 2
                }
                h.pump()
                let covered = h.scrollView?.subviews.contains(where: { $0 is DeckJumpCoverView }) == true
                if revealMs == nil, let at = h.trace.first("reveal ", after: start) {
                    revealMs = (at - start) * 1000
                } else if revealMs != nil, !covered {
                    if h.rowsOnScreen.isEmpty { blank += 1 }
                    if h.distanceFromBottom > 2 {
                        offEnd += 1
                        h.trace.events.append((CFAbsoluteTimeGetCurrent(), "OFFEND frame \(h.distanceFromBottom) pt from the end"))
                    }
                }
            }
            dumpTrace(h, since: start)
            report("switch, \(mb) MB log read quickly first (\(quick.turns.count) turns, then \(full.turns.count))",
                   "reveal \(revealMs.map { String(format: "%.0f ms", $0) } ?? "never"), blank frames \(blank), frames off the end \(offEnd)")
            XCTAssertLessThan(revealMs ?? .infinity, 250, "\(mb) MB: the end of the log shown at once")
            XCTAssertEqual(h.trace.count("reveal fallback", after: start), 0, "\(mb) MB: placed, not by the fallback")
            XCTAssertEqual(blank, 0, "\(mb) MB: no empty viewport")
            XCTAssertEqual(offEnd, 0, "\(mb) MB: the earlier turns came in above, out of sight")
            XCTAssertEqual(h.store.activeTranscript?.turns.count, full.turns.count)
        }
    }

    /// A tab whose conversation is read after the switch, slowly (a launch, a busy Mac): shown once
    /// read and placed. The fallback counts from when it arrives: counted from the switch, a read
    /// near its limit had it show the conversation unplaced, away from its end.
    func testSwitchingToAConversationStillBeingReadRevealsItPlacedOnceRead() throws {
        let small = try parsed(megabytes: 3).0
        for (mb, delay) in [(3, 0.25), (48, 0.7), (48, 1.0)] {
            let (target, _) = try parsed(megabytes: mb)
            let h = makeHarness(first: small)
            let result = switchAndWatch(h, to: "read-\(mb)-\(delay)", transcript: target, after: delay)
            report("switch, \(mb) MB log (\(target.turns.count) turns) arriving \(Int(delay * 1000)) ms after the switch", result)
            assertRevealedInPlace(result, within: delay * 1000 + 250, "\(mb) MB read \(delay) s after the switch")
        }
    }
}

/// The end of an agent's log read first, and conversations read ahead for tabs not opened yet.
@MainActor
final class DeckReadAheadTests: XCTestCase {
    /// The quick read is the end of the usual one: the same turns, read in a fraction of the time.
    func testAQuickReadIsTheEndOfTheUsualReadInAFractionOfTheTime() throws {
        for mb in [3, 48] {
            let url = try DeckTabSwitchRevealTests.fixtureLog(megabytes: mb)
            // Both from the file cache: what is timed is the reading, not the disk.
            _ = try Data(contentsOf: url)
            var start = CFAbsoluteTimeGetCurrent()
            let quick = try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) })
            let quickMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            start = CFAbsoluteTimeGetCurrent()
            let full = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url))
            let fullMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            print(String(format: "TABSWITCH read %d MB log: quick %.0f ms (%d turns), usual %.0f ms (%d turns)", mb, quickMs, quick.turns.count, fullMs, full.turns.count))
            XCTAssertGreaterThanOrEqual(quick.turns.count, 4, "\(mb) MB: the last few turns")
            XCTAssertLessThan(quick.turns.count, full.turns.count, "\(mb) MB: only the end")
            XCTAssertNotNil(quick.earlierOffset, "\(mb) MB: earlier turns left to read")
            // Every turn but a head the quick read starts inside is the usual read's, by id.
            let fullIDs = Set(full.turns.map(\.id))
            for turn in quick.turns.dropFirst() {
                XCTAssertTrue(fullIDs.contains(turn.id), "\(mb) MB: \(turn.id) read the same both ways")
            }
            XCTAssertEqual(quick.turns.last, full.turns.last, "\(mb) MB: the latest turn is the same")
            XCTAssertLessThan(quickMs, fullMs / 2, "\(mb) MB: the quick read is much quicker")
        }
    }

    /// The usual read after the quick one replaces it, with the earlier turns above.
    func testTheUsualReadAfterAQuickOneBringsTheEarlierTurns() throws {
        let url = try DeckTabSwitchRevealTests.fixtureLog(megabytes: 3)
        let quick = DeckTabSwitchRevealTests.transcript(
            try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
        let full = DeckTabSwitchRevealTests.transcript(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)), path: url)
        let merged = DeckStore.keepingEarlierTurns(full, shown: quick)
        XCTAssertEqual(merged.turns.map(\.id), full.turns.map(\.id))
    }

    func testEmptyBackgroundTabIsNotReadAgainOnEveryListing() async throws {
        let store = DeckStore(autoStart: false)
        let local = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        let block = DeckBlockSnapshot(
            block_id: "block:empty", window_id: "window:empty", session_id: "s", title: "", label: nil,
            program_name: "claude", cwd: "/nonexistent", cols: 80, rows: 24, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: [:])
        let window = DeckWindowSnapshot(window_id: block.window_id, session_id: "s", label: "empty",
                                        focused_block_id: block.block_id, blocks: [block])
        store.hosts[local].sessions = [DeckSessionSnapshot(session_id: "s", label: "s", cwd: block.cwd,
                                                         active_window_id: window.window_id, revision: 1, windows: [window])]
        store.blockTransportByID[block.block_id] = .fugueServer(hostID: DeckHostConfig.localMac.id)
        let now = Date()
        store.readAheadSidebarConversations(now: now)
        XCTAssertNotNil(store.readAheadTask)
        await store.readAheadTask?.value
        XCTAssertTrue(store.readAheadTranscripts.isEmpty)
        store.readAheadSidebarConversations(now: now.addingTimeInterval(1))
        XCTAssertNil(store.readAheadTask)
        await store.readAheadTask?.value
        store.hosts[local].sessions[0].windows[0].blocks[0].output_seq += 1
        store.readAheadSidebarConversations(now: now.addingTimeInterval(2))
        XCTAssertNotNil(store.readAheadTask, "new output bypasses the delay")
        await store.readAheadTask?.value
        store.readAheadSidebarConversations(now: now.addingTimeInterval(18))
        XCTAssertNotNil(store.readAheadTask, "retry even when the terminal stayed quiet")
        await store.readAheadTask?.value
        store.hosts[local].sessions = []
        store.readAheadSidebarConversations()
        XCTAssertTrue(store.readAheadMisses.isEmpty)
    }

    /// A store whose Mac has `count` agent tabs, `ra-w0` and so on, in one session.
    private func store(tabs count: Int) throws -> DeckStore {
        let store = DeckStore(autoStart: false)
        let local = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        let windows = (0..<count).map { n in
            let block = DeckBlockSnapshot(
                block_id: "ra-b-\(n)", window_id: "ra-w\(n)", session_id: "ra-s", title: "tab \(n)", label: nil,
                program_name: "claude", cwd: "/nonexistent", cols: 120, rows: 36, pid: 0, foreground_group: 0,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            store.blockTransportByID[block.block_id] = .fugueServer(hostID: DeckHostConfig.localMac.id)
            return DeckWindowSnapshot(window_id: "ra-w\(n)", session_id: "ra-s", label: "tab \(n)", focused_block_id: block.block_id, blocks: [block])
        }
        let session = DeckSessionSnapshot(session_id: "ra-s", label: "ra", cwd: "/nonexistent", active_window_id: "ra-w0", revision: 1, windows: windows)
        store.hosts[local].sessions = [session]
        store.hosts[local].allSessions = [session]
        return store
    }

    private func open(_ n: Int, in store: DeckStore) {
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "ra-s", windowID: "ra-w\(n)")
    }

    private func key(_ n: Int) -> String {
        DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: "ra-s", windowID: "ra-w\(n)")
    }

    private func conversation(_ n: Int, text: String) -> DeckStructuredTranscript {
        let turns = [DeckTranscriptTurn(id: "u-\(n)", kind: .user, text: "Prompt \(n)"), DeckTranscriptTurn(id: "a-\(n)", kind: .assistant, text: text)]
        return DeckStructuredTranscript(agent_name: "Claude", activity: .idle, source: "track_a_claude", source_path: "/tab-\(n).jsonl",
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    /// Going through a day's tabs, each shows its conversation as it was left the moment it is
    /// opened again, not only the last twelve; with conversations that take a lot of memory, the
    /// ones left longest ago are let go, down to those twelve.
    func testEveryTabOfADayShowsItsConversationAsItWasLeft() throws {
        let store = try store(tabs: 40)
        for n in 0..<40 {
            open(n, in: store)
            store.activeTranscript = conversation(n, text: "Answer \(n)")
        }
        for n in 0..<40 {
            open(n, in: store)
            XCTAssertEqual(store.activeTranscript, conversation(n, text: "Answer \(n)"), "tab \(n)")
        }

        // One text for all, so the test itself takes little.
        for (megabytes, kept) in [(3, 15), (9, DeckStore.leftTranscriptsAlwaysKept)] {
            let large = String(repeating: "x", count: megabytes * 1024 * 1024)
            store.leftTranscripts = []
            store.activeTranscript = nil
            for n in 0..<30 {
                open(n, in: store)
                store.activeTranscript = conversation(n, text: large)
            }
            open(39, in: store)
            XCTAssertEqual(store.leftTranscripts.map(\.key), (30 - kept..<30).map(key), "\(megabytes) MB each")
        }
    }

    /// A tab left while its agent worked: what the agent wrote since is read ahead, and shown at
    /// once under the turns the tab showed. Left at rest, it is shown as it was left.
    func testATabLeftWhileItsAgentWorkedOpensAtItsNewEnd() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-left-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.jsonl")
        try DeckClaudeLogFixture.write(to: url, bytes: 600_000)
        func whole() throws -> DeckStructuredTranscript {
            DeckTabSwitchRevealTests.transcript(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)), path: url)
        }
        func end() throws -> DeckStructuredTranscript {
            DeckTabSwitchRevealTests.transcript(try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
        }
        func write(_ lines: String...) throws {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            for line in lines { try handle.write(contentsOf: Data((line + "\n").utf8)) }
        }
        let store = try store(tabs: 2)
        // Read ahead before the tab was opened; its agent then said more, which the tab showed.
        store.readAheadTranscripts[key(0)] = (try end(), Date().addingTimeInterval(-60))
        try write(#"{"type":"user","message":{"content":"Is it built?"}}"#, #"{"type":"assistant","message":{"content":[{"type":"text","text":"Nearly."}]}}"#)
        open(0, in: store)
        // A picture Fugue sent, which the log does not name, is put back into its prompt.
        let prompt = try XCTUnwrap(try whole().turns.last { $0.kind == .user })
        store.sentImagesByTurn["\(key(0))|\(prompt.id)"] = [DeckTurnImage(hash: "00ff00ff00ff00ff", mediaType: "image/png", width: 40, height: 30, bytes: 900)]
        let left = store.withSentImages(try whole(), threadKey: key(0))
        XCTAssertNotEqual(left, try whole())
        store.activeTranscript = left
        open(1, in: store)
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript, left, "as it was left")

        open(1, in: store)
        try write(#"{"type":"user","message":{"content":"And now?"}}"#, #"{"type":"assistant","message":{"content":[{"type":"text","text":"All of it builds."}]}}"#)
        let ahead = try end()
        XCTAssertLessThan(ahead.turns.count, left.turns.count, "the log's end alone")
        store.readAheadTranscripts[key(0)] = (ahead, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript?.turns, store.withSentImages(try whole(), threadKey: key(0)).turns, "the turns it showed, and the new ones")
        XCTAssertEqual(store.activeTranscript?.turns.last?.text, "All of it builds.")
    }

    /// A terminal draws without its agent saying anything (a clock, a resize). The log's end read
    /// ahead then holds nothing new, and inside a long turn it holds nothing else: the tab shows
    /// the conversation as it was left, whole, and with it the place it was left at.
    func testATabWhoseTerminalOnlyDrewIsShownAsItWasLeft() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-drew-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.jsonl")
        // One turn of work about twice as long as what is read ahead.
        try DeckClaudeLogFixture.write(to: url, bytes: 200_000)
        try DeckClaudeLogFixture.append(to: url, tools: 80, toolOutputBytes: 6_000)
        func whole() throws -> DeckStructuredTranscript {
            DeckTabSwitchRevealTests.transcript(try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)), path: url)
        }
        func end() throws -> DeckStructuredTranscript {
            DeckTabSwitchRevealTests.transcript(try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
        }
        let store = try store(tabs: 2)
        open(0, in: store)
        let left = try whole()
        store.activeTranscript = left
        open(1, in: store)
        let ahead = try end()
        XCTAssertEqual(ahead.turns.count, 1)
        XCTAssertNotEqual(ahead.turns[0].id, left.turns.last?.id, "the end of that turn, under a name of its own")
        store.readAheadTranscripts[key(0)] = (ahead, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript, left)
        // What was at its end from the screen stays too: a read ahead has no screen.
        var failed = left
        failed.turns.append(DeckTranscriptTurn(id: "screen-error:x", kind: .system, text: "Out of quota."))
        store.activeTranscript = failed
        open(1, in: store)
        store.readAheadTranscripts[key(0)] = (ahead, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript, failed)
        store.activeTranscript = left

        // The agent goes on in the same turn: its new end, the rest when the log is read.
        open(1, in: store)
        try DeckClaudeLogFixture.append(to: url, tools: 1, toolOutputBytes: 500)
        let further = try end()
        store.readAheadTranscripts[key(0)] = (further, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript?.turns.last?.steps.last, try whole().turns.last?.steps.last)
        XCTAssertNotEqual(store.activeTranscript?.turns.last?.steps.last, left.turns.last?.steps.last)

        // Not in place of earlier turns the reader asked for.
        var loaded = left
        loaded.earlier_loaded = true
        store.activeTranscript = loaded
        open(1, in: store)
        store.readAheadTranscripts[key(0)] = (further, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript, loaded)
        // Another conversation in the tab is shown all the same.
        var other = further
        other.source_path = "/other.jsonl"
        open(1, in: store)
        store.readAheadTranscripts[key(0)] = (other, Date())
        open(0, in: store)
        XCTAssertEqual(store.activeTranscript, other)
    }

    /// Only a tab whose terminal has written since it was left is read ahead again.
    func testATabLeftAtRestIsNotReadAhead() async throws {
        let store = try store(tabs: 3)
        let local = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        for n in 0..<3 {
            open(n, in: store)
            store.activeTranscript = conversation(n, text: "Answer \(n)")
        }
        // The third is on screen, the others are left.
        XCTAssertEqual(store.leftTranscripts.map(\.key), [key(0), key(1)])
        store.readAheadSidebarConversations()
        XCTAssertNil(store.readAheadTask, "nothing new in either")
        store.hosts[local].sessions[0].windows[1].blocks[0].output_seq = 2
        store.readAheadSidebarConversations()
        XCTAssertNotNil(store.readAheadTask, "the second one's agent went on")
        await store.readAheadTask?.value
        XCTAssertEqual(Array(store.readAheadMisses.keys), [key(1)], "and it alone was read (its log is not there)")
    }

    /// A tab never opened shows what was read ahead for it the moment it is selected.
    func testATabReadAheadShowsItsConversationAtOnce() throws {
        let store = DeckStore(autoStart: false)
        let localIdx = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        let windows = ["ra-w0", "ra-w1"].map { wid in
            let block = DeckBlockSnapshot(
                block_id: "ra-b-\(wid)", window_id: wid, session_id: "ra-s", title: wid, label: nil,
                program_name: "claude", cwd: "/tmp", cols: 120, rows: 36, pid: 5000, foreground_group: 5000,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckWindowSnapshot(window_id: wid, session_id: "ra-s", label: wid, focused_block_id: block.block_id, blocks: [block])
        }
        let session = DeckSessionSnapshot(session_id: "ra-s", label: "ra", cwd: "/tmp", active_window_id: "ra-w0", revision: 1, windows: windows)
        store.hosts[localIdx].sessions = [session]
        store.hosts[localIdx].allSessions = [session]
        let host = DeckHostConfig.localMac.id
        let url = try DeckTabSwitchRevealTests.fixtureLog(megabytes: 3)
        let ahead = DeckTabSwitchRevealTests.transcript(
            try XCTUnwrap(DeckLocalTrackAReader.readingQuickly { DeckLocalTrackAReader.parseClaudeLog(at: url) }), path: url)
        store.readAheadTranscripts[DeckStore.threadKey(hostID: host, sessionID: "ra-s", windowID: "ra-w1")] = (ahead, Date())

        store.selectThread(hostID: host, sessionID: "ra-s", windowID: "ra-w0")
        XCTAssertNil(store.activeTranscript, "nothing read for this one")
        store.selectThread(hostID: host, sessionID: "ra-s", windowID: "ra-w1")
        XCTAssertEqual(store.activeTranscript, ahead, "read ahead, shown at once")
    }
}
