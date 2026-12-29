import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class InteractionTests: XCTestCase {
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
    private func workspace() throws -> (WorkspaceModel, NSWindow, TerminalView, NSTextField) {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        let pane = try XCTUnwrap(model.focusedPane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        let root = NSView(frame: window.contentLayoutRect)
        let terminal = TerminalView(pane: pane)
        terminal.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        let search = NSTextField(frame: NSRect(x: 0, y: 320, width: 300, height: 24))
        root.addSubview(terminal)
        root.addSubview(search)
        window.contentView = root
        return (model, window, terminal, search)
    }

    private func settleFocus() {
        let settled = expectation(description: "Pending responder changes finish")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
    }

    func testDismissingPaletteRestoresTerminalFocus() throws {
        let (model, window, terminal, search) = try workspace()
        defer { model.closeAll(); window.close() }
        settleFocus()
        model.showPalette = true
        XCTAssertTrue(window.makeFirstResponder(search))
        model.showPalette = false
        settleFocus()
        XCTAssertTrue(window.firstResponder === terminal,
                      "Closing the palette must return keyboard input to the focused pane")
    }

    func testAttachedPaneFocusAndPaletteDismissalAreImmediate() throws {
        let (model, window, terminal, search) = try workspace()
        defer { model.closeAll(); window.close() }
        XCTAssertTrue(window.makeFirstResponder(search))
        model.focus(terminal.pane.id)
        XCTAssertTrue(window.firstResponder === terminal, "An attached pane must accept the very next keystroke")
        model.showPalette = true
        XCTAssertTrue(window.makeFirstResponder(search))
        model.showPalette = false
        XCTAssertTrue(window.firstResponder === terminal, "Escape must not leave an 80 ms input gap")
    }

    func testLateAttachmentRestoresFocusWithoutStealingPaletteInput() throws {
        let (model, window, terminal, search) = try workspace()
        defer { model.closeAll(); window.close() }
        terminal.removeFromSuperview()
        model.focus(terminal.pane.id)
        settleFocus()
        window.contentView?.addSubview(terminal)
        XCTAssertTrue(window.firstResponder === terminal, "A newly attached terminal must complete pending focus")
        model.showPalette = true
        XCTAssertTrue(window.makeFirstResponder(search))
        terminal.removeFromSuperview()
        window.contentView?.addSubview(terminal)
        XCTAssertFalse(window.firstResponder === terminal, "Mounting a terminal must not override an open palette")
    }

    func testPendingPaneFocusCannotStealPaletteInput() throws {
        let (model, window, terminal, search) = try workspace()
        defer { model.closeAll(); window.close() }
        model.focus(terminal.pane.id)
        model.showPalette = true
        XCTAssertTrue(window.makeFirstResponder(search))
        settleFocus()
        XCTAssertFalse(window.firstResponder === terminal,
                       "An older pane request must not steal input from the palette")
    }

    func testPaletteSelectionWrapsAndResets() {
        var selection = PaletteSelection()
        selection.move(1, count: 2)
        XCTAssertEqual(selection.index, 1)
        selection.move(1, count: 2)
        XCTAssertEqual(selection.index, 0)
        selection.move(-1, count: 2)
        XCTAssertEqual(selection.index, 1)
        selection.reset()
        XCTAssertEqual(selection.index, 0)
        selection.move(-1, count: 0)
        XCTAssertEqual(selection.index, 0)
        XCTAssertNil(selection.validIndex(count: 0))
        selection.select(22)
        XCTAssertEqual(selection.validIndex(count: 2), 0)
        selection.move(1, count: 2)
        XCTAssertEqual(selection.index, 1)
    }

    func testPaletteTakesFocusInTheOpeningEventAndCanImmediatelyReopen() throws {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        settleFocus()
        for _ in 0..<3 {
            model.showPalette = true
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView,
                                       "Opening must move focus before the next input event")
            XCTAssertTrue(editor.isFieldEditor)
            XCTAssertEqual(editor.string, "", "Each opening must reset the previous query synchronously")
            editor.insertText("split", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(editor.string, "split")
            editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
            XCTAssertTrue(model.showPalette, "the reference app clears a nonempty query before dismissing")
            XCTAssertEqual(model.paletteQuery, "")
            XCTAssertEqual(editor.string, "")
            XCTAssertEqual(model.paletteSearchField?.stringValue, "")
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
            editor.insertText("zoom", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(model.paletteQuery, "zoom", "Typing immediately after clearing must not restore stale text")
            editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
            XCTAssertTrue(model.showPalette)
            editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
            XCTAssertFalse(model.showPalette)
            XCTAssertTrue(window.firstResponder is TerminalView)
        }
    }

    func testClosingUnfocusedPanePreservesFocus() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let first = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        model.split(.rows)
        let focused = try XCTUnwrap(model.focusedPane?.id)
        model.closePane(first)
        XCTAssertEqual(model.focusedPane?.id, focused,
                       "Closing a different pane must not move keyboard focus")
    }

    func testPaneTraversalRestoresLayoutInsteadOfFocusingHiddenPane() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let first = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane?.id)
        model.zoom(second)
        model.nextPane()
        XCTAssertEqual(model.focusedPane?.id, first)
        XCTAssertNil(model.zoomed, "the reference app restores the split layout when navigating away from a zoomed pane")
    }

    func testDirectionalFocusRestoresTargetFindFieldWithoutChangingQuery() throws {
        _ = NSApplication.shared
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let model = window.model
        let first = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane)
        settleFocus()
        model.find()
        second.updateSearchQuery("keep this query")
        settleFocus()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        model.focus(first.id)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, first.id)
        model.focusPane(.right)
        XCTAssertEqual(model.focusedPane?.id, second.id)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(second.searchOpen)
        XCTAssertEqual(second.searchQuery, "keep this query")
    }

    func testClosingBackgroundTabPreservesZoom() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let firstTab = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        let zoomed = try XCTUnwrap(model.focusedPane?.id)
        model.newTab()
        let backgroundTab = try XCTUnwrap(model.selectedTab)
        model.selectTab(firstTab)
        model.zoom(zoomed)
        model.closeTab(backgroundTab)
        XCTAssertEqual(model.selectedTab, firstTab)
        XCTAssertEqual(model.zoomed, zoomed,
                       "Closing an inactive tab must preserve the active pane's zoom")
    }

    func testZoomingNestedPaneKeepsNativeTerminalBoundToThatPane() throws {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        model.split(.columns)
        model.split(.rows)
        let target = try XCTUnwrap(model.focusedPane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        settleFocus()
        model.focus(target.id)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, target.id)
        model.zoom(target.id)
        settleFocus()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.zoomed, target.id)
        XCTAssertEqual(model.focusedPane?.id, target.id)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, target.id,
                       "The zoomed native surface must not reuse a different pane's immutable engine")
        model.zoom(target.id)
        settleFocus()
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(model.zoomed)
        XCTAssertEqual(model.focusedPane?.id, target.id)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, target.id)
    }

    func testClosedWindowsLeaveApplicationOwnership() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let window = try XCTUnwrap(delegate.windows.last)
        window.close()
        XCTAssertTrue(delegate.windows.isEmpty,
                      "The app must not retain a closed window and its terminal views")
    }

    func testQueuedPaletteCommandCannotRecreateShellsAfterWindowClose() throws {
        for query in ["", "Settings"] {
            _ = NSApplication.shared
            let delegate = AppDelegate()
            delegate.newWindow(nil)
            let window = try XCTUnwrap(delegate.windows.last)
            let model = window.model
            let original = try XCTUnwrap(model.focusedPane)
            defer { model.closeAll(); window.close() }
            settleFocus()
            // The palette wires its key handlers when SwiftUI next updates; Return sent in the
            // same run-loop turn as opening it reaches no handler, and nothing would be queued.
            model.paletteRenderedRows = []
            model.showPalette = true
            waitUntil("the palette rendered its rows") { !model.paletteRenderedRows.isEmpty }
            let search = try XCTUnwrap(model.paletteSearchField)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            search.stringValue = query
            search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
            XCTAssertEqual(search.delegate?.control?(search, textView: editor,
                doCommandBy: NSSelectorFromString("insertNewline:")), true)
            XCTAssertFalse(model.showPalette)
            // Close in the gap between submitting the command and its deferred execution.
            window.close()
            XCTAssertTrue(model.panes.isEmpty)
            settleFocus()
            XCTAssertTrue(delegate.windows.isEmpty)
            XCTAssertTrue(model.panes.isEmpty, "A queued command cannot create a shell in a closed window")
            XCTAssertTrue(model.tabs.isEmpty)
            XCTAssertNil(model.selectedTab)
            XCTAssertFalse(original.acceptsInput)
            XCTAssertFalse(model.showSettings, "A queued settings action must not present a sheet after close")
        }
    }

    func testClosedWorkspaceRejectsLateNewTab() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        model.closeAll()
        model.newTab(cwd: "/tmp")
        XCTAssertTrue(model.panes.isEmpty, "Workspace close must be terminal for PTY ownership")
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertNil(model.selectedTab)
        XCTAssertNil(model.error)
        model.newTab(cwd: "/fugue-nonexistent-" + UUID().uuidString)
        XCTAssertNil(model.error, "A rejected late request must not attempt shell startup or display an error")
        model.closeAll()
    }

    func testStaleTabSelectionCannotBlankTheWorkspace() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let stale = try XCTUnwrap(model.selectedTab)
        model.newTab()
        let current = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        model.zoom(pane.id)
        model.closeTab(stale)
        model.selectTab(stale)
        XCTAssertEqual(model.selectedTab, current, "A stale tab callback must retain the current visible workspace")
        XCTAssertTrue(model.focusedPane === pane)
        XCTAssertNotNil(model.currentTab)
        XCTAssertEqual(model.zoomed, pane.id)
    }

    func testQueuedPaletteCommandCannotTargetATabSelectedAfterSubmission() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let window = try XCTUnwrap(delegate.windows.last)
        let model = window.model
        let destination = try XCTUnwrap(model.selectedTab)
        model.newTab()
        model.split(.columns)
        defer { model.closeAll(); window.close() }
        settleFocus()
        model.showPalette = true
        let search = try XCTUnwrap(model.paletteSearchField)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        search.stringValue = "Close pane"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        let tabs = model.tabs.map(\.id)
        let panes = Set(model.panes.keys)
        XCTAssertEqual(search.delegate?.control?(search, textView: editor,
            doCommandBy: NSSelectorFromString("insertNewline:")), true)
        model.selectTab(destination)
        settleFocus()
        XCTAssertEqual(model.selectedTab, destination, "A queued command must not follow focus to a different tab")
        XCTAssertEqual(model.tabs.map(\.id), tabs)
        XCTAssertEqual(Set(model.panes.keys), panes)
    }

    func testNewWindowAfterCloseHasIndependentLiveOwnership() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let first = try XCTUnwrap(delegate.windows.last)
        first.close()
        delegate.newWindow(nil)
        let second = try XCTUnwrap(delegate.windows.last)
        defer { second.close() }
        XCTAssertFalse(second.model === first.model)
        XCTAssertEqual(second.model.tabs.count, 1)
        XCTAssertTrue(try XCTUnwrap(second.model.focusedPane).acceptsInput)
        second.model.newTab(cwd: "/tmp")
        XCTAssertEqual(second.model.tabs.count, 2, "Closing one workspace must not disable later windows")
    }

    func testIMETracksSelectionWithinMarkedText() throws {
        let (model, window, terminal, _) = try workspace()
        defer { model.closeAll(); window.close() }
        terminal.setMarkedText("中文🙂", selectedRange: NSRange(location: 2, length: 2),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(terminal.markedRange(), NSRange(location: 0, length: 4))
        XCTAssertEqual(terminal.selectedRange(), NSRange(location: 2, length: 2))
    }

    func testCancellingIMEDiscardsPreedit() throws {
        let (model, window, terminal, _) = try workspace()
        defer { model.closeAll(); window.close() }
        terminal.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        terminal.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(terminal.hasMarkedText(), "Cancelling composition must remove preedit text")
    }

    func testFilteredPaletteReturnRecoversFromAStaleHoverIndex() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FuguePaletteSelection-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set(false, forKey: "autobalanceSplits")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        model.split(.columns)
        guard case .split(let divider, _, _, _, _) = model.currentTab?.layout else {
            model.closeAll()
            return XCTFail("Missing divider")
        }
        model.resizeDivider(divider, ratio: 0.35)
        let focused = model.focusedPane?.id
        let panes = Set(model.panes.keys)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        defer {
            model.closeAll()
            window.close()
            defaults.removeTestSuite(named: suite)
        }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        model.showPalette = true
        settleFocus()
        let search = try XCTUnwrap(model.paletteSearchField)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        search.stringValue = "balance splits"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        settleFocus()
        // A hover callback from the unfiltered list can arrive after query reset.
        model.paletteSelection.select(22)
        settleFocus()
        XCTAssertEqual(search.delegate?.control?(search, textView: editor,
            doCommandBy: NSSelectorFromString("insertNewline:")), true)
        settleFocus()
        XCTAssertFalse(model.showPalette, "Return must execute the first current result without an extra arrow key")
        XCTAssertEqual(model.currentTab?.layout.dividerRatio(divider), 0.5)
        XCTAssertEqual(model.focusedPane?.id, focused)
        XCTAssertEqual(Set(model.panes.keys), panes)
        XCTAssertFalse(model.autobalanceSplits)
        XCTAssertTrue(window.firstResponder is TerminalView)
    }

    func testPaletteKeyboardNavigationExecutesSelectedCommand() throws {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        model.split(.columns)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        model.showPalette = true
        settleFocus()
        host.layoutSubtreeIfNeeded()
        func searchField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == "command-search" { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let search = try XCTUnwrap(searchField(in: host))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor)
        // Build 1853 ranks "split pane" results Up, Left, Down, Right (shorter titles first).
        let before = try XCTUnwrap(model.focusedPane?.id)
        search.stringValue = "split pane"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        settleFocus()
        XCTAssertEqual(search.delegate?.control?(search, textView: editor, doCommandBy: NSSelectorFromString("moveDown:")), true)
        settleFocus()
        XCTAssertEqual(search.delegate?.control?(search, textView: editor, doCommandBy: NSSelectorFromString("insertNewline:")), true)
        settleFocus()
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.panes.count, 3, "Down then Enter should execute Split Pane Left, not Split Pane Up")
        let frames = model.paneFrames()
        let created = try XCTUnwrap(model.focusedPane?.id)
        XCTAssertLessThan(try XCTUnwrap(frames.first { $0.id == created }?.rect.minX), try XCTUnwrap(frames.first { $0.id == before }?.rect.minX))
        XCTAssertTrue(window.firstResponder is TerminalView)
    }
}
