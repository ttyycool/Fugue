import AppKit
import CTerminal
import XCTest
@testable import Fugue

/// A character drawn on its own (the one under the cursor, or one between spaces) sits on the
/// same baseline as the same character inside a shaped run. At Menlo 12 the lone glyph used to
/// be drawn 1 pt higher, so text jumped up wherever the cursor landed.
final class TerminalBaselineTests: XCTestCase {
    /// Ink rows (in points from the cell top) of the first cell on `row`.
    private func ink(_ rep: NSBitmapImageRep, cell: NSRect, row: Int, scale: CGFloat) -> ClosedRange<Int>? {
        let background = rep.colorAt(x: 1, y: 1)!.brightnessComponent
        let top = Int((cell.minY + CGFloat(row) * cell.height) * scale), bottom = Int((cell.minY + CGFloat(row + 1) * cell.height) * scale)
        var rows: [Int] = []
        for y in top..<min(rep.pixelsHigh, bottom) {
            for x in Int(cell.minX * scale)..<Int(cell.maxX * scale) where abs(rep.colorAt(x: x, y: y)!.brightnessComponent - background) > 0.3 {
                rows.append(y - top); break
            }
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        return first...last
    }

    func testALoneCharacterSitsOnTheSameBaselineAsItsRun() throws {
        for size: CGFloat in [11, 12, 13, 14, 15] {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            defer { pane.close() }
            let view = TerminalView(pane: pane)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView?.addSubview(view)
            view.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
            view.typography = TerminalTypography.standard
            view.fontSize = size
            // A run ("xa"), a lone x ("x a"), and an x under the cursor.
            let bytes = Array("\u{1b}[2J\u{1b}[H\u{1b}[?25lxa\r\nx a\r\nxa\u{1b}[3;1H\u{1b}[?25h".utf8)
            tc_terminal_write(pane.engine, bytes, bytes.count)
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsHigh) / view.bounds.height
            let cell = view.firstCellRectForTesting
            let run = try XCTUnwrap(ink(rep, cell: cell, row: 0, scale: scale), "size \(size)")
            XCTAssertEqual(ink(rep, cell: cell, row: 1, scale: scale), run, "lone character at \(size) pt")
        }
    }
}
