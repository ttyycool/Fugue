import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck
@testable import FugueStatusGlyphs

/// A conversation whose agent waits for an answer looked like a finished one in the sidebar: the
/// same blue dot. As Build 2275 does, its row now shows the agent's question by turns with the
/// title and hops its icon, and a failure's dot is red (2026-12-18).
@MainActor
final class DeckSidebarAttentionTests: XCTestCase {
    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func tickers(in view: NSView) -> [TabAttentionTickerView] {
        (view as? TabAttentionTickerView).map { [$0] } ?? view.subviews.flatMap { tickers(in: $0) }
    }

    func testOnlyAWaitingRowCarriesAMessage() {
        typealias Row = DeckSidebarThreadRowView
        XCTAssertEqual(Row.waitingCaption(activity: .waiting_for_user, message: "Which database should the cache use?\n1. SQLite"),
                       "Which database should the cache use?")
        XCTAssertEqual(Row.waitingCaption(activity: .waiting_for_user, message: nil), DeckActivityDetail.waitingForYou,
                       "a wait that says nothing still reads as one")
        XCTAssertEqual(Row.waitingCaption(activity: .waiting_for_user, message: "  \n"), DeckActivityDetail.waitingForYou)
        for activity in [DeckActivityState.idle, .working, .done, .error] {
            XCTAssertNil(Row.waitingCaption(activity: activity, message: "Build failed"), "\(activity)")
        }
    }

    func testTheIconHopsWhileTheAgentWaitsAndWhileAFailureIsUnseen() {
        func hops(_ activity: DeckActivityState, unread: Bool = false, selected: Bool = false, inFront: Bool = true) -> Bool {
            DeckSidebarThreadRowView.hops(activity: activity, isUnread: unread, isSelected: selected, windowInFront: inFront)
        }
        XCTAssertTrue(hops(.waiting_for_user), "a wait the user saw still waits")
        XCTAssertFalse(hops(.waiting_for_user, selected: true), "the conversation on screen")
        XCTAssertTrue(hops(.waiting_for_user, selected: true, inFront: false), "the reference app keeps on for the selected tab of a window in the back")
        XCTAssertTrue(hops(.error, unread: true))
        XCTAssertFalse(hops(.error), "a failure the user saw")
        XCTAssertFalse(hops(.error, unread: true, selected: true, inFront: false), "the selected row has no dot")
        XCTAssertFalse(hops(.done, unread: true), "done does not hop")
        XCTAssertFalse(hops(.working))
    }

    /// The row itself: a waiting one shows its message (scrolling when it is longer than the
    /// row), any other only its title.
    func testAWaitingRowShowsItsMessageInTheCaption() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        func hosted(_ activity: DeckActivityState, message: String?, selected: Bool = false) -> (NSWindow, NSHostingView<AnyView>) {
            let row = DeckSidebarThreadRowView(
                rowKey: "row", title: "Claude Code", agentName: "Claude Code", dirSuffix: "~/repos/Fugue", activity: activity,
                waitingMessage: DeckSidebarThreadRowView.waitingCaption(activity: activity, message: message),
                isSelected: selected, isUnread: !selected, isPinned: false, isRenaming: false,
                renameDraft: .constant(""), palette: .light,
                onSelect: {}, onClose: {}, onCommitRename: {}, onCancelRename: {}
            )
            let hosting = NSHostingView(rootView: AnyView(row.frame(width: 240)))
            let size = NSSize(width: 240, height: 40)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            window.orderFrontRegardless()
            pump(0.4)
            hosting.layoutSubtreeIfNeeded()
            return (window, hosting)
        }

        let (waitingWindow, waiting) = hosted(.waiting_for_user, message: "Which database should the cache use for the new index?")
        defer { waitingWindow.orderOut(nil); waitingWindow.contentView = nil }
        let ticker = try XCTUnwrap(tickers(in: waiting).first, "the question is in the caption")
        XCTAssertEqual(ticker.lines[0].string as? String, "Which database should the cache use for the new index?")
        XCTAssertNotNil(ticker.scrollDistance, "longer than the row: it scrolls")
        XCTAssertLessThan(ticker.frame.width, 240)

        let (shortWindow, short) = hosted(.waiting_for_user, message: nil)
        defer { shortWindow.orderOut(nil); shortWindow.contentView = nil }
        let fallback = try XCTUnwrap(tickers(in: short).first)
        XCTAssertEqual(fallback.lines[0].string as? String, DeckActivityDetail.waitingForYou)
        XCTAssertNil(fallback.scrollDistance, "it fits: it rests")

