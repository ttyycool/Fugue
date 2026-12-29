import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Session (group) reordering in Deck's sidebar: drag geometry, host scoping, hidden shell
/// sessions skipped by both drag and right-click Move Session Up/Down, view-local controller
/// invalidation, and real AppKit mouse events in an offscreen hosting view.
final class DeckSessionDragTests: XCTestCase {
    private func fixtureGroupsAndFrames() -> ([DeckSessionDragGroup], [String: CGRect]) {
        //此 Mac: A (header 26 + 2 rows 64 = 90), B (header 26 + 1 row 32 = 58), C (header 26 + 1 row 32 = 58)
        // DevBox: R1 (58), R2 (58)
        let groups = [
            DeckSessionDragGroup(hostID: "mac", sessionID: "a"),
            DeckSessionDragGroup(hostID: "mac", sessionID: "b"),
            DeckSessionDragGroup(hostID: "mac", sessionID: "c"),
            DeckSessionDragGroup(hostID: "devbox", sessionID: "r1"),
            DeckSessionDragGroup(hostID: "devbox", sessionID: "r2"),
        ]
        let frames: [String: CGRect] = [
            "mac::a": CGRect(x: 0, y: 24, width: 264, height: 90),
            "mac::b": CGRect(x: 0, y: 120, width: 264, height: 58),
            "mac::c": CGRect(x: 0, y: 184, width: 264, height: 58),
            "devbox::r1": CGRect(x: 0, y: 276, width: 264, height: 58),
            "devbox::r2": CGRect(x: 0, y: 340, width: 264, height: 58),
        ]
        return (groups, frames)
    }

    func testDraggingDownAndUpReordersAtNeighbourMidpoints() throws {
        let (groups, frames) = fixtureGroupsAndFrames()
        // Drag A (height 90, minY 24) down: B's midY is 149, so leading edge (top + 90) crosses 149 when dy > 35.
        let startA = CGPoint(x: 80, y: 37)
        var state = try XCTUnwrap(DeckSessionDragState(groupKey: "mac::a", groups: groups, frames: frames, at: startA))
        state.move(to: CGPoint(x: 80, y: startA.y + 20))
        XCTAssertTrue(state.dragging)
        XCTAssertEqual(state.order, ["mac::a", "mac::b", "mac::c"], "before B's midpoint")
        XCTAssertEqual(state.outcome, .cancel)

        state.move(to: CGPoint(x: 80, y: startA.y + 40))
        XCTAssertEqual(state.order, ["mac::b", "mac::a", "mac::c"])
        XCTAssertEqual(state.outcome, .reorder(hostID: "mac", sessionIDs: ["b", "a", "c"]))
        // B slides up to y=24 (-96); A's slot starts at 24 + 58 + 6 = 88 (+64 from 24); C stays at 184 (88 + 90 + 6 = 184).
        XCTAssertEqual(state.siblingOffsets, ["mac::b": -96])
        XCTAssertEqual(state.draggedSlotOffset, 64)

        // Past C's midpoint (213): top + 90 > 213 => dy > 99.
        state.move(to: CGPoint(x: 80, y: startA.y + 110))
        XCTAssertEqual(state.order, ["mac::b", "mac::c", "mac::a"])
        XCTAssertEqual(state.outcome, .reorder(hostID: "mac", sessionIDs: ["b", "c", "a"]))
        XCTAssertEqual(state.siblingOffsets, ["mac::b": -96, "mac::c": -96])
        XCTAssertEqual(state.draggedSlotOffset, 128)

        // Drag C (minY 184) up past A's midpoint (69): top < 69 => dy < -115.
        let startC = CGPoint(x: 80, y: 197)
        var up = try XCTUnwrap(DeckSessionDragState(groupKey: "mac::c", groups: groups, frames: frames, at: startC))
        up.move(to: CGPoint(x: 80, y: startC.y - 120))
        XCTAssertEqual(up.order, ["mac::c", "mac::a", "mac::b"])
        XCTAssertEqual(up.outcome, .reorder(hostID: "mac", sessionIDs: ["c", "a", "b"]))
        XCTAssertEqual(up.siblingOffsets, ["mac::a": 64, "mac::b": 64])
        XCTAssertEqual(up.draggedSlotOffset, -160)
    }

