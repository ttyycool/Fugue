import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A tool card at the end of a conversation, expanded, read to its end and collapsed again: the
/// viewport is at the end, and the view must follow it again. It did not, so the button to the
/// latest message stayed over a conversation already at its end (2026-12-18).
@MainActor
final class DeckBottomButtonAfterCollapseTests: XCTestCase {
    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Twelve rows; the last one is 120 pt tall, or 700 pt when `tall`.
    private func items(tall: Bool) -> [DeckConversationListView.Item] {
        (0..<12).map { i in
            let height: CGFloat = i == 11 && tall ? 700 : 120
            return DeckConversationListView.Item(id: "r\(i)", payload: height, view: { AnyView(Color.clear.frame(height: height)) })
        }
    }

    func testCollapsingTheLastRowAtTheEndFollowsTheEndAgain() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let list = DeckConversationListView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = list
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        list.rowWidth = 500
        list.setItems(items(tall: false))

        let bridge = DeckConversationScrollBridge()
        var atEnd = true
        bridge.onNearBottomChanged = { atEnd = $0 }
        bridge.attach(to: list)
        pump(0.4)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "the conversation starts at its end")
        XCTAssertGreaterThan(list.scrollableHeight, 400, "and it scrolls")

        // The reader expands the last row: it stays where it is and the view stops following.
        bridge.keepRowInPlace("r11", collapsing: false)
        list.setItems(items(tall: true))
        pump(DeckConversationScrollBridge.rowHold + 0.3)
        XCTAssertFalse(atEnd, "what opened is below: the button to the end shows")
        XCTAssertGreaterThan(list.distanceFromBottom, 400)

        // They read to its end.
        let clip = list.contentView
        clip.scroll(to: NSPoint(x: 0, y: list.contentHeight - clip.bounds.height))
        list.reflectScrolledClipView(clip)
        pump(0.2)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5)
        XCTAssertTrue(atEnd, "at the end: the button is gone")

        // And collapse it: the viewport is still at the end.
        bridge.keepRowInPlace("r11", collapsing: true)
        list.setItems(items(tall: false))
        pump(0.2)
        XCTAssertFalse(atEnd, "held in place while the row folds")
        pump(DeckConversationScrollBridge.rowHold + 0.3)
        XCTAssertEqual(list.distanceFromBottom, 0, accuracy: 0.5, "still at the end once folded")
        XCTAssertTrue(atEnd, "the view follows the end again and the button is gone")
        XCTAssertTrue(list.isPinnedToBottom)
    }

    /// The hold's end never rejoins the end from further up: an expanded row whose end is below
    /// the viewport keeps the reader where they are.
    func testAnExpandedRowFurtherUpStaysWhereItIs() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let list = DeckConversationListView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = list
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        list.rowWidth = 500
        list.setItems(items(tall: false))
        let bridge = DeckConversationScrollBridge()
        var atEnd = true
        bridge.onNearBottomChanged = { atEnd = $0 }
        bridge.attach(to: list)
        pump(0.4)

        bridge.keepRowInPlace("r11", collapsing: false)
        list.setItems(items(tall: true))
        let before = list.offsetFromTop
        pump(DeckConversationScrollBridge.rowHold + 0.5)
        XCTAssertFalse(atEnd)
        XCTAssertFalse(list.isPinnedToBottom)
        XCTAssertEqual(list.offsetFromTop, before, accuracy: 0.5, "the reader's place is kept after the hold")
    }
}
