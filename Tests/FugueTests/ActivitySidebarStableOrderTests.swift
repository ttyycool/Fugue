import XCTest
import SwiftUI
@testable import Fugue
import FugueTestDefaults

/// User report: with Show Activity on, clicking a tab in the sidebar reordered the list with an
/// animation. The rows come from every session, so most clicks switch the window's session; the
/// window then handed the incoming session its Activity mode, which the session took for a
/// toggle and redrew the session list for a turn before gliding back to the Activity list.
final class ActivitySidebarStableOrderTests: XCTestCase {
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let sessionA: WorkspaceModel
        let sessionB: WorkspaceModel
        let window: WorkspaceWindow
        let doneTab: UUID      // session A, reporting Done
        let quietTab: UUID     // session A, no report: listed only outside Activity
        let failedTab: UUID   // session B, reporting an error
    }

    private func makeFixture(_ label: String) throws -> Fixture {
        let suite = TestDefaults.name("fugue-activity-order-\(label)-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("left", forKey: "tabStyle")
        let store = WorkspaceSessionStore()
        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let window = WorkspaceWindow(model: sessionA)
        window.alphaValue = 0; window.orderBack(nil)
        sessionA.tabStyle = .left
        sessionA.sidebarVisible = true
        let doneTab = try XCTUnwrap(sessionA.selectedTab)
        sessionA.newTab()
        let quietTab = try XCTUnwrap(sessionA.selectedTab)
        XCTAssertNotEqual(doneTab, quietTab)
        sessionA.selectTab(doneTab)
        let failedTab = try XCTUnwrap(sessionB.selectedTab)
        // Shells clear transient reports as they start; report once they are up. Done and
        // error reports stay until the pane is used.
        spin(0.5)
        let donePane = try XCTUnwrap(sessionA.panes[try XCTUnwrap(sessionA.tabs.first { $0.id == doneTab }).focused])
        donePane.statuses = ["agent": ProgramStatus(id: "agent", state: 2, kind: 0, progress: 0, app: "claude", message: "")]
        let failedPane = try XCTUnwrap(sessionB.panes[try XCTUnwrap(sessionB.tabs.first { $0.id == failedTab }).focused])
        failedPane.statuses = ["agent": ProgramStatus(id: "agent", state: 4, kind: 0, progress: 0, app: "codex", message: "")]
        return Fixture(suite: suite, defaults: defaults, sessionA: sessionA, sessionB: sessionB, window: window,
                       doneTab: doneTab, quietTab: quietTab, failedTab: failedTab)
    }

    private func teardown(_ fixture: Fixture) {
        fixture.window.close()
        fixture.sessionA.closeAll(); fixture.sessionB.closeAll()
        fixture.defaults.removeTestSuite(named: fixture.suite)
    }

    private func sidebarStrip(_ window: WorkspaceWindow) throws -> NativeTabStripView {
        let root = try XCTUnwrap(window.contentView?.superview)
        var stack = [root]
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical { return strip }
            stack.append(contentsOf: view.subviews)
        }
        throw XCTSkip("no sidebar strip")
    }

    /// The listed rows, top to bottom.
    private func rowOrder(_ strip: NativeTabStripView) -> [UUID] {
        strip.tabFrames.sorted { strip.isFlipped ? $0.value.minY < $1.value.minY : $0.value.minY > $1.value.minY }.map(\.key)
    }

    func testSelectingAnotherSessionsRowKeepsTheActivityListInPlace() throws {
        let f = try makeFixture("cross-session")
        defer { teardown(f) }
        XCTAssertTrue(f.sessionA.motionEnabled, "the glitch only shows with motion on")
        f.sessionA.toggleActivity()
        XCTAssertTrue(f.sessionA.sidebarShowsActivity)
        spin(0.6)
        let strip = try sidebarStrip(f.window)
        // Priority view: Failed (session B) above Done (session A); the quiet tab is not listed.
        let before = rowOrder(strip)
        XCTAssertEqual(before, [f.failedTab, f.doneTab])
        let frames = strip.tabFrames

        // Click the Failed row: it belongs to session B, so the window switches session.
        f.sessionA.selectTabInSession(sessionID: f.sessionB.controlID, tabID: f.failedTab)
        XCTAssertTrue(f.window.model === f.sessionB)
        XCTAssertTrue(f.sessionB.sidebarShowsActivity)
        XCTAssertNil(f.sessionB.sidebarActivitySwapFrom, "adopting the window's Activity mode is not a toggle")
        XCTAssertFalse(f.sessionB.isSidebarActivityTransitioning)

        // Across the following turns the list never shows the session list, and no row moves.
        var sawQuietRow = false
        var orders: Set<[UUID]> = []
        let end = Date().addingTimeInterval(0.6)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            let current = try sidebarStrip(f.window)
            if current.tabFrames[f.quietTab] != nil { sawQuietRow = true }
            orders.insert(rowOrder(current))
        }
        XCTAssertFalse(sawQuietRow, "the session list must not flash in")
        XCTAssertEqual(orders, [before])
        let after = try sidebarStrip(f.window).tabFrames
        XCTAssertEqual(after[f.failedTab]?.minY ?? -1, frames[f.failedTab]?.minY ?? -2, accuracy: 0.5)
        XCTAssertEqual(after[f.doneTab]?.minY ?? -1, frames[f.doneTab]?.minY ?? -2, accuracy: 0.5)

        // A new report on another tab, in the session the window left, shows as it arrives (it
        // used to wait for the next click) and lands in its group without moving the clicked row.
        let quietPane = try XCTUnwrap(f.sessionA.panes[try XCTUnwrap(f.sessionA.tabs.first { $0.id == f.quietTab }).focused])
        quietPane.statuses = ["agent": ProgramStatus(id: "agent", state: 2, kind: 0, progress: 0, app: "claude", message: "")]
        spin(0.6)
        let withReport = try sidebarStrip(f.window)
        XCTAssertEqual(rowOrder(withReport), [f.failedTab, f.doneTab, f.quietTab])
        XCTAssertEqual(withReport.tabFrames[f.failedTab]?.minY ?? -1, frames[f.failedTab]?.minY ?? -2, accuracy: 0.5)
        quietPane.statuses = [:]
        spin(0.6)

        // And back to the Done row in session A: still in place.
        f.sessionB.selectTabInSession(sessionID: f.sessionA.controlID, tabID: f.doneTab)
        XCTAssertTrue(f.window.model === f.sessionA)
        XCTAssertNil(f.sessionA.sidebarActivitySwapFrom)
        spin(0.4)
        XCTAssertEqual(rowOrder(try sidebarStrip(f.window)), before)
    }

    func testLeavingActivityInOneSessionReachesTheNextWithoutASwap() throws {
        let f = try makeFixture("off-then-switch")
        defer { teardown(f) }
        f.sessionA.toggleActivity()
        spin(0.4)
        // Visit B (it adopts Activity on), come back and turn Activity off, then visit B again.
        f.sessionA.selectTabInSession(sessionID: f.sessionB.controlID, tabID: f.failedTab)
        f.sessionB.selectTabInSession(sessionID: f.sessionA.controlID, tabID: f.doneTab)
        spin(0.2)
        f.sessionA.toggleActivity()
        XCTAssertFalse(f.sessionA.sidebarShowsActivity)
        XCTAssertEqual(f.sessionA.sidebarActivitySwapFrom, true, "the user's own toggle still swaps the lists")
        spin(0.4)
        f.sessionA.selectTabInSession(sessionID: f.sessionB.controlID, tabID: f.failedTab)
        XCTAssertFalse(f.sessionB.sidebarShowsActivity)
        XCTAssertNil(f.sessionB.sidebarActivitySwapFrom)
        XCTAssertFalse(f.sessionB.isSidebarActivityTransitioning)
    }
}
