import AppKit
import XCTest
@testable import FugueDeck

/// The sidebar's tab drag, as a model: where a released tab goes (along its session, into
/// another session of the same server, a new session) and when it goes back.
final class DeckTabDragTests: XCTestCase {
    typealias Fixture = DeckTabDragFixture

    func testReorderIndexKeepsTheGripPastMidpoints() {
        let slots: [CGFloat] = [66, 98, 130]
        XCTAssertEqual(DeckTabDragGeometry.reorderIndex(center: 66, slots: slots, from: 0), 0)
        XCTAssertEqual(DeckTabDragGeometry.reorderIndex(center: 83, slots: slots, from: 0), 1, "past the midpoint with the next slot")
        XCTAssertEqual(DeckTabDragGeometry.reorderIndex(center: 81, slots: slots, from: 0), 0)
        XCTAssertEqual(DeckTabDragGeometry.reorderIndex(center: 200, slots: slots, from: 0), 2)
        XCTAssertEqual(DeckTabDragGeometry.reorderIndex(center: 0, slots: slots, from: 2), 0)
    }

    func testDraggingAlongTheSessionReorders() {
        let f = Fixture()
        // w1 pulled 40 pt down: past the midpoint with w2.
        var state = f.drag("w1", to: [CGPoint(x: 120, y: f.row("w1").midY + 40)])
        XCTAssertTrue(state.dragging)
        XCTAssertNil(state.target)
        XCTAssertEqual(state.order, ["w2", "w1", "w3"])
        XCTAssertEqual(state.outcome, .reorder(hostID: "mac", sessionID: "a", windowIDs: ["w2", "w1", "w3"]))
        // The rows make room: w2 rises by w1's height, w1's slot is now w2's old one.
        XCTAssertEqual(state.rowOffsets, ["row-w2": -32, "row-w1": 32])
        // Along the session the capsule leans a little across, not with the pointer.
        state.move(to: CGPoint(x: 150, y: f.row("w1").midY + 40), groups: f.groups, frames: f.frames, sidebarWidth: 264)
        XCTAssertEqual(state.previewFrame.minX, DeckTabDragGeometry.crossAxisOffset(30), accuracy: 0.01)
        XCTAssertLessThan(state.previewFrame.minX, 30)
        // To the end, and back to where it was: nothing to do.
        XCTAssertEqual(f.drag("w1", to: [CGPoint(x: 120, y: f.row("w3").midY + 5)]).order, ["w2", "w3", "w1"])
        XCTAssertEqual(f.drag("w1", to: [CGPoint(x: 120, y: f.row("w3").midY), CGPoint(x: 120, y: f.row("w1").midY + 2)]).outcome, .cancel)
    }

    func testAPressThatHardlyMovesIsNotADrag() {
        let f = Fixture()
        let state = f.drag("w2", to: [CGPoint(x: 122, y: f.row("w2").midY + 2)])
        XCTAssertFalse(state.dragging)
        XCTAssertEqual(state.outcome, .cancel)
    }

    func testDraggingIntoAnotherSessionMovesTheTabToTheSlot() {
        let f = Fixture()
        let b = f.frames.groups["mac::b"]!
        // Over w4's upper half: before it.
        var state = f.drag("w2", to: [CGPoint(x: 120, y: f.row("w4").midY - 4)])
        XCTAssertEqual(state.target, .session(hostID: "mac", sessionID: "b", index: 0))
        XCTAssertEqual(state.order, ["w1", "w2", "w3"], "its own rows go back while it is over another session")
        XCTAssertEqual(state.outcome, .move(hostID: "mac", sessionID: "a", windowID: "w2", toSessionID: "b", before: "w4", after: nil))
        // The capsule follows the pointer there.
        XCTAssertEqual(state.previewFrame.midY, f.row("w4").midY - 4, accuracy: 0.01)
        // Over its lower half: after it, the last.
        state = f.drag("w2", to: [CGPoint(x: 120, y: f.row("w4").midY + 4)])
        XCTAssertEqual(state.outcome, .move(hostID: "mac", sessionID: "a", windowID: "w2", toSessionID: "b", before: nil, after: "w4"))
        // Over the header, and in the half-gap above it: the session's top.
        state = f.drag("w2", to: [CGPoint(x: 120, y: b.minY - 2)])
        XCTAssertEqual(state.target, .session(hostID: "mac", sessionID: "b", index: 0))
    }

    func testACollapsedSessionTakesTheTabAtItsEnd() {
        let f = Fixture(bCollapsed: true)
        let b = f.frames.groups["mac::b"]!
        let state = f.drag("w1", to: [CGPoint(x: 120, y: b.midY)])
        XCTAssertEqual(state.target, .session(hostID: "mac", sessionID: "b", index: 1))
        XCTAssertEqual(state.outcome, .move(hostID: "mac", sessionID: "a", windowID: "w1", toSessionID: "b", before: nil, after: "w4"))
    }

