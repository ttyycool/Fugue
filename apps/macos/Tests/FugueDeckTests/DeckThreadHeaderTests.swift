import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Deck's header over the conversation, laid out as Fugue's pane header: the agent's tile, the
/// title and the path, nothing else (the session, agent and host move to the tooltip).
@MainActor
final class DeckThreadHeaderTests: XCTestCase {
    static let home = NSHomeDirectory()

    /// A store showing one Fugue tab running `program` in `cwd`, on this Mac or on a remote host
    /// (`fugueHost` / `directHost`: every remote host is one Deck reaches itself now).
    static func store(program: String, title: String, cwd: String, label: String = "",
                      fugueHost: String? = nil, directHost: String? = nil) -> DeckStore {
        let directHost = directHost ?? fugueHost
        let store = DeckStore(autoStart: false)
        let block = DeckBlockSnapshot(
            block_id: "block:b", window_id: "window:w", session_id: "session:s", title: title, label: nil,
            program_name: program, cwd: cwd, cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let window = DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: label, focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: "session:s", label: "新工具", cwd: cwd, active_window_id: window.window_id, revision: 1,
                                          windows: [window])
        let hostID: String
        if let directHost {
            var runtime = DeckHostRuntime(config: DeckHostConfig(id: "direct", name: directHost, isLocal: false, url: "http://127.0.0.1:1", token: ""))
            runtime.sessions = [session]
            runtime.allSessions = [session]
            runtime.isConnected = true
            store.hosts.append(runtime)
            hostID = "direct"
        } else {
            let index = store.hosts.firstIndex { $0.config.isLocal }!
            store.hosts[index].sessions = [session]
            store.hosts[index].allSessions = [session]
            store.hosts[index].isConnected = true
            hostID = store.hosts[index].id
        }
        store.selectThread(hostID: hostID, sessionID: "session:s", windowID: "window:w")
        return store
    }

    // MARK: - The path

