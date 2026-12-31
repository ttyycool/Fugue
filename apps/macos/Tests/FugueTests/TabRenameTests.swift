import AppKit
import XCTest
@testable import Fugue

final class TabRenameTests: XCTestCase {
    private var shell: String?
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func workspace() -> WorkspaceWindow {
        let window = WorkspaceWindow(directory: "/tmp")
        window.makeKeyAndOrderFront(nil)
        waitUntil { window.model.paletteSearchField?.window === window && window.model.focusedPane?.view?.window === window }
        return window
    }
    private func editor(_ model: WorkspaceModel) throws -> NSTextView {
        try XCTUnwrap(model.paletteSearchField?.currentEditor() as? NSTextView)
    }
    private func command(_ selector: String, model: WorkspaceModel) throws {
        try editor(model).doCommand(by: NSSelectorFromString(selector))
    }
    /// The palette wires its key handlers when SwiftUI next updates (`CommandPaletteView.wireFieldHandlers`),
    /// so Return sent in the same run-loop turn as opening it reaches no handler. A real key event
    /// always arrives after that update; wait for the rendered list as the equivalent.
    private func openPalette(_ model: WorkspaceModel, _ open: () -> Void) {
        model.paletteRenderedRows = []
        open()
        waitUntil("the palette rendered its rows") { !model.paletteRenderedRows.isEmpty }
    }
    private func openFromPalette(_ model: WorkspaceModel) throws {
        openPalette(model) { model.showPalette = true }
        try editor(model).insertText("Rename Tab", replacementRange: NSRange(location: NSNotFound, length: 0))
        try command("insertNewline:", model: model)
        XCTAssertNotNil(model.paletteRenameTabID)
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(try editor(model).string, "")
    }
    func testNativeRenamePreviewCommitAndRestoreDefaultKeepTheSameTerminal() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        model.tabs[0].label = "Original label"
        try openFromPalette(model)
        XCTAssertEqual(model.tabRenameActionTitle, "Restore Default Title")
        try editor(model).insertText("  \u{65b0}\u{540d}\u{79f0}\u{1f642}  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(model.currentTab?.label, "Original label", "Typing is preview-only until Return")
        XCTAssertEqual(model.tabRenameActionTitle, "Rename to “\u{65b0}\u{540d}\u{79f0}\u{1f642}”")
        try command("insertNewline:", model: model)
        XCTAssertEqual(model.currentTab?.label, "\u{65b0}\u{540d}\u{79f0}\u{1f642}")
        XCTAssertFalse(model.showPalette)
        XCTAssertNil(model.paletteRenameTabID)
        XCTAssertTrue(model.focusedPane === pane)
        XCTAssertTrue(window.firstResponder === pane.view)
        openPalette(model) { model.renameTab() }
        try command("insertNewline:", model: model)
        XCTAssertNil(model.currentTab?.label)
        XCTAssertTrue(model.focusedPane === pane)
        XCTAssertTrue(pane.acceptsInput)
    }
    func testEscapeClearsDraftReturnsToParentQueryThenCloses() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        model.tabs[0].label = "Keep me"
        try openFromPalette(model)
        try editor(model).insertText("Uncommitted", replacementRange: NSRange(location: NSNotFound, length: 0))
        try command("cancelOperation:", model: model)
        XCTAssertNotNil(model.paletteRenameTabID)
        XCTAssertEqual(model.paletteQuery, "")
        try command("cancelOperation:", model: model)
        XCTAssertNil(model.paletteRenameTabID)
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteQuery, "Rename Tab")
        XCTAssertEqual(try editor(model).string, "Rename Tab")
        try command("cancelOperation:", model: model)
        XCTAssertEqual(model.paletteQuery, "")
        try command("cancelOperation:", model: model)
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.currentTab?.label, "Keep me")
        openPalette(model) { model.renameTab() }
        try command("cancelOperation:", model: model)
        XCTAssertFalse(model.showPalette, "A direct entry has no parent palette level")
    }
    func testInvalidOrStaleRenameCannotChangeAnotherTabOrClosedWorkspace() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        let original = try XCTUnwrap(model.selectedTab)
        model.tabs[0].label = "Keep me"
        model.renameTab()
        model.paletteQuery = "bad\nname"
        XCTAssertFalse(model.canSubmitTabRename)
        model.submitTabRename()
        XCTAssertEqual(model.currentTab?.label, "Keep me")
        model.paletteQuery = "Valid but stale"
        model.newTab(cwd: "/tmp")
        XCTAssertFalse(model.showPalette)
        model.submitTabRename()
        XCTAssertEqual(model.tabs.first(where: { $0.id == original })?.label, "Keep me")
        XCTAssertNil(model.currentTab?.label)
        model.closeAll()
        model.renameTab(); model.submitTabRename()
        XCTAssertFalse(model.showPalette)
        XCTAssertTrue(model.tabs.isEmpty)
    }
    func testATabsLabelMovesWithItToItsOwnWindow() throws {
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        defer { for window in Array(delegate.windows) { window.close() } }
        let source = try XCTUnwrap(delegate.windows.first)
        XCTAssertNotNil(source.model.newTab(cwd: "/tmp"))
        waitUntil { source.model.focusedPane?.view?.window === source }
        let pane = try XCTUnwrap(source.model.focusedPane)
        let id = try XCTUnwrap(source.model.selectedTab)
        try source.model.setTabLabel(id, label: "Separated tab")
        source.model.presentTab()
        let destination = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(destination === source)
        waitUntil { pane.view?.window === destination }
        XCTAssertEqual(destination.model.currentTab?.label, "Separated tab")
        // Each window renames its own tabs.
        destination.model.renameTab()
        XCTAssertEqual(destination.model.paletteRenameTabID, id)
        destination.model.paletteQuery = "Renamed there"
        destination.model.submitTabRename()
        XCTAssertEqual(destination.model.currentTab?.label, "Renamed there")
        XCTAssertNil(source.model.currentTab?.label)
        XCTAssertTrue(pane.acceptsInput)
    }

    func testInactiveTabMenuActionsPreserveActiveTerminalAndTargetIdentity() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        let target = try XCTUnwrap(model.selectedTab)
        let targetPane = try XCTUnwrap(model.focusedPane)
        model.newTab(cwd: "/tmp")
        let active = try XCTUnwrap(model.selectedTab)
        let activePane = try XCTUnwrap(model.focusedPane)
        waitUntil { activePane.view?.window === window }
        let order = model.tabs.map(\.id)
        XCTAssertTrue(model.canMoveTab(1, tab: target))
        model.moveTab(1, tab: target)
        XCTAssertEqual(model.tabs.map(\.id), Array(order.reversed()))
        XCTAssertFalse(model.canMoveTab(1, tab: target))
        XCTAssertEqual(model.selectedTab, active)
        XCTAssertTrue(model.focusedPane === activePane)
        openPalette(model) { model.renameTab(target) }
        XCTAssertEqual(model.selectedTab, active)
        XCTAssertEqual(model.paletteRenameTabID, target)
        try editor(model).insertText("Inactive renamed", replacementRange: NSRange(location: NSNotFound, length: 0))
        try command("insertNewline:", model: model)
        XCTAssertEqual(model.tabs.first { $0.id == target }?.label, "Inactive renamed")
        XCTAssertNil(model.currentTab?.label)
        XCTAssertTrue(window.firstResponder === activePane.view)
        model.renameTab(target)
        model.paletteQuery = "Stale rename"
        model.closeTab(target)
        XCTAssertFalse(model.showPalette)
        model.submitTabRename()
        model.renameTab(target)
        model.moveTab(-1, tab: target)
        XCTAssertFalse(model.canMoveTab(-1, tab: target))
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.tabs.map(\.id), [active])
        XCTAssertNil(model.currentTab?.label)
        XCTAssertFalse(targetPane.acceptsInput)
        XCTAssertTrue(activePane.acceptsInput)
    }
}