    func testATabStaysOnItsServer() {
        let f = Fixture()
        // The session this Mac's server keeps for a remote host, and DevBox's own: no slot.
        for group in ["mac::r", "devbox::d"] {
            let frame = f.frames.groups[group]!
            let state = f.drag("w1", to: [CGPoint(x: 120, y: frame.midY)])
            XCTAssertNil(state.target, group)
            XCTAssertTrue(state.detached, group)
            XCTAssertEqual(state.outcome, .cancel, group)
        }
        // Nor does a remote tab go to this Mac's sessions.
        let state = f.drag("w5", to: [CGPoint(x: 120, y: f.row("w4").midY)])
        XCTAssertNil(state.target)
        XCTAssertEqual(state.outcome, .cancel)
    }

    func testUnderTheHostsLastSessionTheTabStartsOne() {
        let f = Fixture()
        let r = f.frames.groups["mac::r"]!
        let devbox = f.frames.hosts["devbox"]!
        var state = f.drag("w2", to: [CGPoint(x: 120, y: r.maxY + 8)])
        XCTAssertEqual(state.target, .newSession(hostID: "mac"))
        XCTAssertEqual(state.outcome, .newSession(hostID: "mac", sessionID: "a", windowID: "w2"))
        // Down to the next host's header, not past it.
        state = f.drag("w2", to: [CGPoint(x: 120, y: devbox.minY + 20)])
        XCTAssertEqual(state.target, .newSession(hostID: "mac"))
        state = f.drag("w2", to: [CGPoint(x: 120, y: devbox.minY + 30)])
        XCTAssertNotEqual(state.target, .newSession(hostID: "mac"))
        // DevBox's tab under DevBox's last session: a new session there (its session has two
        // windows on the server, one a shell Deck does not list).
        var withShell = f
        withShell.groups[3].windowCount = 2
        state = withShell.drag("w5", to: [CGPoint(x: 120, y: f.frames.groups["devbox::d"]!.maxY + 20)])
        XCTAssertEqual(state.outcome, .newSession(hostID: "devbox", sessionID: "d", windowID: "w5"))
        // A session's only window: no new session (it would only be renamed).
        state = f.drag("w5", to: [CGPoint(x: 120, y: f.frames.groups["devbox::d"]!.maxY + 20)])
        XCTAssertNil(state.target)
        XCTAssertEqual(state.outcome, .cancel)
    }

    func testPulledAwayOrOutOfTheSidebarItGoesBack() {
        let f = Fixture()
        // 70 pt across the list: past the terminal's tear-off distance, with no slot there.
        var state = f.drag("w2", to: [CGPoint(x: 120 + 70, y: f.row("w2").midY + 40)])
        XCTAssertTrue(state.detached)
        XCTAssertEqual(state.order, ["w1", "w2", "w3"])
        XCTAssertEqual(state.outcome, .cancel)
        // Out of the sidebar, over a session's rows' height.
        state = f.drag("w2", to: [CGPoint(x: 300, y: f.row("w4").midY)])
        XCTAssertNil(state.target)
        XCTAssertEqual(state.outcome, .cancel)
        // Back in: a drag again.
        state.move(to: CGPoint(x: 120, y: f.row("w3").midY + 6), groups: f.groups, frames: f.frames, sidebarWidth: 264)
        XCTAssertEqual(state.outcome, .reorder(hostID: "mac", sessionID: "a", windowIDs: ["w1", "w3", "w2"]))
    }

