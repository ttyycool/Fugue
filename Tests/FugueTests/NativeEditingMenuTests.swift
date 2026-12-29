import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class NativeEditingMenuTests: XCTestCase {
    private func prepareApplication() throws -> Bool {
        _ = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1"
        if background {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else {
                throw NSError(domain: "NativeEditingMenuFixture", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Background editor checks require prohibited activation"])
            }
        }
        return background
    }

    func testPaletteEditorUsesNativeDeleteUndoAndRedoWithoutTouchingClipboard() throws {
        let background = try prepareApplication()
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        let suite = TestDefaults.name("fugue-native-editing-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host; model.window = window
        let delegate = AppDelegate()
        defer {
            XCTAssertFalse(window.isVisible)
            XCTAssertTrue(model.panes.isEmpty, "The editor fixture must not spawn a PTY")
            if background { XCTAssertFalse(NSApp.isActive) }
            model.closeAll(); window.close()
            NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu
            defaults.removeTestSuite(named: suite)
        }
        delegate.buildMenu()
        let edit = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "Edit")?.submenu)
        let undo = try XCTUnwrap(edit.item(withTitle: "Undo"))
        let redo = try XCTUnwrap(edit.item(withTitle: "Redo"))
        let cut = try XCTUnwrap(edit.item(withTitle: "Cut"))
        let delete = try XCTUnwrap(edit.item(withTitle: "Delete"))
        XCTAssertEqual(undo.keyEquivalent, "z")
        XCTAssertEqual(undo.keyEquivalentModifierMask, .command)
        XCTAssertEqual(redo.keyEquivalent, "z")
        XCTAssertEqual(redo.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(cut.keyEquivalent, "x")
        for item in [undo, redo, cut, delete] {
            XCTAssertNil(item.target, "Text editing must resolve through the native responder chain, not the workspace delegate")
        }
        XCTAssertEqual(cut.action, #selector(NSText.cut(_:)))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        model.showPalette = true
        let field = try XCTUnwrap(model.paletteSearchField)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        let clipboardRevision = NSPasteboard.general.changeCount
        editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing()
        // Separate user operations must get separate native event/undo groups.
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(model.paletteQuery, "abc")
        editor.setSelectedRange(NSRange(location: 1, length: 1))
        func perform(_ item: NSMenuItem) throws {
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(window.firstResponder?.tryToPerform(action, with: item) == true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        try perform(delete)
        XCTAssertEqual(model.paletteQuery, "ac")
        try perform(undo)
        XCTAssertEqual(editor.string, "abc")
        XCTAssertEqual(model.paletteQuery, "abc")
        try perform(redo)
        XCTAssertEqual(editor.string, "ac")
        XCTAssertEqual(model.paletteQuery, "ac")
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboardRevision, "Delete/Undo/Redo must not write the user's clipboard")
        model.showPalette = false
        XCTAssertFalse(window.firstResponder === editor)
    }

    func testUndoObservationFollowsOnlyTheEditingFieldAndReleasesOnDetachment() throws {
        let background = try prepareApplication()
        final class Changes: NSObject, NSTextFieldDelegate {
            var values: [String] = []
            func controlTextDidChange(_ notification: Notification) {
                values.append((notification.object as? NSTextField)?.stringValue ?? "?")
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer {
            XCTAssertFalse(window.isVisible)
            if background { XCTAssertFalse(NSApp.isActive) }
            window.close()
        }
        let root = try XCTUnwrap(window.contentView)
        let first = QueryTextField(frame: NSRect(x: 20, y: 10, width: 300, height: 25))
        let second = QueryTextField(frame: NSRect(x: 20, y: 50, width: 300, height: 25))
        let firstChanges = Changes(), secondChanges = Changes()
        first.delegate = firstChanges; second.delegate = secondChanges
        root.addSubview(first); root.addSubview(second)
        func tick() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(window.makeFirstResponder(first))
        let initial = try XCTUnwrap(first.currentEditor() as? NSTextView)
        initial.insertText("first", replacementRange: NSRange(location: NSNotFound, length: 0))
        initial.breakUndoCoalescing(); tick()
        XCTAssertTrue(window.makeFirstResponder(second))
        let editor = try XCTUnwrap(second.currentEditor() as? NSTextView)
        editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing(); tick()
        editor.setSelectedRange(NSRange(location: 1, length: 1)); editor.delete(nil); tick()
        let previous = firstChanges.values
        XCTAssertTrue(editor.tryToPerform(NativeEditingSelectors.undo, with: nil)); tick()
        XCTAssertEqual(secondChanges.values.last, "abc")
        XCTAssertEqual(firstChanges.values, previous, "A window's shared field editor must not notify its inactive field")
        let manager = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(window.makeFirstResponder(nil))
        let ended = secondChanges.values
        NotificationCenter.default.post(name: .NSUndoManagerDidUndoChange, object: manager)
        XCTAssertEqual(secondChanges.values, ended, "An ended editor cannot receive late undo notifications")
        weak var detached: QueryTextField?
        autoreleasepool {
            let field = QueryTextField(frame: .zero)
            root.addSubview(field); detached = field; field.removeFromSuperview()
        }
        XCTAssertNil(detached, "Undo observation must not retain a detached input field")
    }

    func testFindUndoRedoUpdatesSearchAndClosedFindRejectsLateUndo() throws {
        let background = try prepareApplication()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let bar = TerminalFindView(pane: pane, dark: false)
        window.contentView = bar
        defer {
            XCTAssertFalse(window.isVisible)
            if background { XCTAssertFalse(NSApp.isActive) }
            pane.close(); window.close()
        }
        let scene = Array("cart\r\ncart\r\ncat\r\n".utf8)
        tc_terminal_write(pane.engine, scene, scene.count)
        pane.openSearch()
        let editor = try XCTUnwrap(bar.field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        func tick() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        func assertQuery(_ query: String, matches: Int, file: StaticString = #filePath, line: UInt = #line) {
            tick()
            let deadline = Date().addingTimeInterval(5)
            while pane.searchState.busy, Date() < deadline { tick() }
            XCTAssertEqual(editor.string, query, file: file, line: line)
            XCTAssertEqual(pane.searchQuery, query, file: file, line: line)
            XCTAssertFalse(pane.searchState.busy, file: file, line: line)
            XCTAssertEqual(pane.searchState.total, matches, file: file, line: line)
        }
        editor.insertText("cart", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing()
        assertQuery("cart", matches: 2)
        editor.setSelectedRange(NSRange(location: 2, length: 1)); editor.delete(nil)
        assertQuery("cat", matches: 1)
        XCTAssertTrue(editor.tryToPerform(NativeEditingSelectors.undo, with: nil))
        assertQuery("cart", matches: 2)
        XCTAssertTrue(editor.tryToPerform(NativeEditingSelectors.redo, with: nil))
        assertQuery("cat", matches: 1)
        pane.closeSearch()
        _ = editor.tryToPerform(NativeEditingSelectors.undo, with: nil)
        tick()
        XCTAssertFalse(pane.searchOpen)
        XCTAssertEqual(pane.searchQuery, "")
        XCTAssertFalse(pane.isSearchScheduled)
        pane.openSearch()
        XCTAssertEqual(bar.field.stringValue, "")
        XCTAssertEqual(pane.searchQuery, "")
    }

    func testClosedPathBrowserRejectsLateEditingCommandsWithoutStartingWork() throws {
        let background = try prepareApplication()
        let suite = TestDefaults.name("fugue-closed-path-editing-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let browser = TerminalPathBrowser(paneID: UUID(), tabID: UUID(), directory: "/tmp",
                                          defaults: defaults, dark: false, purpose: .goToDirectory)
        defer {
            XCTAssertFalse(browser.panel.isVisible)
            if background { XCTAssertFalse(NSApp.isActive) }
            browser.panel.close(); defaults.removeTestSuite(named: suite)
        }
        let initial = browser.field.stringValue
        let editor = NSTextView()
        editor.string = initial
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.field))
        XCTAssertFalse(browser.loading)
        for action in ["moveDown:", "moveUp:", "insertTab:", "insertNewline:", "cancelOperation:", "deleteToBeginningOfLine:"] {
            XCTAssertFalse(browser.control(browser.field, textView: editor, doCommandBy: Selector(action)), "A closed browser cannot consume \(action)")
        }
        browser.reload(); browser.move(1); browser.complete()
        XCTAssertFalse(browser.removeSelectedRecent())
        XCTAssertEqual(browser.field.stringValue, initial)
        XCTAssertEqual(editor.string, initial)
        XCTAssertFalse(browser.loading, "Late native callbacks cannot start a hidden directory scan")
        XCTAssertFalse(browser.isOpen)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
}