        for activity in [DeckActivityState.done, .error, .working] {
            let (window, hosting) = hosted(activity, message: "Build failed")
            defer { window.orderOut(nil); window.contentView = nil }
            XCTAssertTrue(tickers(in: hosting).isEmpty, "\(activity): the title alone")
        }
    }

    /// The row puts the red dot on a failure nobody has seen, and the blue one on any other report.
    func testAFailedRowHasTheRedDot() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        func dotPixels(_ activity: DeckActivityState) throws -> (red: Int, blue: Int) {
            let row = DeckSidebarThreadRowView(
                rowKey: "row", title: "zsh", agentName: "zsh", programName: "zsh", dirSuffix: "~/repos", activity: activity,
                isSelected: false, isUnread: true, isPinned: false, isRenaming: false,
                renameDraft: .constant(""), palette: .light,
                onSelect: {}, onClose: {}, onCommitRename: {}, onCancelRename: {}
            )
            let hosting = NSHostingView(rootView: row.frame(width: 240).background(Color.white))
            let size = NSSize(width: 240, height: 40)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            pump(0.4)
            hosting.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            var red = 0, blue = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    var p = [Int](repeating: 0, count: 4); bitmap.getPixel(&p, atX: x, y: y)
                    if p[0] > 170, p[1] < 110, p[0] - p[2] > 80 { red += 1 }
                    if p[2] > 170, p[0] < 120, p[2] - p[0] > 80 { blue += 1 }
                }
            }
            return (red, blue)
        }
        let failed = try dotPixels(.error)
        XCTAssertGreaterThan(failed.red, 20, "an unseen failure: the red dot")
        XCTAssertEqual(failed.blue, 0)
        for activity in [DeckActivityState.done, .waiting_for_user] {
            let other = try dotPixels(activity)
            XCTAssertGreaterThan(other.blue, 20, "\(activity): the blue dot")
            XCTAssertEqual(other.red, 0, "\(activity)")
        }
    }

    func testAFailedReportsDotIsRedAndTheOthersStayBlue() throws {
        func centre(failed: Bool, dark: Bool) throws -> NSColor {
            let renderer = ImageRenderer(content: DeckUnseenReportDot(dark: dark, failed: failed).padding(4))
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        for dark in [false, true] {
            let red = try centre(failed: true, dark: dark)
            XCTAssertGreaterThan(red.redComponent, red.blueComponent + 0.3, "a failure's dot is red (dark: \(dark))")
            XCTAssertGreaterThan(red.redComponent, red.greenComponent + 0.3)
            let blue = try centre(failed: false, dark: dark)
            XCTAssertGreaterThan(blue.blueComponent, blue.redComponent + 0.3, "any other report's stays blue (dark: \(dark))")
        }
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves waiting, failed and done rows side by side, light
    /// and dark, with the message showing: `sidebar-attention-*.png`. Skipped otherwise.
    func testRenderAttentionRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            func row(_ title: String, _ activity: DeckActivityState, message: String? = nil, unread: Bool = true) -> some View {
                DeckSidebarThreadRowView(
                    rowKey: title, title: title, agentName: "Claude Code", dirSuffix: "~/repos/Fugue", activity: activity,
                    waitingMessage: DeckSidebarThreadRowView.waitingCaption(activity: activity, message: message),
                    isSelected: false, isUnread: unread, isPinned: false, isRenaming: false,
                    renameDraft: .constant(""), palette: palette,
                    onSelect: {}, onClose: {}, onCommitRename: {}, onCancelRename: {}
                )
            }
            let root = VStack(alignment: .leading, spacing: 0) {
                row("Question", .waiting_for_user, message: "Which database should the cache use?")
                row("Permission", .waiting_for_user, message: "Allow edit to main.swift?")
                row("No message", .waiting_for_user)
                row("Failed", .error)
                row("Done", .done)
                row("Seen", .done, unread: false)
            }
            .padding(.vertical, 10)
            .frame(width: 240, alignment: .topLeading)
            .background(palette.canvasBg)
            let hosting = NSHostingView(rootView: root)
            let size = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            pump(0.6)
            hosting.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("sidebar-attention-\(dark ? "dark" : "light").png"))
        }
    }
}