    func testTinyMoveOrSingleGroupDoesNotStartDrag() throws {
        let (groups, frames) = fixtureGroupsAndFrames()
        let start = CGPoint(x: 80, y: 37)
        var state = try XCTUnwrap(DeckSessionDragState(groupKey: "mac::a", groups: groups, frames: frames, at: start))
        state.move(to: CGPoint(x: 82, y: start.y + 2))
        XCTAssertFalse(state.dragging)
        XCTAssertEqual(state.outcome, .cancel)

        let lone = [DeckSessionDragGroup(hostID: "solo", sessionID: "only")]
        XCTAssertNil(DeckSessionDragState(groupKey: "solo::only", groups: lone, frames: ["solo::only": CGRect(x: 0, y: 0, width: 264, height: 58)], at: start))
    }

    func testGroupsReorderOnlyWithinTheirOwnHostSection() throws {
        let (groups, frames) = fixtureGroupsAndFrames()
        let start = CGPoint(x: 80, y: 289)
        var state = try XCTUnwrap(DeckSessionDragState(groupKey: "devbox::r1", groups: groups, frames: frames, at: start))
        XCTAssertEqual(state.originalOrder, ["devbox::r1", "devbox::r2"])
        // Dragging far upward over local Mac's sessions stays scoped to DevBox.
        state.move(to: CGPoint(x: 80, y: 20))
        XCTAssertEqual(state.order, ["devbox::r1", "devbox::r2"])
        XCTAssertEqual(state.outcome, .cancel)
        // Dragging down past r2's midpoint reorders DevBox only.
        state.move(to: CGPoint(x: 80, y: start.y + 50))
        XCTAssertEqual(state.outcome, .reorder(hostID: "devbox", sessionIDs: ["r2", "r1"]))
    }

    func testCompletedSessionOrderKeepsHiddenShellSessionsInPlace() {
        XCTAssertEqual(
            DeckStore.completedSessionOrder(
                listed: ["b", "a"],
                all: ["shell0", "a", "shell1", "shell2", "b", "shell3"]
            ),
            ["shell0", "b", "shell1", "shell2", "a", "shell3"]
        )
        XCTAssertEqual(
            DeckStore.completedSessionOrder(listed: ["c", "a", "b"], all: ["a", "b", "c"]),
            ["c", "a", "b"]
        )
        // Mismatched id leaves server order untouched.
        XCTAssertEqual(
            DeckStore.completedSessionOrder(listed: ["x", "a"], all: ["a", "b"]),
            ["a", "b"]
        )
    }

