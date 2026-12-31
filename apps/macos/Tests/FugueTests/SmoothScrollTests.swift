import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class SmoothScrollTests: XCTestCase {
    private final class Wheel: NSEvent {
        var delta: CGFloat = 0
        var precise = true
        override var scrollingDeltaY: CGFloat { delta }
        override var hasPreciseScrollingDeltas: Bool { precise }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
    }
    private func state(_ pane: TerminalPane) -> TCScrollbar { var value = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &value)); return value }
    private func bitmap(_ view: TerminalView) throws -> NSBitmapImageRep {
        let result = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: result); return result
    }
    private func scene() throws -> (TerminalPane, TerminalView, NSWindow) {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(pane.exited)
        feed(pane, "\u{1b}[?25l\u{1b}[2J\u{1b}[H" + (0..<100).map { index in
            "\u{1b}[48;2;\(index == 99 ? "18;52;86" : "120;52;18")m\u{1b}]8;;https://example.com/row\(index)\u{7}TARGET\u{1b}]8;;\u{7} row\(index)\u{1b}[K\u{1b}[0m"
        }.joined(separator: "\r\n"))
        return (pane, view, window)
    }
    func testFractionalPositionAccumulatesReversesAndClampsWithoutDrift() {
        var motion = TerminalSmoothScroll(), row: UInt64 = 100
        for _ in 0..<4 { row = motion.advance(offset: row, maximum: 100, delta: -0.25) }
        XCTAssertEqual(row, 99); XCTAssertEqual(motion.fraction, 0)
        row = motion.advance(offset: row, maximum: 100, delta: 0.3)
        XCTAssertEqual(row, 99); XCTAssertEqual(motion.fraction, 0.3, accuracy: 0.000001)
        row = motion.advance(offset: row, maximum: 100, delta: -1000)
        XCTAssertEqual(row, 0); XCTAssertEqual(motion.fraction, 0)
        row = motion.advance(offset: row, maximum: 100, delta: 1000)
        XCTAssertEqual(row, 100); XCTAssertEqual(motion.fraction, 0)
    }
    func testRealOverscanFillsThePartialBottomRowAndSelectionAndLinksHitThatRow() throws {
        let (pane, view, window) = try scene(); defer { pane.close(); window.close() }
        view.inputPreferences.smoothScrolling = true
        let before = state(pane), height = view.cellRect(0, 0).height
        let baseline = try bitmap(view), lastRow = view.cellRect(30, Int(before.visible) - 1)
        let expected = try XCTUnwrap(baseline.colorAt(x: Int(lastRow.midX * CGFloat(baseline.pixelsWide) / view.bounds.width), y: Int((lastRow.minY + height / 4) * CGFloat(baseline.pixelsHigh) / view.bounds.height))?.usingColorSpace(.sRGB))
        let wheel = Wheel(); wheel.delta = height / 4; view.scrollWheel(with: wheel)
        XCTAssertEqual(state(pane).offset, before.offset - 1)
        XCTAssertEqual(view.historyScrollFraction, 0.75, accuracy: 0.000001)
        let image = try bitmap(view)
        let rows = Int(before.visible), row = view.cellRect(0, rows)
        let point = NSPoint(x: view.cellRect(1, rows).midX, y: row.minY + height / 4)
        XCTAssertTrue(view.pointerCursor(at: point, modifiers: .command) === NSCursor.pointingHand)
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 1, row: rows, overscan: true)?.address, "https://example.com/row99")
        XCTAssertNil(TerminalLink.read(pane.engine, column: 1, row: rows), "Ordinary viewport queries retain their strict bounds")
        let pixel = NSPoint(x: view.cellRect(30, rows).midX, y: point.y)
        let color = try XCTUnwrap(image.colorAt(x: Int(pixel.x * CGFloat(image.pixelsWide) / view.bounds.width), y: Int(pixel.y * CGFloat(image.pixelsHigh) / view.bounds.height))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(expected.blueComponent, expected.redComponent, "The real final row differs from the orange preceding history rows")
        XCTAssertEqual(color.redComponent, expected.redComponent, accuracy: 2.0 / 255)
        XCTAssertEqual(color.greenComponent, expected.greenComponent, accuracy: 2.0 / 255)
        XCTAssertEqual(color.blueComponent, expected.blueComponent, accuracy: 2.0 / 255)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 2, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        XCTAssertEqual(view.selectionText(), "TARGET")
        XCTAssertEqual(state(pane).offset, before.offset - 1, "Rendering and hit testing never borrow or move the real viewport")
    }
    func testOffFindAndProgramScrollRemainWholeLineAndBottomNeverInventsAnExtraRow() throws {
        let (pane, view, window) = try scene(); defer { pane.close(); window.close() }
        let before = state(pane), wheel = Wheel(); wheel.delta = view.cellRect(0, 0).height / 4
        for _ in 0..<3 { view.scrollWheel(with: wheel) }
        XCTAssertEqual(state(pane).offset, before.offset); XCTAssertEqual(view.historyScrollFraction, 0)
        view.scrollWheel(with: wheel); XCTAssertEqual(state(pane).offset, before.offset - 1)
        view.inputPreferences.smoothScrolling = true
        view.scrollWheel(with: wheel); XCTAssertGreaterThan(view.historyScrollFraction, 0)
        pane.openSearch(); XCTAssertEqual(view.historyScrollFraction, 0)
        let searching = state(pane).offset; view.scrollWheel(with: wheel)
        XCTAssertEqual(state(pane).offset, searching); XCTAssertEqual(view.historyScrollFraction, 0)
        pane.closeSearch(); feed(pane, "\u{1b}[?1000h")
        view.scrollWheel(with: wheel); XCTAssertEqual(view.historyScrollFraction, 0)
        feed(pane, "\u{1b}[?1000l"); view.scrollToEndOfDocument(nil)
        var cursor = TCCursor()
        XCTAssertEqual(tc_terminal_render_scrolling(pane.engine, nil, { _, _ in }, &cursor, 1), 0)
        XCTAssertNil(TerminalLink.read(pane.engine, column: 1, row: Int(before.visible), overscan: true))
    }
}
