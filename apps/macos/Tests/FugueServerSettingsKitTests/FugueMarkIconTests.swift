import AppKit
import XCTest
@testable import FugueServerSettingsKit

/// The helper's menu bar icon is Fugue's mark: a template image, dimmed when the server is
/// stopped, without the Terminal's `_` prompt cursor, wider than tall like the app icon's mark.
/// Writes both to FUGUE_MARK_ICON_RENDER_DIR when set, to look at them.
final class FugueMarkIconTests: XCTestCase {
    /// Pixels per point: 4 renders the 20 x 18 pt image at 80 x 72 px.
    private let scale = 4

    private func render(_ image: NSImage, scale: Int? = nil) throws -> NSBitmapImageRep {
        let k = scale ?? self.scale
        let w = Int(image.size.width) * k, h = Int(image.size.height) * k
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        if let dir = ProcessInfo.processInfo.environment["FUGUE_MARK_ICON_RENDER_DIR"],
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(image.accessibilityDescription ?? "icon")@\(k)x.png"))
        }
        return rep
    }

    private func alphaSum(_ rep: NSBitmapImageRep) -> Double {
        var sum = 0.0
        for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh { sum += Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) } }
        return sum
    }

    /// The inked pixels' bounds; `colorAt` counts rows from the top.
    private func ink(_ rep: NSBitmapImageRep) throws -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
        for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        XCTAssertGreaterThanOrEqual(maxX, 0, "the mark is drawn")
        return (minX, maxX, minY, maxY)
    }

    func testTheMarkIsATemplateAndDimsWhenStopped() throws {
        let running = FugueMarkIcon.menuBarImage(running: true)
        let stopped = FugueMarkIcon.menuBarImage(running: false)
        XCTAssertTrue(running.isTemplate)
        XCTAssertTrue(stopped.isTemplate)
        XCTAssertEqual(running.size, NSSize(width: 20, height: 18))
        let on = alphaSum(try render(running)), off = alphaSum(try render(stopped))
        XCTAssertGreaterThan(on, 200, "the mark is drawn")
        XCTAssertEqual(off / on, 0.40, accuracy: 0.05, "a stopped server shows the mark at 40 %")
    }

    /// The `>_` cursor sat to the right of the arrow; without it the ribbons and the arrow fill
    /// the image evenly from side to side.
    func testTheMarkHasNoPromptCursorAndIsCentred() throws {
        let rep = try render(FugueMarkIcon.menuBarImage(running: true))
        let box = try ink(rep)
        let side = rep.pixelsWide
        XCTAssertLessThanOrEqual(abs(box.minX - (side - 1 - box.maxX)), 3, "left margin \(box.minX), right margin \(side - 1 - box.maxX)")
        XCTAssertGreaterThan(box.maxX - box.minX, side * 3 / 4, "the mark uses the image's width")
    }

    /// The user found the square mark too tall (2026-12-15): the ink is about 1.5 times as wide
    /// as tall, no taller than the menu bar's own glyphs, and vertically centred, at 1x and 2x.
    func testTheMarkIsFlatAndVerticallyCentred() throws {
        for k in [1, 2, 4] {
            let rep = try render(FugueMarkIcon.menuBarImage(running: true), scale: k)
            let box = try ink(rep)
            let width = Double(box.maxX - box.minX + 1) / Double(k), height = Double(box.maxY - box.minY + 1) / Double(k)
            XCTAssertGreaterThanOrEqual(width / height, 1.35, "@\(k)x ink \(width) x \(height) pt")
            XCTAssertLessThanOrEqual(height, 13.5, "@\(k)x ink \(height) pt tall")
            XCTAssertGreaterThanOrEqual(height, 11.0, "@\(k)x ink \(height) pt tall")
            let top = box.minY, bottom = rep.pixelsHigh - 1 - box.maxY
            XCTAssertLessThanOrEqual(abs(top - bottom), k, "@\(k)x top margin \(top), bottom margin \(bottom)")
        }
    }
}
