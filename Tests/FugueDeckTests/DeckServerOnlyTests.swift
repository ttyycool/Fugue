import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import FugueDeck

/// Deck reads and acts on this Mac's terminals through this Mac's fugue-server only: the same
/// with or without the Fugue Terminal app, which Deck asks only for the sessions it runs on its
/// own remote hosts (until the server keeps the host list, contract C2).
@MainActor
final class DeckServerOnlyTests: XCTestCase {
    private typealias Server = DeckTestFugueServer
    private let local = DeckHostConfig.localMac.id

    // MARK: A real fugue-server, no Terminal app

    /// A scratch fugue-server and no Terminal app socket anywhere Deck looks: the agent's tab is
    /// listed (an agent, by its status report), typed into, read, renamed, shown in the Terminal
    /// (`ui.reveal`, or the offer to open the app when none runs) and closed, all on the server.
    func testThisMacWorksFromItsServerWithNoTerminalApp() async throws {
        let server = try Server.startServer()
        defer { server.stop() }
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let raw = try await Server.connectedClient(server)
        defer { raw.disconnect() }

        // An agent (reports itself as Claude Code, keeps running) and a plain shell.
        let script = "$| = 1; print \"\\e]7501;state=idle:app=claude-code\\a\"; sleep 600;"
        let agentData = try await raw.rpcRaw(method: "session.create", params: [
            "label": "work", "cwd": server.dir, "command": Server.rawInput(["/usr/bin/perl", "-e", script]),
        ])
        let agentSession = try XCTUnwrap(JSONSerialization.jsonObject(with: agentData) as? [String: Any])
        let sessionID = try XCTUnwrap(agentSession["session_id"] as? String)
        let agentWindow = try XCTUnwrap((agentSession["windows"] as? [[String: Any]])?.first)
        let windowID = try XCTUnwrap(agentWindow["window_id"] as? String)
        let agentBlock = try XCTUnwrap((agentWindow["blocks"] as? [[String: Any]])?.first?["block_id"] as? String)
        let shell = try await raw.newWindow(sessionID: sessionID, cwd: server.dir, label: "shell", command: ["/bin/sh"])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        XCTAssertTrue(store.isLinkedToFugueTerminal, "this Mac's server is connected")
        try await Server.waitUntil("the agent's tab listed") {
            await store.refreshHostState(id: self.local)
            return store.hosts.first { $0.id == self.local }?.sessions.flatMap(\.windows).contains { $0.window_id == windowID && $0.hasActiveAgent } == true
        }
        let listed = try XCTUnwrap(store.hosts.first { $0.id == local })
        XCTAssertTrue(listed.isConnected)
        XCTAssertEqual(store.terminalTransport(block: agentBlock), .fugueServer(hostID: local))
        XCTAssertEqual(store.terminalTransport(block: shell.blockID), .fugueServer(hostID: local))
        XCTAssertTrue(store.isThisMacTerminal(agentBlock))
        XCTAssertEqual(listed.sessions.flatMap(\.windows).first { $0.window_id == windowID }?.activeAgentBlock?.detectedAgentName, "Claude Code")

        // Typed and read through the server.
        let route = try XCTUnwrap(store.terminalRoute(block: shell.blockID))
        try await store.typeIntoTerminal(route, blockID: shell.blockID, sequence: "echo DECK-$((40+2))\r")
        try await Server.waitUntil("the shell ran it") {
            (try? await store.captureTerminal(route, blockID: shell.blockID))?.contains("DECK-42") == true
        }

        // Renamed on the server.
        await store.renameWindow(hostID: local, sessionID: sessionID, windowID: windowID, newLabel: "Renamed by Deck")
        let renamed = try await raw.fetchState().sessions.flatMap(\.windows).first { $0.window_id == windowID }?.label
        XCTAssertEqual(renamed, "Renamed by Deck")

        // Show in Terminal: no Terminal app runs, so Deck offers to open it.
        var opened = 0
        store.terminalAppRunningOverride = { false }
        store.openTerminalAppOverride = { opened += 1 }
        XCTAssertTrue(store.canFocusInTerminal(blockID: agentBlock))
        await store.focusInTerminal(blockID: agentBlock)
        XCTAssertEqual(store.terminalAppMissingForReveal, agentBlock)
        store.openTerminalAppAndReveal()
        XCTAssertEqual(opened, 1)
        XCTAssertNil(store.terminalAppMissingForReveal)

        // With a Terminal app running: the server broadcasts `ui.reveal` for it.
        final class Heard: @unchecked Sendable {
            private let lock = NSLock()
            private var names: [String] = []
            func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
        }
        let heard = Heard()
        raw.onEvent = { heard.add($0) }
        store.terminalAppRunningOverride = { true }
        await store.focusInTerminal(blockID: agentBlock)
        XCTAssertNil(store.terminalAppMissingForReveal)
        try await Server.waitUntil("ui.reveal broadcast") { heard.all.contains("ui.reveal") }

        // Closed on the server.
        await store.closeTab(hostID: local, windowID: shell.windowID)
        let windows = try await raw.fetchState().sessions.flatMap(\.windows).map(\.window_id)
        XCTAssertFalse(windows.contains(shell.windowID))
        XCTAssertTrue(windows.contains(windowID))
    }

