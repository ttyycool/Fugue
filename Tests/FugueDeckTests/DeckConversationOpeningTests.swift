import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// What opening a conversation builds and measures (`DeckConversationListView`), row by row.
@MainActor
final class DeckConversationOpeningTests: XCTestCase {
    /// A window on a display of two pixels to a point, whatever this Mac's displays are.
    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    /// A row whose height depends on the display it is laid out for, as text's does: 20 pt more
    /// at two pixels to a point, 10 pt more at one (a view outside a window).
    private struct ScaledRow: View {
        @Environment(\.displayScale) private var scale
        let height: CGFloat
        var body: some View { Color.clear.frame(height: height + 10 * scale) }
    }

    private func row(_ i: Int, height: CGFloat) -> DeckConversationListView.Item {
        DeckConversationListView.Item(
            // The height it has on screen: no row is measured on a wrong idea of where it is.
            id: "r\(i)", estimate: { _ in height + 20 },
            sameContent: { ($0.payload as? CGFloat) == height }, sameView: { ($0.payload as? CGFloat) == height }, payload: height
        ) { AnyView(ScaledRow(height: height)) }
    }

    private func makeList(_ items: [DeckConversationListView.Item], at placement: DeckConversationListView.Placement = .bottom) -> DeckConversationListView {
        NSApplication.shared.setActivationPolicy(.accessory)
        let list = DeckConversationListView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let window = RetinaWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 600, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        list.rowWidth = 500
        list.setItems(items)
        list.place(placement)
        window.contentView = list
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        return list
    }

    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The reader scrolls to `y`.
    private func scroll(_ list: DeckConversationListView, to y: CGFloat) {
        list.stopFollowing()
        list.contentView.scroll(to: NSPoint(x: 0, y: y))
        list.reflectScrolledClipView(list.contentView)
        list.document.layoutSubtreeIfNeeded()
    }

    // MARK: Each row measured once

    /// A row is measured once, at the height it has on screen: when a conversation opens, when
    /// the reader scrolls to rows not built yet, and when a row that changed while it was away
    /// from the viewport comes back. Rows were measured before they were in the document, where
    /// SwiftUI lays them out at one pixel to a point, and all of a row was laid out again, then
    /// measured again, once it was in.
    func testARowIsMeasuredOnceAtItsHeightOnScreen() throws {
        let list = makeList((0..<60).map { row($0, height: 100) })
        pump(0.3)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "at the end")
        XCTAssertEqual(list.frameOfBuiltRow("r59")?.height, 120, "the height at this window's scale")
        XCTAssertGreaterThan(list.builtRowIDs.count, 3)
        XCTAssertEqual(list.rowMeasurements, list.builtRowIDs.count, "opened: each row built was measured once")

        // To rows never seen.
        var measured = list.rowMeasurements
        let opened = Set(list.builtRowIDs)
        scroll(list, to: 2_000)
        pump(0.1)
        let seen = Set(list.builtRowIDs)
        XCTAssertTrue(seen.isDisjoint(with: opened), "far from the end")
        XCTAssertEqual(list.rowMeasurements - measured, seen.count, "scrolled to: each row built was measured once")

