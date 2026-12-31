import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck drawn from the server's activity (a mock Fugue
/// passing on `activity`): the session list and Activity, light and dark, and the whole window
/// with a tab whose only work runs in the background (the strip, the send button) and one whose
/// agent works on its turn (the stop button). The records Fugue lists contradict the activity on
/// purpose: what shows is the server's. Skipped otherwise.
@MainActor
final class DeckServerActivityRenderProbeTests: XCTestCase {
    private static let sessionID = "session:acac0000-0000-0000-0000-0000000000ff"
    private let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

    private func activity(_ phase: String, rev: Int, sinceAgo seconds: Int64, seen: Bool = true,
                          working: [String: Any]? = nil, blocked: [String: Any]? = nil, background: [String: Any]? = nil) -> [String: Any] {
        var a: [String: Any] = ["v": 1, "rev": rev, "agent": "claude", "phase": phase, "since_ms": nowMs - seconds * 1000,
                                "turn": 3, "seen": seen, "source": "native", "confidence": "native"]
        if let group = ["blocked": "blocked", "error": "failed", "working": "working", "done": "done"][phase] { a["group"] = group }
        if phase == "working" { a["working"] = working ?? ["sub": "turn", "message": ""] }
        if let blocked { a["blocked"] = blocked }
        if let background { a["background"] = background }
        return a
    }

    /// Async: the test runs on the main actor, so its tasks (the conversation's reveal) run only
    /// while it waits, not while it spins the run loop.
    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL, settle: TimeInterval = 0.8) async throws {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(settle)
        while Date() < d { try await Task.sleep(nanoseconds: 20_000_000); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    func testRenderRowsActivityStripAndComposerFromTheServer() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let out = URL(fileURLWithPath: dir)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(["activity.v1", "activity.prompt_sent", "activity.report"])
        let bg: [String: Any] = ["phase": "waiting_for_agents", "own_turn_over": true, "agents": 2, "shells": 1, "other": 0, "tasks": [
            ["id": "a04b8b6ac2e4becff", "kind": "agent", "title": "Explore the activity crate", "since_ms": nowMs - 95_000],
            ["id": "a1c264860f0c4b966", "kind": "agent", "title": "Port the screen fixtures", "since_ms": nowMs - 80_000],
            ["id": "bdcloxsg2", "kind": "shell", "title": "cargo test -p fugue-agents", "since_ms": nowMs - 40_000],
        ]]
        func w(_ id: String, _ label: String, _ record: String?, _ a: [String: Any]) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: label, blockID: "block:\(id)", programName: "claude", title: "Claude Code",
                  cwd: "/Users/me/repos/Fugue", statusState: record, activity: a)
        }
        server.seedSession(id: Self.sessionID, label: "Fugue", windows: [
            w("bg", "Waits on subagents", "idle", activity("working", rev: 4, sinceAgo: 95, working: ["sub": "background_only", "message": ""], background: bg)),
            w("turn", "Works on its turn", "done", activity("working", rev: 2, sinceAgo: 42)),
            w("ask", "Asks a question", "working", activity("blocked", rev: 2, sinceAgo: 130, seen: false, blocked: ["kind": "question", "detail": "ask_user_question", "message": ""])),
            w("fail", "Failed", "idle", activity("error", rev: 2, sinceAgo: 400, seen: false)),
            w("unseen", "Done, not seen", "working", activity("done", rev: 2, sinceAgo: 300, seen: false)),
            w("seen", "Done, seen", "working", activity("done", rev: 2, sinceAgo: 1_900)),
            w("idle", "Idle", "done", activity("idle", rev: 1, sinceAgo: 3_000)),
        ], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionID, windowID: "window:bg")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.activeComposerActivity, .idle)

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            store.isDarkMode = dark
            let size = NSSize(width: store.sidebarWidth, height: 520)
            if store.sidebarShowsActivity { store.toggleSidebarActivity() }
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                       size: size, dark: dark, to: out.appendingPathComponent("server-activity-rows-\(dark ? "dark" : "light").png"))
            store.toggleSidebarActivity()
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                       size: size, dark: dark, to: out.appendingPathComponent("server-activity-groups-\(dark ? "dark" : "light").png"))
            store.toggleSidebarActivity()
            // The whole window, from a store given the same listing and activity with no Fugue
            // behind it: no read of the tab replaces the conversation set below.
            let shown = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-sa-\(UUID().uuidString)")
            defer { shown.shutdownAllTransports() }
            let local = try XCTUnwrap(shown.hosts.firstIndex { $0.config.isLocal })
            let listed = try XCTUnwrap(store.hosts.first { $0.config.isLocal })
            shown.hosts[local].isConnected = true
            shown.hosts[local].sessions = listed.sessions
            shown.hosts[local].allSessions = listed.allSessions
            shown.isDarkMode = dark
            shown.indexServerActivityRows(hostID: DeckHostConfig.localMac.id, sessions: listed.sessions)
            shown.applyActivityChanges(listed.sessions.flatMap(\.windows).flatMap(\.blocks).compactMap { block in
                block.activity.map { DeckActivityChange(blockID: block.block_id, activity: $0) }
            })
            shown.selectedHostID = DeckHostConfig.localMac.id
            shown.selectedSessionID = Self.sessionID
            for id in ["bg", "turn"] {
                shown.selectedWindowID = "window:\(id)"
                // A conversation to put the strip under (the mock has no agent log to read).
                shown.activeTranscript = DeckStructuredTranscript(
                    agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
                    turns: [
                        DeckTranscriptTurn(id: "u1", kind: .user, text: "Port the activity fixtures and run them."),
                        DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Two subagents explore the crate and port the screens; a shell runs the tests."),
                    ],
                    viewport_tail: ""
                )
                XCTAssertEqual(shown.activeComposerActivity, id == "bg" ? .idle : .working)
                let root = DeckRootView(store: shown, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .background(palette.canvasBg)
                // The conversation shows once placed, or after 0.8 s.
                try await render(root, size: NSSize(width: 1180, height: 640), dark: dark,
                           to: out.appendingPathComponent("server-activity-\(id)-\(dark ? "dark" : "light").png"), settle: 1.6)
            }
        }
    }
}
