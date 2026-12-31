import AppKit
import SwiftUI
import XCTest
import FugueStatusGlyphs
@testable import FugueDeck

/// Fugue Agents' side of the Web Shell's Deck mode chrome check (`scripts/web-deck.py`, check
/// `chrome`): the sidebar, the whole window and a new tab's draft hero, drawn by Deck for the
/// same two sessions the script starts ("deck-check" and "other-work", an agent tab each), light
/// and dark. With `FUGUE_DECK_CHROME_OUT` set it writes `deck-sidebar-*.png`,
/// `deck-window-*.png` and `deck-draft-*.png` there; `FUGUE_DECK_CHROME_CWD` is the folder the
/// tabs show (the script's scratch one). Skipped otherwise.
@MainActor
final class DeckWebChromeProbeTests: XCTestCase {
    private static let sessionA = "session:dec00000-0000-0000-0000-0000000000a1"
    private static let sessionB = "session:dec00000-0000-0000-0000-0000000000b2"
    private let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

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

    private func activity(_ phase: String, seen: Bool) -> [String: Any] {
        ["v": 1, "rev": 2, "agent": "claude", "phase": phase, "since_ms": nowMs - 60_000, "turn": 2, "seen": seen,
         "source": "native", "confidence": "native", "group": phase]
    }