    /// Right-click Move Session Up/Down and drag `reorderSessions` operate on the visible sessions
    /// so hidden shell-only sessions between (or above/below) visible groups never swallow a move.
    @MainActor
    func testMoveSessionAndReorderSessionsSkipHiddenShellSessions() async throws {
        let local = DeckHostConfig.localMac.id
        let server = try MockLocalControlServer()
        defer { server.stop() }
        func win(_ id: String, program: String, title: String) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: id, blockID: "block:\(id)",
                  programName: program, title: title, cwd: "/tmp", statusState: nil)
        }
        server.seedSession(id: "session:shell0", label: "ShellTop", windows: [win("s0", program: "zsh", title: "zsh")])
        server.seedSession(id: "session:a", label: "Alpha", windows: [win("a1", program: "claude", title: "Claude Code")])
        server.seedSession(id: "session:shell1", label: "ShellMid", windows: [win("s1", program: "zsh", title: "zsh")])
        server.seedSession(id: "session:b", label: "Beta", windows: [win("b1", program: "codex", title: "Codex")])
        server.seedSession(id: "session:shell2", label: "ShellBot", windows: [win("s2", program: "zsh", title: "zsh")])
        server.setServerAgentMeta(true, agents: [
            "block:a1": ("claude", "Alpha task"),
            "block:b1": ("codex", "Beta task"),
        ])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        await store.refreshHostState(id: local)

        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:a", "session:b"])

        // Alpha is the top visible session (even though ShellTop precedes it on the server).
        let alphaMenu = store.sessionMenuState(hostID: local, sessionID: "session:a")
        XCTAssertTrue(alphaMenu.viaFugue)
        XCTAssertFalse(alphaMenu.canMoveUp, "hidden shell session above must not enable Move Up")
        XCTAssertTrue(alphaMenu.canMoveDown)

        // Beta is the bottom visible session (even though ShellBot follows it on the server).
        let betaMenu = store.sessionMenuState(hostID: local, sessionID: "session:b")
        XCTAssertTrue(betaMenu.canMoveUp)
        XCTAssertFalse(betaMenu.canMoveDown, "hidden shell session below must not enable Move Down")

        // Moving Beta up skips ShellMid in a single step and lands above Alpha.
        await store.moveSession(hostID: local, sessionID: "session:b", step: -1)
        XCTAssertEqual(
            server.serverCalls().last { $0.method == "session.reorder" }?.params["session_ids"] as? [String],
            ["session:shell0", "session:b", "session:shell1", "session:a", "session:shell2"]
        )
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:b", "session:a"])

        // Dragging via reorderSessions moves Alpha back above Beta while keeping hidden shells put.
        await store.reorderSessions(hostID: local, sessionIDs: ["session:a", "session:b"])
        XCTAssertEqual(
            server.serverCalls().last { $0.method == "session.reorder" }?.params["session_ids"] as? [String],
            ["session:shell0", "session:a", "session:shell1", "session:b", "session:shell2"]
        )
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:a", "session:b"])
    }

    /// A remote host keeps the server's session order instead of forcing `Fugue Agents` / `Deck`
    /// back to the top on refresh (which undid moving that session down).
    @MainActor
    func testRemoteHostRefreshPreservesServerSessionOrder() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        func win(_ id: String) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: id, blockID: "block:\(id)",
                  programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: nil)
        }
        server.seedSession(id: "session:alpha", label: "Alpha", windows: [win("a1")])
        server.seedSession(id: "session:deck", label: DeckStore.deckTerminalSessionLabel, windows: [win("d1")])
        server.setServerAgentMeta(true, agents: [
            "block:a1": ("claude", "Alpha task"),
            "block:d1": ("claude", "Deck task"),
        ])

        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-remote-order-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        let remoteID = "remote-order-test"
        let cfg = DeckHostConfig(id: remoteID, name: "DevBox", isLocal: false, url: server.dir + "/server.sock", token: "tok", kind: "unixSocket")
        store.hosts.append(DeckHostRuntime(config: cfg))
        await store.connectHost(id: remoteID)

        await store.refreshHostState(id: remoteID)
        XCTAssertEqual(
            store.hosts.first { $0.id == remoteID }?.sessions.map(\.session_id),
            ["session:alpha", "session:deck"],
            "remote host preserves server order without forcing Fugue Agents to the top"
        )

        await store.moveSession(hostID: remoteID, sessionID: "session:deck", step: -1)
        XCTAssertEqual(
            store.hosts.first { $0.id == remoteID }?.sessions.map(\.session_id),
            ["session:deck", "session:alpha"]
        )
        await store.moveSession(hostID: remoteID, sessionID: "session:deck", step: 1)
        XCTAssertEqual(
            store.hosts.first { $0.id == remoteID }?.sessions.map(\.session_id),
            ["session:alpha", "session:deck"]
        )
    }
}

/// Controller invalidation isolation, Esc cancellation, and single commit on release.
@MainActor
final class DeckSessionDragControllerTests: XCTestCase {
    private func makeController(performed: @escaping (DeckSessionDragOutcome) -> Void) -> DeckSessionDragController {
        let controller = DeckSessionDragController()
        controller.frames = [
            "mac::a": CGRect(x: 0, y: 24, width: 264, height: 90),
            "mac::b": CGRect(x: 0, y: 120, width: 264, height: 58),
            "mac::c": CGRect(x: 0, y: 184, width: 264, height: 58),
        ]
        controller.snapshot = {
            [
                DeckSessionDragGroup(hostID: "mac", sessionID: "a"),
                DeckSessionDragGroup(hostID: "mac", sessionID: "b"),
                DeckSessionDragGroup(hostID: "mac", sessionID: "c"),
            ]
        }
        controller.perform = { performed($0) }
        return controller
    }

