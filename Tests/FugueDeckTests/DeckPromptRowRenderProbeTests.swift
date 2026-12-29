import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The buttons under a prompt the pointer is on: 复制, for a prompt the agent has and for one still
/// waiting or queued in Deck alike; 编辑 joins it only on a prompt that has not gone to the agent
/// (`DeckPromptEditTests`). Deck does not edit a prompt the agent has (Claude Code's Rewind,
/// Codex's thread revert).
final class DeckPromptRowActionsTests: XCTestCase {
    private let quoted = formatDeckPromptWithQuotes(
        text: "照这个做",
        quotes: [DeckQuote(text: "引用的段落", author: "Claude Code", isExcerpt: false,
                           source: DeckQuoteSource(threadKey: "A", threadTitle: "t", agentName: "Claude Code"))],
        destination: DeckQuoteDestination(threadKey: "A", agentName: "Claude Code"))

    func testADeliveredPromptOffersOnlyCopyOfTheTextAsSent() {
        for text in ["把这个按钮改成蓝色", quoted, "[Image #1] 看这张图"] {
            let turn = DeckTranscriptTurn(id: "u1", kind: .user, text: text)
            XCTAssertEqual(DeckTimelineTurnRow.promptActions(for: turn), [.copy(text)], text)
        }
        // The quote goes out as the Markdown that was sent, not as the card the bubble shows.
        XCTAssertTrue(quoted.hasPrefix("> Quoting Claude Code's reply:"), quoted)
    }

    func testAQueuedOrWaitingPromptOffersOnlyCopyToo() {
        for id in [DeckPendingPrompt.queuedIDPrefix + "x", "deck-pending-x"] {
            let turn = DeckTranscriptTurn(id: id, kind: .user, text: quoted)
            XCTAssertEqual(DeckTimelineTurnRow.promptActions(for: turn), [.copy(quoted)], id)
        }
    }
}

/// With `FUGUE_DECK_RENDER_DIR` set, saves the buttons under a prompt the pointer is on, for a
/// prompt already read, one queued (with 编辑) and one sent with a quote. A visual check, skipped
/// otherwise.
@MainActor
final class DeckPromptRowRenderProbeTests: XCTestCase {
    func testRenderPromptHoverButtons() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let delivered = DeckTranscriptTurn(id: "u1", kind: .user, text: "还有 askuserquestion 这些在 deck 也不显示了，我记得之前也是可以的")
        let queued = DeckTranscriptTurn(id: DeckPendingPrompt.queuedIDPrefix + "x", kind: .user, text: "顺便看看 Codex 的情况")
        let quote = DeckQuote(text: "引用回复这个功能在输入框里很美观", author: "Claude Code", isExcerpt: true,
                              source: DeckQuoteSource(threadKey: "A", threadTitle: "t", agentName: "Claude Code"))
        let quoted = DeckTranscriptTurn(id: "u2", kind: .user, text: formatDeckPromptWithQuotes(
            text: "到正文也这样显示", quotes: [quote], destination: DeckQuoteDestination(threadKey: "A", agentName: "Claude Code")))
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let rows = VStack(alignment: .trailing, spacing: 24) {
                ForEach([delivered, queued, quoted], id: \.id) { turn in
                    DeckTimelineTurnRow(
                        turn: turn, agentName: "Claude Code", isWorkingLastTurn: false, palette: palette,
                        onQuote: { _ in }, editOffer: turn.id == queued.id ? .pullBack(count: 2) : nil, startsHovered: true
                    )
                }
            }
            try render(rows.frame(width: 720).padding(24), size: NSSize(width: 768, height: 420), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "prompt-hover-dark.png" : "prompt-hover-light.png"))
        }
    }

    /// Prompts waiting behind the agent's step ("排队中"): 编辑 and 立即发送 beside the note at all
    /// times, greyed out where the agent does not allow them (Codex: steered into its turn;
    /// Cursor: only its first follow-up goes now). Drawn as the pointer leaves the rows, and on
    /// the last one as it rests there (复制 shows).
    func testRenderQueuedPromptButtons() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let rows: [(String, DeckTranscriptTurn, DeckPromptEditOffer?, DeckQueuedPromptButtons, Bool)] = [
            ("Claude Code", DeckTranscriptTurn(id: DeckPendingPrompt.queuedIDPrefix + "a", kind: .user, text: "顺便看看登录页的样式"),
             .pullBack(count: 2), DeckQueuedPromptButtons(editRefusal: nil, sendNow: .wholeQueue(count: 2)), false),
            ("Codex", DeckTranscriptTurn(id: DeckPendingPrompt.queuedIDPrefix + "b", kind: .user, text: "再跑一下测试"),
             nil, DeckQueuedPromptButtons(editRefusal: "Codex 已把这条消息并入当前轮次，无法取回编辑",
                                          sendNow: .unavailable("Codex 运行中收到的消息已并入当前轮次")), false),
            ("Cursor", DeckTranscriptTurn(id: DeckPendingPrompt.terminalQueuedIDPrefix + "cursor-0-1", kind: .user, text: "顺便修一下卡片"),
             nil, DeckQueuedPromptButtons(editRefusal: "Cursor 的排队消息请在它的终端里按 ↑ 编辑", sendNow: .cursorFirstFollowUp), true),
        ]
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let view = VStack(alignment: .trailing, spacing: 24) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    DeckTimelineTurnRow(
                        turn: row.1, agentName: row.0, isWorkingLastTurn: false, palette: palette, onQuote: { _ in },
                        isPending: row.1.id.hasPrefix("deck-pending-"), editOffer: row.2, queuedButtons: row.3, startsHovered: row.4
                    )
                }
            }
            try render(view.frame(width: 720).padding(24), size: NSSize(width: 768, height: 360), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "prompt-queued-dark.png" : "prompt-queued-light.png"))
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, palette: DeckPalette, to url: URL) throws {
        let root = view.frame(width: size.width, height: size.height).background(palette.canvasBg)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(0.8)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
