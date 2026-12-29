import AppKit
import SwiftUI
import CTerminal
import XCTest
@testable import Fugue

final class SearchTests: XCTestCase {
    // Panes here start a real shell. The user's own shell can redraw or clear the screen while it
    // starts (prompt frameworks do), which removes the text these tests search for.
    private var shell: String?
    override func setUp() {
        super.setUp()
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func query(_ terminal: OpaquePointer, _ text: String) {
        let bytes = Array(text.utf8)
        XCTAssertTrue(tc_terminal_search_set(terminal, bytes, bytes.count))
    }
    private func settle(_ terminal: OpaquePointer) -> TCSearchState {
        var state = TCSearchState()
        for _ in 0..<10000 {
            XCTAssertTrue(tc_terminal_search_step(terminal, &state))
            if !state.busy { return state }
        }
        XCTFail("Bounded search did not complete")
        return state
    }
    private func text(_ terminal: OpaquePointer, selected: Bool = false) -> String {
        var count = 0
        guard let bytes = selected ? tc_terminal_selection_text(terminal, &count) : tc_terminal_viewport_text(terminal, &count) else { return "" }
        defer { tc_buffer_free(bytes, count) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
    }
    private func activeCells(_ terminal: OpaquePointer) -> [(Int, Int)] {
        var positions: [(Int, Int)] = []
        var cursor = TCCursor()
        withUnsafeMutablePointer(to: &positions) { context in
            tc_terminal_render(terminal, context, { context, cell in
                if let context, let cell, cell.pointee.search_active {
                    context.assumingMemoryBound(to: [(Int, Int)].self).pointee.append((Int(cell.pointee.column), Int(cell.pointee.row)))
                }
            }, &cursor)
        }
        return positions
    }

    func testSearchFindsHistoryAndWrapsWithoutReplacingSelection() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(24, 6))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "needle-old\r\n" + (0..<80).map { "line-\($0)" }.joined(separator: "\r\n") + "\r\nNEEDLE-new")
        tc_terminal_selection_all(terminal)
        let original = text(terminal, selected: true)
        query(terminal, "needle")
        var state = settle(terminal)
        XCTAssertEqual(state.total, 2)
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        XCTAssertEqual(state.selected, 0)
        XCTAssertTrue(text(terminal).contains("NEEDLE-new"))
        XCTAssertEqual(activeCells(terminal).count, 6)
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        XCTAssertEqual(state.selected, 1)
        XCTAssertTrue(text(terminal).contains("needle-old"))
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        XCTAssertEqual(state.selected, 0)
        XCTAssertEqual(tc_terminal_search_move(terminal, false, &state), 1)
        XCTAssertEqual(state.selected, 1)
        XCTAssertEqual(text(terminal, selected: true), original)
        tc_terminal_search_end(terminal)
        XCTAssertTrue(activeCells(terminal).isEmpty)
        XCTAssertEqual(text(terminal, selected: true), original)
    }

    func testSearchHighlightsSoftWrappedUnicodeAndWideCellTails() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(8, 5))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "xxxx中文🙂e\u{301}end")
        query(terminal, "中文🙂e\u{301}")
        var state = settle(terminal)
        XCTAssertEqual(state.total, 1)
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        let cells = activeCells(terminal)
        XCTAssertEqual(cells.count, 7, "Every occupied cell, including wide tails, must be highlighted")
        XCTAssertTrue(cells.contains { $0.1 == 0 })
        XCTAssertTrue(cells.contains { $0.1 == 1 })
        tc_terminal_resize(terminal, 20, 5)
        state = settle(terminal)
        XCTAssertEqual(state.total, 1)
        // Reflow invalidates flattened match positions; navigation must reselect safely.
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        XCTAssertTrue(state.has_selected)
        XCTAssertEqual(activeCells(terminal).count, 7)
    }

    func testRenderingBeforeSearchRefreshAfterReflowKeepsHighlightsNavigable() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(64, 13))
        defer { tc_terminal_free(terminal) }
        feed(terminal, String(repeating: "filler\r\n", count: 9) + "needle-old\r\nneedle-middle\r\n" +
             String(repeating: "a", count: 120) + "needle")
        query(terminal, "needle")
        var state = settle(terminal)
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        XCTAssertEqual(activeCells(terminal).count, 6)
        for columns: UInt16 in [60, 64, 60, 64] {
            tc_terminal_resize(terminal, columns, 13)
            // Native layout can draw before the pane's periodic search refresh.
            _ = activeCells(terminal)
            state = settle(terminal)
            XCTAssertEqual(state.total, 3)
            XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
            XCTAssertTrue(state.has_selected)
            XCTAssertEqual(activeCells(terminal).count, 6,
                           "Rendering before search refresh must not discard reflowed match positions")
            XCTAssertEqual(activeCells(terminal).count, 6,
                           "The active highlight must survive a subsequent unchanged draw")
        }
    }

    func testRealShellPromptRedrawPreservesSearchHighlightsAfterResize() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let view = TerminalView(pane: pane)
        let metrics = TerminalMetrics(fontSize: 14)
        func size(_ columns: Int) -> NSSize {
            NSSize(width: CGFloat(columns) * metrics.cell.width + TerminalMetrics.horizontalInset * 2,
                   height: 13 * metrics.cell.height + TerminalMetrics.verticalInset * 2)
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size(64)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { pane.close(); window.close() }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("examples/showcase.sh").path.replacingOccurrences(of: "'", with: "'\\''")
        pane.send(Data("PS1='READY>'; sh '\(script)' links\n".utf8))
        let ready = expectation(description: "Real shell links output and prompt are ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            let output = pane.capture()
            if output.contains("Wrapped address:") && output.hasSuffix("READY>") {
                timer.invalidate(); ready.fulfill()
            }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        pane.openSearch()
        pane.updateSearchQuery("example")
        settle(pane)
        let expected = pane.capture().lowercased().components(separatedBy: "example").count - 1
        XCTAssertGreaterThanOrEqual(expected, 3)
        XCTAssertEqual(pane.searchState.total, expected)
        XCTAssertEqual(activeCells(pane.engine).count, 7)
        for columns in [60, 64, 60, 64] {
            window.setContentSize(size(columns))
            window.contentView?.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            // Include the real integrated shell's redraw after SIGWINCH, not only VT reflow.
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            settle(pane)
            pane.moveSearch(older: true)
            XCTAssertEqual(pane.searchState.total, expected)
            XCTAssertNotNil(pane.searchState.selected)
            XCTAssertEqual(activeCells(pane.engine).count, 7,
                           "Search navigation after prompt redraw must keep its active match visible")
        }
    }

    func testLiveOutputAndAlternateScreenKeepIndependentSearchResults() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(24, 6))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "needle-primary")
        query(terminal, "needle")
        var state = settle(terminal)
        XCTAssertEqual(tc_terminal_search_move(terminal, true, &state), 1)
        feed(terminal, "\r\nneedle-added")
        state = settle(terminal)
        XCTAssertEqual(state.total, 2)
        XCTAssertTrue(state.has_selected)
        feed(terminal, "\u{1b}[?1049hneedle-alternate")
        state = settle(terminal)
        XCTAssertEqual(state.total, 1)
        feed(terminal, "\u{1b}[?1049l")
        state = settle(terminal)
        XCTAssertEqual(state.total, 2)
        XCTAssertTrue(state.has_selected)
        query(terminal, "missing")
        state = settle(terminal)
        XCTAssertEqual(state.total, 0)
        XCTAssertFalse(state.has_selected)
        XCTAssertTrue(activeCells(terminal).isEmpty)
        query(terminal, "")
        state = settle(terminal)
        XCTAssertEqual(state.total, 0)
        XCTAssertFalse(state.busy)
    }

    private func hostedWorkspace() -> (WorkspaceModel, NSWindow, NSHostingView<WorkspaceView>) {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        host.layoutSubtreeIfNeeded()
        return (model, window, host)
    }

    private func settle(_ pane: TerminalPane) {
        for _ in 0..<10000 {
            pane.refreshSearch()
            if !pane.searchState.busy { return }
        }
        XCTFail("Pane search did not finish its bounded steps")
    }

    func testFindFocusImmediateTypingNavigationEscapeAndReopening() throws {
        let (model, window, host) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let pane = try XCTUnwrap(model.focusedPane)
        // End on a new line: the pane's shell is starting, and a prompt drawn while the cursor is
        // still on the last needle's line would overwrite it and leave one match.
        feed(pane.engine, "\r\nfugue-find-needle-old\r\nfugue-find-needle-new\r\n")
        for iteration in 0..<3 {
            model.find()
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(editor.isFieldEditor, "Cmd+F must focus before another input event")
            editor.insertText("fugue-find-needle", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(pane.searchQuery, "fugue-find-needle")
            settle(pane)
            XCTAssertEqual(pane.searchState.total, 2)
            XCTAssertEqual(pane.searchState.selected, 0)
            if iteration == 0 {
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(".build/terminal-find-workspace.png"))
            }
            editor.doCommand(by: NSSelectorFromString("insertNewline:"))
            XCTAssertEqual(pane.searchState.selected, 1)
            editor.doCommand(by: NSSelectorFromString("moveDown:"))
            XCTAssertEqual(pane.searchState.selected, 1, "Arrow keys retain ordinary field editing")
            model.findNext(older: false)
            XCTAssertEqual(pane.searchState.selected, 0)
            XCTAssertTrue(window.firstResponder === editor)
            editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
            XCTAssertFalse(pane.searchOpen)
            XCTAssertFalse(pane.isSearchScheduled)
            XCTAssertTrue(window.firstResponder === pane.view)
            XCTAssertEqual(pane.searchQuery, "", "the reference app starts a new empty query after closing Find")
            let bar = try XCTUnwrap(pane.searchBar)
            XCTAssertEqual(bar.field.stringValue, "")
            bar.field.stringValue = "late field notification"
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
            XCTAssertEqual(pane.searchQuery, "", "A closed field must not resurrect the old search")
        }
    }

    func testFindDoesNotReplaceCopySelectionAndClearStopsScanning() throws {
        let pane = try TerminalPane(cwd: "/tmp")
        defer { pane.close() }
        feed(pane.engine, "needle-first\r\nneedle-second")
        tc_terminal_selection_all(pane.engine)
        let selection = text(pane.engine, selected: true)
        pane.openSearch()
        pane.updateSearchQuery("needle")
        settle(pane)
        XCTAssertEqual(pane.searchState.total, 2)
        XCTAssertFalse(pane.isSearchScheduled, "Settled search must not allocate an idle timer")
        XCTAssertTrue(pane.isSearchTimerParked)
        pane.moveSearch(older: true)
        XCTAssertEqual(text(pane.engine, selected: true), selection)
        pane.updateSearchQuery("")
        XCTAssertEqual(pane.searchState, TerminalSearchState())
        XCTAssertFalse(pane.isSearchScheduled)
        XCTAssertTrue(activeCells(pane.engine).isEmpty)
        pane.updateSearchQuery("needle")
        pane.close()
        XCTAssertFalse(pane.isSearchScheduled)
        XCTAssertTrue(activeCells(pane.engine).isEmpty)
    }

    func testFindIsIndependentAcrossPanesAndTabFocus() throws {
        let (model, window, host) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let firstTab = try XCTUnwrap(model.selectedTab)
        let first = try XCTUnwrap(model.focusedPane)
        model.find()
        first.updateSearchQuery("first-query")
        model.split(.columns)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
        let second = try XCTUnwrap(model.focusedPane)
        XCTAssertFalse(second.searchOpen)
        model.find()
        second.updateSearchQuery("second-query")
        model.focus(first.id)
        XCTAssertTrue(first.searchBar?.field.currentEditor() === window.firstResponder,
                      "bar=\(String(describing: first.searchBar?.window)), terminal=\(String(describing: first.view?.window)), responder=\(String(describing: window.firstResponder)), focused=\(model.focusedPane?.id == first.id)")
        XCTAssertEqual(first.searchQuery, "first-query")
        XCTAssertEqual(second.searchQuery, "second-query")
        model.newTab()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        model.selectTab(firstTab)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(first.searchBar?.field.currentEditor() === window.firstResponder)
        model.closePane(second.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(first.searchBar?.field.currentEditor() === window.firstResponder)
        model.showPalette = true
        let paletteEditor = window.firstResponder
        XCTAssertFalse(first.searchBar?.field.currentEditor() === paletteEditor)
        model.find()
        XCTAssertFalse(model.showPalette, "Find must not focus a terminal field underneath the palette")
        XCTAssertTrue(first.searchBar?.field.currentEditor() === window.firstResponder)
        first.closeSearch()
        model.showSettings = true
        model.find()
        model.findNext(older: true)
        XCTAssertFalse(first.searchOpen, "Find must not steal a modal settings responder")
        model.showSettings = false
        model.error = "Test modal error"
        model.find()
        XCTAssertFalse(first.searchOpen)
    }

    func testFindBarFitsNarrowPaneAndKeepsTerminalHitTestingOutsideIt() throws {
        let (model, window, _) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let pane = try XCTUnwrap(model.focusedPane)
        model.find()
        let bar = try XCTUnwrap(pane.searchBar)
        bar.frame.size = NSSize(width: 130, height: 34)
        bar.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(bar.field.frame.width, 0)
        for control in bar.subviews where !control.isHidden {
            XCTAssertTrue(bar.bounds.contains(control.frame), "Find controls must stay inside a narrow pane")
        }
        let terminal = try XCTUnwrap(pane.view)
        let point = terminal.convert(NSPoint(x: 24, y: 100), to: nil)
        XCTAssertTrue(window.contentView?.hitTest(point) === terminal,
                      "An open find overlay must not steal clicks across the whole terminal")
    }

    func testFindNavigationButtonsFocusOwningPaneBeforeQueryInput() throws {
        for label in ["Find Next", "Find Previous"] {
            let (model, window, host) = hostedWorkspace()
            defer { model.closeAll(); window.close() }
            let first = try XCTUnwrap(model.focusedPane)
            model.find()
            first.updateSearchQuery("needle")
            model.split(.columns)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
            feed(first.engine, "\r\nneedle-old\r\nneedle-new")
            settle(first)
            if label == "Find Previous" {
                first.moveSearch(older: true)
                first.moveSearch(older: false)
            }
            let second = try XCTUnwrap(model.focusedPane)
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertTrue(window.firstResponder === second.view)
            let bar = try XCTUnwrap(first.searchBar)
            XCTAssertTrue(bar.window === window, "The tested button must belong to the attached find bar")
            let button = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label })
            XCTAssertTrue(button.isEnabled)
            button.performClick(nil)
            XCTAssertEqual(first.searchState.selected, 1)
            XCTAssertEqual(model.focusedPane?.id, first.id,
                           "Navigation in another pane must make that pane the input owner")
            let editor = try XCTUnwrap(bar.field.currentEditor() as? NSTextView,
                                      "Typing after match navigation must edit the clicked pane's query")
            XCTAssertTrue(window.firstResponder === editor)
            editor.insertText("changed-query", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(first.searchQuery, "changed-query")
            XCTAssertEqual(second.searchQuery, "")
        }
    }

    func testInitialPreviousButtonGateDoesNotBlockWrappingShortcutAndResetsOnClose() throws {
        let (model, window, _) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let pane = try XCTUnwrap(model.focusedPane)
        feed(pane.engine, "\r\nreference-gate-old\r\nreference-gate-middle\r\nreference-gate-new")
        model.find()
        pane.updateSearchQuery("reference-gate")
        settle(pane)
        let bar = try XCTUnwrap(pane.searchBar)
        func button(_ label: String) throws -> NSButton {
            try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label })
        }
        let previous = try button("Find Previous"), next = try button("Find Next")
        XCTAssertEqual(pane.searchState.total, 3)
        XCTAssertEqual(pane.searchState.selected, 0)
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(next.isEnabled)
        // Repeated Cmd-F focuses the field without starting another find session.
        model.find()
        XCTAssertFalse(previous.isEnabled)
        model.findNext(older: false)
        XCTAssertEqual(pane.searchState.selected, 2, "Initial Shift-Cmd-G still wraps, as in reference app")
        XCTAssertTrue(previous.isEnabled)
        pane.updateSearchQuery("reference-gate-new")
        settle(pane)
        XCTAssertTrue(previous.isEnabled, "Editing the query retains the session's navigation state")
        pane.updateSearchQuery("not-present-7FC2")
        settle(pane)
        XCTAssertFalse(previous.isEnabled)
        XCTAssertFalse(next.isEnabled)
        pane.updateSearchQuery("reference-gate")
        settle(pane)
        XCTAssertTrue(previous.isEnabled)
        let done = try button("Done")
        done.performClick(nil)
        XCTAssertFalse(pane.searchOpen)
        XCTAssertFalse(pane.hasNavigatedSearch)
        model.find()
        pane.updateSearchQuery("reference-gate")
        settle(pane)
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(next.isEnabled)
    }

    func testFindNavigationButtonsPreserveQueryCaretAndPartialSelection() throws {
        let (model, window, _) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let pane = try XCTUnwrap(model.focusedPane)
        feed(pane.engine, "\r\nneedle-old\r\nneedle-new")
        model.find()
        pane.updateSearchQuery("needle")
        settle(pane)
        let bar = try XCTUnwrap(pane.searchBar)
        let editor = try XCTUnwrap(bar.field.currentEditor() as? NSTextView)
        for (label, range) in [("Find Next", NSRange(location: 3, length: 0)),
                               ("Find Previous", NSRange(location: 1, length: 2))] {
            editor.setSelectedRange(range)
            let button = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label })
            button.performClick(nil)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), range,
                           "Match navigation must not reset the query caret or select the entire query")
        }
        editor.insertText("X", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(pane.searchQuery, "nXdle", "Editing must replace only the user's partial query selection")
    }

    func testFindRefreshesOutputAndReselectsAfterReflow() throws {
        let pane = try TerminalPane(cwd: "/tmp")
        defer { pane.close() }
        feed(pane.engine, "needle-one")
        pane.openSearch()
        pane.updateSearchQuery("needle")
        feed(pane.engine, "\r\nneedle-two")
        pane.refreshSearch()
        XCTAssertEqual(pane.searchState.total, 2)
        tc_terminal_resize(pane.engine, 10, 6)
        settle(pane)
        XCTAssertEqual(pane.searchState.total, 2)
        XCTAssertNotNil(pane.searchState.selected)
        XCTAssertEqual(activeCells(pane.engine).count, 6)
    }

    func testLargeHistorySearchYieldsAndCanBeCancelled() throws {
        let pane = try TerminalPane(cwd: "/tmp")
        defer { pane.close() }
        feed(pane.engine, (0..<15000).map { "history-\($0)-needle\r\n" }.joined())
        pane.openSearch()
        pane.updateSearchQuery("needle")
        XCTAssertTrue(pane.searchState.busy, "Large history must not be searched synchronously in the opening event")
        XCTAssertTrue(pane.isSearchScheduled)
        pane.closeSearch()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertFalse(pane.isSearchScheduled)
        XCTAssertEqual(pane.searchState, TerminalSearchState())
        XCTAssertEqual(pane.searchQuery, "", "Closing Find clears the draft, as in the reference app")
        pane.openSearch()
        pane.updateSearchQuery("needle")
        settle(pane)
        XCTAssertEqual(pane.searchState.total, 15000)
        XCTAssertEqual(pane.searchState.selected, 0)
    }

    func testNativeRendererPaintsDistinctActiveAndOtherMatchesInBothThemes() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let pane = try TerminalPane(cwd: "/tmp")
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { pane.close(); window.close() }
            let view = TerminalView(pane: pane)
            window.contentView = view
            view.dark = dark
            feed(pane.engine, "\u{1b}[?25lneedle-old\r\nneedle-new")
            pane.openSearch()
            pane.updateSearchQuery("needle")
            settle(pane)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
            let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
            for (row, rgb) in [(0, dark ? 0x635635 : 0xf5e4ab), (1, dark ? 0x805d39 : 0xe7b471)] {
                let rect = view.cellRect(0, row).union(view.cellRect(5, row))
                var pixels = 0
                for y in Int(rect.minY * scaleY)..<Int(rect.maxY * scaleY) {
                    for x in Int(rect.minX * scaleX)..<Int(rect.maxX * scaleX) {
                        guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                        if abs(color.redComponent - CGFloat((rgb >> 16) & 255) / 255) < 0.02 &&
                           abs(color.greenComponent - CGFloat((rgb >> 8) & 255) / 255) < 0.02 &&
                           abs(color.blueComponent - CGFloat(rgb & 255) / 255) < 0.02 { pixels += 1 }
                    }
                }
                XCTAssertGreaterThan(pixels, 100, "The native renderer must paint both match styles, not only expose C flags")
            }
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let artifact = root.appendingPathComponent(".build/terminal-search-\(dark ? "dusk" : "pearl").png")
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: artifact)
        }
    }

    func testSettledSearchParksTimerAtDistantFutureInsteadOfPollingIdleTerminal() throws {
        let pane = try TerminalPane(cwd: "/tmp")
        defer { pane.close() }
        feed(pane.engine, "alpha\r\nbeta\r\nalpha")
        pane.openSearch()
        pane.updateSearchQuery("alpha")
        settle(pane)
        XCTAssertEqual(pane.searchState.total, 2)
        XCTAssertFalse(pane.isSearchScheduled, "Idle finished search must release its timer instead of allocating a .distantFuture Timer")
        XCTAssertTrue(pane.isSearchTimerParked)
    }

    func testLookupWordReadsViewportRowsWithDeepScrollback() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { pane.close(); window.close() }
        let view = TerminalView(pane: pane)
        window.contentView = view
        window.contentView?.layoutSubtreeIfNeeded()

        let scrollback = (0..<200).map { "history_row_\($0)" }.joined(separator: "\r\n")
        feed(pane.engine, scrollback + "\r\n\u{1b}[2J\u{1b}[Hviewport_token rest")
        let rect = view.cellRect(3, 0)
        XCTAssertEqual(view.lookupWord(at: NSPoint(x: rect.midX, y: rect.midY)), "viewport_token")
    }

    func testAltScreenHistoryRecorderStitchesScrollAndFiltersChrome() {
        let recorder = AltScreenHistoryRecorder(maxLines: 500)
        let frame1 = """
        ─── Claude Code ───
        Turn 1: 排查 Issue 问题 1234567890
        Found root cause in audio_graph.cpp
        Line A
        Line B
        ───────────────────
        > prompt
        """
        let frame2 = """
        ─── Claude Code ───
        Line A
        Line B
        Turn 2: 修复编译错误
        All tests passed!
        ───────────────────
        > prompt
        """
        recorder.recordSnapshot(viewportText: frame1)
        XCTAssertTrue(recorder.lines.isEmpty, "Baseline frame stays in viewport until scrolled off")
        recorder.recordSnapshot(viewportText: frame2)
        XCTAssertEqual(recorder.lines, [
            "Turn 1: 排查 Issue 问题 1234567890",
            "Found root cause in audio_graph.cpp"
        ])

        // Noise / divider-only frames must be ignored
        XCTAssertTrue(AltScreenHistoryRecorder.isNoiseLine("──────────"))
        XCTAssertTrue(AltScreenHistoryRecorder.isNoiseLine("⠋⠙⠹"))
        XCTAssertFalse(AltScreenHistoryRecorder.isNoiseLine("● 修复完成"))

        recorder.reset()
        XCTAssertTrue(recorder.lines.isEmpty)
    }

    func testAltScreenHistorySearcherCombinesTranscriptAndScreenHistoryAndExcludesLiveViewport() {
        let transcript = [
            "> 第一轮：分析 Issue 报错",
            "● 已定位 Issue 1234567890 在渲染管线",
            "> 第二轮：继续验证 live-row-needle"
        ]
        let captured = [
            "captured older Issue trace line",
            "● 已定位 Issue 1234567890 在渲染管线"
        ]
        let currentViewport = "> 第二轮：继续验证 live-row-needle\n当前画面内容"

        let result = AltScreenHistorySearcher.search(
            query: "issue",
            currentViewportText: currentViewport,
            capturedLines: captured,
            transcriptLines: transcript,
            transcriptAgentName: "Claude"
        )
        // Newest-first, deduplicated across transcript & captured, with transcript preferred
        XCTAssertEqual(result.totalCount, 3)
        XCTAssertEqual(result.matches[0].text, "● 已定位 Issue 1234567890 在渲染管线")
        XCTAssertEqual(result.matches[0].source, .agentTranscript("Claude"))
        XCTAssertEqual(result.matches[0].contextBefore, "> 第一轮：分析 Issue 报错")
        XCTAssertEqual(result.matches[1].text, "> 第一轮：分析 Issue 报错")
        XCTAssertEqual(result.matches[2].text, "captured older Issue trace line")
        XCTAssertEqual(result.matches[2].source, .altScreenCapture)

        // Live viewport-only needle must not be duplicated into history matches
        let liveOnly = AltScreenHistorySearcher.search(
            query: "live-row-needle",
            currentViewportText: currentViewport,
            capturedLines: captured,
            transcriptLines: transcript,
            transcriptAgentName: "Claude"
        )
        XCTAssertEqual(liveOnly.totalCount, 0)
    }

    func testAlternateScreenPaneSearchFindsOffScreenHistoryAndNavigatesSeamlessly() throws {
        let (model, window, host) = hostedWorkspace()
        defer { model.closeAll(); window.close() }
        let pane = try XCTUnwrap(model.focusedPane)

        // Enter Alternate Screen (like Claude Code / Codex / TRAE / less / vim)
        feed(pane.engine, "\u{1b}[?1049h\u{1b}[H")
        feed(pane.engine, "Header Bar\r\n历史记录-1234567890\r\nshared-keyword-old\r\nVisible Anchor\r\nFooter")
        pane.recordAltScreenHistorySnapshot(immediate: true)

        // Simulate TUI scrolling down so old lines leave the alt-screen viewport
        feed(pane.engine, "\u{1b}[2J\u{1b}[HHeader Bar\r\nVisible Anchor\r\nshared-keyword-live\r\nCurrent Screen\r\nFooter")
        pane.recordAltScreenHistorySnapshot(immediate: true)

        // 1. Query matching ONLY off-screen alt-screen history
        model.find()
        pane.updateSearchQuery("1234567890")
        settle(pane)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            try? bitmap.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent(".build/terminal-alt-history-find.png"))
        }
        XCTAssertTrue(pane.searchInAlternateScreen)
        XCTAssertEqual(pane.searchState.total, 0)
        XCTAssertEqual(pane.totalHistoryMatches, 1)
        XCTAssertEqual(pane.selectedHistoryMatchIndex, 0)
        XCTAssertEqual(pane.historyMatches.first?.text, "历史记录-1234567890")

        // 2. Query matching BOTH current viewport and off-screen history navigates seamlessly across both
        pane.updateSearchQuery("shared-keyword")
        settle(pane)
        XCTAssertEqual(pane.searchState.total, 1)
        XCTAssertEqual(pane.searchState.selected, 0)
        XCTAssertEqual(pane.totalHistoryMatches, 1)
        XCTAssertNil(pane.selectedHistoryMatchIndex)

        // Next (older) moves from viewport match 0 -> history match 0
        pane.moveSearch(older: true)
        XCTAssertEqual(pane.selectedHistoryMatchIndex, 0)
        // Next (older) wraps from oldest history match back to viewport match 0
        pane.moveSearch(older: true)
        XCTAssertNil(pane.selectedHistoryMatchIndex)
        XCTAssertEqual(pane.searchState.selected, 0)
        // Previous (newer) wraps from viewport match 0 to history match 0
        pane.moveSearch(older: false)
        XCTAssertEqual(pane.selectedHistoryMatchIndex, 0)

        pane.closeSearch()
        XCTAssertTrue(pane.historyMatches.isEmpty)
        XCTAssertNil(pane.selectedHistoryMatchIndex)
    }
}
