import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The window resized or zoomed: the conversation keeps up without piling work on the main thread.
@MainActor
final class DeckWindowResizeTests: XCTestCase {
    private func transcript(turnCount: Int) -> DeckStructuredTranscript {
        var turns: [DeckTranscriptTurn] = []
        for idx in 0..<turnCount {
            let lineCount = 1 + (idx * 7) % 23
            let body = (0..<lineCount).map { "turn \(idx) line \($0): the quick brown fox jumps over the lazy dog" }
                .joined(separator: "\n\n")
            turns.append(DeckTranscriptTurn(id: "rz-\(idx)", kind: idx % 2 == 0 ? .user : .assistant, text: body))
        }
        return DeckStructuredTranscript(agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil,
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func conversationScrollView(in root: NSView) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// A zoom (682 → 1862 pt, as when Deck froze on 2026-12-08) re-measures every row, and each
    /// layout notification asked for the end of the conversation again: dozens of `scrollTo`
    /// in one run-loop turn. They come once per turn now, and the view still ends at the bottom.
    func testAZoomAsksForTheEndOnceATurnAndStaysAtTheBottom() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "zoom")
        store.appServerTranscripts[key] = transcript(turnCount: 160)
        store.selectAppServerThread(provider: .codex, threadID: "zoom")

        let small = NSSize(width: 682, height: 700), large = NSSize(width: 1862, height: 1100)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: small)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: small),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        pump(1.5)
        let sv = try XCTUnwrap(conversationScrollView(in: hosting))

        func distanceFromBottom() -> CGFloat {
            deckDistanceFromConversationEnd(sv)
        }
        XCTAssertLessThan(distanceFromBottom(), 2, "starts at the latest message")

        var worstTurn = 0
        for size in [large, small, large, small] {
            window.setContentSize(size)
            hosting.frame = NSRect(origin: .zero, size: size)
            // Run-loop turn by turn: no turn may ask for the end more than twice (a
            // layout notification and the coalesced placement can share one).
            let deadline = Date().addingTimeInterval(1.2)
            while Date() < deadline {
                let before = DeckScrollTrace.followBottomRequests
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                worstTurn = max(worstTurn, DeckScrollTrace.followBottomRequests - before)
            }
            XCTAssertLessThan(distanceFromBottom(), 2, "still at the latest message after the zoom to \(size)")
        }
        XCTAssertLessThanOrEqual(worstTurn, 2, "scrollTo requests in one run-loop turn")
    }

    /// The inspector's diff is given its view's height in steps, so a window resized by a few
    /// points does not rebuild every line in view.
    func testTheDiffViewportHeightMovesInSteps() {
        XCTAssertEqual(DeckDiffRows.viewportBucket(0), DeckDiffRows.viewportStep)
        XCTAssertEqual(DeckDiffRows.viewportBucket(700), 768)
        XCTAssertEqual(DeckDiffRows.viewportBucket(701), 768)
        XCTAssertEqual(DeckDiffRows.viewportBucket(768), 768)
        XCTAssertEqual(DeckDiffRows.viewportBucket(769), 1024)
        for height in stride(from: 300.0, through: 1400.0, by: 7.0) {
            XCTAssertGreaterThanOrEqual(DeckDiffRows.viewportBucket(height), height, "never shorter than the view")
            XCTAssertLessThan(DeckDiffRows.viewportBucket(height) - height, DeckDiffRows.viewportStep)
        }
    }
}