    // MARK: The mock's server and Terminal app

    private func seededStore(_ server: MockLocalControlServer) async -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        await store.connectHost(id: local)
        return store
    }

    private func window(_ id: String, program: String, title: String, label: String = "") -> MockLocalControlServer.WindowEntry {
        .init(id: "window:\(id)", label: label, blockID: "block:\(id)", programName: program, title: title, cwd: "/tmp", statusState: nil)
    }

    /// Deck never talks to the Terminal app: listing, typing and screens all go to the server,
    /// even with an app socket in the same directory answering and listing the same sessions.
    func testTheTerminalAppIsNeverAsked() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:mac", label: "Mac", windows: [window("mac", program: "claude", title: "Claude Code")], captureText: "❯ \n")
        let store = await seededStore(server)
        defer { store.shutdownAllTransports() }

        let sessions = try XCTUnwrap(store.hosts.first { $0.id == local }).allSessions.map(\.session_id)
        XCTAssertEqual(sessions, ["session:mac"])
        XCTAssertEqual(store.terminalTransport(block: "block:mac"), .fugueServer(hostID: local))

        store.selectThread(hostID: local, sessionID: "session:mac", windowID: "window:mac")
        store.sendRawInput("hello\r")
        try await waitUntil("typed") { server.recordedOps.contains { $0["op"] as? String == "send" && $0["text"] as? String == "hello" } }
        try await waitUntil("Enter") { server.recordedOps.contains { $0["op"] as? String == "send-key" && $0["text"] as? String == "enter" } }
        await store.refreshHostState(id: local)

        // Nothing reached the app's socket (every op the mock recorded came over server.sock).
        let appOps = server.recordedOps.filter { $0["via_server"] == nil && $0["server_rpc"] == nil }
        XCTAssertTrue(appOps.isEmpty, "\(appOps)")
    }

    /// The agent and the conversation's title come from the server when it names them
    /// (`agent_meta.v1`): a Node program is Codex, a `claude` binary the server says is none is
    /// not listed as an agent. Without it Deck reads the program and title, as before.
    func testAgentsAndTitlesFromTheServer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:s", label: "S", windows: [
            window("a", program: "node", title: "node"),
            window("z", program: "claude", title: "Claude Code"),
        ])
        server.setServerAgentMeta(true, agents: ["block:a": ("codex", "Fix the login bug"), "block:z": (nil, nil)])
        let store = await seededStore(server)
        defer { store.shutdownAllTransports() }
        let blocks = try XCTUnwrap(store.hosts.first { $0.id == local }).allSessions.flatMap(\.windows).flatMap(\.blocks)
        let a = try XCTUnwrap(blocks.first { $0.block_id == "block:a" })
        let z = try XCTUnwrap(blocks.first { $0.block_id == "block:z" })
        XCTAssertEqual(a.detectedAgentName, "Codex")
        XCTAssertEqual(a.displayName, "Fix the login bug")
        XCTAssertNil(z.detectedAgentName, "the server says no agent runs there")
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.flatMap(\.windows).map(\.window_id), ["window:a"])

        // An older server: Deck's own reading.
        server.setServerAgentMeta(false)
        let older = await seededStore(server)
        defer { older.shutdownAllTransports() }
        let olderBlocks = try XCTUnwrap(older.hosts.first { $0.id == local }).allSessions.flatMap(\.windows).flatMap(\.blocks)
        XCTAssertEqual(olderBlocks.first { $0.block_id == "block:z" }?.detectedAgentName, "Claude Code")
        XCTAssertNil(olderBlocks.first { $0.block_id == "block:a" }?.detectedAgentName)
    }

    /// The tab menu's Mute Tab is the server's (`window.set_muted`), offered only when the server
    /// keeps the mute; moves, Move Tab to, Move Session and Copy Web Shell Link go to the server.
    func testTabAndSessionMenusActOnTheServer() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:one", label: "One", windows: [
            window("a", program: "claude", title: "Claude Code", label: "A"),
            window("b", program: "claude", title: "Claude Code", label: "B"),
        ])
        server.seedSession(id: "session:two", label: "Two", windows: [window("c", program: "codex", title: "Codex", label: "C")])
        let plain = await seededStore(server)
        let before = plain.tabMenuState(hostID: local, sessionID: "session:one", windowID: "window:a")
        plain.shutdownAllTransports()
        XCTAssertTrue(before.viaFugue)
        XCTAssertFalse(before.canMute, "the server does not keep a tab's mute")
        XCTAssertFalse(before.offersWebShellLink)
        XCTAssertFalse(DeckSidebarMenus.tabMenu(.init(state: before)).menuOutline().contains("静音标签页"))

        server.setServerAgentMeta(true)
        server.setWebShellOn(true)
        let store = await seededStore(server)
        defer { store.shutdownAllTransports() }
        var state = store.tabMenuState(hostID: local, sessionID: "session:one", windowID: "window:a")
        XCTAssertTrue(state.canMute)
        XCTAssertFalse(state.isMuted)
        XCTAssertTrue(state.offersWebShellLink)
        XCTAssertTrue(state.canMoveDown)
        XCTAssertFalse(state.canMoveUp)
        XCTAssertEqual(state.destinations.map(\.sessionID), ["session:two"])
        XCTAssertTrue(DeckSidebarMenus.tabMenu(.init(state: state)).menuOutline().contains("静音标签页"))

        await store.setTabMuted(hostID: local, sessionID: "session:one", windowID: "window:a", muted: true)
        XCTAssertEqual(server.serverCalls().last { $0.method == "window.set_muted" }?.params["muted"] as? Bool, true)
        state = store.tabMenuState(hostID: local, sessionID: "session:one", windowID: "window:a")
        XCTAssertTrue(state.isMuted)

        await store.moveTab(hostID: local, sessionID: "session:one", windowID: "window:a", step: 1)
        XCTAssertEqual(server.serverCalls().last { $0.method == "session.reorder_windows" }?.params["window_ids"] as? [String],
                       ["window:b", "window:a"])
        XCTAssertEqual(store.hosts.first { $0.id == local }?.allSessions.first?.windows.map(\.window_id), ["window:b", "window:a"])

        await store.moveTab(hostID: local, sessionID: "session:one", windowID: "window:a", to: .session("session:two"))
        XCTAssertEqual(server.serverCalls().last { $0.method == "window.move" }?.params["to_session_id"] as? String, "session:two")
        XCTAssertEqual(server.snapshotSessions().first { $0.id == "session:two" }?.windows.map(\.id), ["window:c", "window:a"])

        await store.moveSession(hostID: local, sessionID: "session:two", step: -1)
        XCTAssertEqual(server.serverCalls().last { $0.method == "session.reorder" }?.params["session_ids"] as? [String],
                       ["session:two", "session:one"])

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("deck-server-only-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        await store.copyWebShellLink(hostID: local, sessionID: "session:two", windowID: "window:c", blockID: nil, pasteboard: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "http://127.0.0.1:7681/t/token?pane=block:c")
        XCTAssertEqual(server.serverCalls().last { $0.method == "webshell.status" }?.params["block_id"] as? String, "block:c")
        // No menu action reached the Terminal app.
        XCTAssertFalse(server.recordedOps.contains { ["session.set_window_muted", "session.move_window", "session.move", "session.web_shell_link"]
            .contains($0["method"] as? String ?? "") })
    }

    /// The sidebar as Deck draws a server-sourced list: agent tabs with their agents' icons (one
    /// the server names by `agent`, one known from its status report), the shell left out. Saved
    /// to `FUGUE_DECK_RENDER_DIR` when set, for a look.
    func testSidebarOfAServerSourcedList() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        var claude = window("claude", program: "claude", title: "✳ Claude Code", label: "Claude tab")
        claude.statusState = "idle"
        server.seedSession(id: "session:s", label: "Fugue", windows: [
            claude,
            window("codex", program: "node", title: "node", label: ""),
            window("zsh", program: "zsh", title: "zsh", label: "shell"),
        ])
        server.setServerAgentMeta(true, agents: ["block:claude": ("claude", nil), "block:codex": ("codex", "Review the diff")])
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = await seededStore(server)
        defer { store.shutdownAllTransports() }
        let rows = DeckSidebarView.listedRows(store: store, hostID: local).map(\.key)
        XCTAssertEqual(rows, ["window:claude", "window:codex"].map { DeckStore.threadKey(hostID: local, sessionID: "session:s", windowID: $0) })
        let windows = try XCTUnwrap(store.hosts.first { $0.id == local }).sessions.flatMap(\.windows)
        let agents = windows.map { $0.activeAgentBlock?.detectedAgentName }
        XCTAssertEqual(agents, ["Claude Code", "Codex"])
        XCTAssertEqual(windows.map { DeckProgramTile.tileProgram(programName: $0.activeAgentBlock?.program_name ?? "", agentName: $0.activeAgentBlock?.detectedAgentName) },
                       ["claude", "codex"], "each row's icon is its agent's")

        let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"]
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: store.sidebarWidth, height: 360)
            let hosting = NSHostingView(rootView: AnyView(
                DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .frame(width: size.width, height: size.height)
            ))
            hosting.frame = NSRect(origin: .zero, size: size)
            let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.contentView = hosting
            win.orderFrontRegardless()
            defer { win.orderOut(nil); win.contentView = nil }
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1000)
            if let dir {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "deck-server-sidebar-dark.png" : "deck-server-sidebar-light.png"))
            }
        }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 4, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }
}
