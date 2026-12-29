import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves sidebar rows side by side, light and dark, for a
/// visual check: a new tab (picking its agent, and launching) among agents' tabs, and a tab
/// waiting on its subagents (the same working dots) among working tabs and an unseen one. Skipped
/// otherwise.
@MainActor
final class DeckSidebarRowsRenderProbeTests: XCTestCase {
    func testRenderNewTabAndStatusRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let waiting = DeckBackgroundWork(
            phase: .waitingForAgents,
            tasks: [DeckBackgroundTask(id: "a1", title: "Explore", kind: .agent), DeckBackgroundTask(id: "a2", title: "Plan", kind: .agent)]
        ).rowNote
        XCTAssertNotNil(waiting)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            func row(_ title: String, agent: String, activity: DeckActivityState = .idle, backgroundNote: String? = nil,
                     selected: Bool = false, unread: Bool = false) -> some View {
                DeckSidebarThreadRowView(
                    rowKey: title, title: title, agentName: agent, dirSuffix: "Fugue", activity: activity,
                    backgroundNote: backgroundNote, isSelected: selected, isUnread: unread, isPinned: false, isRenaming: false,
                    renameDraft: .constant(""), palette: palette,
                    onSelect: {}, onClose: {}, onCommitRename: {}, onCancelRename: {}
                )
            }
            func pending(_ title: String, selected: Bool, launching: Bool) -> some View {
                DeckSidebarPendingTabRowView(
                    rowKey: title, title: title, isSelected: selected, isLaunching: launching, isRenaming: false,
                    renameDraft: .constant(""), palette: palette,
                    onSelect: {}, onClose: {}, onCommitRename: {}, onCancelRename: {}
                )
            }
            let width: CGFloat = 280
            let root = VStack(alignment: .leading, spacing: 0) {
                row("Claude Code", agent: "Claude Code")
                pending("新建 Agent", selected: true, launching: false)
                row("Codex", agent: "Codex")
                pending("新建 Agent", selected: false, launching: true)
                row("zsh", agent: "zsh")
                Divider().padding(.vertical, 8)
                row("Working", agent: "Claude Code", activity: .working)
                row("Subagents", agent: "Claude Code", activity: .working, backgroundNote: waiting)
                row("Working too", agent: "Codex", activity: .working)
                row("Unseen", agent: "Claude Code", activity: .done, unread: true)
                row("Subagents, selected", agent: "Claude Code", activity: .working, backgroundNote: waiting, selected: true)
            }
            .padding(.vertical, 10)
            .frame(width: width, alignment: .topLeading)
            .background(palette.canvasBg)
            let hosting = NSHostingView(rootView: root)
            let size = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "sidebar-rows-dark.png" : "sidebar-rows-light.png"))
        }
    }
}
