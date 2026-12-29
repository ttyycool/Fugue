import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class AutobalanceTests: XCTestCase {
    private var originalShell: String?
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("FugueAutobalance-" + UUID().uuidString)
        defaults = TestDefaults.suite(suite)!
    }

    override func tearDown() {
        if let originalShell { setenv("SHELL", originalShell, 1) }
        else { unsetenv("SHELL") }
        defaults.removeTestSuite(named: suite)
        defaults = nil
        super.tearDown()
    }

    func testThreeColumnsShareTheSameAxisRatherThanRepeatedlyHalvingTheLastPane() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.split(.columns)
        model.split(.columns)
        guard case .split(_, .columns, let ratio, _, .split(_, .columns, let nested, _, _)) = model.currentTab?.layout else {
            return XCTFail("Missing three-column layout")
        }
        XCTAssertEqual(ratio, 1.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(nested, 0.5)
    }

    // Build 1853 (checked by dragging the reference app's divider to 30 %, then splitting and closing
    // a pane): "Evens out a tab's panes when one opens or closes. Dragged dividers stay put."
    func testAddingRowsKeepsDraggedDividersAfterLayoutChanges() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let column, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing column divider") }
        model.resizeDivider(column, ratio: 0.31)
        model.split(.rows)
        guard case .split(_, _, _, _, .split(let row, _, _, let top, _)) = model.currentTab?.layout else {
            return XCTFail("Missing row divider")
        }
        model.resizeDivider(row, ratio: 0.2)
        model.split(.rows, pane: try XCTUnwrap(top.panes.first))
        let added = try XCTUnwrap(model.focusedPane?.id)
        guard case .split(_, _, let rootRatio, _, .split(_, .rows, let rowsRatio, .split(_, .rows, let nested, _, _), _)) = model.currentTab?.layout else {
            return XCTFail("Missing three-row layout")
        }
        XCTAssertEqual(rootRatio, 0.31)
        XCTAssertEqual(rowsRatio, 0.2)
        XCTAssertEqual(nested, 0.5, "the new split still balances")
        model.closePane(added)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(column), 0.31)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(row), 0.2)
        model.balanceSplits()
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(column), 0.5, "Balance Splits still evens dragged dividers")
        model.split(.rows)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(column), 0.5)
    }

    func testDisabledAutobalancePreservesManualRatiosAcrossSplitAndClose() throws {
        defaults.set(false, forKey: "autobalanceSplits")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let divider, _, _, let first, _) = model.currentTab?.layout else {
            return XCTFail("Missing divider")
        }
        model.resizeDivider(divider, ratio: 0.3)
        model.split(.left, pane: try XCTUnwrap(first.panes.first))
        let added = try XCTUnwrap(model.focusedPane?.id)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(divider), 0.3)
        model.closePane(added)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(divider), 0.3)
    }

    func testClosingInactivePaneBalancesSurvivorsAndPreservesFocusAndZoom() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        let original = try XCTUnwrap(model.focusedPane?.id)
        for _ in 0..<3 { model.split(.rows) }
        let order = try XCTUnwrap(model.currentTab?.layout.panes)
        let closing = try XCTUnwrap(model.panes[order[1]])
        model.focus(original)
        model.zoom(original)
        model.closePane(closing.id)
        guard case .split(_, .rows, let ratio, _, .split(_, .rows, let nested, _, _)) = model.currentTab?.layout else {
            return XCTFail("Missing surviving three-row layout")
        }
        XCTAssertEqual(ratio, 1.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(nested, 0.5)
        XCTAssertEqual(model.currentTab?.layout.panes, [order[0], order[2], order[3]])
        XCTAssertEqual(model.focusedPane?.id, original)
        XCTAssertEqual(model.zoomed, original)
        XCTAssertFalse(closing.acceptsInput)
    }

    func testNestedMutationKeepsDraggedDividersAndBalancesNewOnesAfterLayoutChanges() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let outer, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing outer divider") }
        model.resizeDivider(outer, ratio: 0.23)
        model.split(.rows)
        guard case .split(_, _, _, _, .split(let row, _, _, let top, _)) = model.currentTab?.layout else {
            return XCTFail("Missing row divider")
        }
        model.resizeDivider(row, ratio: 0.41)
        model.split(.columns, pane: try XCTUnwrap(top.panes.first))
        guard case .split(_, _, _, _, .split(_, _, _, .split(let inner, _, _, let first, _), _)) = model.currentTab?.layout else {
            return XCTFail("Missing inner column group")
        }
        model.resizeDivider(inner, ratio: 0.72)
        model.split(.left, pane: try XCTUnwrap(first.panes.first))
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(outer), 0.23)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(row), 0.41)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(inner), 0.72)
        let fresh = Set(model.currentTab?.layout.dividerIDs ?? []).subtracting([outer, row, inner])
        XCTAssertEqual(fresh.count, 1)
        XCTAssertEqual(fresh.first.flatMap { model.currentTab?.layout.dividerRatio($0) }, 0.5)
    }

    func testPerpendicularSubtreeCountsAsOneRegionAndBalancesItsOwnAxis() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        let left = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        let right = try XCTUnwrap(model.focusedPane?.id)
        guard case .split(let column, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing column divider") }
        model.split(.rows, pane: left)
        guard case .split(_, _, _, .split(let row, _, _, _, _), _) = model.currentTab?.layout else {
            return XCTFail("Missing row divider")
        }
        model.resizeDivider(row, ratio: 0.37)
        model.split(.columns, pane: right)
        model.split(.columns)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(column), 0.25)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(row), 0.37, "a dragged divider stays put (Build 1853)")
        XCTAssertEqual(model.panes.count, 5)
    }

    func testPreferencePersistsWithoutRebalancingExistingManualLayouts() throws {
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { first.closeAll() }
        XCTAssertTrue(first.autobalanceSplits)
        first.split(.columns)
        guard case .split(let divider, _, _, _, _) = first.currentTab?.layout else { return XCTFail("Missing divider") }
        first.resizeDivider(divider, ratio: 0.32)
        let layout = first.currentTab?.layout
        first.autobalanceSplits = false
        XCTAssertEqual(first.currentTab?.layout, layout)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { second.closeAll() }
        XCTAssertFalse(second.autobalanceSplits)
        first.autobalanceSplits = true
        XCTAssertEqual(first.currentTab?.layout, layout)
    }

    func testAutobalancedRatiosOutsidePreferredDragRangeStillRender() {
        let first = NSSize(width: 260, height: 124)
        let seven = NSSize(width: 260 * 7 + PaneGeometry.gutter * 6, height: 124)
        for (ratio, a, b) in [(1.0 / 8, first, seven), (7.0 / 8, seven, first)] {
            let split = SplitGeometry(axis: .columns, size: NSSize(width: 3000, height: 500), ratio: ratio,
                                      firstMinimum: a, secondMinimum: b)
            XCTAssertEqual(split.ratio, ratio, accuracy: 1e-12)
            XCTAssertTrue(split.limits.contains(ratio), "Autobalance must not jump into the manual preferred range")
        }
    }

    func testProjectedAutobalancedFramesMatchMountedNativeTerminals() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host
        model.window = window
        window.makeKeyAndOrderFront(nil)
        model.split(.columns)
        model.split(.columns)
        model.split(.rows)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        host.layoutSubtreeIfNeeded()
        func terminals(in view: NSView) -> [TerminalView] {
            if let terminal = view as? TerminalView { return [terminal] }
            return view.subviews.flatMap { terminals(in: $0) }
        }
        let frames = model.paneFrames()
        // Assert the final projection after structural motion, with animations enabled.
        // A single layout pass can legitimately expose an intermediate spring frame.
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
            let mounted = terminals(in: host)
            if mounted.count == frames.count && mounted.allSatisfy({ view in
                guard let expected = frames.first(where: { $0.id == view.pane.id })?.rect else { return false }
                let actual = view.convert(view.bounds, to: host)
                let top = host.isFlipped ? actual.minY : host.bounds.maxY - actual.maxY
                return abs(actual.minX - expected.minX) < 0.5
                    && abs(top - expected.minY - PaneGeometry.headerHeight) < 0.5
                    && abs(actual.width - expected.width) < 0.5
                    && abs(actual.height - expected.height + PaneGeometry.headerHeight) < 0.5
            }) { break }
        }
        let views = terminals(in: host)
        XCTAssertEqual(views.count, 4)
        for view in views {
            let expected = try XCTUnwrap(frames.first { $0.id == view.pane.id }).rect
            let actual = view.convert(view.bounds, to: host)
            let top = host.isFlipped ? actual.minY : host.bounds.maxY - actual.maxY
            XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.5)
            XCTAssertEqual(top, expected.minY + PaneGeometry.headerHeight, accuracy: 0.5)
            XCTAssertEqual(actual.width, expected.width, accuracy: 0.5)
            XCTAssertEqual(actual.height, expected.height - PaneGeometry.headerHeight, accuracy: 0.5)
        }
    }

    func testEightColumnNativeDividerCrossesOldPreferredBoundaryAndReturnsWithoutSticking() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 3200, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host
        model.window = window
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<7 { model.split(.columns) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.panes.count, 8)
        guard case .split(let root, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing root divider") }
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(root), 1.0 / 8)
        func dividers(in view: NSView) -> [DividerView] {
            if let divider = view as? DividerView { return [divider] }
            return view.subviews.flatMap { dividers(in: $0) }
        }
        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        let handle = try XCTUnwrap(dividers(in: host).min { center($0).x < center($1).x })
        let start = center(handle)
        func deliver(_ type: NSEvent.EventType, delta: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: NSPoint(x: start.x + delta, y: start.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try deliver(.leftMouseDown, delta: 0)
        for delta in [CGFloat(10), 200, 100, 0, -40, 0, 200, 0] {
            try deliver(.leftMouseDragged, delta: delta)
            XCTAssertTrue(dividers(in: host).contains { $0 === handle })
            XCTAssertEqual(center(handle).x, start.x + delta, accuracy: 0.5)
        }
        try deliver(.leftMouseUp, delta: 0)
        XCTAssertEqual(try XCTUnwrap(model.currentTab?.layout.dividerRatio(root)), 1.0 / 8, accuracy: 1e-12)
    }

    func testExplicitBalancePreservesPaneIdentityFocusZoomAndInactiveTabs() throws {
        defaults.set(false, forKey: "autobalanceSplits")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let inactiveDivider, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing inactive divider") }
        model.resizeDivider(inactiveDivider, ratio: 0.29)
        let inactive = try XCTUnwrap(model.currentTab)
        model.newTab(cwd: "/tmp")
        let original = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        model.split(.columns)
        guard case .split(let root, _, _, _, .split(let nested, _, _, _, _)) = model.currentTab?.layout else {
            return XCTFail("Missing active column group")
        }
        model.resizeDivider(root, ratio: 0.4)
        model.resizeDivider(nested, ratio: 0.7)
        model.focus(original)
        model.zoom(original)
        let ids = Set(model.panes.keys)
        let order = model.currentTab?.layout.panes
        model.balanceSplits()
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(root), 1.0 / 3)
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(nested), 0.5)
        XCTAssertEqual(model.currentTab?.layout.panes, order)
        XCTAssertEqual(Set(model.panes.keys), ids)
        XCTAssertEqual(model.tabs.first { $0.id == inactive.id }?.layout, inactive.layout)
        XCTAssertEqual(model.focusedPane?.id, original)
        XCTAssertEqual(model.zoomed, original)
        XCTAssertFalse(model.autobalanceSplits)
        model.closeAll()
        model.balanceSplits()
        XCTAssertTrue(model.tabs.isEmpty)
    }

    func testNativePaneMenuOffersExplicitBalanceWithoutInventingAShortcut() throws {
        let originalMenu = NSApp.mainMenu
        let originalWindowMenu = NSApp.windowsMenu
        let originalPreference = UserDefaults.app.object(forKey: "autobalanceSplits")
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let window = try XCTUnwrap(delegate.windows.last)
        defer {
            window.close()
            NSApp.mainMenu = originalMenu
            NSApp.windowsMenu = originalWindowMenu
            UserDefaults.app.set(originalPreference, forKey: "autobalanceSplits")
            withExtendedLifetime(delegate) {}
        }
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        delegate.buildMenu()
        window.model.autobalanceSplits = false
        window.model.split(.columns)
        window.model.split(.columns)
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { items(in: $0) } ?? []) }
        }
        guard let item = items(in: try XCTUnwrap(NSApp.mainMenu)).first(where: { $0.title == "Balance Splits" }) else {
            return XCTFail("The reference app Balance Splits action needs a native Fugue menu entry")
        }
        XCTAssertEqual(item.keyEquivalent, "")
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        guard case .split(let divider, .columns, let ratio, _, _) = window.model.currentTab?.layout else { return XCTFail("Missing columns") }
        XCTAssertEqual(ratio, 1.0 / 3)
        window.model.resizeDivider(divider, ratio: 0.41)
        let layout = window.model.currentTab?.layout
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        defer {
            if sheet.sheetParent === window { window.endSheet(sheet) }
            sheet.close()
        }
        window.beginSheet(sheet)
        delegate.windowContext = { AppWindowContext(key: sheet, main: window, modal: nil) }
        XCTAssertFalse(delegate.validateMenuItem(item))
        delegate.balanceSplits(nil)
        XCTAssertEqual(window.model.currentTab?.layout, layout, "Balance cannot mutate a workspace behind its sheet")
    }
}
