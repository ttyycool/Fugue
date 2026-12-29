import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PaneTabTransferTests: XCTestCase {
    private func workspace(_ body: (WorkspaceWindow) throws -> Void) throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-pane-transfer-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.model.animationStyle = .off
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        settle(window)
        try body(window)
    }
    private func settle(_ window: NSWindow) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    func testMoveCreatesTabWithoutReplacingTerminalAndKeepsSourceSelected() throws {
        try workspace { window in
            let model = window.model
            let original = try XCTUnwrap(model.focusedPane)
            let originalView = try XCTUnwrap(original.view)
            let source = try XCTUnwrap(model.selectedTab)
            model.tabs[0].label = "Source label"
            model.split(.columns); settle(window)
            let moved = try XCTUnwrap(model.focusedPane)
            let engine = moved.engine
            let bytes = Array("\u{1b}[?25lTRANSFER_SENTINEL\r\n".utf8)
            tc_terminal_write(engine, bytes, bytes.count)
            moved.updateSearchQuery("TRANSFER_SENTINEL")
            model.movePaneToNewTab()
            settle(window)
            XCTAssertEqual(model.selectedTab, source)
            XCTAssertTrue(model.focusedPane === original)
            XCTAssertTrue(original.view === originalView)
            XCTAssertTrue(window.firstResponder === originalView)
            XCTAssertEqual(model.tabs.count, 2)
            XCTAssertEqual(model.tabs[0].label, "Source label")
            XCTAssertEqual(model.tabs[0].paneIDs, [original.id])
            XCTAssertEqual(model.tabs[1].paneIDs, [moved.id])
            XCTAssertNil(model.tabs[1].label)
            XCTAssertTrue(model.panes[moved.id] === moved)
            XCTAssertEqual(moved.engine, engine)
            XCTAssertTrue(moved.acceptsInput)
            XCTAssertTrue(moved.capture().contains("TRANSFER_SENTINEL"))
            XCTAssertEqual(moved.searchQuery, "TRANSFER_SENTINEL")
            XCTAssertEqual(model.panes.count, 2, "Moving must not create another shell")
            model.closeTab(source)
            settle(window)
            XCTAssertFalse(original.acceptsInput)
            XCTAssertTrue(model.focusedPane === moved)
            XCTAssertTrue(moved.acceptsInput, "Closing the source must not close the transferred PTY")
        }
    }
    func testFloatingTransfersRemoveAnchorsAndCanPromoteRemainingGroup() throws {
        for moveDocked in [false, true] {
            try workspace { window in
                let model = window.model
                let docked = try XCTUnwrap(model.focusedPane)
                model.split(.columns)
                let floating = try XCTUnwrap(model.focusedPane)
                model.toggleFloating(); settle(window)
                let moving = moveDocked ? docked : floating
                let staying = moveDocked ? floating : docked
                let source = try XCTUnwrap(model.selectedTab)
                model.movePaneToNewTab(moving.id); settle(window)
                XCTAssertEqual(model.selectedTab, source)
                XCTAssertTrue(model.focusedPane === staying)
                XCTAssertEqual(model.tabs[0].paneIDs, [staying.id])
                XCTAssertTrue(model.tabs[0].floating.isEmpty)
                XCTAssertTrue(model.tabs[0].dockAnchors.isEmpty)
                XCTAssertEqual(model.tabs[1].paneIDs, [moving.id])
                XCTAssertTrue(moving.acceptsInput && staying.acceptsInput)
            }
        }
    }
    func testSoleForeignAndModalRequestsDoNotChangeOwnership() throws {
        try workspace { window in
            let model = window.model
            let sole = try XCTUnwrap(model.focusedPane)
            let source = try XCTUnwrap(model.selectedTab)
            XCTAssertFalse(model.canMovePaneToNewTab())
            model.movePaneToNewTab()
            XCTAssertEqual(model.tabs.count, 1)
            XCTAssertTrue(model.focusedPane === sole)
            model.split(.columns); settle(window)
            let before = try XCTUnwrap(model.currentTab?.layout)
            model.movePaneToNewTab(UUID())
            XCTAssertEqual(model.currentTab?.layout, before)
            model.showSettings = true
            XCTAssertFalse(model.canMovePaneToNewTab())
            model.movePaneToNewTab()
            XCTAssertEqual(model.tabs.count, 1)
            XCTAssertEqual(model.selectedTab, source)
            XCTAssertEqual(model.currentTab?.layout, before)
            XCTAssertTrue(model.panes.values.allSatisfy(\.acceptsInput))
        }
    }
    func testExistingDestinationIsSelectedAndNonemptySourceSurvives() throws {
        try workspace { window in
            let model = window.model
            let destination = try XCTUnwrap(model.selectedTab)
            let resident = try XCTUnwrap(model.focusedPane)
            model.newTab(cwd: "/tmp")
            let source = try XCTUnwrap(model.selectedTab)
            let survivor = try XCTUnwrap(model.focusedPane)
            model.split(.columns); settle(window)
            let moved = try XCTUnwrap(model.focusedPane), engine = moved.engine
            model.movePaneToTab(destination); settle(window)
            XCTAssertEqual(model.tabs.count, 2)
            XCTAssertEqual(model.selectedTab, destination)
            XCTAssertTrue(model.focusedPane === moved)
            XCTAssertEqual(model.tabs.first { $0.id == source }?.paneIDs, [survivor.id])
            XCTAssertEqual(model.currentTab?.paneIDs, [resident.id, moved.id])
            XCTAssertEqual(moved.engine, engine)
            XCTAssertTrue([resident, survivor, moved].allSatisfy(\.acceptsInput))
            model.closeTab(source)
            XCTAssertFalse(survivor.acceptsInput)
            XCTAssertTrue(moved.acceptsInput && resident.acceptsInput)
        }
    }
    func testExistingTransferClosesEmptySourceAndPreservesDestinationRatios() throws {
        try workspace { window in
            let model = window.model
            let destination = try XCTUnwrap(model.selectedTab)
            let left = try XCTUnwrap(model.focusedPane)
            model.split(.columns)
            let right = try XCTUnwrap(model.focusedPane)
            guard case .split(let divider, .columns, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing destination split") }
            model.autobalanceSplits = true
            model.newTab(cwd: "/tmp")
            let moved = try XCTUnwrap(model.focusedPane)
            model.movePaneToTab(destination); settle(window)
            XCTAssertEqual(model.tabs.count, 1)
            guard case .split(let retained, .columns, let ratio, let first, .split(_, .columns, let inner, let old, let added)) = model.currentTab?.layout else {
                return XCTFail("the reference app inserts right of the previous destination focus, including tall panes")
            }
            XCTAssertEqual(retained, divider); XCTAssertEqual(ratio, 0.5); XCTAssertEqual(inner, 0.5)
            XCTAssertEqual(first.panes, [left.id]); XCTAssertEqual(old.panes, [right.id]); XCTAssertEqual(added.panes, [moved.id])
            XCTAssertEqual(model.paneFrames().map(\.rect.width), [628, 310, 310])
            XCTAssertTrue(model.focusedPane === moved && moved.acceptsInput)
        }
    }
    func testDestinationChooserRetainsDistinctIDsForDuplicateTitlesAndCancelsInStages() throws {
        try workspace { window in
            let model = window.model
            let source = try XCTUnwrap(model.selectedTab), moved = try XCTUnwrap(model.focusedPane)
            model.newTab(cwd: "/tmp"); let first = try XCTUnwrap(model.selectedTab); model.tabs[1].label = "Same title"
            model.newTab(cwd: "/tmp"); let second = try XCTUnwrap(model.selectedTab); model.tabs[2].label = "Same title"
            model.selectTab(source); model.showPalette = true
            model.paletteQuery = "Move pane to tab"; model.paletteSelection.select(2)
            model.choosePaneTabDestination()
            XCTAssertTrue(model.paneTransferContextIsValid)
            XCTAssertEqual(model.paneTabDestinations.map(\.id), [first, second])
            XCTAssertEqual(model.paneTabDestinations.map(\.title), ["Same title", "Same title"])
            model.cancelPalette()
            XCTAssertNil(model.palettePaneTransfer)
            XCTAssertTrue(model.showPalette)
            XCTAssertEqual(model.paletteQuery, "Move pane to tab")
            XCTAssertEqual(model.paletteSelection.index, 2)
            model.choosePaneTabDestination(); model.closeTab(first)
            model.submitPaneTabDestination(first)
            XCTAssertEqual(model.selectedTab, source)
            XCTAssertTrue(model.focusedPane === moved)
            model.selectTab(second)
            XCTAssertNil(model.palettePaneTransfer)
            XCTAssertFalse(model.showPalette)
            model.submitPaneTabDestination(second)
            XCTAssertEqual(model.tabs.first { $0.id == source }?.paneIDs, [moved.id])
        }
    }
    func testExistingTransferToFloatingDestinationAndModalGuard() throws {
        try workspace { window in
            let model = window.model
            let destination = try XCTUnwrap(model.selectedTab)
            let docked = try XCTUnwrap(model.focusedPane)
            model.split(.columns); let floating = try XCTUnwrap(model.focusedPane)
            model.toggleFloating()
            model.newTab(cwd: "/tmp"); let moved = try XCTUnwrap(model.focusedPane)
            let source = try XCTUnwrap(model.selectedTab)
            model.showSettings = true
            XCTAssertFalse(model.canMovePaneToTab(destination))
            model.movePaneToTab(destination)
            XCTAssertEqual(model.selectedTab, source)
            model.showSettings = false
            model.movePaneToTab(destination); settle(window)
            XCTAssertEqual(model.currentTab?.layout.panes, [docked.id])
            XCTAssertEqual(model.currentTab?.floating.first?.layout.panes, [floating.id, moved.id])
            XCTAssertTrue(model.focusedPane === moved)
            XCTAssertEqual(model.tabs.count, 1)
            XCTAssertTrue([docked, floating, moved].allSatisfy(\.acceptsInput))
        }
    }
}