    func testPointerMovesWithinOneSlotOnlyUpdateLiftedOffset() {
        final class Box: @unchecked Sendable { var count = 0 }
        let drag = makeController { _ in }
        let layoutChanges = Box(), offsetChanges = Box()
        func trackLayout() {
            withObservationTracking { _ = drag.layout } onChange: { layoutChanges.count += 1; DispatchQueue.main.async { trackLayout() } }
        }
        func trackOffset() {
            withObservationTracking { _ = drag.liftedOffset } onChange: { offsetChanges.count += 1; DispatchQueue.main.async { trackOffset() } }
        }
        let start = CGPoint(x: 80, y: 37)
        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 8))
        trackLayout(); trackOffset()

        for step in 1...20 {
            drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 8 + CGFloat(step) * 0.5))
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        XCTAssertEqual(layoutChanges.count, 0, "moving within one slot does not invalidate sibling groups")
        XCTAssertGreaterThanOrEqual(offsetChanges.count, 1)

        // Crossing B's midpoint updates layout once.
        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 45))
        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 46))
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        XCTAssertEqual(layoutChanges.count, 1)
        XCTAssertEqual(drag.layout?.liftedKey, "mac::a")
        XCTAssertEqual(drag.layout?.offsets["mac::b"], -96)
    }

    func testEscCancelsAndIgnoresRestOfGesture() throws {
        var performed: [DeckSessionDragOutcome] = []
        let drag = makeController { performed.append($0) }
        let start = CGPoint(x: 80, y: 37)
        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 50))
        XCTAssertTrue(drag.isDragging)

        let other = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, characters: "a",
                                                   charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        XCTAssertNotNil(drag.handleKeyDown(other), "non-Esc keys pass through")

        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, characters: "\u{1b}",
                                                 charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertNil(drag.handleKeyDown(esc), "Esc cancels the active session drag")
        XCTAssertFalse(drag.isDragging)
        XCTAssertEqual(drag.layout?.offsets ?? [:], [:])

        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 100))
        XCTAssertFalse(drag.isDragging, "rest of gesture after Esc is ignored")
        drag.gestureEnded(location: CGPoint(x: 80, y: start.y + 100))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(performed, [])
        XCTAssertNil(drag.layout)
    }

    func testReleaseCommitsOnce() {
        var performed: [DeckSessionDragOutcome] = []
        let drag = makeController { performed.append($0) }
        let start = CGPoint(x: 80, y: 37)
        drag.gestureChanged(groupKey: "mac::a", start: start, location: CGPoint(x: 80, y: start.y + 50))
        drag.gestureEnded(location: CGPoint(x: 80, y: start.y + 50))
        drag.gestureReset()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(performed, [.reorder(hostID: "mac", sessionIDs: ["b", "a", "c"])])
        XCTAssertNil(drag.layout)
    }
}

