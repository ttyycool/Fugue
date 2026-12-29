import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The model picker's agent rail scrolls when its agents do not fit, opens on the composer's
/// agent, and follows the selection. With `FUGUE_DECK_RENDER_DIR` set, also saves how it looks
/// scrolled to its top and bottom, and the favourites with a starred Cursor model.
@MainActor
final class DeckModelPickerRailTests: XCTestCase {
    /// Every agent Deck has, installed on this Mac as its server's catalog says; Cursor with models.
    private func store(agent: DeckAgentPreset) throws -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.favoriteModelKeys = DeckStore.migratedFavoriteModelKeys([
            "Claude Code::opus", "Grok Build::gemini-4-neon", "Grok Build::gpt-6.2-sol"
        ])
        let json = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"opus","label":"Opus","efforts":["high"],"is_default":true},{"id":"sonnet","label":"Sonnet","efforts":["high"]}]},
          {"id":"codex","display_name":"Codex","installed":true},
          {"id":"traex","display_name":"TRAE","installed":true},
          {"id":"agy","display_name":"Antigravity","installed":true},
          {"id":"cursor","display_name":"Cursor","installed":true,
           "models":[{"id":"auto","label":"Auto","efforts":[],"is_default":true},{"id":"gemini-4-neon","label":"Gemini 4 Neon","efforts":[]},{"id":"gpt-6.2-sol","label":"GPT 6.2 Sol","efforts":[]}]},
          {"id":"opencode","display_name":"OpenCode","installed":true},
          {"id":"pi","display_name":"Pi","installed":true,"models":[]},
          {"id":"grok","display_name":"Grok Build","installed":true}
        ]}
        """#
        store.agentCatalogByHost[DeckHostConfig.localMac.id] = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/me/repos/Fugue", agent: agent)
        return store
    }

    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for w in windows { w.orderOut(nil); w.contentView = nil }
        windows = []
    }

    private func host<V: View>(_ view: V, size: NSSize, dark: Bool = false) -> NSHostingView<V> {
        NSApplication.shared.setActivationPolicy(.accessory)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        // Borderless: a titled window is moved onto the screen, where the pointer may hover it.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        windows.append(window)
        pump(hosting, 0.8)
        return hosting
    }

    private func pump(_ view: NSView, _ t: TimeInterval = 0.3) {
        let deadline = Date().addingTimeInterval(t)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            view.layoutSubtreeIfNeeded()
        }
    }

    /// The rail's scroll view: the narrow one at the picker's left.
    private func rail(_ root: NSView) -> NSScrollView? {
        var found: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let sv = v as? NSScrollView { found.append(sv) }
            v.subviews.forEach(collect)
        }
        collect(root)
        return found.filter { $0.bounds.width <= 60 }.min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    }

    /// How far the rail is scrolled, and how far it can be.
    private func offset(_ sv: NSScrollView) -> (y: CGFloat, max: CGFloat) {
        let doc = sv.documentView?.frame.height ?? 0
        let visible = sv.contentView.bounds
        // Flipped or not, the distance from the content's top.
        let y = sv.contentView.isFlipped ? visible.minY : doc - visible.maxY
        return (y, max(0, doc - visible.height))
    }

    func testTheRailScrollsToTheComposersAgentAndFollowsTheSelection() throws {
        let store = try store(agent: .cursor)
        XCTAssertEqual(store.listedAgents, [.claude, .codex, .trae, .agy, .cursor], "no tile for Grok Build, OpenCode or Pi")
        let hosting = host(DeckModelPickerPopover(store: store, palette: .light, columnsHeight: 148), size: NSSize(width: 560, height: 228))
        let sv = try XCTUnwrap(rail(hosting))
        let opened = offset(sv)
        XCTAssertGreaterThan(opened.max, 60, "five agents overflow a 148 pt rail")
        XCTAssertEqual(opened.y, opened.max, accuracy: 1, "opened on Cursor, the last tile: scrolled to the end")

        // The composer's agent changes (a pick elsewhere): the rail brings it into view, no
        // further than its cell with the rail's 8 pt inset. Claude's cell starts 51 pt down
        // (8 pt inset, the 32 pt favourites cell, the divider with 5 pt either side).
        store.selectProviderModel(agent: .claude, modelID: "opus")
        pump(hosting, 0.6)
        XCTAssertEqual(offset(sv).y, 51 - 8, accuracy: 1, "Claude, the first agent: in view, 8 pt under the top")

        store.selectProviderModel(agent: .trae, modelID: "")
        pump(hosting, 0.6)
        XCTAssertEqual(offset(sv).y, 51 - 8, accuracy: 1, "TRAE, already in view: the rail stays")
        store.selectProviderModel(agent: .cursor, modelID: "auto")
        pump(hosting, 0.6)
        XCTAssertEqual(offset(sv).y, opened.max, accuracy: 1, "Cursor again: down to the end")

        // At full height every agent fits: nothing to scroll.
        let full = host(DeckModelPickerPopover(store: try self.store(agent: .cursor), palette: .light), size: NSSize(width: 560, height: 400))
        let fullRail = try XCTUnwrap(rail(full))
        XCTAssertEqual(offset(fullRail).max, 0, accuracy: 1, "five agents fit 320 pt")
    }

    func testRenderPickerRail() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        let cases: [(String, DeckAgentPreset, CGFloat, Bool)] = [
            ("rail-top", .claude, 148, false),
            ("rail-bottom", .cursor, 148, false),
            ("rail-full", .cursor, 320, false),
            ("rail-favourites", .cursor, 320, true)
        ]
        for (name, agent, height, favourites) in cases {
            for dark in [false, true] {
                let store = try store(agent: agent)
                store.isDarkMode = dark
                let palette: DeckPalette = dark ? .dark : .light
                let size = NSSize(width: 600, height: height + 80)
                let root = DeckModelPickerPopover(store: store, palette: palette, columnsHeight: height)
                    .padding(20)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(palette.canvasBg)
                let hosting = host(root, size: size, dark: dark)
                if favourites {
                    // The favourites cell: the rail's first, 8 pt under the picker's top.
                    let p = hosting.convert(NSPoint(x: 20 + 23, y: 20 + 8 + 16), to: nil)
                    let window = try XCTUnwrap(hosting.window)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        window.sendEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
                    }
                    pump(hosting, 0.5)
                }
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("picker-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
