import AppKit
import FugueStatusGlyphs
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's to-do list (`activity.todos`) as a mock Fugue
/// passes it on, light and dark: the card above the composer unfolded, folded (a long list) and
/// finished ("全部完成"), the history popover's content, the session list's and Activity's rows
/// with their "3/7", and the whole window with the card docked above the composer. Skipped
/// otherwise.
@MainActor
final class DeckTodosRenderProbeTests: XCTestCase {
    private static let sessionID = "session:7d000000-0000-0000-0000-0000000000ff"
    private let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

    private func todos(_ items: [(String, String)], turn: Int = 3, active: [String: String] = [:]) -> [String: Any] {
        let list = items.map { text, status -> [String: Any] in
            var item: [String: Any] = ["text": text, "status": status, "since_ms": nowMs - 30_000]
            if let a = active[text] { item["active_text"] = a }
            return item
        }
        var t: [String: Any] = ["items": list, "done": items.filter { $0.1 == "completed" }.count,
                                "total": items.filter { $0.1 != "cancelled" }.count, "updated_ms": nowMs,
                                "source": "claude_todowrite", "turn": turn, "rev": 4]
        if let current = items.first(where: { $0.1 == "in_progress" }) { t["current"] = active[current.0] ?? current.0 }
        return t
    }

    private func activity(_ phase: String, rev: Int, sinceAgo seconds: Int64, todos: [String: Any]? = nil) -> [String: Any] {
        var a: [String: Any] = ["v": 1, "rev": rev, "agent": "claude", "phase": phase, "since_ms": nowMs - seconds * 1000,
                                "turn": 3, "seen": true, "source": "native", "confidence": "native"]
        if let group = ["working": "working", "done": "done", "blocked": "blocked"][phase] { a["group"] = group }
        if phase == "working" { a["working"] = ["sub": "turn", "message": ""] }
        if let todos { a["todos"] = todos }
        return a
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL, settle: TimeInterval = 0.6) async throws {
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

    private let short: [(String, String)] = [
        ("Read the activity crate", "completed"),
        ("Decode activity.todos in Deck", "completed"),
        ("Dock the to-do card above the composer", "in_progress"),
        ("Show 3/7 in the sidebar rows", "pending"),
        ("Drop the old prototype", "cancelled"),
        ("Render probes, light and dark", "pending"),
    ]
    private var long: [(String, String)] {
        (1...9).map { ("Port screen fixture \($0) to the new reader", $0 <= 3 ? "completed" : $0 == 4 ? "in_progress" : "pending") }
    }

    func testRenderTodoCardRowsAndWindow() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let out = URL(fileURLWithPath: dir)
        let active = ["Dock the to-do card above the composer": "Docking the to-do card above the composer"]

        // The card alone.
        func card(_ items: [(String, String)], folded: Bool, palette: DeckPalette) throws -> some View {
            let list = try XCTUnwrap(AgentTodoList.parse(todos(items, active: active)))
            return DeckTodoCard(todos: DeckRowTodos(list: list, blockID: "block:x", blockTurn: 3), folded: folded, palette: palette,
                                onToggle: {}, loadHistory: { AgentTodosResult(block_id: "block:x", supported: true) })
                .padding(14)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .background(palette.canvasBg)
        }
        let history: [AgentTodoChange] = [
            AgentTodoChange(at_ms: nowMs - 600_000, text: "Read the activity crate", from: nil, to: .pending),
            AgentTodoChange(at_ms: nowMs - 540_000, text: "Read the activity crate", from: .pending, to: .in_progress),
            AgentTodoChange(at_ms: nowMs - 420_000, text: "Read the activity crate", from: .in_progress, to: .completed),
            AgentTodoChange(at_ms: nowMs - 300_000, text: "Decode activity.todos in Deck", from: .in_progress, to: .completed),
            AgentTodoChange(at_ms: nowMs - 200_000, text: "Drop the old prototype", from: .pending, to: .cancelled),
            AgentTodoChange(at_ms: nowMs - 60_000, text: "Dock the to-do card above the composer", from: .pending, to: .in_progress),
        ]
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let suffix = dark ? "dark" : "light"
            try await render(try card(short, folded: false, palette: palette), size: NSSize(width: 680, height: 210), dark: dark,
                             to: out.appendingPathComponent("todo-card-expanded-\(suffix).png"))
            try await render(try card(long, folded: true, palette: palette), size: NSSize(width: 680, height: 70), dark: dark,
                             to: out.appendingPathComponent("todo-card-collapsed-\(suffix).png"))
            try await render(try card(long, folded: false, palette: palette), size: NSSize(width: 680, height: 270), dark: dark,
                             to: out.appendingPathComponent("todo-card-long-expanded-\(suffix).png"))
            try await render(try card(short.map { ($0.0, $0.1 == "cancelled" ? "cancelled" : "completed") }, folded: true, palette: palette),
                             size: NSSize(width: 680, height: 70), dark: dark, to: out.appendingPathComponent("todo-card-all-done-\(suffix).png"))
            try await render(DeckTodoHistoryView(palette: palette, load: { AgentTodosResult(block_id: "b", supported: true, history: history) })
                                .background(palette.raisedBg),
                             size: NSSize(width: 340, height: 220), dark: dark, to: out.appendingPathComponent("todo-history-\(suffix).png"))
        }