    func testOrdersAndIndexesOnTheServer() {
        // The listed tabs in their new order; the shells Deck leaves out keep their places.
        XCTAssertEqual(DeckTabDragGeometry.completedWindowOrder(listed: ["c", "a", "b"], all: ["a", "s1", "b", "c", "s2"]),
                       ["c", "s1", "a", "b", "s2"])
        XCTAssertEqual(DeckTabDragGeometry.completedWindowOrder(listed: ["b", "a"], all: ["a", "b"]), ["b", "a"])
        // A list that does not match the server's is left alone.
        XCTAssertEqual(DeckTabDragGeometry.completedWindowOrder(listed: ["x", "a"], all: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(DeckTabDragGeometry.serverIndex(before: "b", after: nil, all: ["a", "s1", "b"]), 2)
        XCTAssertEqual(DeckTabDragGeometry.serverIndex(before: nil, after: "a", all: ["a", "s1", "b"]), 1)
        XCTAssertNil(DeckTabDragGeometry.serverIndex(before: nil, after: nil, all: ["s1"]))
    }

    /// The groups a drag sees are the list's: tabs as windows (a tab split into agent panes is
    /// one, with a row each), in order, with the session's server and its window count.
    @MainActor
    func testDragGroupsFollowTheList() throws {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-drag-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        func tab(_ id: String, _ session: String, fugue: String? = nil) -> DeckWindowSnapshot {
            var win = DeckSidebarHostSpacingRenderProbeTests.tab(id, session: session, label: id)
            if let fugue { win.fugue_window_id = fugue }
            return win
        }
        var remote = DeckSessionSnapshot(session_id: "session:r", label: "r", cwd: "/", active_window_id: nil, revision: 1, windows: [tab("r1", "session:r")])
        remote.host_id = "devbox-id"
        let listed = [
            DeckSessionSnapshot(session_id: "session:a", label: "a", cwd: "/", active_window_id: nil, revision: 1, windows: [
                tab("a1", "session:a"), tab("a2-p1", "session:a", fugue: "window:a2"), tab("a2-p2", "session:a", fugue: "window:a2"),
            ]),
            remote,
        ]
        let all = [
            DeckSessionSnapshot(session_id: "session:a", label: "a", cwd: "/", active_window_id: nil, revision: 1, windows: [
                tab("a1", "session:a"), tab("a2", "session:a"), tab("shell", "session:a"),
            ]),
            remote,
        ]
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].sessions = listed
        store.hosts[idx].allSessions = all
        store.toggleSessionCollapsed(hostID: store.hosts[idx].id, sessionID: "session:r")
        let groups = DeckSidebarView.dragGroups(store: store)
        let host = store.hosts[idx].id
        XCTAssertEqual(groups.map(\.key), ["\(host)::session:a", "\(host)::session:r"])
        XCTAssertEqual(groups[0].units, [
            DeckTabDragUnit(windowID: "window:a1", rowKeys: [DeckStore.threadKey(hostID: host, sessionID: "session:a", windowID: "window:a1")]),
            DeckTabDragUnit(windowID: "window:a2", rowKeys: [
                DeckStore.threadKey(hostID: host, sessionID: "session:a", windowID: "window:a2-p1"),
                DeckStore.threadKey(hostID: host, sessionID: "session:a", windowID: "window:a2-p2"),
            ]),
        ])
        XCTAssertEqual(groups[0].windowCount, 3, "the shell Deck does not list counts")
        XCTAssertEqual(groups[0].route, "")
        XCTAssertEqual(groups[1].route, "devbox-id")
        XCTAssertTrue(groups[1].collapsed)
    }
}

/// Two hosts' lists as the sidebar lays them out (rows 32 high under a 26 pt header, groups
/// 6 apart, hosts 10 apart under a 24 pt header): this Mac's "a" (w1, w2, w3) and "b" (w4),
/// a session "r" the server keeps for a remote host, then DevBox's "d" (w5).
struct DeckTabDragFixture {
    var groups: [DeckTabDragGroup]
    var frames = DeckTabDragFrames()

    init(bCollapsed: Bool = false, aWindows: Int = 3) {
        func group(_ host: String, _ session: String, route: String = "", _ ids: [String], collapsed: Bool = false, windows: Int? = nil) -> DeckTabDragGroup {
            DeckTabDragGroup(hostID: host, sessionID: session, route: route, collapsed: collapsed,
                             units: ids.map { DeckTabDragUnit(windowID: $0, rowKeys: ["row-\($0)"]) }, windowCount: windows ?? ids.count)
        }
        groups = [
            group("mac", "a", ["w1", "w2", "w3"], windows: aWindows),
            group("mac", "b", ["w4"], collapsed: bCollapsed),
            group("mac", "r", route: "devbox-id", ["w6"]),
            group("devbox", "d", ["w5"]),
        ]
        var y: CGFloat = 24
        frames.hosts["mac"] = CGRect(x: 0, y: 0, width: 264, height: 0)
        for (index, g) in groups.enumerated() {
            if index == 3 {
                frames.hosts["mac"]!.size.height = y
                y += 10
                frames.hosts["devbox"] = CGRect(x: 0, y: y, width: 264, height: 0)
                y += 24
            } else if index > 0 {
                y += 6
            }
            let top = y
            y += 26
            if !g.collapsed {
                for unit in g.units {
                    frames.rows[unit.rowKeys[0]] = CGRect(x: 0, y: y, width: 264, height: 32)
                    y += 32
                }
            }
            frames.groups[g.key] = CGRect(x: 0, y: top, width: 264, height: y - top)
        }
        frames.hosts["devbox"]!.size.height = y - frames.hosts["devbox"]!.minY
    }

    func row(_ id: String) -> CGRect { frames.rows["row-\(id)"]! }

