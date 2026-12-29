import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Deck's sidebar in a window, offscreen, dragged with mouse events as AppKit delivers them, on
/// a real fugue-server: a click still selects, a drag along the session reorders it on the
/// server, a drag into another session moves the tab there at the slot, under the last session
/// it starts a new session, and a release outside the sidebar changes nothing. A second
/// Deck on the same server follows every move from the server's events, as Fugue and the web
/// page do. (Esc, which comes through a local event monitor that an XCTest process without a
/// running NSApplication never calls, is `DeckTabDragControllerTests`'.)
@MainActor
final class DeckTabDragHostingTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    private var window: NSWindow!
    private var size = NSSize(width: 264, height: 600)

    /// The sidebar's window, off every screen.
    private func offscreenWindow(_ hosting: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        return window
    }

    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            // The display refresh's layout pass, where SwiftUI takes in a gesture's events and
            // redraws: a window off every screen never gets one by itself.
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    /// A point of the sidebar (top-left origin) as the window takes it.
    private func windowPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: size.height - y) }

    private func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
        let event = NSEvent.mouseEvent(with: type, location: windowPoint(x, y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        window.sendEvent(event)
        spin(0.02)
    }

    /// Press at `from`, move in steps to each of `through`, release at the last unless `release` is false.
    private func drag(from: CGPoint, through points: [CGPoint], release: Bool = true) {
        send(.leftMouseDown, from.x, from.y)
        var last = from
        for point in points {
            for step in 1...6 {
                let t = CGFloat(step) / 6
                send(.leftMouseDragged, last.x + (point.x - last.x) * t, last.y + (point.y - last.y) * t)
            }
            last = point
        }
        spin(0.1)
        if release { send(.leftMouseUp, last.x, last.y) }
    }

    /// The list's y of each row, as the sidebar lays out one host with no header: each session a
    /// 26 pt header and 32 pt rows, sessions 6 pt apart.
    private func rowCenters(_ store: DeckStore) -> [String: CGFloat] {
        var y = DeckWindowChromeGeometry.sectionTop
        var centers: [String: CGFloat] = [:]
        for (index, session) in (store.hosts.first?.sessions ?? []).enumerated() {
            if index > 0 { y += DeckSidebarGeometry.groupGap }
            y += DeckSidebarGeometry.groupHeaderHeight
            for win in session.windows {
                centers[win.displayLabel] = y + DeckSidebarGeometry.rowHeight / 2
                y += DeckSidebarGeometry.rowHeight
            }
        }
        centers["__bottom__"] = y
        return centers
    }

    private func labels(_ client: DeckServerClient) async throws -> [[String]] {
        try await client.fetchState().sessions.map { $0.windows.map { $0.label ?? "" } }
    }

    private func shownLabels(_ store: DeckStore) -> [[String]] {
        (store.hosts.first?.sessions ?? []).map { $0.windows.map(\.displayLabel) }
    }

    func testDraggingTabRowsWithTheMouse() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try Server.startServer()
        defer { server.stop() }
        let stubDir = NSTemporaryDirectory() + "deck-drag-stub-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: stubDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: stubDir) }
        try FileManager.default.createSymbolicLink(atPath: stubDir + "/claude", withDestinationPath: "/bin/sleep")
        let command = Server.rawInput([stubDir + "/claude", "600"])
        let raw = try await Server.connectedClient(server)
        defer { raw.disconnect() }
        for (label, tabs) in [("SHOP", ["one", "two", "three"]), ("Fugue", ["four"])] {
            let created = try await raw.createSession(label: label, cwd: "/tmp", command: command)
            if let first = created.initialWindowID { try await raw.renameWindow(windowID: first, label: tabs[0]) }
            for tab in tabs.dropFirst() { _ = try await raw.newWindow(sessionID: created.sessionID, cwd: "/tmp", label: tab, command: command) }
        }

        func connectedStore() async throws -> DeckStore {
            let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
            store.deckIsInFront = { false }
            await store.connectHost(id: DeckHostConfig.localMac.id)
            try await Server.waitUntil("the sessions") {
                await store.refreshHostState(id: DeckHostConfig.localMac.id)
                return self.shownLabels(store) == [["one", "two", "three"], ["four"]]
            }
            return store
        }
        let store = try await connectedStore()
        defer { store.shutdownAllTransports() }
        // Another client of the same server: it hears of each move from the server's events.
        let other = try await connectedStore()
        defer { other.shutdownAllTransports() }

        let hosting = NSHostingView(rootView: DeckSidebarView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window = offscreenWindow(hosting)
        defer { window.orderOut(nil); window.contentView = nil }
        spin(0.6)

        // A click selects, as before.
        var rows = rowCenters(store)
        send(.leftMouseDown, 120, rows["three"]!)
        send(.leftMouseUp, 120, rows["three"]!)
        try await Server.waitUntil("the clicked row selected") {
            store.hosts.first?.sessions.first?.windows.first { $0.window_id == store.selectedWindowID }?.displayLabel == "three"
        }

        // Along the session: "one" 40 pt down, past the midpoint with "two".
        drag(from: CGPoint(x: 120, y: rows["one"]!), through: [CGPoint(x: 124, y: rows["one"]! + 40)])
        try await Server.waitUntil("reordered on the server") { try await self.labels(raw) == [["two", "one", "three"], ["four"]] }
        try await Server.waitUntil("this Deck shows it") { self.shownLabels(store) == [["two", "one", "three"], ["four"]] }
        try await Server.waitUntil("the other Deck follows") { self.shownLabels(other) == [["two", "one", "three"], ["four"]] }

        // Into the other session, over the upper half of its row: before "four".
        spin(0.4)
        rows = rowCenters(store)
        drag(from: CGPoint(x: 120, y: rows["three"]!), through: [CGPoint(x: 130, y: rows["four"]! - 6)])
        try await Server.waitUntil("moved into Fugue before four") { try await self.labels(raw) == [["two", "one"], ["three", "four"]] }
        try await Server.waitUntil("the other Deck follows the move") { self.shownLabels(other) == [["two", "one"], ["three", "four"]] }

        // A release outside the sidebar puts it back.
        spin(0.4)
        rows = rowCenters(store)
        drag(from: CGPoint(x: 120, y: rows["two"]!), through: [CGPoint(x: 120, y: rows["one"]! + 10), CGPoint(x: size.width + 40, y: rows["one"]! + 10)])
        spin(0.8)
        let unchanged = try await labels(raw)
        XCTAssertEqual(unchanged, [["two", "one"], ["three", "four"]])

        // Under the last session: a new session with the tab.
        rows = rowCenters(store)
        drag(from: CGPoint(x: 120, y: rows["one"]!), through: [CGPoint(x: 120, y: rows["__bottom__"]! + 20)])
        try await Server.waitUntil("a new session with one") { try await self.labels(raw) == [["two"], ["three", "four"], ["one"]] }
        try await Server.waitUntil("the other Deck lists it") { self.shownLabels(other).count == 3 }
    }

    /// While the mouse is still down the drag is live: the row lifts, the capsule follows each
    /// move and the other row makes room, then a release outside the sidebar puts it back and a
    /// click still selects. The row is a `Button`; with the drag as a plain `.gesture` on it the
    /// button held every mouse event until the release, and SwiftUI then replayed the whole drag
    /// at once (no feedback, then a jump: the user's report of 2026-12-16).
    func testTheDragIsLiveBeforeTheRelease() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = try DeckSidebarHostSpacingRenderProbeTests.hostStore()
        defer { store.shutdownAllTransports() }
        let drag = DeckTabDragController()
        let hosting = NSHostingView(rootView: DeckSidebarView(store: store, palette: .light, onNewThread: { _, _, _ in },
                                                              onAddRemoteHost: {}, tabDrag: drag)
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window = offscreenWindow(hosting)
        defer { window.orderOut(nil); window.contentView = nil }
        spin(0.6)

        // Window coordinates: the list starts at `sectionTop`; this Mac's header (24), SHOP's
        // header (26), then its rows "one" and "two" (32 pt each).
        let one = DeckWindowChromeGeometry.sectionTop + 24 + 26 + 16, two = one + 32
        send(.leftMouseDown, 120, one)
        var capsuleTops: [CGFloat] = []
        for step in 1...8 {
            send(.leftMouseDragged, 122, one + CGFloat(step) * 5)
            if drag.isDragging { capsuleTops.append(drag.previewFrame.minY) }
        }
        spin(0.1)
        XCTAssertTrue(drag.isDragging, "the row lifts while the mouse is down")
        let local = DeckHostConfig.localMac.id
        XCTAssertEqual(drag.layout?.hidden, [DeckStore.threadKey(hostID: local, sessionID: "session:a", windowID: "window:one")],
                       "the row is drawn as the capsule, not in place")
        XCTAssertGreaterThanOrEqual(capsuleTops.count, 6, "the capsule moves with each pointer move: \(capsuleTops)")
        XCTAssertEqual(capsuleTops, capsuleTops.sorted(), "the capsule goes down with the pointer: \(capsuleTops)")
        XCTAssertGreaterThan((capsuleTops.last ?? 0) - (capsuleTops.first ?? 0), 20)
        // 40 pt down, past the middle of "two": "two" moves up into the slot "one" left, and
        // "one" (drawn as the capsule) takes the slot below.
        XCTAssertEqual(drag.layout?.offsets, [
            DeckStore.threadKey(hostID: local, sessionID: "session:a", windowID: "window:one"): 32,
            DeckStore.threadKey(hostID: local, sessionID: "session:a", windowID: "window:two"): -32,
        ])

        // Out of the sidebar and released: back, nothing moved.
        send(.leftMouseDragged, size.width + 40, one + 40)
        spin(0.1)
        XCTAssertEqual(drag.layout?.offsets ?? [:], [:])
        send(.leftMouseUp, size.width + 40, one + 40)
        spin(0.5)
        XCTAssertNil(drag.layout)
        XCTAssertFalse(drag.isDragging)
        XCTAssertEqual(store.hosts.first?.sessions.first?.windows.map(\.window_id), ["window:one", "window:two"])

        // A click (no pull) still selects the row.
        send(.leftMouseDown, 120, two)
        send(.leftMouseUp, 120, two)
        spin(0.2)
        XCTAssertEqual(store.selectedWindowID, "window:two")
        XCTAssertNil(drag.layout)
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the sidebar mid-drag (light and dark): along the
    /// session (`deck-drag-reorder-*.png`), over another session (`deck-drag-move-*.png`), and
    /// under this Mac's last session (`deck-drag-new-*.png`). The drag is moved through its
    /// controller, which places the pointer exactly. Skipped otherwise.
    func testRenderDragStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = try DeckSidebarHostSpacingRenderProbeTests.hostStore()
        defer { store.shutdownAllTransports() }
        // List coordinates: this Mac's header (24), SHOP (one, two), Fugue (three), DevBox.
        let one: CGFloat = 24 + 26 + 16, two = one + 32
        let three = 24 + 26 + 64 + 6 + 26 + 16 as CGFloat
        let local = DeckHostConfig.localMac.id
        func content(_ title: String) -> DeckTabDragPreviewContent { DeckTabDragPreviewContent(title: title, programName: "zsh", agentName: "Shell") }
        for dark in [false, true] {
            let drag = DeckTabDragController()
            let hosting = NSHostingView(rootView: DeckSidebarView(store: store, palette: dark ? .dark : .light, onNewThread: { _, _, _ in },
                                                                  onAddRemoteHost: {}, tabDrag: drag)
                .frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            window = offscreenWindow(hosting)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            spin(0.6)
            func capture(_ name: String) throws {
                spin(0.5)
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
            func move(_ window: String, from: CGFloat, to points: [CGPoint]) {
                for point in points {
                    drag.gestureChanged(windowID: window, groupKey: "\(local)::session:a", start: CGPoint(x: 120, y: from),
                                        location: point, preview: content(window == "window:one" ? "one" : "two"))
                    spin(0.03)
                }
            }
            move("window:one", from: one, to: [CGPoint(x: 124, y: one + 20), CGPoint(x: 140, y: one + 40)])
            XCTAssertEqual(drag.layout?.offsets.isEmpty, false)
            try capture("deck-drag-reorder")
            drag.gestureReset()
            spin(0.4)
            move("window:two", from: two, to: [CGPoint(x: 130, y: two + 20), CGPoint(x: 150, y: three - 6)])
            XCTAssertEqual(drag.layout?.target, .session(hostID: local, sessionID: "session:b", index: 0))
            try capture("deck-drag-move")
            drag.gestureReset()
            spin(0.4)
            move("window:one", from: one, to: [CGPoint(x: 124, y: one + 40), CGPoint(x: 130, y: three + 33)])
            XCTAssertEqual(drag.layout?.target, .newSession(hostID: local))
            try capture("deck-drag-new")
            drag.gestureReset()
            spin(0.4)
            XCTAssertNil(drag.layout)
            window.orderOut(nil)
            window.contentView = nil
        }
    }
}
