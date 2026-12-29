import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's sidebar by host (`deck-hosts-light.png`,
/// `deck-hosts-dark.png`): 此 Mac with sessions SHOP (two tabs) and Fugue (one), then DevBox with
/// one session, next to Fugue's (`HostSectionSidebarRenderProbeTests`, same sessions), for the
/// spacing under the host headers. Skipped otherwise.
@MainActor
final class DeckSidebarHostSpacingRenderProbeTests: XCTestCase {
    static func tab(_ id: String, session: String, label: String) -> DeckWindowSnapshot {
        let block = DeckBlockSnapshot(
            block_id: "block:\(id)", window_id: "window:\(id)", session_id: session, title: "zsh", label: nil,
            program_name: "zsh", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        return DeckWindowSnapshot(window_id: "window:\(id)", session_id: session, label: label, focused_block_id: block.block_id, blocks: [block])
    }

    /// 此 Mac: SHOP (one, two) and Fugue (three); DevBox: wispy-willow (dev).
    static func hostStore() throws -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-hosts-\(UUID().uuidString)")
        let local = [
            DeckSessionSnapshot(session_id: "session:a", label: "SHOP", cwd: "/tmp", active_window_id: "window:one", revision: 1,
                                windows: [tab("one", session: "session:a", label: "one"), tab("two", session: "session:a", label: "two")]),
            DeckSessionSnapshot(session_id: "session:b", label: "Fugue", cwd: "/tmp", active_window_id: "window:three", revision: 1,
                                windows: [tab("three", session: "session:b", label: "three")]),
        ]
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = local
        store.hosts[idx].allSessions = local
        let remote = [
            DeckSessionSnapshot(session_id: "session:r", label: "wispy-willow", cwd: "/home/x", active_window_id: "window:dev", revision: 1,
                                windows: [tab("dev", session: "session:r", label: "dev")]),
        ]
        var devbox = DeckHostRuntime(config: DeckHostConfig(id: "devbox", name: "DevBox", isLocal: false,
                                                            url: "http://127.0.0.1:1", token: "tok", kind: nil))
        devbox.isConnected = true
        devbox.sessions = remote
        devbox.allSessions = remote
        store.hosts.append(devbox)
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = "session:a"
        store.selectedWindowID = "window:one"
        return store
    }

    static func render(_ store: DeckStore, dark: Bool, height: CGFloat = 420) throws -> NSBitmapImageRep {
        let palette: DeckPalette = dark ? .dark : .light
        let size = NSSize(width: store.sidebarWidth, height: height)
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
        return rep
    }

    func testRenderHostSections() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = try Self.hostStore()
        defer { store.shutdownAllTransports() }
        for dark in [false, true] {
            let rep = try Self.render(store, dark: dark)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "deck-hosts-dark.png" : "deck-hosts-light.png"))
        }
    }

    /// The same sessions on real fugue-servers (this Mac's and DevBox's), as the running Deck
    /// gets them.
    func testRenderHostSectionsFromServers() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let local = try DeckTestFugueServer.startServer()
        defer { local.stop() }
        let remote = try DeckTestFugueServer.startServer()
        defer { remote.stop() }
        // A Claude Code stand-in (a process named `claude`): Deck lists agent tabs only.
        let stubDir = NSTemporaryDirectory() + "deck-hosts-stub-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: stubDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: stubDir) }
        try FileManager.default.createSymbolicLink(atPath: stubDir + "/claude", withDestinationPath: "/bin/sleep")
        let command = DeckTestFugueServer.rawInput([stubDir + "/claude", "600"])
        for (server, sessions) in [(local, [("SHOP", ["one", "two"]), ("Fugue", ["three"])]), (remote, [("wispy-willow", ["dev"])])] {
            let client = try await DeckTestFugueServer.connectedClient(server)
            defer { client.disconnect() }
            for (label, tabs) in sessions {
                let created = try await client.createSession(label: label, cwd: "/tmp", command: command)
                if let first = created.initialWindowID { try await client.renameWindow(windowID: first, label: tabs[0]) }
                for tab in tabs.dropFirst() {
                    _ = try await client.newWindow(sessionID: created.sessionID, cwd: "/tmp", label: tab, command: command)
                }
            }
        }
        let store = DeckStore(autoStart: false, localControlDirectory: local.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        _ = await store.attachTestRemoteHost(name: "DevBox", url: "http://127.0.0.1:\(remote.port)", token: "tok")
        try await DeckTestFugueServer.waitUntil("both hosts' sessions") {
            for host in store.hosts { await store.refreshHostState(id: host.id) }
            return store.hosts.count == 2 && store.hosts.flatMap(\.sessions).count == 3
        }
        if let first = store.hosts[0].sessions.first(where: { $0.displayName == "SHOP" }), let win = first.windows.first {
            store.selectThread(hostID: store.hosts[0].id, sessionID: first.session_id, windowID: win.window_id)
        }
        for dark in [false, true] {
            let rep = try Self.render(store, dark: dark)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "deck-hosts-server-dark.png" : "deck-hosts-server-light.png"))
        }
    }
}