    func testThePathAbbreviatesHomeAsTheTerminalDoes() {
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: Self.home + "/repos/demo-photo-viewer", title: "Claude Agy Review", remoteHost: nil),
                       "~/repos/demo-photo-viewer")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: Self.home, title: "zsh", remoteHost: nil), "~")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "/tmp/x", title: "zsh", remoteHost: nil), "/tmp/x")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "  ", title: "zsh", remoteHost: nil), "")
    }

    func testAPathTheTitleAlreadySaysIsNotRepeated() {
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: Self.home + "/repos/Fugue", title: "~/repos/Fugue", remoteHost: nil), "")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "/tmp/x", title: "/tmp/x", remoteHost: nil), "")
    }

    func testARemoteTabSaysItsHostBeforeThePathWithTheHostsHome() {
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "/home/dev/repo", title: "Claude Code", remoteHost: "DevBox"), "DevBox:~/repo")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "/root", title: "zsh", remoteHost: "DevBox"), "DevBox:~")
        XCTAssertEqual(DeckThreadHeaderContent.displayPath(cwd: "", title: "zsh", remoteHost: "DevBox"), "DevBox")
    }

    // MARK: - Title and path widths

    func testTheTitleTakesAtMostSixtyPercentAndThePathTheRest() {
        // Room for both: each its own width.
        var w = DeckThreadHeaderTitleLayout.widths(available: 500, title: 120, path: 150, spacing: 7)
        XCTAssertEqual(w.title, 120); XCTAssertEqual(w.path, 150)
        // A long title stops at 60 %, the path gets what is left.
        w = DeckThreadHeaderTitleLayout.widths(available: 300, title: 400, path: 400, spacing: 7)
        XCTAssertEqual(w.title, 180); XCTAssertEqual(w.path, 113)
        // A title past 60 % of the room keeps its width while both fit.
        w = DeckThreadHeaderTitleLayout.widths(available: 300, title: 200, path: 90, spacing: 7)
        XCTAssertEqual(w.title, 200); XCTAssertEqual(w.path, 90)
        // Without a path the title may use the whole room.
        w = DeckThreadHeaderTitleLayout.widths(available: 300, title: 400, path: nil, spacing: 7)
        XCTAssertEqual(w.title, 300); XCTAssertEqual(w.path, 0)
    }

    // MARK: - What a tab shows

    func testAnAgentTabShowsItsTileTitleAndPathAndTheRestInTheTooltip() {
        let cases: [(program: String, title: String, agent: String)] = [
            ("claude", "Claude Code", "Claude Code"),
            ("codex", "Codex", "Codex"),
            ("cursor-agent", "Cursor Agent", "Cursor"),
        ]
        for c in cases {
            let store = Self.store(program: c.program, title: c.title, cwd: Self.home + "/repos/Fugue", label: "issue-fix")
            let content = DeckThreadHeaderContent(store: store)
            XCTAssertEqual(content.kind, .thread)
            XCTAssertEqual(content.icon, .agent(c.agent), c.program)
            XCTAssertNotNil(DeckAgentBrand(agentName: c.agent), "\(c.program) gets its coloured brand tile")
            // The terminal's tab tile for the tab's program, as the sidebar row draws it.
            XCTAssertEqual(content.tileProgram, c.program)
            XCTAssertNotNil(DeckProgramTile.tile(for: content.tileProgram, side: 18, dark: false), c.program)
            XCTAssertEqual(content.title, "issue-fix")
            XCTAssertEqual(content.path, "~/repos/Fugue")
            // What the removed breadcrumb and agent pill said is in the tooltip.
            XCTAssertTrue(content.help.contains("\(c.agent) · 新工具"), content.help)
            XCTAssertTrue(content.help.contains(Self.home + "/repos/Fugue"), content.help)
        }
    }

    func testAShellTabShowsTheTerminalTile() {
        let store = Self.store(program: "zsh", title: "zsh", cwd: Self.home + "/Downloads")
        let content = DeckThreadHeaderContent(store: store)
        guard case .agent(let name) = content.icon else { return XCTFail("\(content.icon)") }
        XCTAssertNil(DeckAgentBrand(agentName: name), "a shell draws the terminal tile")
        XCTAssertEqual(content.tileProgram, "zsh", "the shell's own tile, as its sidebar row and tab")
        XCTAssertEqual(content.kind, .thread)
        XCTAssertEqual(content.title, "zsh")
        XCTAssertEqual(content.path, "~/Downloads")
    }

    func testATabOnFuguesRemoteHostNamesItsHostInThePathAndTooltip() {
        let store = Self.store(program: "claude", title: "Claude Code", cwd: "/home/dev/repo", label: "fix", fugueHost: "DevBox")
        let content = DeckThreadHeaderContent(store: store)
        XCTAssertEqual(content.path, "DevBox:~/repo")
        XCTAssertTrue(content.help.contains("Claude Code · 新工具 · DevBox"), content.help)
        XCTAssertTrue(content.help.contains("DevBox:/home/dev/repo"), content.help)
    }

    func testATabOnADirectRemoteHostNamesItsHost() {
        let store = Self.store(program: "codex", title: "Codex", cwd: "/home/dev/app", label: "x", directHost: "Box")
        let content = DeckThreadHeaderContent(store: store)
        XCTAssertEqual(content.path, "Box:~/app")
    }

    func testANewTabShowsItsTitleAndFolderWithAPendingTile() {
        let store = DeckStore(autoStart: false)
        let tab = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: Self.home + "/repos/Fugue").tab
        let content = DeckThreadHeaderContent(store: store)
        XCTAssertEqual(content.kind, .pending(id: tab.id))
        XCTAssertEqual(content.icon, .pending)
        XCTAssertEqual(content.title, tab.title)
        XCTAssertEqual(content.path, "~/repos/Fugue")
    }

    func testTheDraftPageShowsTheComposersAgentTile() {
        let store = DeckStore(autoStart: false)
        let content = DeckThreadHeaderContent(store: store)
        XCTAssertEqual(content.kind, .draft)
        XCTAssertEqual(content.title, "新建对话")
        XCTAssertEqual(content.icon, .preset(store.effectiveComposerAgent))
        XCTAssertEqual(content.tileProgram, store.effectiveComposerAgent.command?.first)
    }

    // MARK: - The drawn header

    /// The band is the terminal's pane header in its sidebar layout: 8 pt of title bar, a 36 pt
    /// row, its content centred 1 pt above the row's middle, on the line of the traffic lights and
    /// the sidebar's toolbar (25 pt down); the columns' content starts 44 pt down.
    func testTheHeaderRowIsTheTerminalsPaneHeaderRow() {
        XCTAssertEqual(DeckWindowChromeGeometry.headerHeight, 36)
        XCTAssertEqual(DeckWindowChromeGeometry.headerTop, 8)
        XCTAssertEqual(DeckWindowChromeGeometry.headerCenterY, DeckWindowChromeGeometry.controlsCenter.y)
        XCTAssertEqual(DeckWindowChromeGeometry.controlsCenter, NSPoint(x: 25, y: 25), "the traffic lights stay where the terminal puts them")
        XCTAssertEqual(DeckPalette.topChromeHeight, DeckWindowChromeGeometry.headerBottom)
        XCTAssertEqual(DeckPalette.topChromeHeight, 44)
        // The sidebar's list starts under the band, as the terminal's does (49 pt).
        XCTAssertGreaterThan(DeckWindowChromeGeometry.sectionTop, DeckPalette.topChromeHeight)
    }

    /// Rendered: the tile is centred 25 pt down, the hairline is the band's last point, and nothing
    /// else draws a line in it.
    func testTheRenderedRowIsCentredOnTheTrafficLightsLine() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = Self.store(program: "claude", title: "Claude Code", cwd: Self.home + "/repos/Fugue", label: "issue-1234567890-fix")
        store.sidebarVisible = true
        let rep = try Self.render(store: store, palette: .light, width: 900)
        XCTAssertEqual(rep.pixelsHigh, 88)
        let background = Self.pixel(rep, 2, 2)
        // The tile's rows, in the column through its middle.
        let x = Int((DeckThreadHeaderMetrics.leading + DeckThreadHeaderMetrics.iconSide / 2) * 2)
        let rows = (0..<84).filter { Self.distance(Self.pixel(rep, x, $0), background) > 40 }
        let first = try XCTUnwrap(rows.first), last = try XCTUnwrap(rows.last)
        XCTAssertEqual(Double(first + last + 1) / 4, 25, accuracy: 0.5, "tile rows \(first)...\(last)")
        // The terminal's program tile: wider than tall, its rounded rect as `DeckProgramTile.layout`.
        let tileHeight = DeckProgramTile.layout(side: DeckThreadHeaderMetrics.iconSide).tile.height
        XCTAssertEqual(Double(last - first + 1) / 2, Double(tileHeight), accuracy: 2.5, "the tile, give or take its soft edge")
        // The hairline: the last point (two pixel rows), across the row; nothing above it but the row.
        for y in 86..<88 { XCTAssertGreaterThan(Self.distance(Self.pixel(rep, 600, y), background), 3, "hairline row \(y)") }
        for y in 0..<86 { XCTAssertEqual(Self.distance(Self.pixel(rep, 600, y), background), 0, "no line at \(y)") }
    }

    /// The inspector's Changes / Files row sits on the same row: its tabs centred 25 pt down,
    /// its hairline on the header's.
    func testTheInspectorsTabRowIsOnTheHeadersRow() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        let size = NSSize(width: 400, height: 500)
        let hosting = NSHostingView(rootView: DeckInspectorView(store: store, palette: .light).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let background = Self.pixel(rep, 2, 2)
        // The tab track, through its leading part (10 pt in, then 4 pt into it).
        let rows = (0..<84).filter { Self.distance(Self.pixel(rep, 28, $0), background) > 2 }
        let first = try XCTUnwrap(rows.first), last = try XCTUnwrap(rows.last)
        XCTAssertEqual(Double(first + last + 1) / 4, Double(DeckWindowChromeGeometry.headerCenterY), accuracy: 0.5, "track rows \(first)...\(last)")
        XCTAssertGreaterThanOrEqual(first, Int(DeckWindowChromeGeometry.headerTop * 2), "inside the row")
        let x = Int(size.width) // the middle, clear of the tabs and the buttons
        for y in 86..<88 { XCTAssertGreaterThan(Self.distance(Self.pixel(rep, x, y), background), 3, "hairline row \(y)") }
        for y in 0..<86 { XCTAssertEqual(Self.distance(Self.pixel(rep, x, y), background), 0, "no line at \(y)") }
    }

    /// The header's actions are the terminal's 22 pt pane-header actions, the last 7 pt in.
    func testThePanelToggleIsAPaneHeaderAction() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = Self.store(program: "claude", title: "Claude Code", cwd: Self.home + "/repos/Fugue", label: "x")
        store.inspectorVisible = false
        XCTAssertTrue(store.hasActiveThread)
        let rep = try Self.render(store: store, palette: .light, width: 600)
        let background = Self.pixel(rep, 2, 2)
        // The toggle's glyph: ink only within its 22 pt square, 7 pt from the right, centred 25 pt down.
        var ink: [(Int, Int)] = []
        for x in (rep.pixelsWide - 80)..<rep.pixelsWide {
            for y in 0..<84 where Self.distance(Self.pixel(rep, x, y), background) > 20 { ink.append((x, y)) }
        }
        let xs = ink.map(\.0), ys = ink.map(\.1)
        let minX = try XCTUnwrap(xs.min()), maxX = try XCTUnwrap(xs.max())
        let minY = try XCTUnwrap(ys.min()), maxY = try XCTUnwrap(ys.max())
        let right = CGFloat(rep.pixelsWide) / 2 - DeckThreadHeaderMetrics.actionTrailing
        XCTAssertGreaterThanOrEqual(CGFloat(minX) / 2, right - DeckThreadHeaderMetrics.actionSide)
        XCTAssertLessThanOrEqual(CGFloat(maxX + 1) / 2, right)
        XCTAssertEqual(Double(minX + maxX + 1) / 4, Double(right - DeckThreadHeaderMetrics.actionSide / 2), accuracy: 1)
        XCTAssertEqual(Double(minY + maxY + 1) / 4, 25, accuracy: 1)
    }

    /// The header draws its row in the terminal's pane-header band, and no longer the agent pill
    /// or the session breadcrumb: rendered with and without them, only the title and path are
    /// laid out (the row's ink ends where the path ends).
    func testTheHeaderDrawsOnlyTheTileTitleAndPath() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = Self.store(program: "claude", title: "Claude Code", cwd: Self.home + "/repos/Fugue", label: "issue-1234567890-fix")
        store.sidebarVisible = true
        store.inspectorVisible = false
        let rep = try Self.render(store: store, palette: .light, width: 900)
        XCTAssertEqual(rep.pixelsHigh, Int(DeckPalette.topChromeHeight * 2))
        // Ink columns in the content row (above the 1 pt bottom border), left of the trailing toggle.
        let background = Self.pixel(rep, 2, 2)
        var lastInk = 0
        for x in 0..<(rep.pixelsWide - 200) {
            for y in 20..<80 where Self.distance(Self.pixel(rep, x, y), background) > 40 { lastInk = x; break }
        }
        let title = ("issue-1234567890-fix" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        let path = ("~/repos/Fugue" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        let expectedEnd = (DeckThreadHeaderMetrics.leading + DeckThreadHeaderMetrics.iconSide + 7 + title + 7 + path) * 2
        XCTAssertEqual(Double(lastInk), Double(expectedEnd), accuracy: 8, "ink ends with the path: no agent pill after it")
        // The icon is the coloured Claude tile: its middle is warm (orange), not grey.
        let tile = Self.pixel(rep, Int((DeckThreadHeaderMetrics.leading + 3) * 2), 50)
        XCTAssertGreaterThan(tile[0] - tile[2], 60, "orange tile, got \(tile)")
    }

    static func render(store: DeckStore, palette: DeckPalette, width: CGFloat) throws -> NSBitmapImageRep {
        let size = NSSize(width: width, height: DeckPalette.topChromeHeight)
        let root = DeckThreadHeaderView(store: store, palette: palette).frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    static func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return Array(p.prefix(3))
    }

    static func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }
}

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's header for a Claude, Codex, Cursor, plain
/// shell and remote-host tab, light and dark, to compare with Fugue's pane header
/// (`PaneHeaderRenderProbeTests` in FugueTests renders the same tabs). A visual check.
@MainActor
final class DeckThreadHeaderRenderProbeTests: XCTestCase {
    func testRenderHeaders() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let home = NSHomeDirectory()
        let cases: [(name: String, store: () -> DeckStore)] = [
            ("claude", { DeckThreadHeaderTests.store(program: "claude", title: "Claude Code", cwd: home + "/repos/demo-photo-viewer", label: "Claude Agy Review") }),
            ("codex", { DeckThreadHeaderTests.store(program: "codex", title: "Codex", cwd: home + "/repos/Fugue", label: "issue-1234567890-fix") }),
            ("cursor", { DeckThreadHeaderTests.store(program: "cursor-agent", title: "Cursor Agent", cwd: home + "/repos/photo-studio", label: "Repo Function") }),
            ("shell", { DeckThreadHeaderTests.store(program: "zsh", title: "zsh", cwd: home + "/Downloads") }),
            ("remote", { DeckThreadHeaderTests.store(program: "claude", title: "Claude Code", cwd: "/home/devbox/repos/builder", label: "夜间构建", fugueHost: "DevBox") }),
        ]
        for c in cases {
            for dark in [false, true] {
                let store = c.store()
                store.sidebarVisible = true
                let rep = try DeckThreadHeaderTests.render(store: store, palette: dark ? .dark : .light, width: 700)
                try rep.representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("deck-header-\(c.name)-\(dark ? "dark" : "light").png"))
            }
            // Narrow: the title and path truncate as the terminal's do.
            let narrow = try DeckThreadHeaderTests.render(store: c.store(), palette: .light, width: 300)
            try narrow.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("deck-header-\(c.name)-narrow.png"))
        }
    }

    /// The header in the window, beside the sidebar's toolbar row and the inspector's tab row
    /// (demo data), light and dark, with the sidebar shown and hidden, and a new tab's header.
    func testRenderHeaderInTheWindow() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            for (sidebar, pending) in [(true, false), (false, false), (true, true)] {
                let store = DeckStore(autoStart: false)
                store.loadDemoShowcase()
                store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
                if pending { _ = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: NSHomeDirectory() + "/repos/Fugue") }
                store.isDarkMode = dark
                store.sidebarVisible = sidebar
                store.inspectorVisible = !pending
                let palette: DeckPalette = dark ? .dark : .light
                let size = NSSize(width: 1400, height: 260)
                let root = DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .frame(width: size.width, height: size.height)
                let hosting = NSHostingView(rootView: root)
                hosting.frame = NSRect(origin: .zero, size: size)
                // Deck's own window (`FugueDeckApp`), drawn with its frame so the traffic lights show.
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                      backing: .buffered, defer: false)
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = hosting
                window.orderFrontRegardless()
                defer { window.orderOut(nil); window.contentView = nil }
                let deadline = Date().addingTimeInterval(1.0)
                while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
                let frameView = hosting.superview ?? hosting
                let rep = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("deck-window-\(dark ? "dark" : "light")\(sidebar ? "" : "-nosidebar")\(pending ? "-newtab" : "").png"))
            }
        }
    }
}
