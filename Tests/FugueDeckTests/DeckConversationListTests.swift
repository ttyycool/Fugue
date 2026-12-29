import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The conversation's rows are placed by Deck (`DeckConversationListView`), not by a SwiftUI lazy
/// stack: a placement is one pass that measures the rows the viewport reaches and ends there.
@MainActor
final class DeckConversationListTests: XCTestCase {
    private func makeList(_ transcript: DeckStructuredTranscript, id: String) throws -> (store: DeckStore, window: NSWindow, list: DeckConversationListView) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: id)] = transcript
        store.selectAppServerThread(provider: .codex, threadID: id)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 900, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        pump(1.0)
        var found: DeckConversationListView?
        func walk(_ view: NSView) {
            if let list = view as? DeckConversationListView { found = list; return }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        return (store, window, try XCTUnwrap(found, "the conversation is a DeckConversationListView"))
    }

    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A long conversation of very uneven rows is shown at its end, exactly, with only the rows
    /// near the viewport built and measured; no SwiftUI lazy stack anywhere in it.
    func testALongConversationIsPlacedAtItsEndBuildingOnlyTheRowsNearIt() throws {
        let transcript = DeckTabSwitchRevealTests.variedTranscript(turns: 400)
        let (_, _, list) = try makeList(transcript, id: "list-long")
        XCTAssertGreaterThan(list.rowCount, 400)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "at the end of the conversation")
        XCTAssertLessThan(list.builtRowIDs.count, 40, "only the rows near the viewport are built")
        XCTAssertTrue(list.builtRowIDs.contains("v-399"), "the last turn is built")
        func hasLazyStack(_ view: NSView) -> Bool {
            if String(describing: type(of: view)).contains("Lazy") { return true }
            return view.subviews.contains(where: hasLazyStack)
        }
        XCTAssertFalse(hasLazyStack(list), "no lazy stack hosts the rows")
    }

    /// Scrolling up into rows not measured yet: each is measured as it comes into view and the
    /// rows already on screen stay where they are (the row being read does not jump).
    func testScrollingUpIntoUnmeasuredRowsKeepsTheRowsOnScreenStill() throws {
        let transcript = DeckTabSwitchRevealTests.variedTranscript(turns: 200)
        let (_, _, list) = try makeList(transcript, id: "list-scroll")
        let clip = list.contentView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
        var steps = 0
        while clip.bounds.minY > 300, steps < 40 {
            steps += 1
            let before = try XCTUnwrap(list.anchorAtViewportTop())
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 300))
            list.reflectScrolledClipView(clip)
            list.document.layoutSubtreeIfNeeded()
            // The row that was at the top is 300 pt lower on screen, whatever was measured above it.
            let onScreen = try XCTUnwrap(list.topOfRow(before.id)) - clip.bounds.minY
            XCTAssertEqual(onScreen, -before.offset + 300, accuracy: 0.5, "the rows on screen keep their place (step \(steps))")
        }
        XCTAssertGreaterThan(steps, 5, "scrolled a long way up")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list)
    }

    /// Rows go away while the reader is further up (a conversation compacted, another one shown
    /// in the same tab): what the bridge reads before the next pass (the reader's row, for the
    /// saved position) is the layout on screen. It read the new rows at the old row positions
    /// and trapped on an index out of range (found by the live harness, 2026-12-12).
    func testRowsGoingAwayWhileReadingFurtherUpKeepTheSavedPositionReadable() throws {
        let transcript = DeckTabSwitchRevealTests.variedTranscript(turns: 120)
        let (store, _, list) = try makeList(transcript, id: "list-shrink")
        let clip = list.contentView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY * 0.8))
        list.reflectScrolledClipView(clip)
        pump(0.1)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list)
        pump(0.3)
        var short = transcript
        short.turns = Array(transcript.turns.prefix(6))
        store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "list-shrink")] = short
        store.activeTranscript = short
        pump(0.5)
        XCTAssertLessThan(list.rowCount, 20)
        XCTAssertNotNil(list.anchorAtViewportTop(), "a row at the viewport top")
    }

    // MARK: Wheel over tables and code blocks

    /// A conversation whose last turn has a wide table and a wide code block, on screen at the
    /// end of a conversation long enough to scroll.
    private static func wideContentTranscript() -> DeckStructuredTranscript {
        var transcript = DeckTabSwitchRevealTests.variedTranscript(turns: 30)
        let columns = (0..<14).map { "column \($0) heading" }
        let header = "| " + columns.joined(separator: " | ") + " |"
        let rule = "|" + columns.map { _ in "---" }.joined(separator: "|") + "|"
        let rows = (0..<6).map { r in "| " + columns.indices.map { "cell \(r).\($0) with some text" }.joined(separator: " | ") + " |" }
        let code = "```swift\n" + (0..<6).map { "let wide\($0) = [" + (0..<40).map { "value\($0)" }.joined(separator: ", ") + "]" }.joined(separator: "\n") + "\n```"
        let body = "A wide table:\n\n" + ([header, rule] + rows).joined(separator: "\n") + "\n\nA wide code block:\n\n" + code + "\n\nThe end."
        transcript.turns.append(DeckTranscriptTurn(id: "wide", kind: .assistant, text: body))
        return transcript
    }

    /// The scroll views nested in the list's rows that are wider than their viewport.
    private func wideInnerScrollViews(in list: DeckConversationListView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if view !== list, let sv = view as? NSScrollView, let doc = sv.documentView,
               doc.frame.width > sv.contentView.bounds.width + 20 {
                found.append(sv)
            }
            view.subviews.forEach(walk)
        }
        walk(list.document)
        return found
    }

    /// A scroll wheel event at `point` (in `view`), as the window server makes them: a CGEvent of
    /// the window with the scroll fields (and gesture phases) made into an NSEvent.
    private func makeScroll(at point: NSPoint, in view: NSView, dx: Int32, dy: Int32,
                            phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase? = nil,
                            after delay: TimeInterval = 0) throws -> NSEvent {
        let window = try XCTUnwrap(view.window)
        let inWindow = view.convert(point, to: nil)
        // A mouse wheel clicks lines; a trackpad moves points, in phases.
        let gesture = phase != nil || momentum != nil
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: gesture ? .pixel : .line, wheelCount: 2,
                                          wheel1: dy, wheel2: dx, wheel3: 0))
        // The window and the point in it come with a mouse event AppKit makes for them; it
        // becomes the wheel event (type and scroll fields).
        let cg = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: inWindow, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 0, pressure: 0)?.cgEvent?.copy())
        cg.type = .scrollWheel
        cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(delay * 1e9)
        let scrollFields: [CGEventField] = [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                            .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
                                            .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                            .scrollWheelEventIsContinuous]
        for field in scrollFields { cg.setIntegerValueField(field, value: wheel.getIntegerValueField(field)) }
        if gesture {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum?.rawValue ?? 0))
        }
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertTrue(event.window === window, "the event is the window's")
        XCTAssertEqual(event.locationInWindow.x, inWindow.x, accuracy: 0.5)
        XCTAssertEqual(event.locationInWindow.y, inWindow.y, accuracy: 0.5)
        return event
    }

    /// A mouse wheel event, queued and dispatched as `NSApplication.run` does (local monitors
    /// see it, then the window delivers it).
    private func sendScroll(at point: NSPoint, in view: NSView, dx: Int32, dy: Int32) throws {
        NSApp.postEvent(try makeScroll(at: point, in: view, dx: dx, dy: dy), atStart: false)
        dispatchQueuedEvents(for: 0.05)
    }

    /// Dispatches events until `done` (at most 2 s), then a little longer for what follows from
    /// it (an animation ending) to show.
    private func settle(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !done(), Date() < end { dispatchQueuedEvents(for: 0.02) }
        dispatchQueuedEvents(for: 0.3)
    }

    private func dispatchQueuedEvents(for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }

    /// A trackpad gesture as the window server delivers it: its events come into the queue one
    /// every 8 ms, from another thread, while the main thread dispatches them as
    /// `NSApplication.run` does. A scroll view tracking the gesture takes them from the queue
    /// itself, waiting for each, so they must keep coming while it does.
    private func postGesture(at point: NSPoint, in view: NSView,
                             _ steps: [(dx: Int32, dy: Int32, phase: CGScrollPhase?, momentum: CGMomentumScrollPhase?)]) throws {
        let interval = 0.008
        let events = try steps.enumerated().map { i, step in
            try makeScroll(at: point, in: view, dx: step.dx, dy: step.dy, phase: step.phase, momentum: step.momentum,
                           after: Double(i) * interval)
        }
        final class Box: @unchecked Sendable { let events: [NSEvent]; init(_ events: [NSEvent]) { self.events = events } }
        let box = Box(events)
        DispatchQueue.global(qos: .userInteractive).async {
            for event in box.events {
                NSApp.postEvent(event, atStart: false)
                usleep(UInt32(interval * 1_000_000))
            }
        }
        dispatchQueuedEvents(for: Double(events.count) * interval + 0.5)
        pump(0.2)
    }

    /// A swipe of `count` moves of `move`, then momentum of `coast`.
    private func swipe(_ first: (Int32, Int32), _ move: (Int32, Int32), count: Int, coast: (Int32, Int32))
        -> [(dx: Int32, dy: Int32, phase: CGScrollPhase?, momentum: CGMomentumScrollPhase?)] {
        [(0, 0, .mayBegin, nil), (first.0, first.1, .began, nil)]
            + Array(repeating: (move.0, move.1, .changed, nil), count: count)
            + [(0, 0, .ended, nil),
               (coast.0, coast.1, nil, .begin), (coast.0, coast.1, nil, CGMomentumScrollPhase(rawValue: 2)), (0, 0, nil, .end)]
    }

    /// AppKit gives wheel events to a window on a display only: the test window goes on one,
    /// invisible and letting real clicks through.
    private func putOnScreen(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let screen = NSScreen.screens.first?.frame ?? .zero
        window.setFrameOrigin(NSPoint(x: screen.minX + 40, y: screen.minY + 40))
        pump(0.2)
    }

    private func scrollTarget(_ inner: NSScrollView) -> NSPoint {
        let visible = inner.visibleRect
        return NSPoint(x: visible.midX, y: visible.midY)
    }

    /// The wheel over a wide table or code block, mostly up or down, scrolls the conversation
    /// (it did nothing: the row's horizontal scroll view took every wheel event); sideways it
    /// scrolls the table, and the conversation stays.
    func testAMouseWheelOverAWideTableOrCodeBlockScrollsTheConversationUpAndDownAndTheBlockSideways() throws {
        let (_, window, list) = try makeList(Self.wideContentTranscript(), id: "list-wheel")
        putOnScreen(window)
        let inners = wideInnerScrollViews(in: list)
        XCTAssertGreaterThanOrEqual(inners.count, 2, "the table and the code block scroll sideways")
        // The scroll bridge (follow logic) hears of every wheel event through the list.
        let bridgeNote = try XCTUnwrap(list.onScrollWheel, "the bridge listens")
        var noted = 0
        list.onScrollWheel = { event in noted += 1; bridgeNote(event) }
        for inner in inners {
            XCTAssertFalse(inner.visibleRect.isEmpty, "on screen")
            let point = scrollTarget(inner)
            let listBefore = list.offsetFromTop
            let innerBefore = inner.contentView.bounds.minX
            let notedBefore = noted
            try sendScroll(at: point, in: inner, dx: 1, dy: 4)
            // AppKit animates a wheel click over a few frames.
            settle { noted > notedBefore && list.offsetFromTop < listBefore - 10 }
            XCTAssertEqual(noted, notedBefore + 1, "the follow logic heard of the wheel")
            XCTAssertLessThan(list.offsetFromTop, listBefore - 10, "a vertical wheel over it scrolls the conversation")
            XCTAssertEqual(inner.contentView.bounds.minX, innerBefore, accuracy: 0.5, "and not the block")

            let listMid = list.offsetFromTop
            try sendScroll(at: point, in: inner, dx: -4, dy: 1)
            settle { inner.contentView.bounds.minX > innerBefore + 10 }
            XCTAssertGreaterThan(inner.contentView.bounds.minX, innerBefore + 10, "a sideways wheel scrolls the block")
            XCTAssertEqual(list.offsetFromTop, listMid, accuracy: 0.5, "and not the conversation")
            list.place(.bottom)
            pump(0.1)
        }
    }

    /// A trackpad gesture is routed once, when it begins, and keeps its way through its momentum:
    /// a mostly vertical swipe that begins over a table scrolls the conversation; a sideways one
    /// scrolls the table only. The conversation's live-scroll notifications come.
    ///
    /// In a test process AppKit's concurrent scrolling takes a whole synthesized gesture only while
    /// no scroll animation of the list ran before (two gestures over plain text in a row: the
    /// second moves nothing, with or without this routing). The conversation moving at all, and
    /// the table not moving through the gesture's sideways parts, is what holds in any order.
    /// Named to run first in this class.
    func testAGestureOverAWideTableIsRoutedWhenItBeginsAndKeepsItsWay() throws {
        let (_, window, list) = try makeList(Self.wideContentTranscript(), id: "list-gesture")
        putOnScreen(window)
        let inner = try XCTUnwrap(wideInnerScrollViews(in: list).first)
        let point = scrollTarget(inner)
        var liveStarts = 0
        let token = NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: list, queue: nil) { _ in liveStarts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        // Mostly vertical, with sideways parts bigger than the first event's: the conversation's.
        let listBefore = list.offsetFromTop
        let innerBefore = inner.contentView.bounds.minX
        try postGesture(at: point, in: inner, swipe((1, 12), (9, 20), count: 10, coast: (6, 10)))
        XCTAssertLessThan(list.offsetFromTop, listBefore - 5, "the swipe scrolled the conversation")
        XCTAssertEqual(inner.contentView.bounds.minX, innerBefore, accuracy: 0.5, "the table did not move")
        XCTAssertGreaterThan(liveStarts, 0, "the conversation saw a live scroll (follow logic)")

        // Mostly sideways, with vertical parts bigger than the first event's: the table's.
        pump(0.5)
        let listMid = list.offsetFromTop
        try postGesture(at: point, in: inner, swipe((-14, 2), (-12, 9), count: 5, coast: (-8, 6)))
        XCTAssertGreaterThan(inner.contentView.bounds.minX, innerBefore + 10, "the swipe scrolled the table")
        XCTAssertEqual(list.offsetFromTop, listMid, accuracy: 0.5, "the conversation did not move")
    }

    /// The routing decision: once per gesture, at its begin (its touch-down over a nested scroll
    /// view held back until then); per event for a mouse wheel; nothing changes over plain text.
    func testNestedScrollRoutingDecidesOncePerGestureAndPerEventForAMouseWheel() {
        typealias R = DeckNestedScrollRouting
        let table = R.Inner(scrollsHorizontally: true, scrollsVertically: false)
        let narrow = R.Inner(scrollsHorizontally: false, scrollsVertically: false)
        XCTAssertEqual(R.route(dx: 1, dy: 30, over: table), .list)
        XCTAssertEqual(R.route(dx: -30, dy: 1, over: table), .asDelivered)
        XCTAssertEqual(R.route(dx: -30, dy: 1, over: narrow), .list, "a block that fits takes nothing")
        XCTAssertEqual(R.route(dx: 1, dy: 30, over: nil), .asDelivered, "plain text: as AppKit delivers it")
        XCTAssertEqual(R.route(dx: 0, dy: 30, over: R.Inner(scrollsHorizontally: false, scrollsVertically: true)), .asDelivered)

        var routing = R()
        var asked = 0
        var under: R.Inner? = table
        func step(_ phase: NSEvent.Phase, _ momentum: NSEvent.Phase = [], dx: CGFloat, dy: CGFloat) -> R.Decision {
            routing.route(phase: phase, momentumPhase: momentum, dx: dx, dy: dy) { asked += 1; return under }
        }
        // Vertical swipe: the begin decides, the rest follows, sideways parts included.
        XCTAssertEqual(step(.mayBegin, dx: 0, dy: 0), .held)
        XCTAssertEqual(step(.began, dx: 1, dy: 10), .list)
        XCTAssertEqual(step(.changed, dx: 40, dy: 2), .list)
        XCTAssertEqual(step(.ended, dx: 0, dy: 0), .list)
        XCTAssertEqual(step([], .began, dx: 30, dy: 1), .list)
        XCTAssertEqual(step([], .ended, dx: 0, dy: 0), .list)
        XCTAssertEqual(asked, 2, "asked at touch-down and begin only")
        // Sideways swipe: as delivered (the table), vertical parts included.
        XCTAssertEqual(step(.mayBegin, dx: 0, dy: 0), .held)
        XCTAssertEqual(step(.began, dx: -10, dy: 1), .asDelivered)
        XCTAssertEqual(step(.changed, dx: 1, dy: 40), .asDelivered)
        XCTAssertEqual(step([], .changed, dx: 1, dy: 40), .asDelivered)
        // Touch-down and lift without moving: both held back.
        XCTAssertEqual(step(.mayBegin, dx: 0, dy: 0), .held)
        XCTAssertEqual(step(.cancelled, dx: 0, dy: 0), .held)
        XCTAssertEqual(step([], .changed, dx: 0, dy: 5), .asDelivered, "nothing held after it")
        // Over plain text nothing is held or moved.
        under = nil
        XCTAssertEqual(step(.mayBegin, dx: 0, dy: 0), .asDelivered)
        XCTAssertEqual(step(.began, dx: 0, dy: 10), .asDelivered)
        // Mouse wheel: each event its own way.
        under = table
        XCTAssertEqual(step([], dx: 0, dy: 12), .list)
        XCTAssertEqual(step([], dx: -12, dy: 0), .asDelivered)
    }


}
