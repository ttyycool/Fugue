import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The conversation must never sit on empty space. Seen live on 2026-12-05: right after a prompt,
/// the viewport rested at the bottom of the lazy stack's estimated height, where no row was
/// built, for about 11 s; twelve scroll-to-bottom passes in a row reported "not placed".
@MainActor
final class DeckConversationBlankTests: XCTestCase {
    @MainActor private struct Harness {
        let store: DeckStore
        let key: String
        let hosting: NSView
        let window: NSWindow
        let scrollView: NSScrollView

        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
                hosting.layoutSubtreeIfNeeded()
            }
        }

        /// From the viewport's bottom to where the conversation ends (`deckDistanceFromConversationEnd`).
        var distanceFromBottom: CGFloat {
            deckDistanceFromConversationEnd(scrollView)
        }

        /// Ids of the rows built and at least partly inside the viewport.
        var rowsOnScreen: [String] {
            guard let doc = scrollView.documentView else { return [] }
            let visible = scrollView.contentView.documentVisibleRect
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

        func show(_ transcript: DeckStructuredTranscript) {
            store.appServerTranscripts[key] = transcript
            store.activeTranscript = transcript
        }
    }

    private func makeHarness(_ transcript: DeckStructuredTranscript, id: String) throws -> Harness {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: id)
        store.appServerTranscripts[key] = transcript
        store.selectAppServerThread(provider: .codex, threadID: id)
        let size = NSSize(width: 900, height: 600)
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        let harness = Harness(store: store, key: key, hosting: hosting, window: window, scrollView: NSScrollView())
        harness.pump(0.8)
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        return Harness(store: store, key: key, hosting: hosting, window: window, scrollView: sv)
    }

    private func paragraph(_ tag: String, lines: Int) -> String {
        (0..<lines).map { "\(tag) line \($0): the quick brown fox jumps over the lazy dog, again and again" }
            .joined(separator: "\n\n")
    }

    private func transcript(_ turns: [DeckTranscriptTurn], working: Bool) -> DeckStructuredTranscript {
        DeckStructuredTranscript(
            agent_name: "Codex",
            activity: working ? .working : .idle,
            source: "app_server",
            source_path: nil,
            approval: nil,
            turns: turns,
            viewport_tail: ""
        )
    }

    private func history(_ count: Int) -> [DeckTranscriptTurn] {
        (0..<count).map { idx in
            DeckTranscriptTurn(
                id: "h-\(idx)",
                kind: idx % 2 == 0 ? .user : .assistant,
                text: paragraph("turn \(idx)", lines: 1 + (idx * 7) % 23)
            )
        }
    }

    private func assertShowsTheEnd(_ h: Harness, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(h.rowsOnScreen.isEmpty, "\(message): rows on screen", file: file, line: line)
        XCTAssertLessThan(h.distanceFromBottom, 2, "\(message): at the end", file: file, line: line)
    }

    /// The long last turn is replaced by a short one (a new prompt after a long answer, a
    /// conversation compacted): the document must shrink to what is there and show it.
    func testTheLastTurnShrinkingLeavesNoEmptyViewport() throws {
        let long = DeckTranscriptTurn(id: "a-last", kind: .assistant, text: paragraph("long answer", lines: 120))
        let h = try makeHarness(transcript(history(24) + [long], working: false), id: "blank-shrink")
        assertShowsTheEnd(h, "before")

        h.show(transcript(history(24) + [
            DeckTranscriptTurn(id: "a-last", kind: .assistant, text: "short now")
        ], working: false))
        h.pump(1.5)
        assertShowsTheEnd(h, "after the last turn shrank")
    }

    /// A prompt sent shows as pending, then the agent's log has it and the answer starts.
    func testAPendingPromptReplacedByTheRealTurnLeavesNoEmptyViewport() throws {
        let long = DeckTranscriptTurn(id: "a-1", kind: .assistant, text: paragraph("answer", lines: 80))
        let h = try makeHarness(transcript(history(24) + [long], working: false), id: "blank-pending")
        assertShowsTheEnd(h, "before")

        h.store.pendingPromptsByThread[h.key] = [DeckPendingPrompt(
            id: "deck-pending-x", text: "next question", sentAt: Date(),
            knownTurnIDs: Set((history(24) + [long]).filter { $0.kind == .user }.map(\.id)), ahead: 0
        )]
        h.show(transcript(history(24) + [long], working: true))
        h.pump(1.0)
        assertShowsTheEnd(h, "pending prompt shown")

        h.show(transcript(history(24) + [
            long,
            DeckTranscriptTurn(id: "u-2", kind: .user, text: "next question"),
            DeckTranscriptTurn(id: "a-2", kind: .assistant, text: "")
        ], working: true))
        h.pump(1.5)
        assertShowsTheEnd(h, "real turn in place of the pending one")
    }

    /// A prompt sent while the agent works waits in a queue, under the working answer. Seen live
    /// on 2026-12-06 in a short conversation (about 3 600 pt): the queued row went in and no row
    /// was built anywhere for a minute, until the agent took the prompt up.
    func testAQueuedPromptUnderAWorkingAnswerLeavesNoEmptyViewport() throws {
        let turns = Array(history(10)) + [
            DeckTranscriptTurn(id: "a-work", kind: .assistant, text: paragraph("working answer", lines: 6))
        ]
        let h = try makeHarness(transcript(turns, working: true), id: "blank-queued")
        assertShowsTheEnd(h, "before")

        h.store.pendingPromptsByThread[h.key] = [DeckPendingPrompt(
            id: "\(DeckPendingPrompt.queuedIDPrefix)one",
            text: "另外，发送第二句排队的信息时，排队的文字看起来很别扭，不是右对齐的，应该是给hover出现的功能让位置，但这样很丑，你想一个解决方案。另外这个会话又整体黑屏了",
            sentAt: Date(),
            knownTurnIDs: Set(turns.filter { $0.kind == .user }.map(\.id)), ahead: 0
        )]
        h.show(transcript(turns, working: true))
        h.pump(1.5)
        assertShowsTheEnd(h, "queued prompt shown")

        // The answer keeps growing under it.
        h.show(transcript(Array(history(10)) + [
            DeckTranscriptTurn(id: "a-work", kind: .assistant, text: paragraph("working answer", lines: 9))
        ], working: true))
        h.pump(1.5)
        assertShowsTheEnd(h, "answer grew above the queued prompt")
    }

    /// The last resort when no row gets built: the rows built afresh, shown at the latest message.
    func testARebuiltConversationShowsTheEndAgain() throws {
        let h = try makeHarness(transcript(history(30), working: true), id: "blank-rebuild")
        assertShowsTheEnd(h, "before")

        NotificationCenter.default.post(name: DeckConversationView.rebuildForTesting, object: nil)
        h.pump(1.5)
        assertShowsTheEnd(h, "after the rebuild")

        h.show(transcript(history(31), working: true))
        h.pump(1.5)
        assertShowsTheEnd(h, "following new output after the rebuild")
    }

    /// A conversation cut down to a couple of turns (compaction, /clear) while at the bottom.
    func testTheConversationShrinkingToAFewTurnsLeavesNoEmptyViewport() throws {
        let h = try makeHarness(transcript(history(40), working: true), id: "blank-compact")
        assertShowsTheEnd(h, "before")

        h.show(transcript([
            DeckTranscriptTurn(id: "c-0", kind: .user, text: "summary of the earlier conversation"),
            DeckTranscriptTurn(id: "c-1", kind: .assistant, text: paragraph("resumed", lines: 3))
        ], working: true))
        h.pump(1.5)
        assertShowsTheEnd(h, "after compaction")
    }
}

