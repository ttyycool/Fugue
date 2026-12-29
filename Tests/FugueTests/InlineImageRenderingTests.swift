import AppKit
import CTerminal
import Metal
import XCTest
@testable import Fugue

/// Kitty graphics images drawn by `TerminalView`: position on the cell grid, clipping, layers
/// relative to text, the CoreGraphics fallback and animation redraws.
@MainActor
final class InlineImageRenderingTests: XCTestCase {
    private let magenta: (UInt8, UInt8, UInt8) = (255, 0, 255)

    private func fixture(height: CGFloat = 240) throws -> (TerminalPane, TerminalView, NSWindow) {
        _ = NSApplication.shared
        // A program that exits at once keeps a shell prompt from moving the cursor mid-test.
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.fontSize = 14
        view.layoutSubtreeIfNeeded()
        write(pane, "\u{1b}[2J\u{1b}[H")
        return (pane, view, window)
    }

    private func write(_ pane: TerminalPane, _ text: String) {
        let bytes = Array(text.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
    }

    /// A solid 2x2 image scaled to `columns` x `rows` cells, placed at the cursor.
    private func solid(id: UInt32, _ rgb: (UInt8, UInt8, UInt8), columns: Int, rows: Int, z: Int = 0,
                       moveCursor: Bool = true) -> String {
        let pixel = [rgb.0, rgb.1, rgb.2, 255]
        let payload = Data(Array(repeating: pixel, count: 4).joined()).base64EncodedString()
        return "\u{1b}_Ga=T,f=32,s=2,v=2,c=\(columns),r=\(rows),i=\(id),z=\(z),C=\(moveCursor ? 0 : 1),q=2;\(payload)\u{1b}\\"
    }

    /// The rectangle of cells (column, row, columns, rows) in backing pixels.
    private func cellRect(_ view: TerminalView, column: Int, row: Int, columns: Int, rows: Int) -> CGRect {
        let scale = view.renderBackingScale
        return CGRect(x: (view.renderHorizontalInset + CGFloat(column) * view.renderCellWidth) * scale,
                      y: (view.renderTopInset + CGFloat(row) * view.renderCellHeight) * scale,
                      width: CGFloat(columns) * view.renderCellWidth * scale,
                      height: CGFloat(rows) * view.renderCellHeight * scale)
    }

    /// BGRA readback from the offscreen Metal path.
    private func pixel(_ frame: (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int),
                       x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        let i = (y * frame.width + x) * 4
        return (frame.pixels[i + 2], frame.pixels[i + 1], frame.pixels[i])
    }

    private func isColor(_ value: (UInt8, UInt8, UInt8), _ expected: (UInt8, UInt8, UInt8), tolerance: Int = 8) -> Bool {
        abs(Int(value.0) - Int(expected.0)) <= tolerance && abs(Int(value.1) - Int(expected.1)) <= tolerance &&
            abs(Int(value.2) - Int(expected.2)) <= tolerance
    }

    private func count(_ frame: (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int),
                       _ color: (UInt8, UInt8, UInt8), in rect: CGRect) -> Int {
        let bounds = rect.intersection(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        guard !bounds.isNull else { return 0 }
        var hits = 0
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            for x in Int(bounds.minX)..<Int(bounds.maxX) where isColor(pixel(frame, x: x, y: y), color) { hits += 1 }
        }
        return hits
    }

    func testMetalDrawsTheImageOverItsCells() throws {
        guard let renderer = TerminalMetalRenderer() else { throw XCTSkip("No Metal device available") }
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        write(pane, "\u{1b}[2;3H" + solid(id: 1, magenta, columns: 4, rows: 2))
        let frame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        XCTAssertEqual(view.debugInlineImagePlacementCount, 1)
        XCTAssertEqual(view.debugInlineImageTextureCount, 1)

        let rect = cellRect(view, column: 2, row: 1, columns: 4, rows: 2)
        let inner = rect.insetBy(dx: 2, dy: 2)
        XCTAssertTrue(isColor(pixel(frame, x: Int(inner.midX), y: Int(inner.midY)), magenta))
        XCTAssertEqual(count(frame, magenta, in: inner), Int(inner.width) * Int(inner.height),
                       "the image fills exactly its 4x2 cells")
        let outside = CGRect(x: 0, y: 0, width: CGFloat(frame.width), height: rect.minY - 2)
        XCTAssertEqual(count(frame, magenta, in: outside), 0, "nothing above the image's first row")
        let left = CGRect(x: 0, y: rect.minY, width: rect.minX - 2, height: rect.height)
        XCTAssertEqual(count(frame, magenta, in: left), 0, "nothing left of the image's first column")

        // Deleting the image removes it from the next frame and frees its texture.
        write(pane, "\u{1b}_Ga=d,d=I,i=1,q=2\u{1b}\\")
        let cleared = try view.renderMetalOffscreenForTesting(renderer: renderer)
        XCTAssertEqual(count(cleared, magenta, in: inner), 0)
        XCTAssertEqual(view.debugInlineImageTextureCount, 0)
    }

    func testDisplayP3LayersGetConvertedImagePixels() throws {
        guard let renderer = TerminalMetalRenderer() else { throw XCTSkip("No Metal device available") }
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        write(pane, solid(id: 10, (255, 0, 0), columns: 4, rows: 2))
        let rect = cellRect(view, column: 0, row: 0, columns: 4, rows: 2)
        let srgb = try view.renderMetalOffscreenForTesting(renderer: renderer)
        XCTAssertTrue(isColor(pixel(srgb, x: Int(rect.midX), y: Int(rect.midY)), (255, 0, 0)))
        var preferences = view.colorPreferences
        preferences.useDisplayP3 = true
        view.colorPreferences = preferences
        let p3 = try view.renderMetalOffscreenForTesting(renderer: renderer)
        // sRGB red expressed in Display P3 is about (234, 51, 35).
        let converted = pixel(p3, x: Int(rect.midX), y: Int(rect.midY))
        XCTAssertTrue(isColor(converted, (234, 51, 35), tolerance: 4), "P3 pixel was \(converted)")
    }

    func testImagesAreClippedToTheTextGrid() throws {
        guard let renderer = TerminalMetalRenderer() else { throw XCTSkip("No Metal device available") }
        let (pane, view, window) = try fixture(height: 200)
        defer { window.close(); pane.close() }
        // Far taller and wider than the pane; it must not spill into the padding.
        write(pane, solid(id: 2, magenta, columns: 200, rows: 60))
        let frame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        let columns = Int(pane.size.columns), rows = Int(pane.size.rows)
        let grid = cellRect(view, column: 0, row: 0, columns: columns, rows: rows)
        XCTAssertGreaterThan(count(frame, magenta, in: grid.insetBy(dx: 2, dy: 2)), 0)
        let right = CGRect(x: grid.maxX + 1, y: 0, width: CGFloat(frame.width) - grid.maxX - 1, height: CGFloat(frame.height))
        let below = CGRect(x: 0, y: grid.maxY + 1, width: CGFloat(frame.width), height: CGFloat(frame.height) - grid.maxY - 1)
        if right.width >= 1 { XCTAssertEqual(count(frame, magenta, in: right), 0, "clipped at the last column") }
        if below.height >= 1 { XCTAssertEqual(count(frame, magenta, in: below), 0, "clipped at the last row") }
    }

    func testImageScrolledPartlyAboveTheViewportStillShowsItsBottom() throws {
        guard let renderer = TerminalMetalRenderer() else { throw XCTSkip("No Metal device available") }
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        let rows = Int(pane.size.rows)
        write(pane, solid(id: 3, magenta, columns: 3, rows: 4))
        // The cursor sits below the image; scroll until only its last row remains visible.
        write(pane, String(repeating: "\r\n", count: rows - 1))
        let frame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        let top = cellRect(view, column: 0, row: 0, columns: 3, rows: 1).insetBy(dx: 2, dy: 2)
        XCTAssertGreaterThan(count(frame, magenta, in: top), 0, "the image's bottom row shows at the top")
        let second = cellRect(view, column: 0, row: 1, columns: 3, rows: 1).insetBy(dx: 2, dy: 2)
        XCTAssertEqual(count(frame, magenta, in: second), 0)
    }

    func testLayersOrderImagesAgainstText() throws {
        guard let renderer = TerminalMetalRenderer() else { throw XCTSkip("No Metal device available") }
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        let white: (UInt8, UInt8, UInt8) = (255, 255, 255)
        let text = "\u{1b}[38;2;255;255;255m" + String(repeating: "\u{2588}", count: 4) + "\u{1b}[0m"
        // z < 0: below the text, so the full-block glyphs stay visible on top of the image.
        write(pane, "\u{1b}[1;1H" + solid(id: 4, magenta, columns: 4, rows: 1, z: -1, moveCursor: false) + text)
        // z >= 0: above the text, so the image hides the glyphs under it.
        write(pane, "\u{1b}[3;1H" + solid(id: 5, magenta, columns: 4, rows: 1, z: 0, moveCursor: false) + text)
        let frame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        let below = cellRect(view, column: 0, row: 0, columns: 4, rows: 1).insetBy(dx: 2, dy: 2)
        let above = cellRect(view, column: 0, row: 2, columns: 4, rows: 1).insetBy(dx: 2, dy: 2)
        XCTAssertGreaterThan(count(frame, white, in: below), 0, "text draws over a below-text image")
        XCTAssertEqual(count(frame, white, in: above), 0, "an above-text image hides the text")
        XCTAssertGreaterThan(count(frame, magenta, in: above), 0)
    }

    func testCoreGraphicsFallbackDrawsImages() throws {
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        XCTAssertFalse(view.metalRendererEnabled, "offscreen views draw with CoreGraphics")
        write(pane, "\u{1b}[2;3H" + solid(id: 6, magenta, columns: 4, rows: 2))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        XCTAssertEqual(view.debugInlineImagePlacementCount, 1)
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let points = NSRect(x: view.renderHorizontalInset + 2 * view.renderCellWidth,
                            y: view.renderTopInset + view.renderCellHeight,
                            width: 4 * view.renderCellWidth, height: 2 * view.renderCellHeight)
        // cacheDisplay supplies device RGB samples; do not reinterpret them as calibrated RGB.
        func sample(_ x: CGFloat, _ y: CGFloat) -> (UInt8, UInt8, UInt8)? {
            guard let color = bitmap.colorAt(x: Int(x * scaleX), y: Int(y * scaleY)) else { return nil }
            return (UInt8((color.redComponent * 255).rounded()), UInt8((color.greenComponent * 255).rounded()),
                    UInt8((color.blueComponent * 255).rounded()))
        }
        let center = try XCTUnwrap(sample(points.midX, points.midY))
        XCTAssertTrue(isColor(center, magenta, tolerance: 12), "center was \(center)")
        let corner = try XCTUnwrap(sample(points.minX + 2, points.minY + 2))
        XCTAssertTrue(isColor(corner, magenta, tolerance: 12), "the image's top-left corner was \(corner); is it flipped?")
        let outside = try XCTUnwrap(sample(points.minX - 4, points.midY))
        XCTAssertFalse(isColor(outside, magenta, tolerance: 12))
    }

    func testCoreGraphicsDrawsTheTopRowOfTheImageAtTheTop() throws {
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        // Top row red, bottom row blue, scaled to 2x2 cells.
        let pixels: [UInt8] = [255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255]
        write(pane, "\u{1b}_Ga=T,f=32,s=2,v=2,c=2,r=2,i=7,q=2;\(Data(pixels).base64EncodedString())\u{1b}\\")
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let x = view.renderHorizontalInset + view.renderCellWidth
        let top = try XCTUnwrap(bitmap.colorAt(x: Int(x * scaleX), y: Int((view.renderTopInset + view.renderCellHeight * 0.4) * scaleY)))
        let bottom = try XCTUnwrap(bitmap.colorAt(x: Int(x * scaleX), y: Int((view.renderTopInset + view.renderCellHeight * 1.6) * scaleY)))
        XCTAssertGreaterThan(top.redComponent, 0.8)
        XCTAssertLessThan(top.blueComponent, 0.2)
        XCTAssertGreaterThan(bottom.blueComponent, 0.8)
        XCTAssertLessThan(bottom.redComponent, 0.2)
    }

    func testPlayingAnimationSchedulesARedraw() throws {
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        write(pane, solid(id: 8, magenta, columns: 2, rows: 1))
        view.display()
        XCTAssertFalse(view.debugImageAnimationScheduled, "a still image needs no timer")

        write(pane, "\u{1b}_Ga=f,f=32,s=2,v=2,i=8,z=40,q=2;\(Data(repeating: 255, count: 16).base64EncodedString())\u{1b}\\")
        write(pane, "\u{1b}_Ga=a,i=8,r=1,z=40,q=2\u{1b}\\\u{1b}_Ga=a,i=8,s=3,v=1,q=2\u{1b}\\")
        view.display()
        XCTAssertTrue(view.debugImageAnimationScheduled, "a playing animation asks for its next frame")
    }

    func testAnimationInTheScrollbackDoesNotKeepRedrawing() throws {
        let (pane, view, window) = try fixture()
        defer { window.close(); pane.close() }
        write(pane, solid(id: 9, magenta, columns: 2, rows: 1))
        write(pane, "\u{1b}_Ga=f,f=32,s=2,v=2,i=9,z=40,q=2;\(Data(repeating: 255, count: 16).base64EncodedString())\u{1b}\\")
        write(pane, "\u{1b}_Ga=a,i=9,r=1,z=40,q=2\u{1b}\\\u{1b}_Ga=a,i=9,s=3,v=1,q=2\u{1b}\\")
        write(pane, String(repeating: "\r\n", count: Int(pane.size.rows) + 4))
        var delay: UInt64 = 0
        XCTAssertTrue(tc_terminal_image_animation_tick(pane.engine, &delay), "the storage still plays the animation")
        view.display()
        XCTAssertEqual(view.debugInlineImagePlacementCount, 0, "the image scrolled out of view")
        XCTAssertFalse(view.debugImageAnimationScheduled, "an animation nobody can see does not drive redraws")
    }
}
