import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's sidebar with Activity on, light and dark
/// (`deck-activity-light.png`, `deck-activity-dark.png`), next to Fugue's
/// (`ActivitySidebarRenderProbeTests`, same tabs: Blocked, Failed, Working and Done, and a quiet
/// shell Activity leaves out), and the empty list. Skipped otherwise.
@MainActor
final class DeckSidebarActivityRenderProbeTests: XCTestCase {
    private let start = Date()

    /// A record `age` seconds old; done, blocked and error ones not yet seen on any client.
    private func status(_ state: Int, app: String, msg: String = "", title: String = "", age: TimeInterval = 0) -> DeckProgramStatus {
        var record = DeckProgramStatus(id: "", state: state, kind: 0, progress: 0, app: app, message: msg, title: title,
                                       updated_at_ms: Int64(start.addingTimeInterval(-age).timeIntervalSince1970 * 1000))
        if (2...4).contains(state) { record.seen = false }
        return record
    }

    private func tab(_ id: String, session: String, label: String, program: String, statuses: [String: DeckProgramStatus]) -> DeckWindowSnapshot {
        let block = DeckBlockSnapshot(
            block_id: "block:\(id)", window_id: "window:\(id)", session_id: session, title: program == "codex" ? "Codex" : "✳ Claude Code", label: nil,
            program_name: program, cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
        return DeckWindowSnapshot(window_id: "window:\(id)", session_id: session, label: label, focused_block_id: block.block_id, blocks: [block])
    }

    private func render(_ store: DeckStore, dark: Bool, name: String, to dir: String) throws {
        let palette: DeckPalette = dark ? .dark : .light
        let size = NSSize(width: store.sidebarWidth, height: 520)
        let hosting = NSHostingView(rootView: AnyView(
            DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        ))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    func testRenderActivitySidebar() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-activity-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        let a = [
            tab("done", session: "session:a", label: "Done", program: "claude", statuses: ["": status(2, app: "claude", age: 180)]),
            tab("working", session: "session:a", label: "Working", program: "claude", statuses: ["": status(1, app: "claude", msg: "Thinking")]),
        ]
        let b = [
            tab("failed", session: "session:b", label: "Failed", program: "codex", statuses: ["": status(4, app: "codex")]),
            tab("blocked", session: "session:b", label: "Blocked", program: "codex", statuses: ["": status(3, app: "codex")]),
            // Waiting on its subagents: the working dots, under Working as Fugue files it.
            tab("subagents", session: "session:b", label: "Subagents", program: "claude", statuses: [
                "": status(1, app: "claude"), "a1": status(1, app: "claude", title: "Explore"),
            ]),
        ]
        let sessions = [
            DeckSessionSnapshot(session_id: "session:a", label: "tmp", cwd: "/tmp", active_window_id: "window:done", revision: 1, windows: a),
            DeckSessionSnapshot(session_id: "session:b", label: "tmp", cwd: "/tmp", active_window_id: "window:failed", revision: 1, windows: b),
        ]
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = sessions
        store.hosts[idx].allSessions = sessions
        let host = DeckHostConfig.localMac.id
        for session in sessions {
            for win in session.windows {
                let key = DeckStore.threadKey(hostID: host, sessionID: session.session_id, windowID: win.window_id)
                store.threadActivityByKey[key] = win.blocks[0].statusActivity ?? .idle
            }
        }
        // Unseen as the server reports it (Deck's rule, `updateActivityMetadata`, Fugue's too: a
        // done, blocked or error report nobody has seen), the selected Done row aside.
        store.unreadCompletedThreads = Set(sessions.flatMap { session in
            session.windows.filter { $0.blocks[0].attentionReportsSeen == false && $0.window_id != "window:done" }
                .map { DeckStore.threadKey(hostID: host, sessionID: session.session_id, windowID: $0.window_id) }
        })
        store.selectedHostID = host
        store.selectedSessionID = "session:a"
        store.selectedWindowID = "window:done"
        store.toggleSidebarActivity()
        XCTAssertEqual(DeckSidebarView.activitySections(store: store).map(\.group), [.blocked, .failed, .working, .done])

        for dark in [false, true] {
            try render(store, dark: dark, name: dark ? "deck-activity-dark.png" : "deck-activity-light.png", to: dir)
        }
        // Nothing reporting: the current session's header and Fugue's line.
        store.searchText = "no such tab"
        try render(store, dark: false, name: "deck-activity-empty-light.png", to: dir)
    }
}
