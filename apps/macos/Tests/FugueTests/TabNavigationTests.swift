import AppKit
import SwiftUI
import XCTest
@testable import Fugue

final class TabNavigationTests: XCTestCase {
    private var originalShell: String?

    private func browseToStart(_ scroll: NSScrollView) throws {
        for (phase, movement) in [(NSEvent.Phase.began, Int32(0)), (.changed, 8000), (.ended, 0)] {
            let input = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                             wheelCount: 2, wheel1: 0, wheel2: movement, wheel3: 0))
            input.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            input.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            // Target the owned scroll view directly, never the user's desktop.
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: input)))
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }

    override func tearDownWithError() throws {
        if let originalShell { setenv("SHELL", originalShell, 1) }
        else { unsetenv("SHELL") }
        try super.tearDownWithError()
    }

    private func workspace() throws -> (WorkspaceModel, NSWindow, NSScrollView) {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/private/tmp")
        try model.setWorkspaceName("calm-harbour")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        window.contentView = NSHostingView(rootView: WorkspaceView(model: model))
        window.makeKeyAndOrderFront(nil)
        settle(window)
        func scrollers(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrollers(in: $0) }
        }
        guard let scroll = scrollers(in: try XCTUnwrap(window.contentView)).first else {
            model.closeAll(); window.close()
            throw NSError(domain: "TabNavigationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing native tab scroll view"])
        }
        return (model, window, scroll)
    }

    private func settle(_ window: NSWindow) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func addTabs(_ model: WorkspaceModel, window: NSWindow, count: Int = 12) {
        model.tabs[0].label = "Workspace 01"
        for index in 2...count {
            model.newTab(cwd: "/private/tmp")
            model.tabs[model.tabs.count - 1].label = String(format: "Workspace %02d", index)
        }
        settle(window)
    }

    func testNewSelectedTabIsVisibleWhenTabStripOverflows() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.width, scroll.contentView.bounds.width + 100,
                             "The fixture must really overflow the native clip view")
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0,
                             "A new selected tab must not remain offscreen to the right")
        XCTAssertEqual(scroll.contentView.bounds.maxX, document.bounds.maxX, accuracy: 5)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, model.focusedPane?.id,
                       "Revealing a tab must not take input focus from its terminal")
    }

    func testRealWorkspacePillDocumentKeepsItsVerticalViewport() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.contentView = nil; window.close() }
        let document = try XCTUnwrap(scroll.documentView as? TabStripHostingView)
        XCTAssertEqual(document.frame.height, PaneGeometry.tabStripHeight, accuracy: 0.01)
        XCTAssertEqual(document.bounds.height, PaneGeometry.tabStripHeight, accuracy: 0.01)
        XCTAssertTrue(document.safeAreaRegions.isEmpty,
                      "Native tab content must ignore the workspace titlebar safe area")
        XCTAssertEqual(document.visibleRect.minY, 0, accuracy: 0.01)
        XCTAssertEqual(document.visibleRect.height, PaneGeometry.tabStripHeight, accuracy: 0.01)
    }

    func testSelectedTabRemainsVisibleAfterWindowNarrows() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window, count: 18)
        model.selectTab(index: 10)
        settle(window)
        // Scroll-to-trailing has placed this selected middle pill at the current right edge.
        let rightEdge = scroll.contentView.bounds.maxX
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 100)
        XCTAssertLessThan(rightEdge, try XCTUnwrap(scroll.documentView).bounds.maxX - 100)
        window.setContentSize(NSSize(width: 760, height: 700))
        settle(window)
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.maxX, rightEdge - 3,
                                    "Shrinking the header must not clip the selected middle pill at the right edge")
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, model.focusedPane?.id)
    }

    func testLabelGrowthKeepsPreviouslyVisibleSelectedTabInsideClip() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.contentView.bounds.maxX, document.bounds.maxX, accuracy: 5)
        for index in model.tabs.indices { model.tabs[index].label = "Renamed workspace number \(index + 1)" }
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.maxX, document.bounds.maxX, accuracy: 5,
                       "Changing presentation width must not hide a previously visible current tab")
    }

    func testManualBrowsingIsNotResetByUnrelatedLabelGrowth() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        try browseToStart(scroll)
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 3,
                       "The fixture must still be browsing manually before metadata changes")
        for index in model.tabs.indices { model.tabs[index].label = "Renamed workspace number \(index + 1)" }
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 3,
                       "Metadata updates must not yank a manually browsing user back to the current tab")
    }

    func testLongLabelIsVisuallyBoundedWithoutTrimmingModelText() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        window.setContentSize(NSSize(width: 760, height: 700))
        let label = String(repeating: "very-long-workspace-name-", count: 40)
        model.tabs[0].label = label
        settle(window)
        XCTAssertEqual(model.currentTab?.label, label, "Display truncation must not rewrite the tab's name")
        XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).bounds.width,
                                 scroll.contentView.bounds.width + 3,
                                 "One named tab should fit inside the minimum-size window's tab strip")
    }

    func testShortLabelsKeepTheirCompactPillWidth() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        window.setContentSize(NSSize(width: 760, height: 700))
        model.tabs[0].label = "A"
        model.newTab(cwd: "/private/tmp")
        model.tabs[1].label = "B"
        settle(window)
        XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).bounds.width,
                                 scroll.contentView.bounds.width + 3,
                                 "The long-name cap must not stretch short names into oversized pills")
    }

    func testWrappedNavigationAndClosingCurrentTabRevealTheirNewSelection() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        model.selectTab(index: 0)
        model.nextTab(-1)
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.maxX, try XCTUnwrap(scroll.documentView).bounds.maxX, accuracy: 5)
        model.nextTab()
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 3)
        model.nextTab(-1)
        settle(window)
        let closing = try XCTUnwrap(model.selectedTab)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(window)
        model.closeTab(closing)
        settle(window)
        XCTAssertEqual(model.tabs.count, 11)
        XCTAssertNotEqual(model.selectedTab, closing)
        XCTAssertEqual(scroll.contentView.bounds.maxX, try XCTUnwrap(scroll.documentView).bounds.maxX, accuracy: 5,
                       "Closing a hidden current tab must reveal its newly selected adjacent survivor")
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, model.focusedPane?.id)
    }

    func testSelectingFirstTabAfterManualScrollRevealsItWithoutStealingFocus() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        let document = try XCTUnwrap(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: document.bounds.maxX - scroll.contentView.bounds.width, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
        model.selectTab(index: 0)
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minX, document.bounds.minX, accuracy: 5,
                       "Keyboard/model selection must reveal a tab hidden by manual scrolling")
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, model.focusedPane?.id)
    }

    func testReorderingHiddenSelectedTabRevealsItWithoutChangingTerminalOrZoom() throws {
        let (model, window, scroll) = try workspace()
        defer { model.closeAll(); window.close() }
        addTabs(model, window: window)
        let selected = model.selectedTab
        model.split(.rows)
        let pane = try XCTUnwrap(model.focusedPane)
        model.zoom(pane.id)
        settle(window)
        try browseToStart(scroll)
        settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 3)
        model.moveTab(-1)
        settle(window)
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertTrue(model.focusedPane === pane)
        XCTAssertEqual(model.zoomed, pane.id)
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 100,
                             "Reordering is explicit navigation, unlike an unrelated metadata update")
        XCTAssertLessThan(scroll.contentView.bounds.maxX,
                          try XCTUnwrap(scroll.documentView).bounds.maxX - 50)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, pane.id)
    }
}
