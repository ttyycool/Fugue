import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PaneGeometryTests: XCTestCase {
    func testClassicComfortableChromeMatchesBaselineAX() throws {
        struct Rect: Decodable { let x, y, width, height: CGFloat }
        struct Actions: Decodable {
            let size, spacing, trailingInset, centerY: CGFloat
            let centersFromWindowLeft: [CGFloat]
        }
        // The window only needs size; the immutable reference stores no origin.
        struct WindowSize: Decodable { let width, height: CGFloat }
        struct Reference: Decodable {
            let format: String
            let window: WindowSize
            let selectedTab, terminal, terminalCell: Rect
            let toolbarHeight, paneHeaderHeight, outerInset: CGFloat
            let paneActions: Actions
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-classic-comfortable-layout", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(reference.format, "fugue-reference-native-chrome-v1")
        XCTAssertEqual(PaneGeometry.toolbarHeight, reference.toolbarHeight)
        XCTAssertEqual(PaneGeometry.headerHeight, reference.paneHeaderHeight)
        XCTAssertEqual(PaneGeometry.outerInset, reference.outerInset)
        XCTAssertEqual(PaneGeometry.tabHeight, reference.selectedTab.height)
        XCTAssertEqual(PaneGeometry.tabWidth, reference.selectedTab.width)
        XCTAssertEqual(PaneGeometry.headerControlSize, reference.paneActions.size)
        XCTAssertEqual(PaneGeometry.headerControlSpacing, reference.paneActions.spacing)
        XCTAssertEqual(PaneGeometry.headerControlTrailing, reference.paneActions.trailingInset)
        let pane = PaneGeometry.layoutBounds(contentSize: NSSize(width: reference.window.width, height: reference.window.height))
        XCTAssertEqual(pane.minX, reference.terminal.x)
        XCTAssertEqual(pane.minY + PaneGeometry.headerHeight, reference.terminal.y)
        XCTAssertEqual(pane.width, reference.terminal.width)
        XCTAssertEqual(pane.height - PaneGeometry.headerHeight, reference.terminal.height)
        XCTAssertEqual(pane.minY + PaneGeometry.headerHeight / 2, reference.paneActions.centerY)
        let lastCenter: CGFloat = pane.maxX - PaneGeometry.headerControlTrailing - PaneGeometry.headerControlSize / 2
        let step: CGFloat = PaneGeometry.headerControlSize + PaneGeometry.headerControlSpacing
        let centers: [CGFloat] = (0..<5).map { lastCenter - CGFloat(4 - $0) * step }
        XCTAssertEqual(centers, reference.paneActions.centersFromWindowLeft)
        let terminal = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        terminal.close()
        let view = TerminalView(pane: terminal)
        view.fontSize = 12
        view.headerAbove = true   // the reference pane has a header above its terminal
        view.frame = NSRect(origin: .zero, size: NSSize(width: reference.terminal.width, height: reference.terminal.height))
        let first = reference.terminalCell
        XCTAssertEqual(view.cellRect(0, 0), NSRect(x: first.x, y: first.y, width: first.width, height: first.height))
        XCTAssertEqual(view.cellRect(1, 0).minX, first.x + first.width)
    }
    func testMenlo12MatchesInstalledReferenceGrid() throws {
        _ = NSApplication.shared
        let metrics = TerminalMetrics(fontSize: 12, backingScale: 2)
        XCTAssertEqual(metrics.cell, NSSize(width: 7, height: 14), "the reference app reports 14×28 backing pixels at 2x")
        for scale: CGFloat in [1, 2] {
            for size: CGFloat in [10, 12, 14, 18, 28] {
                let cell = TerminalMetrics(fontSize: size, backingScale: scale).cell
                XCTAssertEqual(cell.width * scale, (cell.width * scale).rounded())
                XCTAssertEqual(cell.height * scale, (cell.height * scale).rounded())
            }
        }
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        view.fontSize = 12
        view.headerAbove = true
        // The installed 1696 terminal viewport and measured 10/2-point padding (1853's 6 pt Y below
        // the text still leaves 50 rows: (710 - 2 - 6) / 14).
        view.frame = NSRect(x: 0, y: 0, width: 1264, height: 710)
        var scrollbar = TCScrollbar(), cursor = TCCursor(), columns = 0
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &scrollbar))
        XCTAssertEqual(scrollbar.visible, 50)
        tc_terminal_render(pane.engine, &columns, { context, cell in
            if let context, let cell {
                let count = context.assumingMemoryBound(to: Int.self)
                count.pointee = max(count.pointee, Int(cell.pointee.column) + 1)
            }
        }, &cursor)
        XCTAssertEqual(columns, 177)
        XCTAssertEqual(view.cellRect(0, 1).minY - view.cellRect(0, 0).minY, 14)
    }
    private var fixtureDefaults: UserDefaults!
    private var fixtureSuite: String!
    private var background: Bool { ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" }

    override func setUp() {
        super.setUp(); _ = NSApplication.shared
        if background { _ = NSApp.setActivationPolicy(.prohibited) }
        fixtureSuite = TestDefaults.name("fugue-pane-geometry-" + UUID().uuidString)
        fixtureDefaults = TestDefaults.suite(fixtureSuite)!
        fixtureDefaults.set(14, forKey: "fontSize")
    }
    override func tearDown() {
        let drained = expectation(description: "Geometry fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        fixtureDefaults.removeTestSuite(named: fixtureSuite)
        fixtureDefaults = nil; fixtureSuite = nil
        super.tearDown()
    }
    private func present(_ window: NSWindow) {
        if background { window.contentView?.layoutSubtreeIfNeeded() }
        else { window.makeKeyAndOrderFront(nil) }
    }

    private func terminals(in view: NSView) -> [TerminalView] {
        if let terminal = view as? TerminalView { return [terminal] }
        return view.subviews.flatMap { terminals(in: $0) }
    }

    private func settle(_ window: NSWindow) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func testHiddenPaletteDoesNotEnlargeMinimumWindow() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        window.setContentSize(NSSize(width: 760, height: 440))
        settle(window)
        XCTAssertEqual(window.contentView?.bounds.size, NSSize(width: 760, height: 440),
            "Invisible palette commands must not contribute to the workspace's minimum size")
    }

    func testMinimumWindowPaletteScrollsToKeyboardSelectionWithoutResizingWorkspace() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        window.setContentSize(NSSize(width: 760, height: 440))
        settle(window)
        let model = window.model
        model.showPalette = true
        settle(window)
        func scrolls(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrolls($0) }
        }
        let scroll = try XCTUnwrap(scrolls(try XCTUnwrap(window.contentView)).first {
            $0.contentView.bounds.height > 100 && ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height
        })
        XCTAssertLessThanOrEqual(scroll.bounds.height, 265)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        // Initial mouse hover may legitimately select a row; pin the wraparound start.
        model.paletteSelection.reset()
        editor.doCommand(by: NSSelectorFromString("moveUp:"))
        settle(window)
        XCTAssertTrue(model.canInsertPath)
        XCTAssertGreaterThan(model.paletteSelection.index, 0, "Up from the first result must wrap to the final command")
        // The list is a LazyVStack: its height is an estimate until the final rows are laid out, so the
        // scroll lands in more than one layout pass. Wait for it to arrive instead of sampling one pass.
        let document = try XCTUnwrap(scroll.documentView)
        _ = pollUntil(timeout: 3, pollInterval: 0.02) {
            window.contentView?.layoutSubtreeIfNeeded()
            return scroll.contentView.bounds.maxY >= document.bounds.maxY - 10
        }
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.maxY, document.bounds.maxY - 10,
            "Wrapped keyboard selection must reveal the last command rather than select offscreen")
        XCTAssertEqual(window.contentView?.bounds.size, NSSize(width: 760, height: 440))
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(model.showPalette)
        XCTAssertTrue(window.firstResponder is TerminalView)
    }

    func testSplittingSmallRowPaneKeepsTerminalInputVisible() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        let model = window.model
        model.fontSize = 14
        present(window)
        model.split(.columns)
        model.split(.rows)
        settle(window)
        guard case .split(_, _, _, _, .split(let row, _, _, let top, _)) = model.currentTab?.layout else {
            return XCTFail("Missing nested row split")
        }
        model.resizeDivider(row, ratio: 0.15)
        settle(window)
        model.split(.rows, pane: try XCTUnwrap(top.panes.first))
        settle(window)
        let views = terminals(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(views.count, 4, "A feasible split should redistribute ancestor space")
        for view in views {
            XCTAssertGreaterThanOrEqual(view.bounds.height, TerminalMetrics.verticalInset * 2 + TerminalMetrics(fontSize: 14).cell.height * 3 - 0.5,
                "Each terminal needs padding and three visible input rows, not just a pane header")
        }
    }

    func testImpossibleSplitDoesNotCreatePTYOrChangeFocusAndDisablesMenu() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        window.setContentSize(NSSize(width: 760, height: 440))
        present(window)
        let model = window.model
        model.split(.columns)
        settle(window)
        let before = try XCTUnwrap(model.currentTab)
        let paneIDs = Set(model.panes.keys)
        let responder = window.firstResponder
        XCTAssertFalse(model.canSplit(.columns))
        XCTAssertTrue(model.canSplit(.rows))
        model.split(.columns)
        settle(window)
        XCTAssertEqual(model.currentTab?.layout, before.layout)
        XCTAssertEqual(model.currentTab?.focused, before.focused)
        XCTAssertEqual(Set(model.panes.keys), paneIDs, "Rejected splits must not start an orphan shell")
        XCTAssertTrue(window.firstResponder === responder)
        let delegate = AppDelegate()
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        let columns = NSMenuItem(title: "Split", action: #selector(AppDelegate.splitColumns(_:)), keyEquivalent: "d")
        let rows = NSMenuItem(title: "Split", action: #selector(AppDelegate.splitRows(_:)), keyEquivalent: "d")
        XCTAssertFalse(delegate.validateMenuItem(columns))
        XCTAssertTrue(delegate.validateMenuItem(rows))
        window.setContentSize(NSSize(width: 1000, height: 700))
        settle(window)
        XCTAssertTrue(model.canSplit(.columns), "Enlarging the window must immediately restore split admission")
        XCTAssertTrue(delegate.validateMenuItem(columns))
    }

    func testWindowMinimumProtectsAllTabsAndShrinksAfterClosingSplitTab() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        let model = window.model
        let splitTab = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        model.split(.columns)
        settle(window)
        XCTAssertEqual(window.contentMinSize.width, 812)
        model.newTab()
        settle(window)
        XCTAssertEqual(window.contentMinSize.width, 812, "Inactive layouts must survive a smaller active tab")
        model.closeTab(splitTab)
        settle(window)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 760, height: 440))
    }

    func testLargestFontAndMinimumWindowKeepEveryTerminalUsable() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        let model = window.model
        model.split(.columns)
        model.split(.rows)
        model.split(.rows)
        model.fontSize = 28
        settle(window)
        let minimum = PaneGeometry.minimum(fontSize: 28)
        XCTAssertGreaterThan(window.contentMinSize.height, 440)
        window.setContentSize(window.contentMinSize)
        settle(window)
        for view in terminals(in: try XCTUnwrap(window.contentView)) {
            XCTAssertGreaterThanOrEqual(view.bounds.width, minimum.width - 0.5)
            XCTAssertGreaterThanOrEqual(view.bounds.height, minimum.height - PaneGeometry.headerHeight - 0.5)
        }
    }

    func testAncestorAdjustedByNewSplitFollowsFirstDragAndEdgeReversal() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        let model = window.model
        // Retain the minimum-clamped fixture independently of automatic balancing.
        model.autobalanceSplits = false
        model.split(.columns)
        model.split(.rows)
        settle(window)
        guard case .split(_, _, _, _, .split(let row, _, _, let top, _)) = model.currentTab?.layout else {
            return XCTFail("Missing nested row split")
        }
        model.resizeDivider(row, ratio: 0.15)
        model.split(.rows, pane: try XCTUnwrap(top.panes.first))
        settle(window)
        func dividers(_ view: NSView) -> [DividerView] {
            if let divider = view as? DividerView { return [divider] }
            return view.subviews.flatMap { dividers($0) }
        }
        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        let handle = try XCTUnwrap(dividers(try XCTUnwrap(window.contentView)).filter { $0.axis == .rows }.min {
            center($0).y < center($1).y
        })
        let start = center(handle)
        func deliver(_ type: NSEvent.EventType, delta: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: NSPoint(x: start.x, y: start.y - delta), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if background {
                // A hidden window has no AppKit mouse capture. Exercise its
                // actual handle without publishing input to the user's desktop.
                switch type {
                case .leftMouseDown: handle.mouseDown(with: event)
                case .leftMouseDragged: handle.mouseDragged(with: event)
                case .leftMouseUp: handle.mouseUp(with: event)
                default: XCTFail("Unexpected fixture event")
                }
            } else { window.sendEvent(event) }
        }
        try deliver(.leftMouseDown, delta: 0)
        for delta in [CGFloat(2), 20, -40, -20, 0, 10, 40, 0] {
            try deliver(.leftMouseDragged, delta: delta)
            XCTAssertEqual(center(handle).y, start.y - max(0, delta), accuracy: 0.5,
                "New subtree minima must not consume pointer movement or lose its edge anchor")
        }
        try deliver(.leftMouseUp, delta: 7)
        XCTAssertEqual(center(handle).y, start.y - 7, accuracy: 0.5)
    }

    func testRecursiveMinimumAndPreferredRatioFallback() {
        let leaf = NSSize(width: 260, height: 124)
        let layout = PaneLayout.split(UUID(), .columns, 0.5, .terminal(UUID()),
            .split(UUID(), .rows, 0.5, .terminal(UUID()), .terminal(UUID())))
        XCTAssertEqual(layout.minimumSize(leaf: leaf), NSSize(width: 528, height: 256))
        let skewed = SplitGeometry(axis: .columns, size: NSSize(width: 1010, height: 400), ratio: 0.5,
                                   firstMinimum: NSSize(width: 900, height: 124), secondMinimum: NSSize(width: 50, height: 124))
        XCTAssertEqual(skewed.firstLength, 900)
        XCTAssertEqual(skewed.secondLength, 102)
        let undersized = SplitGeometry(axis: .rows, size: .zero, ratio: 0.15, firstMinimum: leaf, secondMinimum: leaf)
        XCTAssertEqual(undersized.firstLength, 0)
        XCTAssertEqual(undersized.secondLength, 0)
    }

    func testNavigationProjectionMatchesNativePaneFramesAfterMinimumRedistribution() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: fixtureDefaults)
        defer { window.close() }
        present(window)
        let model = window.model
        model.autobalanceSplits = false
        model.split(.columns)
        guard case .split(let divider, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing divider") }
        model.resizeDivider(divider, ratio: 0.15)
        let left = try XCTUnwrap(model.currentTab?.layout.panes.first)
        model.split(.columns, pane: left)
        let root = try XCTUnwrap(window.contentView)
        // Natural motion is asynchronous. Require every native endpoint to
        // agree with the projection across consecutive frames, with a deadline.
        let deadline = Date().addingTimeInterval(2)
        var stableFrames = 0
        repeat {
            settle(window)
            let projected = model.paneFrames(), native = terminals(in: root)
            let aligned = native.count == projected.count && native.allSatisfy { view in
                guard let expected = projected.first(where: { $0.id == view.pane.id })?.rect else { return false }
                let frame = view.convert(view.bounds, to: root)
                let top = root.isFlipped ? frame.minY : root.bounds.maxY - frame.maxY
                return abs(frame.minX - expected.minX) <= 0.5 && abs(top - expected.minY - PaneGeometry.headerHeight) <= 0.5 &&
                    abs(frame.width - expected.width) <= 0.5 && abs(frame.height - expected.height + PaneGeometry.headerHeight) <= 0.5
            }
            stableFrames = aligned ? stableFrames + 1 : 0
        } while stableFrames < 3 && Date() < deadline
        XCTAssertEqual(stableFrames, 3, "Native geometry never converged to the projected layout")
        let frames = model.paneFrames()
        for view in terminals(in: root) {
            let expected = try XCTUnwrap(frames.first { $0.id == view.pane.id }).rect
            let native = view.convert(view.bounds, to: root)
            let top = root.isFlipped ? native.minY : root.bounds.maxY - native.maxY
            XCTAssertEqual(native.minX, expected.minX, accuracy: 0.5)
            XCTAssertEqual(top, expected.minY + PaneGeometry.headerHeight, accuracy: 0.5)
            XCTAssertEqual(native.width, expected.width, accuracy: 0.5)
            XCTAssertEqual(native.height, expected.height - PaneGeometry.headerHeight, accuracy: 0.5)
        }
        XCTAssertEqual(terminals(in: root).count, frames.count)
    }

    func testExactlyFittingAsymmetricChildrenCannotReverseFloatingPointLimits() {
        let split = SplitGeometry(axis: .columns, size: NSSize(width: 14, height: 20), ratio: 0.5,
                                  firstMinimum: NSSize(width: 1, height: 10),
                                  secondMinimum: NSSize(width: 5, height: 10))
        XCTAssertEqual(split.firstLength, 1, accuracy: 1e-12)
        XCTAssertEqual(split.secondLength, 5, accuracy: 1e-12)
        XCTAssertEqual(split.limits.lowerBound, split.limits.upperBound, accuracy: 1e-12)
    }
}