/// Real AppKit mouse events against `DeckSidebarView` in an offscreen window:
/// dragging a session header lifts live before release, reorders on the server on drop,
/// single-clicking still folds/unfolds, and searching/Activity disables dragging.
@MainActor
final class DeckSessionDragHostingTests: XCTestCase {
    private var window: NSWindow!
    private let size = NSSize(width: 264, height: 600)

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
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func windowPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: x, y: size.height - y)
    }

    private func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clickCount: Int = 1) {
        let event = NSEvent.mouseEvent(
            with: type, location: windowPoint(x, y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1
        )!
        window.sendEvent(event)
        spin(0.02)
    }

    func testSessionHeaderDragIsLiveCommitsReorderAndKeepsClickCollapse() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let local = DeckHostConfig.localMac.id
        let server = try MockLocalControlServer()
        defer { server.stop() }
        func win(_ id: String, label: String) -> MockLocalControlServer.WindowEntry {
            .init(id: "window:\(id)", label: label, blockID: "block:\(id)",
                  programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: nil)
        }
        server.seedSession(id: "session:a", label: "Alpha", windows: [win("a1", label: "one"), win("a2", label: "two")])
        server.seedSession(id: "session:b", label: "Beta", windows: [win("b1", label: "three")])
        server.setServerAgentMeta(true, agents: [
            "block:a1": ("claude", "one"),
            "block:a2": ("claude", "two"),
            "block:b1": ("claude", "three"),
        ])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        await store.refreshHostState(id: local)
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:a", "session:b"])

        let sessionDrag = DeckSessionDragController()
        let hosting = NSHostingView(rootView: DeckSidebarView(
            store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {},
            sessionDrag: sessionDrag
        ).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window = offscreenWindow(hosting)
        defer { window.orderOut(nil); window.contentView = nil }
        spin(0.6)

        // Single host (no "此 Mac" header): Alpha header starts at sectionTop (height 26), two rows (64),
        // 6 pt gap, Beta header (26), one row (32).
        let alphaHeaderY = DeckWindowChromeGeometry.sectionTop + 13
        let alphaKey = "\(local)::session:a"
        let betaKey = "\(local)::session:b"

        // Drag Alpha down by 56 pt (leading edge crosses Beta's midpoint) — verify LIVE before mouseUp.
        send(.leftMouseDown, 80, alphaHeaderY)
        var offsetsSeen: [CGFloat] = []
        for step in 1...8 {
            send(.leftMouseDragged, 80, alphaHeaderY + CGFloat(step) * 7)
            if sessionDrag.isDragging { offsetsSeen.append(sessionDrag.liftedOffset) }
        }
        spin(0.1)
        XCTAssertTrue(sessionDrag.isDragging, "session header lifts live while mouse is down")
        XCTAssertEqual(sessionDrag.layout?.liftedKey, alphaKey)
        XCTAssertGreaterThanOrEqual(offsetsSeen.count, 5, "liftedOffset tracks pointer moves: \(offsetsSeen)")
        XCTAssertEqual(sessionDrag.layout?.offsets[betaKey], -96, "Beta slides up to make room for Alpha")

        // Release: commits `session.reorder` on the server and reorders the visible list.
        // Suspend with `Task.sleep` so the MainActor task spawned by `gestureEnded` can run.
        send(.leftMouseUp, 80, alphaHeaderY + 56)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && store.hosts.first(where: { $0.id == local })?.sessions.map(\.session_id) != ["session:b", "session:a"] {
            try await Task.sleep(nanoseconds: 20_000_000)
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(
            server.serverCalls().last { $0.method == "session.reorder" }?.params["session_ids"] as? [String],
            ["session:b", "session:a"]
        )
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:b", "session:a"])
        try await Task.sleep(nanoseconds: 50_000_000)
        // Pump the offscreen hosting view's layout pass before the next mouse events (as in DeckTabDragHostingTests).
        spin(0.4)
        XCTAssertNil(sessionDrag.layout)

        // Click without dragging still collapses and expands the top session (now Beta).
        // Pause past macOS's double-click interval between the two clicks so they aren't coalesced
        // into the header's double-click inline rename gesture.
        XCTAssertFalse(store.isSessionCollapsed(hostID: local, sessionID: "session:b"))
        send(.leftMouseDown, 80, alphaHeaderY)
        send(.leftMouseUp, 80, alphaHeaderY)
        spin(0.2)
        XCTAssertTrue(store.isSessionCollapsed(hostID: local, sessionID: "session:b"), "click still toggles collapse")
        spin(0.55)
        send(.leftMouseDown, 80, alphaHeaderY)
        send(.leftMouseUp, 80, alphaHeaderY)
        spin(0.4)
        XCTAssertFalse(store.isSessionCollapsed(hostID: local, sessionID: "session:b"), "second click expands again")

        // Dragging back up from Alpha works in the reverse direction too (using Alpha's current
        // header frame in the sidebar).
        let alphaFrame = try XCTUnwrap(sessionDrag.frames[alphaKey])
        let alphaNewHeaderY = DeckWindowChromeGeometry.sectionTop + alphaFrame.minY + 13
        let pullUp = max(40, alphaFrame.minY + 10)
        send(.leftMouseDown, 80, alphaNewHeaderY)
        for step in 1...8 {
            send(.leftMouseDragged, 80, alphaNewHeaderY - pullUp * CGFloat(step) / 8)
        }
        XCTAssertTrue(sessionDrag.isDragging, "dragging upward also lifts live")
        send(.leftMouseUp, 80, alphaNewHeaderY - pullUp)
        let upDeadline = Date().addingTimeInterval(3)
        while Date() < upDeadline && store.hosts.first(where: { $0.id == local })?.sessions.map(\.session_id) != ["session:a", "session:b"] {
            try await Task.sleep(nanoseconds: 20_000_000)
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(store.hosts.first { $0.id == local }?.sessions.map(\.session_id), ["session:a", "session:b"])

        // While filtering, session header drag is disabled.
        store.searchText = "Alpha"
        spin(0.2)
        send(.leftMouseDown, 80, alphaHeaderY)
        for step in 1...6 {
            send(.leftMouseDragged, 80, alphaHeaderY + CGFloat(step) * 8)
        }
        XCTAssertFalse(sessionDrag.isDragging, "filtered sidebar disables session drag")
        send(.leftMouseUp, 80, alphaHeaderY + 48)
        store.searchText = ""
    }
}
