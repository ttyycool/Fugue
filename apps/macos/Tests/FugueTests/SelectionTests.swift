import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class SelectionTests: XCTestCase {
    private var fixturePanes: [TerminalPane] = []
    override func tearDown() {
        fixturePanes.forEach { $0.close() }; fixturePanes.removeAll()
        let done = expectation(description: "Selection fixtures release their PTYs")
        PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
        super.tearDown()
    }
    private func terminal() throws -> TerminalView {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        fixturePanes.append(pane)
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(pane.exited)
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 180, height: 200)
        return view
    }

    private func render(_ view: TerminalView) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        view.draw(view.bounds)
    }

    private func mouse(_ view: TerminalView, column: Int, row: Int,
                       type: NSEvent.EventType = .leftMouseDown, clicks: Int = 2) throws -> NSEvent {
        let cell = view.cellRect(column, row)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type,
            location: NSPoint(x: cell.midX, y: view.bounds.height - cell.midY),
            modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
            eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    func testCopyUnwrapsVisualLines() throws {
        let view = try terminal()
        let line = String(repeating: "1234567890", count: 5)
        feed(view, line + "\r\nsecond")
        try render(view)
        view.selectAll(nil)
        XCTAssertEqual(view.selectionText()?.trimmingCharacters(in: .newlines), line + "\nsecond",
                       "Visual wrapping must not insert newlines into copied text")
    }

    func testWordSelectionSurvivesScrollbackAndResize() throws {
        let view = try terminal()
        feed(view, "chosen")
        try render(view)
        view.mouseDown(with: try mouse(view, column: 0, row: 0))
        XCTAssertEqual(view.selectionText(), "chosen")
        feed(view, (0..<20).map { "\r\nline-\($0)" }.joined())
        view.setFrameSize(NSSize(width: 130, height: 200))
        try render(view)
        XCTAssertEqual(view.selectionText(), "chosen",
                       "Selection must stay attached to content, not viewport coordinates")
    }

    func testCopyPreservesWideUnicodeGraphemes() throws {
        let view = try terminal()
        let text = "中文🙂e\u{301}"
        feed(view, text)
        try render(view)
        view.selectAll(nil)
        XCTAssertEqual(view.selectionText(), text)
    }

    func testTripleClickSelectsLogicalWrappedLine() throws {
        let view = try terminal()
        let line = String(repeating: "1234567890", count: 5)
        feed(view, line + "\r\nnext")
        try render(view)
        view.mouseDown(with: try mouse(view, column: 2, row: 1, clicks: 3))
        XCTAssertEqual(view.selectionText(), line)
    }

    func testWordDragExtendsSelectionAndReleaseKeepsIt() throws {
        let view = try terminal()
        feed(view, "alpha beta")
        try render(view)
        view.mouseDown(with: try mouse(view, column: 1, row: 0))
        XCTAssertEqual(view.selectionText(), "alpha")
        var selectedCount = 0
        var cursor = TCCursor()
        tc_terminal_render(view.pane.engine, &selectedCount, { context, cell in
            if let context, let cell, cell.pointee.selected {
                context.assumingMemoryBound(to: Int.self).pointee += 1
            }
        }, &cursor)
        XCTAssertEqual(selectedCount, 5, "The renderer must highlight the actual tracked word")
        view.mouseDragged(with: try mouse(view, column: 7, row: 0, type: .leftMouseDragged))
        view.mouseUp(with: try mouse(view, column: 7, row: 0, type: .leftMouseUp))
        XCTAssertEqual(view.selectionText(), "alpha beta")
    }

    func testTypingClearsSelection() throws {
        let view = try terminal()
        feed(view, "selected")
        view.selectAll(nil)
        XCTAssertNotNil(view.selectionText())
        view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNil(view.selectionText())
    }

    func testAccessibilityExposesCurrentViewportAndSelection() throws {
        let view = try terminal()
        feed(view, "old")
        try render(view)
        view.mouseDown(with: try mouse(view, column: 0, row: 0))
        XCTAssertEqual(view.accessibilityValue() as? String, "old")
        feed(view, (0..<20).map { "\r\nline-\($0)" }.joined())
        let value = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertFalse(value.contains("old"), "The accessible value should describe the current viewport")
        XCTAssertTrue(value.contains("line-19"))
        XCTAssertEqual(view.accessibilitySelectedText(), "old")
    }

    func testDraggingAboveViewportScrollsAndExtendsTrackedSelection() throws {
        _ = NSApplication.shared
        let view = try terminal()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(view, (0..<40).map { "line-\($0)" }.joined(separator: "\r\n"))
        let before = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertFalse(before.contains("line-20\n"))
        let origin = view.cellRect(2, 4)
        func event(_ type: NSEvent.EventType, point: NSPoint, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, point: NSPoint(x: origin.midX, y: origin.midY), clicks: 3))
        let anchor = try XCTUnwrap(view.selectionText())
        let outside = NSPoint(x: origin.midX, y: -40)
        view.mouseDragged(with: try event(.leftMouseDragged, point: outside))
        let scrolled = expectation(description: "Stationary out-of-bounds drag reaches earlier history")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if (view.accessibilityValue() as? String)?.contains("line-20\n") == true {
                timer.invalidate(); scrolled.fulfill()
            }
        }
        defer { poll.invalidate() }
        wait(for: [scrolled], timeout: 2)
        view.mouseUp(with: try event(.leftMouseUp, point: outside))
        let selection = try XCTUnwrap(view.selectionText())
        XCTAssertTrue(selection.contains(anchor), "The original logical-line anchor must survive scrolling")
        XCTAssertTrue(selection.contains("line-20\n"), "The selection must include history reached outside the viewport")
        let stopped = view.accessibilityValue() as? String
        let settled = expectation(description: "Release stops selection autoscroll")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertEqual(view.accessibilityValue() as? String, stopped)
    }

    func testDownwardSelectionAutoscrollStopsOnReentryAndFocusLoss() throws {
        _ = NSApplication.shared
        let view = try terminal()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(view, (0..<40).map { "line-\($0)" }.joined(separator: "\r\n"))
        tc_terminal_scroll(view.pane.engine, -25)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 3, pressure: 1))
        }
        let cell = view.cellRect(2, 3)
        view.mouseDown(with: try event(.leftMouseDown, NSPoint(x: cell.midX, y: cell.midY)))
        view.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: cell.midX, y: view.bounds.maxY + 40)))
        let scrolled = expectation(description: "Downward drag reaches later history")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if (view.accessibilityValue() as? String)?.contains("line-25\n") == true {
                timer.invalidate(); scrolled.fulfill()
            }
        }
        defer { poll.invalidate() }
        wait(for: [scrolled], timeout: 2)
        XCTAssertTrue(view.selectionText()?.contains("line-25\n") == true)
        view.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: cell.midX, y: cell.midY)))
        func assertStopped() {
            let viewport = view.accessibilityValue() as? String
            let settled = expectation(description: "Autoscroll has stopped")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { settled.fulfill() }
            wait(for: [settled], timeout: 1)
            XCTAssertEqual(view.accessibilityValue() as? String, viewport)
        }
        assertStopped()
        view.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: cell.midX, y: -40)))
        XCTAssertTrue(view.resignFirstResponder())
        assertStopped()
        view.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: cell.midX, y: -40)))
        view.removeFromSuperview()
        assertStopped()
    }

    func testDensePointerEventsOutsideViewportDoNotMultiplyScrollSpeed() throws {
        _ = NSApplication.shared
        let view = try terminal()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(view, (0..<100).map { "line-\($0)" }.joined(separator: "\r\n"))
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let cell = view.cellRect(2, 4)
        view.mouseDown(with: try event(.leftMouseDown, NSPoint(x: cell.midX, y: cell.midY)))
        let outside = NSPoint(x: cell.midX, y: 10)
        view.mouseDragged(with: try event(.leftMouseDragged, outside))
        let firstStep = view.accessibilityValue() as? String
        for x in 0..<20 {
            view.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: outside.x + CGFloat(x) / 10, y: outside.y)))
        }
        XCTAssertEqual(view.accessibilityValue() as? String, firstStep,
                       "Sub-cell pointer jitter must not trigger twenty immediate scroll steps before a timer tick")
        view.mouseUp(with: try event(.leftMouseUp, outside))
    }

    func testFocusLossCancelsSelectionGestureIncludingLateDragEvents() throws {
        _ = NSApplication.shared
        let view = try terminal()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(view, (0..<100).map { "line-\($0)" }.joined(separator: "\r\n"))
        let cell = view.cellRect(2, 4)
        func event(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: view.convert(NSPoint(x: cell.midX, y: y), to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 3, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, y: cell.midY))
        view.mouseDragged(with: try event(.leftMouseDragged, y: -40))
        XCTAssertTrue(window.makeFirstResponder(nil))
        let viewport = view.accessibilityValue() as? String
        let selection = view.selectionText()
        for _ in 0..<5 { view.mouseDragged(with: try event(.leftMouseDragged, y: -80)) }
        view.mouseUp(with: try event(.leftMouseUp, y: -80))
        XCTAssertEqual(view.accessibilityValue() as? String, viewport,
                       "Late input after losing focus must not restart history autoscroll")
        XCTAssertEqual(view.selectionText(), selection,
                       "Focus loss must retain the selected content without extending it")
    }

    func testDetachmentCancelsSelectionGestureBeforeLateInput() throws {
        _ = NSApplication.shared
        let view = try terminal()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        feed(view, (0..<100).map { "line-\($0)" }.joined(separator: "\r\n"))
        view.mouseDown(with: try mouse(view, column: 2, row: 4, clicks: 3))
        view.removeFromSuperview()
        let viewport = view.accessibilityValue() as? String
        let selection = view.selectionText()
        view.mouseDragged(with: try mouse(view, column: 2, row: -4, type: .leftMouseDragged))
        view.mouseUp(with: try mouse(view, column: 2, row: -4, type: .leftMouseUp))
        XCTAssertEqual(view.accessibilityValue() as? String, viewport)
        XCTAssertEqual(view.selectionText(), selection)
    }

    func testSelectAllAndTypingEndPreviousSelectionGesture() throws {
        for typing in [false, true] {
            let view = try terminal()
            feed(view, "alpha beta")
            view.mouseDown(with: try mouse(view, column: 1, row: 0))
            if typing { view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            else { view.selectAll(nil) }
            let selection = view.selectionText()
            view.mouseDragged(with: try mouse(view, column: 7, row: 0, type: .leftMouseDragged))
            view.mouseUp(with: try mouse(view, column: 7, row: 0, type: .leftMouseUp))
            XCTAssertEqual(view.selectionText(), selection)
            if typing { XCTAssertNil(selection) }
            else { XCTAssertEqual(selection, "alpha beta") }
        }
    }
}
