import AppKit
import XCTest
@testable import Fugue

final class PaneNavigationTests: XCTestCase {
    // Panes here start a real shell. The user's own shell can redraw or clear the screen while it
    // starts (prompt frameworks do) and print more lines, which races what these tests feed and measure.
    private var userShell: String?
    override func setUp() {
        super.setUp()
        userShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let userShell { setenv("SHELL", userShell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    func testProjectionUsesSameMinimumClampsAsRenderedSplits() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let leaf = NSSize(width: 260, height: 120)
        let layout = PaneLayout.split(UUID(), .columns, 0.15,
            .split(UUID(), .columns, 0.5, .terminal(a), .terminal(b)), .terminal(c))
        let frames = layout.frames(in: NSRect(x: 8, y: 44, width: 900, height: 500), leafMinimum: leaf)
        XCTAssertEqual(frames.map(\.id), [a, b, c])
        XCTAssertEqual(frames[0].rect, NSRect(x: 8, y: 44, width: 260, height: 500))
        XCTAssertEqual(frames[1].rect, NSRect(x: 276, y: 44, width: 260, height: 500))
        XCTAssertEqual(frames[2].rect, NSRect(x: 544, y: 44, width: 364, height: 500))
        XCTAssertEqual(PaneNavigation.target(from: b, direction: .left, frames: frames), a)
        XCTAssertEqual(PaneNavigation.target(from: c, direction: .right, frames: frames), a)
    }

    func testTLayoutMatchesObservedReferenceFocusTieAndBoundaryWrap() {
        let a = UUID(), b = UUID(), c = UUID()
        let frames = [PaneFrame(id: a, rect: NSRect(x: 0, y: 0, width: 500, height: 300)),
            PaneFrame(id: b, rect: NSRect(x: 0, y: 308, width: 500, height: 300)),
            PaneFrame(id: c, rect: NSRect(x: 508, y: 0, width: 500, height: 608))]
        XCTAssertEqual(PaneNavigation.target(from: b, direction: .right, frames: frames), c)
        XCTAssertEqual(PaneNavigation.target(from: c, direction: .left, frames: frames), a)
        XCTAssertEqual(PaneNavigation.target(from: c, direction: .right, frames: frames), a)
        XCTAssertEqual(PaneNavigation.target(from: a, direction: .left, frames: frames), c)
        XCTAssertEqual(PaneNavigation.target(from: a, direction: .down, frames: frames), b)
        XCTAssertEqual(PaneNavigation.target(from: b, direction: .down, frames: frames), a)
        XCTAssertNil(PaneNavigation.target(from: c, direction: .up, frames: frames))
    }

    func testNavigationChoosesNearestAlignedPaneRatherThanTreeNeighbor() {
        let source = UUID(), diagonal = UUID(), near = UUID(), far = UUID()
        let frames = [PaneFrame(id: source, rect: NSRect(x: 0, y: 0, width: 100, height: 100)),
            PaneFrame(id: diagonal, rect: NSRect(x: 108, y: 108, width: 100, height: 100)),
            PaneFrame(id: far, rect: NSRect(x: 216, y: 0, width: 100, height: 100)),
            PaneFrame(id: near, rect: NSRect(x: 108, y: 0, width: 100, height: 100))]
        XCTAssertEqual(PaneNavigation.target(from: source, direction: .right, frames: frames), near)
        XCTAssertEqual(PaneNavigation.target(from: far, direction: .right, frames: frames), source)
        XCTAssertNil(PaneNavigation.target(from: UUID(), direction: .left, frames: frames))
        XCTAssertNil(PaneNavigation.target(from: source, direction: .left, frames: [frames[0]]))
    }

    func testDirectionalRequestsIgnoreStalePaneAndClosedModel() throws {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let original = try XCTUnwrap(model.focusedPane?.id)
        model.newTab()
        let layout = model.currentTab?.layout, ids = Set(model.panes.keys)
        model.split(.left, pane: original)
        XCTAssertNil(model.bestFitSplitDirection(pane: original))
        XCTAssertEqual(model.currentTab?.layout, layout)
        XCTAssertEqual(Set(model.panes.keys), ids)
        model.closeAll()
        for direction in PaneDirection.allCases { model.split(direction); model.focusPane(direction) }
        model.splitBestFit()
        XCTAssertNil(model.bestFitSplitDirection())
        XCTAssertTrue(model.panes.isEmpty)
    }
}