        // Rows and the whole window, from a mock Fugue.
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(["activity.v1", "activity.prompt_sent", "activity.todos"])
        func w(_ id: String, _ label: String, _ a: [String: Any]) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: label, blockID: "block:\(id)", programName: "claude", title: "Claude Code",
                  cwd: "/Users/me/repos/Fugue", statusState: "working", activity: a)
        }
        server.seedSession(id: Self.sessionID, label: "Fugue", windows: [
            w("plan", "To-do UI", activity("working", rev: 5, sinceAgo: 95, todos: todos(short, active: active))),
            w("long", "Port fixtures", activity("working", rev: 3, sinceAgo: 40, todos: todos(long))),
            w("asks", "Asks a question", activity("blocked", rev: 2, sinceAgo: 130, todos: todos([("Pick a name", "in_progress"), ("Rename", "pending")]))),
            w("done", "Finished its list", activity("done", rev: 6, sinceAgo: 300, todos: todos(short.map { ($0.0, "completed") }))),
            w("plain", "No list", activity("working", rev: 2, sinceAgo: 20)),
        ], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        XCTAssertEqual(store.todoProgressText(forThreadKey: DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionID, windowID: "window:plan")), "2/5")

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let suffix = dark ? "dark" : "light"
            store.isDarkMode = dark
            let size = NSSize(width: store.sidebarWidth, height: 330)
            if store.sidebarShowsActivity { store.toggleSidebarActivity() }
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: size, dark: dark, to: out.appendingPathComponent("todo-rows-\(suffix).png"))
            store.toggleSidebarActivity()
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: NSSize(width: store.sidebarWidth, height: 420), dark: dark, to: out.appendingPathComponent("todo-activity-\(suffix).png"))
            store.toggleSidebarActivity()

            let shown = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-todo-\(UUID().uuidString)")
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
            for id in ["plan", "long"] {
                shown.selectedWindowID = "window:\(id)"
                XCTAssertNotNil(shown.activeTodos)
                shown.activeTranscript = DeckStructuredTranscript(
                    agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
                    turns: [
                        DeckTranscriptTurn(id: "u1", kind: .user, text: "Show every agent's to-do list and how far it has got."),
                        DeckTranscriptTurn(id: "a1", kind: .assistant, text: "I'll decode the server's list, dock a card above the composer and add the progress to the rows."),
                    ],
                    viewport_tail: ""
                )
                if id == "plan" {
                    // A `/goal` banner too: it docks first, above the to-do card.
                    shown.activeTranscript?.goal_state = DeckGoalState(
                        objective: "Show every agent's to-do list in Fugue and Deck", status: .active, duration_label: "12m 30s")
                }
                let root = DeckRootView(store: shown, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .background(palette.canvasBg)
                try await render(root, size: NSSize(width: 1180, height: 640), dark: dark,
                                 to: out.appendingPathComponent("todo-window-\(id)-\(suffix).png"), settle: 1.6)
            }
        }
    }
}