        // The last three rows change while they are away; then the reader comes back.
        measured = list.rowMeasurements
        list.setItems((0..<60).map { row($0, height: $0 < 57 ? 100 : 130) })
        pump(0.1)
        XCTAssertEqual(list.rowMeasurements, measured, "nothing on screen changed")
        list.place(.bottom)
        pump(0.1)
        XCTAssertEqual(list.frameOfBuiltRow("r59")?.height, 150)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5)
        XCTAssertEqual(list.rowMeasurements - measured, 3, "back: the rows that changed were measured once")
    }

    // MARK: The rows on screen first

    /// Rows of very uneven heights, none of them near its estimate.
    private static func height(_ i: Int) -> CGFloat { [44, 310, 26, 128, 690, 60, 205, 33][i % 8] }

    private func uneven(_ range: Range<Int>) -> [DeckConversationListView.Item] {
        range.map { i in
            DeckConversationListView.Item(
                id: "u\(i)", estimate: { _ in i % 3 == 0 ? 400.4 : 21.7 },
                sameContent: { ($0.payload as? Int) == i }, sameView: { ($0.payload as? Int) == i }, payload: i
            ) {
                AnyView(Text("row \(i)").font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .topLeading)
                    .frame(height: Self.height(i), alignment: .topLeading).background(Color.blue.opacity(0.2 + 0.1 * Double(i % 7))))
            }
        }
    }

    /// The built rows, top to bottom, with their frames in the document.
    private func built(_ list: DeckConversationListView) -> [(id: String, frame: NSRect)] {
        list.builtRowIDs.compactMap { id in list.frameOfBuiltRow(id).map { (id, $0) } }.sorted { $0.1.minY < $1.1.minY }
    }

    /// Rows are built one under the other, at their own heights, from above `minY` to below `maxY`.
    private func assertCovered(_ list: DeckConversationListView, from minY: CGFloat, to maxY: CGFloat, _ what: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        let rows = built(list)
        guard let first = rows.first, let last = rows.last else { return XCTFail("no rows: \(what)", file: file, line: line) }
        // A gap between two rows, or the inset above the first one, may be where it starts.
        XCTAssertLessThanOrEqual(first.frame.minY, max(minY + 20, list.topInset), "\(what): rows from the top", file: file, line: line)
        XCTAssertGreaterThanOrEqual(last.frame.maxY, min(maxY, list.contentHeight) - 20, "\(what): rows to the bottom", file: file, line: line)
        for (a, b) in zip(rows, rows.dropFirst()) {
            XCTAssertEqual(b.frame.minY - a.frame.maxY, 20, accuracy: 0.01, "\(what): nothing missing between \(a.id) and \(b.id)", file: file, line: line)
        }
        for row in rows {
            let i = Int(row.id.dropFirst())!
            XCTAssertEqual(row.frame.height, Self.height(i), accuracy: 0.01, "\(what): \(row.id) at its height", file: file, line: line)
        }
    }

    private func picture(_ list: DeckConversationListView) throws -> Data {
        let rep = try XCTUnwrap(list.bitmapImageRepForCachingDisplay(in: list.bounds))
        list.cacheDisplay(in: list.bounds, to: rep)
        return try XCTUnwrap(rep.tiffRepresentation)
    }

    /// Where a row is on screen.
    private func onScreen(_ list: DeckConversationListView, _ id: String) throws -> CGFloat {
        try XCTUnwrap(list.frameOfBuiltRow(id)).minY - list.contentView.bounds.minY
    }

    /// The rows on screen when a conversation opens are all it builds for its first frame, each
    /// measured once and none for nothing; the rows around them come a few frames later, by
    /// themselves, and nothing on screen moves or changes when they do.
    func testAConversationOpensWithTheRowsOnScreenAndTheOnesAroundThemComeAfterwards() throws {
        // The third one's rows do not fill the viewport: the conversation is at its end.
        for (what, placement, atEnd) in [("at the end", .bottom, true), ("at a row", .row(id: "u98", offset: 5), false),
                                         ("at a row near the end", .row(id: "u197", offset: 5), true)]
            as [(String, DeckConversationListView.Placement, Bool)] {
            let list = makeList(uneven(0..<200), at: placement)
            list.hasVerticalScroller = false
            list.layoutSubtreeIfNeeded()
            let view = list.contentView.bounds
            XCTAssertTrue(list.marginWaits, what)
            XCTAssertEqual(Set(list.builtRowIDs), Set(built(list).filter { $0.frame.maxY > view.minY && $0.frame.minY < view.maxY }.map(\.id)),
                           "\(what): only the rows on screen are built")
            assertCovered(list, from: view.minY, to: view.maxY, what)
            XCTAssertEqual(list.rowMeasurements, list.builtRowIDs.count, "\(what): and only they were measured")
            func assertPlaced(_ when: String) throws {
                XCTAssertEqual(atEnd ? list.distanceFromBottom : try onScreen(list, "u98"), atEnd ? 0 : -5, accuracy: 0.01, "\(what): exactly there, \(when)")
            }
            try assertPlaced("opened")
            let rows = try built(list).map { try onScreen(list, $0.id) }, ids = built(list).map(\.id)
            let before = try picture(list)

            pump(DeckConversationListView.marginDelay + 0.15)
            XCTAssertFalse(list.marginWaits, what)
            let margin = DeckConversationListView.margin
            assertCovered(list, from: max(0, view.minY - margin), to: list.contentView.bounds.maxY + margin, "\(what), with the rows around")
            XCTAssertEqual(try ids.map { try onScreen(list, $0) }, rows, "\(what): nothing on screen moved")
            XCTAssertEqual(try picture(list), before, "\(what): nor changed")
            try assertPlaced("with the rows around")
        }
    }

    /// A reader who scrolls before the rows around the viewport are built finds rows everywhere:
    /// the pass of that scroll builds them.
    func testScrollingRightAfterOpeningShowsNoBlankStrip() throws {
        let list = makeList(uneven(0..<200), at: .bottom)
        list.layoutSubtreeIfNeeded()
        XCTAssertTrue(list.marginWaits)
        for step in 1...12 {
            let before = try XCTUnwrap(list.anchorAtViewportTop())
            let distance = CGFloat(step * 60)
            scroll(list, to: list.contentView.bounds.minY - distance)
            let view = list.contentView.bounds
            assertCovered(list, from: view.minY, to: view.maxY, "step \(step)")
            XCTAssertEqual(try XCTUnwrap(list.topOfRow(before.id)) - view.minY, distance - before.offset, accuracy: 0.01, "step \(step): the rows on screen moved by the scroll alone")
            XCTAssertFalse(list.marginWaits, "the first scroll ends the wait")
        }
    }

    private func thread(_ id: String, turns: Int) -> DeckStructuredTranscript {
        let turns = (0..<turns).flatMap { i -> [DeckTranscriptTurn] in
            let answer = (0..<(1 + i % 5)).map { "- Point \($0) of answer \(i): " + String(repeating: "what was found there, ", count: 2 + i % 7) }
            return [DeckTranscriptTurn(id: "\(id)-u\(i)", kind: .user, text: "Question \(i)"),
                    DeckTranscriptTurn(id: "\(id)-a\(i)", kind: .assistant, text: "## Answer \(i)\n\n" + answer.joined(separator: "\n"))]
        }
        return DeckStructuredTranscript(agent_name: "Codex", activity: .idle, source: "app_server_codex", source_path: nil,
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    /// A tab left further up opens there, and the rows around the screen, built a moment later,
    /// are not the reader moving: the place saved is still the one they chose, and messages that
    /// came while they were away, read right after, still bring the latest.
    func testTheRowsBuiltAfterwardsAreNotTheReaderMoving() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "open-a")
        store.appServerTranscripts[key] = thread("a", turns: 40)
        store.appServerTranscripts[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "open-b")] = thread("b", turns: 12)
        store.selectAppServerThread(provider: .codex, threadID: "open-a")
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light).frame(width: 900, height: 600))
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        func list() throws -> DeckConversationListView {
            var found: DeckConversationListView?
            func walk(_ view: NSView) {
                if let list = view as? DeckConversationListView, list.window != nil { found = list }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return try XCTUnwrap(found)
        }
        pump(0.6)
        let read = try list()
        read.contentView.scroll(to: NSPoint(x: 0, y: (read.scrollableHeight * 0.55).rounded() + 0.5))
        read.reflectScrolledClipView(read.contentView)
        pump(0.5)
        let left = try XCTUnwrap(store.scrollBookmark(for: key))
        XCTAssertFalse(left.isPinnedToBottom)
        let row = try XCTUnwrap(left.anchorTurnID)

        store.selectAppServerThread(provider: .codex, threadID: "open-b")
        pump(0.4)
        store.selectAppServerThread(provider: .codex, threadID: "open-a")
        hosting.layoutSubtreeIfNeeded()
        let list = try list()
        XCTAssertTrue(list.marginWaits)
        func offset() throws -> CGFloat { list.contentView.bounds.minY - (try XCTUnwrap(list.topOfRow(row))) }
        XCTAssertEqual(try offset(), left.anchorOffset, accuracy: 0.01, "where it was left")
        let opened = list.offsetFromTop
        pump(DeckConversationListView.marginDelay + 0.45)
        XCTAssertFalse(list.marginWaits)
        XCTAssertNotEqual(list.offsetFromTop, opened, "the rows above are not of the heights guessed for them")
        XCTAssertEqual(try offset(), left.anchorOffset, accuracy: 0.01, "still there")
        let saved = try XCTUnwrap(store.scrollBookmark(for: key))
        XCTAssertEqual(saved.anchorTurnID, left.anchorTurnID)
        XCTAssertEqual(saved.anchorOffset, left.anchorOffset, "the place saved is the one the reader chose")

        // The refresh of the tab brings what the agent wrote in the meantime.
        var fresh = try XCTUnwrap(store.activeTranscript)
        fresh.turns.append(DeckTranscriptTurn(id: "a-new", kind: .assistant, text: "Done.\n\nAll of it builds."))
        store.appServerTranscripts[key] = fresh
        store.activeTranscript = fresh
        pump(0.4)
        XCTAssertLessThanOrEqual(list.distanceFromBottom, 2, "to the latest")
        XCTAssertNotNil(list.frameOfBuiltRow("a-new"))
    }

    /// The same when the transcript takes the place of the loading line in a list already on
    /// screen, as in a tab whose conversation was not read ahead.
    func testATranscriptAfterTheLoadingLineOpensWithTheRowsOnScreen() throws {
        func end(_ height: CGFloat) -> DeckConversationListView.Item {
            // As the conversation's last item: made anew each time.
            DeckConversationListView.Item(id: "end", estimate: { _ in height }) { AnyView(Color.clear.frame(height: height)) }
        }
        let loading = DeckConversationListView.Item(id: "loading") { AnyView(Color.clear.frame(height: 80)) }
        let list = makeList([loading, end(24)])
        pump(0.2)
        XCTAssertFalse(list.marginWaits)
        XCTAssertEqual(Set(list.builtRowIDs), ["loading", "end"])

        list.setItems(uneven(0..<200) + [end(24)])
        list.layoutSubtreeIfNeeded()
        let view = list.contentView.bounds
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.01)
        XCTAssertTrue(list.marginWaits)
        XCTAssertTrue(built(list).allSatisfy { $0.frame.maxY > view.minY }, "only the rows on screen are built: \(built(list))")
        pump(DeckConversationListView.marginDelay + 0.15)
        XCTAssertLessThan(try XCTUnwrap(built(list).first).frame.minY, view.minY - 300, "and the ones above them afterwards")

        // A reply that grows changes a row or two: nothing opens.
        list.setItems(uneven(0..<201) + [end(24)])
        list.layoutSubtreeIfNeeded()
        XCTAssertFalse(list.marginWaits)
        XCTAssertLessThan(try XCTUnwrap(built(list).first).frame.minY, view.minY - 300, "the rows around stay built")
    }
}
