import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue

final class ScrollTests: XCTestCase {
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
    private func key(_ code: UInt16, modifiers: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
            timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: code))
    }

    func testCommandArrowsBrowseHistoryWithoutClearingCopySelection() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        feed(pane.engine, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        view.selectAll(nil)
        let selected = view.selectionText()
        XCTAssertFalse((view.accessibilityValue() as? String)?.contains("history-0\n") == true)
        view.keyDown(with: try key(126, modifiers: .command))
        XCTAssertTrue((view.accessibilityValue() as? String)?.contains("history-0\n") == true,
                      "Cmd+Up must safely navigate to the oldest retained output")
        XCTAssertEqual(view.selectionText(), selected, "Host scrolling must preserve the copy selection")
        view.keyDown(with: try key(125, modifiers: .command))
        XCTAssertTrue((view.accessibilityValue() as? String)?.contains("history-99") == true)
        XCTAssertEqual(view.selectionText(), selected)
    }

    func testHistoryShortcutsStayLocalWhilePageKeysReachRawTUI() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        let expected = Data("\u{1b}[5~\u{1b}[6~Z".utf8)
        // The tty echoes this line while the shell is still starting, so the markers must not appear
        // in it literally: printf builds them, and they show only once `stty raw -echo` has run.
        // Otherwise the keys can reach the shell's line editor before it reads the command.
        pane.send(Data("stty raw -echo; printf '\\033[?1049h\\nSCROLL_%s\\n' READY; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nSCROLL_%s\\n' DONE; exit\n".utf8))
        let ready = expectation(description: "Raw program is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("SCROLL_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        // This waits for the shell to start and run the line, seconds on a busy machine.
        wait(for: [ready], timeout: 20)
        for (code, modifiers) in [(UInt16(126), NSEvent.ModifierFlags.command), (125, .command), (116, .shift), (121, .shift)] {
            view.keyDown(with: try key(code, modifiers: modifiers))
            view.keyUp(with: try key(code, modifiers: modifiers, type: .keyUp))
        }
        view.keyDown(with: try key(116, modifiers: []))
        view.keyDown(with: try key(121, modifiers: []))
        pane.send(Data("Z".utf8))
        let exited = expectation(description: "Only the explicit sentinel reaches the program")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 10)
        let output = (pane.capture().components(separatedBy: "SCROLL_READY\n").last ?? "")
            .components(separatedBy: "SCROLL_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "),
                       "Only unmodified TUI page keys and the explicit sentinel should reach the program")
    }

    func testNativeTerminalExposesAHistoryScroller() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        XCTAssertTrue(view.subviews.contains { $0 is NSScroller },
                      "History should expose native position and direct navigation, not only a wheel")
    }

    private func scrollbar(_ engine: OpaquePointer) -> TCScrollbar {
        var state = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(engine, &state))
        return state
    }
    private func selectedText(_ engine: OpaquePointer) -> String {
        var count = 0
        guard let bytes = tc_terminal_selection_text(engine, &count) else { return "" }
        defer { tc_buffer_free(bytes, count) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
    }

    func testAbsoluteRowsRoundTripAndClampWithoutReplacingSelection() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(24, 6))
        defer { tc_terminal_free(terminal) }
        feed(terminal, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        tc_terminal_selection_all(terminal)
        let selection = selectedText(terminal)
        let state = scrollbar(terminal)
        XCTAssertEqual(state.visible, 6)
        XCTAssertGreaterThan(state.total, state.visible)
        XCTAssertEqual(state.offset, state.total - state.visible)
        tc_terminal_scroll_to_row(terminal, 17)
        XCTAssertEqual(scrollbar(terminal).offset, 17)
        XCTAssertEqual(selectedText(terminal), selection)
        tc_terminal_scroll_to_row(terminal, UInt64.max)
        XCTAssertEqual(scrollbar(terminal).offset, state.total - state.visible)
        tc_terminal_top(terminal)
        XCTAssertEqual(scrollbar(terminal).offset, 0)
        XCTAssertEqual(selectedText(terminal), selection)
        feed(terminal, "\u{1b}[?1049hAlternate")
        tc_terminal_scroll_to_row(terminal, 17)
        let alternate = scrollbar(terminal)
        XCTAssertEqual(alternate.total, alternate.visible)
        XCTAssertEqual(alternate.offset, 0)
        feed(terminal, "\u{1b}[?1049l")
        XCTAssertEqual(scrollbar(terminal).offset, 0, "Leaving the alternate screen must restore primary history position")
    }

    private final class ScrollerFixture: NSScroller {
        var part: NSScroller.Part = .knob
        override var hitPart: NSScroller.Part { part }
    }

    func testNativeScrollerMapsKnobPositionAndPageStepsToActualRows() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        feed(pane.engine, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        view.selectAll(nil)
        let selection = view.selectionText()
        let fixture = ScrollerFixture(frame: NSRect(x: 0, y: 0, width: 12, height: 200))
        let bottom = scrollbar(pane.engine)
        fixture.doubleValue = 0.25
        view.historyScrollerChanged(fixture)
        let quarter = scrollbar(pane.engine)
        XCTAssertEqual(quarter.offset, UInt64((Double(bottom.total - bottom.visible) * 0.25).rounded()))
        XCTAssertEqual(view.selectionText(), selection)
        fixture.part = .incrementPage
        view.historyScrollerChanged(fixture)
        XCTAssertEqual(scrollbar(pane.engine).offset, quarter.offset + quarter.visible - 1)
        fixture.part = .decrementPage
        view.historyScrollerChanged(fixture)
        XCTAssertEqual(scrollbar(pane.engine).offset, quarter.offset)
        let scroller = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScroller }.first)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertEqual(scroller.knobProportion, CGFloat(bottom.visible) / CGFloat(bottom.total), accuracy: 0.001)
        XCTAssertEqual(scroller.doubleValue, Double(scrollbar(pane.engine).offset) / Double(bottom.total - bottom.visible), accuracy: 0.001)
        tc_terminal_selection_clear(pane.engine)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(".build/terminal-history-scroller.png"))
        view.dark = true
        view.refreshHistoryScroller()
        XCTAssertEqual(scroller.knobStyle, .light)
        XCTAssertEqual(scroller.appearance?.name, .darkAqua)
        scroller.needsDisplay = false
        view.refreshHistoryScroller()
        XCTAssertFalse(scroller.needsDisplay, "An unchanged viewport must not dirty the native scroller again")
        let dusk = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: dusk)
        try XCTUnwrap(dusk.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(".build/terminal-history-scroller-dusk.png"))
    }

    func testScrollerVisibilityHoverAndFindBarClearance() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        let scroller = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScroller }.first)
        feed(pane.engine, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        view.refreshHistoryScroller()
        XCTAssertTrue(scroller.isHidden, "A live prompt should remain visually quiet")
        let point = view.convert(NSPoint(x: view.bounds.maxX - 4, y: 100), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
            modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 0, pressure: 0))
        view.mouseMoved(with: event)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertTrue(view.pointerCursor(at: NSPoint(x: view.bounds.maxX - 4, y: 100), modifiers: []) === NSCursor.arrow)
        XCTAssertTrue(view.pointerCursor(at: NSPoint(x: 24, y: 100), modifiers: []) === NSCursor.iBeam)
        view.mouseExited(with: event)
        XCTAssertTrue(scroller.isHidden)
        view.scrollToBeginningOfDocument(nil)
        XCTAssertFalse(scroller.isHidden, "Being away from the prompt must expose history position")
        pane.openSearch()
        view.refreshHistoryScroller()
        XCTAssertGreaterThanOrEqual(scroller.frame.minY, 50, "The find overlay must not cover the top knob")
        feed(pane.engine, "\u{1b}[?1049h")
        view.refreshHistoryScroller()
        XCTAssertTrue(scroller.isHidden, "Full-screen programs without history must not expose a host scroller")
    }

    func testShiftPageNavigationUsesViewportWithOneRowOverlap() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        feed(pane.engine, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        let before = scrollbar(pane.engine)
        view.keyDown(with: try key(116, modifiers: .shift))
        XCTAssertEqual(scrollbar(pane.engine).offset, before.offset - before.visible + 1)
        view.keyDown(with: try key(121, modifiers: .shift))
        XCTAssertEqual(scrollbar(pane.engine).offset, before.offset)
    }

    func testWorkspaceHistoryActionKeepsFindFocusAndOnlyMovesCurrentPane() throws {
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
        let focused = try XCTUnwrap(model.focusedPane)
        let other = try XCTUnwrap(model.panes.values.first { $0.id != focused.id })
        let output = (0..<100).map { "history-\($0)" }.joined(separator: "\r\n")
        feed(focused.engine, output)
        feed(other.engine, output)
        let otherOffset = scrollbar(other.engine).offset
        model.find()
        let editor = try XCTUnwrap(focused.searchBar?.field.currentEditor() as? NSTextView)
        editor.insertText("history", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        model.scrollHistory(toTop: true)
        XCTAssertEqual(scrollbar(focused.engine).offset, 0)
        XCTAssertEqual(scrollbar(other.engine).offset, otherOffset)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
        model.showSettings = true
        model.scrollHistory(toTop: false)
        XCTAssertEqual(scrollbar(focused.engine).offset, 0, "History commands must not act through a modal settings sheet")
        model.showSettings = false
        model.scrollHistory(toTop: false)
        let bottom = scrollbar(focused.engine)
        XCTAssertEqual(bottom.offset, bottom.total - bottom.visible)
    }

    func testHistoryNavigationKeepsPreeditLocalAndUpdatesCandidateGeometry() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(pane.engine, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        view.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let range = NSRange(location: 8, length: 0)
        let candidate = view.firstRect(forCharacterRange: range, actualRange: nil)
        XCTAssertGreaterThan(candidate.height, 0)
        view.scrollToBeginningOfDocument(nil)
        XCTAssertTrue(view.hasMarkedText(), "Browsing history must not commit or cancel input-method preedit")
        XCTAssertEqual(view.firstRect(forCharacterRange: range, actualRange: nil), .zero,
                       "An offscreen terminal cursor must not leave the candidate anchored to stale viewport geometry")
        view.scrollToEndOfDocument(nil)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.firstRect(forCharacterRange: range, actualRange: nil), candidate)
    }
}