    /// Fugue Agents' side of `scripts/web-deck-ui.py`'s `icons` check: the sidebar with an agent of
    /// each kind ("agents": Codex, Cursor, TRAE, Antigravity, after the two Claude Code tabs), a
    /// connected remote host and an offline one, drawn light and dark (`deck-icons-*.png`, also with
    /// a pinned tab and as Activity), and `deck-icons.json`: the symbols the sidebar draws
    /// (`DeckSidebarSymbols`), and per tab the program tile its row shows and the agent tile its
    /// Activity row shows, as the views pick them. With `FUGUE_DECK_ICONS_OUT` set.
    func testRenderDecksSidebarIconsForTheWebPage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FUGUE_DECK_ICONS_OUT"] else { throw XCTSkip("FUGUE_DECK_ICONS_OUT not set") }
        let root = env["FUGUE_DECK_CHROME_CWD"] ?? "/tmp/web-deck"
        NSApplication.shared.setActivationPolicy(.accessory)
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(["activity.v1", "activity.prompt_sent", "activity.report"])
        func act(_ agent: String, seen: Bool) -> [String: Any] {
            ["v": 1, "rev": 2, "agent": agent, "phase": "done", "since_ms": nowMs - 60_000, "turn": 2, "seen": seen,
             "source": "native", "confidence": "native", "group": "done"]
        }
        func w(_ id: String, _ program: String, _ agent: String, _ title: String, _ cwd: String, seen: Bool = true) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: "", blockID: "block:\(id)", programName: program, title: title,
                  cwd: cwd, statusState: "done", activity: act(agent, seen: seen))
        }
        let sessionC = "session:dec00000-0000-0000-0000-0000000000c3"
        server.seedSession(id: Self.sessionA, label: "deck-check", windows: [w("a", "claude", "claude", "Web Deck check", root + "/proj-a")], captureText: "❯ \n")
        server.seedSession(id: Self.sessionB, label: "other-work", windows: [w("b", "claude", "claude", "Web Deck check", root + "/proj-b", seen: false)], captureText: "❯ \n")
        server.seedSession(id: sessionC, label: "agents", windows: [
            // Unseen, as the page's stub agents report their turn done.
            w("c1", "codex", "codex", "codex", root + "/agents", seen: false),
            w("c2", "cursor-agent", "cursor", "cursor-agent", root + "/agents", seen: false),
            w("c3", "traex", "traex", "traex", root + "/agents", seen: false),
            w("c4", "agy", "agy", "agy", root + "/agents", seen: false),
        ], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionA, windowID: "window:a")
        let local = try XCTUnwrap(store.hosts.first { $0.config.isLocal })
        XCTAssertEqual(local.sessions.count, 3)
        // Two remote hosts as this Mac's server keeps them: one connected with no sessions, one offline.
        var far = DeckHostRuntime(config: DeckHostConfig(id: "devbox-a", name: "devbox-a", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        far.isConnected = true
        var gone = DeckHostRuntime(config: DeckHostConfig(id: "devbox-b", name: "devbox-b", isLocal: false, url: "http://127.0.0.1:2", token: ""))
        gone.errorMessage = "Not connected"
        store.hosts += [far, gone]

        // What the rows show, as `threadRow` and the Activity row pick it.
        var rows: [[String: String]] = []
        for session in local.sessions {
            for win in session.windows {
                let blk = win.activeAgentBlock ?? win.focusedBlock
                let agentName = blk?.detectedAgentName ?? blk?.program_name ?? "Shell"
                let program = DeckProgramTile.tileProgram(programName: blk?.program_name ?? "", agentName: agentName)
                rows.append([
                    "session": session.label, "agent": agentName, "program": program,
                    "tile": DeckProgramTile.definition(for: program)?.id ?? "terminal",
                    "agentTile": DeckAgentBrand(agentName: agentName)?.rawValue ?? "terminal",
                ])
            }
        }
        // The menus' symbols in order, a submenu's after its own (`DeckSidebarMenus`), for what the
        // page's menus offer: a tab Fugue moves and mutes, with a directory, unpinned, one pane.
        func flat<A>(_ entries: [DeckMenuEntry<A>]) -> [[String: String]] {
            entries.flatMap { entry -> [[String: String]] in
                switch entry {
                case .divider: return []
                case .item(let item): return [["title": item.title, "symbol": item.symbol ?? ""]]
                case .submenu(let title, let symbol, _, let children): return [["title": title, "symbol": symbol ?? ""]] + flat(children)
                }
            }
        }
        var tabState = DeckTabMenuState()
        tabState.viaFugue = true
        tabState.offersWebShellLink = true
        tabState.canMoveDown = true
        tabState.destinations = [.init(sessionID: Self.sessionB, name: "other-work")]
        tabState.canMoveToNewSession = true
        var sessionState = DeckSessionMenuState()
        sessionState.viaFugue = true
        sessionState.canMoveDown = true
        let menus: [String: Any] = [
            "tab": flat(DeckSidebarMenus.tabMenu(.init(state: tabState, canFocusInTerminal: true, directory: root + "/proj-a"))),
            "session": flat(DeckSidebarMenus.sessionMenu(.init(state: sessionState))),
            "localHost": [["title": "新建会话于 此 Mac", "symbol": "rectangle.stack.badge.plus"]],
            "remoteHost": flat(DeckSidebarMenus.deckHostMenu(name: "devbox-a", isConnected: true, allowsPeerControl: false)),
            "background": flat(DeckSidebarMenus.backgroundMenu(currentSession: "deck-check", remoteHosts: [
                .init(target: .deckHost("devbox-a"), name: "devbox-a", isOnline: true),
                .init(target: .deckHost("devbox-b"), name: "devbox-b", isOnline: false),
            ])),
        ]
        let icons: [String: Any] = [
            "symbols": DeckSidebarSymbols.all.mapValues(\.id),
            "rows": rows,
            "menus": menus,
        ]
        try JSONSerialization.data(withJSONObject: icons, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("deck-icons.json"))

        let size = NSSize(width: store.sidebarWidth, height: 560)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let scheme = dark ? "dark" : "light"
            store.isDarkMode = dark
            store.pinnedThreadKeys = []
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: size, dark: dark, to: out.appendingPathComponent("deck-icons-\(scheme).png"))
            store.pinnedThreadKeys = [DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionB, windowID: "window:b")]
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: size, dark: dark, to: out.appendingPathComponent("deck-icons-pinned-\(scheme).png"))
            store.pinnedThreadKeys = []
            if !store.sidebarShowsActivity { store.toggleSidebarActivity() }
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: size, dark: dark, to: out.appendingPathComponent("deck-icons-activity-\(scheme).png"))
            store.toggleSidebarActivity()
        }
    }

    func testRenderDecksChromeForTheWebPage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FUGUE_DECK_CHROME_OUT"] else { throw XCTSkip("FUGUE_DECK_CHROME_OUT not set") }
        let root = env["FUGUE_DECK_CHROME_CWD"] ?? "/tmp/web-deck"
        NSApplication.shared.setActivationPolicy(.accessory)
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(["activity.v1", "activity.prompt_sent", "activity.report"])
        func w(_ id: String, _ cwd: String, _ a: [String: Any]) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: "", blockID: "block:\(id)", programName: "claude", title: "Web Deck check",
                  cwd: cwd, statusState: "done", activity: a)
        }
        server.seedSession(id: Self.sessionA, label: "deck-check", windows: [w("a", root + "/proj-a", activity("done", seen: true))], captureText: "❯ \n")
        server.seedSession(id: Self.sessionB, label: "other-work", windows: [w("b", root + "/proj-b", activity("done", seen: false))], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionA, windowID: "window:a")
        let listed = try XCTUnwrap(store.hosts.first { $0.config.isLocal })
        XCTAssertEqual(listed.sessions.count, 2)

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let scheme = dark ? "dark" : "light"
            store.isDarkMode = dark
            store.pinnedThreadKeys = []
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: NSSize(width: store.sidebarWidth, height: 420), dark: dark, to: out.appendingPathComponent("deck-sidebar-\(scheme).png"))
            // A pinned tab: the pinned section over the sessions, the pin after the caption.
            store.pinnedThreadKeys = [DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionB, windowID: "window:b")]
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: NSSize(width: store.sidebarWidth, height: 420), dark: dark, to: out.appendingPathComponent("deck-sidebar-pinned-\(scheme).png"))
            store.pinnedThreadKeys = []
            if !store.sidebarShowsActivity { store.toggleSidebarActivity() }
            try await render(DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}),
                             size: NSSize(width: store.sidebarWidth, height: 420), dark: dark, to: out.appendingPathComponent("deck-sidebar-activity-\(scheme).png"))
            store.toggleSidebarActivity()

            // The whole window: the thread with a short conversation, then a new tab's draft.
            let shown = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-wc-\(UUID().uuidString)")
            defer { shown.shutdownAllTransports() }
            let local = try XCTUnwrap(shown.hosts.firstIndex { $0.config.isLocal })
            shown.hosts[local].isConnected = true
            shown.hosts[local].sessions = listed.sessions
            shown.hosts[local].allSessions = listed.allSessions
            shown.isDarkMode = dark
            shown.indexServerActivityRows(hostID: DeckHostConfig.localMac.id, sessions: listed.sessions)
            shown.selectedHostID = DeckHostConfig.localMac.id
            shown.selectedSessionID = Self.sessionA
            shown.selectedWindowID = "window:a"
            shown.activeTranscript = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
                turns: [
                    DeckTranscriptTurn(id: "u1", kind: .user, text: "Thanks. Keep the tests targeted."),
                    DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Will do: only the affected test classes, with `swift test --filter`."),
                ],
                viewport_tail: ""
            )
            let size = NSSize(width: 1280, height: 800)
            try await render(DeckRootView(store: shown, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}).background(palette.canvasBg),
                             size: size, dark: dark, to: out.appendingPathComponent("deck-window-\(scheme).png"), settle: 1.6)
            _ = shown.createNewTabInCurrentSession(cwd: root + "/proj-a")
            try await render(DeckRootView(store: shown, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}).background(palette.canvasBg),
                             size: size, dark: dark, to: out.appendingPathComponent("deck-draft-\(scheme).png"), settle: 1.6)
        }
    }

    /// Fugue Agents' side of web-deck-ui.py's cards: the cards over the composer drawn by Deck for
    /// the states the page draws (an interstitial, Cursor's question, the to-do card with /btw's
    /// card, the to-do card alone), light and dark, as `deck-card-<state>-<scheme>.png` in
    /// `FUGUE_DECK_CARDS_OUT`. Skipped otherwise.
    func testRenderDecksCardsForTheWebPage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FUGUE_DECK_CARDS_OUT"] else { throw XCTSkip("FUGUE_DECK_CARDS_OUT not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(["activity.v1"])
        server.seedSession(id: Self.sessionA, label: "deck-check", windows: [
            .init(id: "window:a", label: "", blockID: "block:a", programName: "claude", title: "Web Deck check",
                  cwd: "/tmp/web-deck/proj-a", statusState: "done", activity: activity("done", seen: true)),
        ], captureText: "❯ \n")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        let listed = try XCTUnwrap(store.hosts.first { $0.config.isLocal })
        func transcript(_ extra: String) throws -> DeckStructuredTranscript {
            let json = """
            {"agent_name":"Claude Code","activity":"waiting_for_user","source":"track_a_claude","turns":[
              {"id":"u1","kind":"user","text":"Thanks. Keep the tests targeted."},
              {"id":"a1","kind":"assistant","text":"Will do: only the affected test classes."}],"viewport_tail":""\(extra)}
            """
            return try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(json.utf8))
        }
        let todos = try JSONDecoder().decode(AgentTodoList.self, from: Data("""
            {"items":[{"text":"Read the code","active_text":"Reading the code","status":"completed","since_ms":0},
              {"text":"Fix the bug","active_text":"Fixing the bug","status":"in_progress","since_ms":0},
              {"text":"Run the tests","active_text":"Running the tests","status":"pending","since_ms":0}],
             "done":1,"total":3,"current":"Fixing the bug","updated_ms":0,"source":"claude","turn":2,"rev":1}
            """.utf8))
        let interstitial = #","interstitial":{"kind":"folderTrust","title":"Agent 在询问是否信任这个文件夹","prompt":"Trust this folder? Codex can read, edit, and run files here.","options":[{"label":"Yes, continue","role":"accept"},{"label":"No, quit","role":"decline"}],"highlighted":0}"#
        let question = #","pending_question":{"tool_use_id":"cursor-screen:1:1:x","picker_kind":"cursor","questions":[{"question":"Which colour should the button be?","header":"Clarifying Questions · 第 1/1 题","options":[{"label":"Red"},{"label":"Blue"}],"multi_select":false}]}"#
        let key = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: Self.sessionA, windowID: "window:a")
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let scheme = dark ? "dark" : "light"
            for (state, extra, withTodos, side) in [("interstitial", interstitial, false, false), ("question", question, false, false),
                                                     ("todo", "", true, false), ("btw", "", true, true)] {
                let shown = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-cards-\(UUID().uuidString)")
                defer { shown.shutdownAllTransports() }
                let local = try XCTUnwrap(shown.hosts.firstIndex { $0.config.isLocal })
                shown.hosts[local].isConnected = true
                shown.hosts[local].sessions = listed.sessions
                shown.hosts[local].allSessions = listed.allSessions
                shown.isDarkMode = dark
                shown.indexServerActivityRows(hostID: DeckHostConfig.localMac.id, sessions: listed.sessions)
                shown.selectedHostID = DeckHostConfig.localMac.id
                shown.selectedSessionID = Self.sessionA
                shown.selectedWindowID = "window:a"
                shown.inspectorVisible = false
                shown.activeTranscript = try transcript(extra)
                if withTodos { shown.serverTodosByKey[key] = DeckRowTodos(list: todos, blockID: "block:a", blockTurn: 2) }
                if side {
                    var q = DeckSideQuestion(question: "what is the answer")
                    q.state = .answered
                    q.answer = "Side answer: forty-two."
                    shown.sideQuestionsByThread[key] = [q]
                }
                try await render(DeckRootView(store: shown, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {}).background(palette.canvasBg),
                                 size: NSSize(width: 1280, height: 800), dark: dark, to: out.appendingPathComponent("deck-card-\(state)-\(scheme).png"), settle: 1.4)
            }
        }
    }
}
