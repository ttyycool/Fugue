import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Build 1853 reorders sessions by dragging their sidebar headers (probed with the
/// pointer on four one-tab sessions, 64 pt apart).
final class SessionDragTests: XCTestCase {
    private let ids = (0..<4).map { _ in UUID() }
    private var frames: [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            (id, CGRect(x: 0, y: CGFloat(index) * 64, width: 270, height: 58))
        })
    }

    func testLiftedSessionPassesANeighbourWhenItsEdgeCrossesTheMiddle() {
        let last = ids[3]
        // Baseline: 39 pt up, the last session had already passed the one above it ...
        var result = SessionDragGeometry.layout(session: last, order: ids, frames: frames, top: 192 - 39)
        XCTAssertEqual(result.order, [ids[0], ids[1], last, ids[2]])
        XCTAssertEqual(result.offset, 25, "the card stays under the pointer while its slot moves")
        // ... and at 79 pt it had not yet passed the next.
        result = SessionDragGeometry.layout(session: last, order: ids, frames: frames, top: 192 - 79)
        XCTAssertEqual(result.order, [ids[0], ids[1], last, ids[2]])
        result = SessionDragGeometry.layout(session: last, order: ids, frames: frames, top: 192 - 110)
        XCTAssertEqual(result.order, [ids[0], last, ids[1], ids[2]])
        // Downwards the trailing edge counts.
        result = SessionDragGeometry.layout(session: ids[0], order: ids, frames: frames, top: 6)
        XCTAssertEqual(result.order, ids)
        result = SessionDragGeometry.layout(session: ids[0], order: ids, frames: frames, top: 40)
        XCTAssertEqual(result.order, [ids[1], ids[0], ids[2], ids[3]])
        XCTAssertEqual(result.offset, 40 - 64)
        XCTAssertEqual(SessionDragGeometry.layout(session: ids[0], order: ids, frames: frames, top: 999).order,
                       [ids[1], ids[2], ids[3], ids[0]])
    }

    func testPressLiftsOnlyPastTheThresholdAndWithOtherSessions() {
        let controller = SessionDragController()
        controller.press(session: ids[3], order: ids, frames: frames, at: CGPoint(x: 40, y: 205))
        XCTAssertFalse(controller.move(to: CGPoint(x: 40, y: 201)), "4 pt is still a click")
        XCTAssertNil(controller.lifted)
        XCTAssertTrue(controller.move(to: CGPoint(x: 40, y: 166)))
        XCTAssertEqual(controller.lifted, ids[3])
        XCTAssertEqual(controller.state?.order, [ids[0], ids[1], ids[3], ids[2]])
        controller.end()
        XCTAssertNil(controller.state)
        controller.press(session: ids[0], order: [ids[0]], frames: frames, at: .zero)
        XCTAssertFalse(controller.move(to: CGPoint(x: 0, y: 80)), "a lone session has nowhere to go")
    }

    func testLiftedCardLeansWithSidewaysSpeedAndSettlesLevel() {
        let controller = SessionDragController()
        controller.press(session: ids[3], order: ids, frames: frames, at: CGPoint(x: 40, y: 205))
        controller.move(to: CGPoint(x: 40, y: 160), at: 1)
        XCTAssertEqual(controller.state?.tilt, 0, "straight up does not lean")
        // Moving left lifts the card's right end (counter-clockwise), in proportion to speed.
        controller.move(to: CGPoint(x: 34, y: 160), at: 1.01)
        XCTAssertEqual(controller.state?.tilt ?? 0, -600 * SessionDragGeometry.tiltPerSpeed, accuracy: 0.01)
        XCTAssertEqual(controller.state?.offset, controller.state.map { _ in
            SessionDragGeometry.layout(session: ids[3], order: ids, frames: frames, top: 192 - 45).offset }, "sideways motion does not move the card")
        controller.move(to: CGPoint(x: 526, y: 160), at: 1.02)
        let lean = controller.state?.tilt ?? 0
        XCTAssertTrue(lean > 0 && lean <= SessionDragGeometry.maximumTilt, "a fast swing the other way leans the other way, within bounds")
        let settled = expectation(description: "card settles level")
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionDragGeometry.tiltSettleDelay + 0.1) {
            XCTAssertEqual(controller.state?.tilt, 0); settled.fulfill()
        }
        wait(for: [settled], timeout: 2)
        controller.end()
    }

    func testSidebarScrollsOnlyOncePointerLeavesTheList() {
        // Build 1853, measured with the pointer 30 / 18 / 7 pt below the window top (Fugue's list
        // starts at 48 pt): 151 / 377 / 590 pt/s, and nothing from 38 pt down.
        XCTAssertEqual(SessionDragGeometry.autoscrollSpeed(overshoot: -10), 0)
        XCTAssertEqual(SessionDragGeometry.autoscrollSpeed(overshoot: 48 - 38), 0)
        XCTAssertEqual(SessionDragGeometry.autoscrollSpeed(overshoot: 48 - 30), 151, accuracy: 3)
        XCTAssertEqual(SessionDragGeometry.autoscrollSpeed(overshoot: 48 - 18), 377, accuracy: 5)
        XCTAssertEqual(SessionDragGeometry.autoscrollSpeed(overshoot: 48 - 7), 590, accuracy: 5)
    }

    func testCloseQuestionsAreAsWideAsReferences() {
        // Build 1853: 236 / 212 / 222 pt for the session, tab and pane questions.
        XCTAssertEqual(CloseConfirmationView.width(CloseScope.session(UUID()).question), 236, accuracy: 3)
        XCTAssertEqual(CloseConfirmationView.width(CloseScope.tab(UUID()).question), 212, accuracy: 3)
        XCTAssertEqual(CloseConfirmationView.width(CloseScope.pane(UUID()).question), 222, accuracy: 3)
    }

    func testStoreReordersListedSessionsInTheirOwnSlots() throws {
        let suite = TestDefaults.name("fugue-session-drag-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let store = WorkspaceSessionStore()
        let models = (0..<3).map { _ in
            WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        }
        defer { models.forEach { $0.closeAll() } }
        let order = models.map(\.controlID)
        XCTAssertEqual(store.sessions.map(\.controlID), order)
        models[0].applySessionOrder([order[2], order[0], order[1]])
        XCTAssertEqual(store.sessions.map(\.controlID), [order[2], order[0], order[1]])
        // Sessions hidden from the sidebar keep their slots.
        XCTAssertTrue(store.reorder([order[1], order[2]]))
        XCTAssertEqual(store.sessions.map(\.controlID), [order[1], order[0], order[2]])
        XCTAssertFalse(store.reorder([order[1], order[1]]))
        XCTAssertFalse(store.reorder([order[1], order[0], order[2]]), "an unchanged order is not a move")
    }
}
