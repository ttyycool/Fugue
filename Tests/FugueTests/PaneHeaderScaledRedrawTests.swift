import AppKit
import XCTest
@testable import Fugue

/// A split's new pane enters scaled to 0.9; header glyphs drawn then must come out whole and be
/// drawn again at full scale.
@MainActor
final class PaneHeaderScaledRedrawTests: XCTestCase {
    private var window: NSWindow?

    private func scaledButton() -> (NSView, PaneHeaderButton) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        self.window = window
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 90, height: 90))
        window.contentView?.addSubview(container)
        container.bounds = NSRect(x: 0, y: 0, width: 100, height: 100)
        let button = PaneHeaderButton(commandID: .closePane, ownerPaneID: UUID())
        button.frame = NSRect(x: 10, y: 10, width: 22, height: 22)
        container.addSubview(button)
        return (container, button)
    }

    func testButtonDrawnScaledDrawsAgainShortlyAfter() {
        let (_, button) = scaledButton()
        XCTAssertTrue(button.isDrawnScaled)
        button.needsDisplay = false
        XCTAssertTrue(button.redrawLaterIfScaled())
        XCTAssertFalse(button.redrawLaterIfScaled(), "one redraw is pending at a time")
        let redrawn = expectation(description: "redraw requested")
        DispatchQueue.main.asyncAfter(deadline: .now() + PaneHeaderButton.scaledRedrawDelay + 0.05) {
            XCTAssertTrue(button.needsDisplay)
            redrawn.fulfill()
        }
        wait(for: [redrawn], timeout: 2)
    }

    func testButtonAtFullScaleSchedulesNothing() {
        let (container, button) = scaledButton()
        container.bounds = container.frame
        XCTAssertFalse(button.isDrawnScaled)
        XCTAssertFalse(button.redrawLaterIfScaled())
    }

    func testButtonAHairUnderFullScaleStillCountsAsScaled() {
        let (container, button) = scaledButton()
        container.frame.size = NSSize(width: 99.9999, height: 99.9999)
        XCTAssertTrue(button.isDrawnScaled)
        XCTAssertTrue(button.redrawLaterIfScaled())
    }

    func testScaledButtonDrawsTheSameGlyphTheCellDrawsAtFullScale() throws {
        let symbols = ["rectangle.split.2x1", "rectangle.split.1x2", "rectangle.on.rectangle", "arrow.up.left.and.arrow.down.right",
                       "arrow.down.right.and.arrow.up.left", WorkspacePaneHeaderButton.minimizeFloating.symbol, "xmark"]
        for symbol in symbols {
            let (container, button) = scaledButton()
            button.image = try XCTUnwrap(NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: PaneGeometry.headerActionSymbolSize, weight: .medium)), symbol)
            button.baseTint = .black
            let scaled = try XCTUnwrap(button.fullScaleImage())
            container.bounds = container.frame
            XCTAssertFalse(button.isDrawnScaled)
            let bitmap = try XCTUnwrap(button.bitmapImageRepForCachingDisplay(in: button.bounds))
            button.cacheDisplay(in: button.bounds, to: bitmap)
            let cell = try XCTUnwrap(bitmap.cgImage)
            let ink = try XCTUnwrap(Self.inkBox(scaled), symbol)
            XCTAssertEqual(scaled.width, cell.width, symbol)
            XCTAssertEqual(ink, Self.inkBox(cell), symbol)
            XCTAssertGreaterThan(ink.height, 8, symbol)
        }
    }

    /// The pixel box holding everything the image paints.
    private static func inkBox(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var box: CGRect?
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 16 {
                let pixel = CGRect(x: x, y: y, width: 1, height: 1)
                box = box?.union(pixel) ?? pixel
            }
        }
        return box
    }

    func testButtonLastDrawnScaledDrawsAgainWhenShown() {
        let (container, button) = scaledButton()
        button.isHidden = true
        button.redrawLaterIfScaled()
        XCTAssertTrue(button.lastDrawnScaled)
        container.bounds = container.frame
        button.needsDisplay = false
        button.isHidden = false
        XCTAssertTrue(button.needsDisplay)
    }

    func testAPermanentlyScaledButtonStopsRetrying() {
        let (_, button) = scaledButton()
        var scheduled = 0
        for _ in 0..<(PaneHeaderButton.scaledRedrawLimit + 5) {
            if button.redrawLaterIfScaled() { scheduled += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(PaneHeaderButton.scaledRedrawDelay + 0.02))
        }
        XCTAssertEqual(scheduled, PaneHeaderButton.scaledRedrawLimit)
    }
}