    /// A drag of `id` from its row's centre to `to`.
    func drag(_ id: String, to points: [CGPoint]) -> DeckTabDragState {
        let source = groups.first { $0.units.contains { $0.windowID == id } }!
        let start = CGPoint(x: 120, y: row(id).midY)
        var state = DeckTabDragState(source: source, windowID: id, at: start, frames: frames)!
        for point in points { state.move(to: point, groups: groups, frames: frames, sidebarWidth: 264) }
        return state
    }
}

/// The drag's controller: what it publishes while the pointer moves, Esc, and the release.
@MainActor
final class DeckTabDragControllerTests: XCTestCase {
    private func controller(_ f: DeckTabDragFixture, performed: @escaping (DeckTabDragOutcome) -> Void) -> DeckTabDragController {
        let controller = DeckTabDragController()
        controller.frames = f.frames
        controller.viewport = CGRect(x: 0, y: 0, width: 264, height: 2000)
        controller.snapshot = { (f.groups, 264) }
        controller.perform = { performed($0) }
        return controller
    }

    private func preview() -> DeckTabDragPreviewContent { DeckTabDragPreviewContent(title: "w1", programName: "claude", agentName: "Claude Code") }

    /// The rows read `layout`, the capsule `previewFrame`: moving the pointer within one slot
    /// moves the capsule each time and changes the rows' part only when the tab crosses a slot.
    func testThePointerMovesOnlyTheCapsule() {
        let f = DeckTabDragFixture()
        let drag = controller(f) { _ in }
        var layoutChanges = 0, previewChanges = 0
        func track() {
            withObservationTracking { _ = drag.layout } onChange: { layoutChanges += 1; DispatchQueue.main.async { track() } }
        }
        func trackPreview() {
            withObservationTracking { _ = drag.previewFrame } onChange: { previewChanges += 1; DispatchQueue.main.async { trackPreview() } }
        }
        let start = CGPoint(x: 120, y: f.row("w1").midY)
        drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 6), preview: preview())
        track(); trackPreview()
        for step in 1...30 {
            drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 6 + CGFloat(step) * 0.3), preview: preview())
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        XCTAssertEqual(layoutChanges, 0, "within one slot the rows stay as they are")
        XCTAssertGreaterThanOrEqual(previewChanges, 1)
        // Past the midpoint with w2: the rows' part changes, once.
        drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 40), preview: preview())
        drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 41), preview: preview())
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        XCTAssertEqual(layoutChanges, 1)
        XCTAssertEqual(drag.layout?.offsets["row-w2"], -32)
        XCTAssertEqual(drag.layout?.hidden, ["row-w1"])
    }

    func testEscPutsTheTabBackAndIgnoresTheRestOfTheGesture() throws {
        let f = DeckTabDragFixture()
        var performed: [DeckTabDragOutcome] = []
        let drag = controller(f) { performed.append($0) }
        let start = CGPoint(x: 120, y: f.row("w1").midY)
        drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 40), preview: preview())
        XCTAssertTrue(drag.isDragging)
        let other = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        XCTAssertNotNil(drag.handleKeyDown(other), "other keys pass")
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertNil(drag.handleKeyDown(esc), "Esc is the drag's")
        XCTAssertFalse(drag.isDragging)
        XCTAssertEqual(drag.layout?.offsets ?? [:], [:], "the rows go back")
        drag.gestureChanged(windowID: "w1", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: start.y + 70), preview: preview())
        XCTAssertFalse(drag.isDragging, "the rest of the gesture is ignored")
        drag.gestureEnded(location: CGPoint(x: 120, y: start.y + 70))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(performed, [])
        XCTAssertNil(drag.layout, "the capsule has settled")
        XCTAssertNotNil(drag.handleKeyDown(esc), "no drag: Esc passes")
    }

    func testAReleaseIsCarriedOutOnce() {
        let f = DeckTabDragFixture()
        var performed: [DeckTabDragOutcome] = []
        let drag = controller(f) { performed.append($0) }
        let start = CGPoint(x: 120, y: f.row("w2").midY)
        drag.gestureChanged(windowID: "w2", groupKey: "mac::a", start: start, location: CGPoint(x: 120, y: f.row("w4").midY - 4), preview: preview())
        XCTAssertEqual(drag.layout?.target, .session(hostID: "mac", sessionID: "b", index: 0))
        XCTAssertEqual(drag.layout?.lineRow, "row-w4")
        XCTAssertEqual(drag.layout?.lineBelow, false)
        drag.gestureEnded(location: CGPoint(x: 120, y: f.row("w4").midY - 4))
        // Until the move is done the tab is not drawn in its old session.
        XCTAssertEqual(drag.layout?.hidden, ["row-w2"])
        drag.gestureReset()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(performed, [.move(hostID: "mac", sessionID: "a", windowID: "w2", toSessionID: "b", before: "w4", after: nil)])
        XCTAssertNil(drag.layout)
    }
}
