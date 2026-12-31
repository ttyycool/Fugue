import AppKit
import ImageIO
import XCTest
@testable import FugueDeck

/// The composer's image chip: its shape follows the image, and its thumbnail is made at the
/// screen's pixel size so nothing scales it again on screen.
final class DeckChipThumbnailTests: XCTestCase {
    private func png(width: Int, height: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: width / 3, height: height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func source(_ data: Data) -> CGImageSource {
        CGImageSourceCreateWithData(data as CFData, nil)!
    }

    func testTheChipTakesTheImagesShapeWithinLimits() {
        let h = DeckChipThumbnail.height
        XCTAssertEqual(DeckChipThumbnail.chipSize(pixelWidth: 2880, pixelHeight: 1800), CGSize(width: 90, height: h))
        XCTAssertEqual(DeckChipThumbnail.chipSize(pixelWidth: 300, pixelHeight: 300), CGSize(width: h, height: h))
        XCTAssertEqual(DeckChipThumbnail.chipSize(pixelWidth: 900, pixelHeight: 1600), CGSize(width: DeckChipThumbnail.minWidth, height: h))
        XCTAssertEqual(DeckChipThumbnail.chipSize(pixelWidth: 5000, pixelHeight: 400), CGSize(width: DeckChipThumbnail.maxWidth, height: h))
    }

    func testAScreenshotIsScaledOnceToTheChipsScreenPixels() throws {
        let data = png(width: 2880, height: 1800)
        let retina = try XCTUnwrap(DeckChipThumbnail.render(source(data), scale: 2))
        XCTAssertEqual(retina.pointSize, CGSize(width: 90, height: 56))
        XCTAssertEqual(retina.scale, 2)
        XCTAssertEqual(retina.image.width, 180)
        XCTAssertEqual(retina.image.height, 112)

        let plain = try XCTUnwrap(DeckChipThumbnail.render(source(data), scale: 1))
        XCTAssertEqual(plain.image.width, 90)
        XCTAssertEqual(plain.image.height, 56)
    }

    func testATallImageIsCroppedToTheNarrowestChip() throws {
        let thumb = try XCTUnwrap(DeckChipThumbnail.render(source(png(width: 900, height: 1600)), scale: 2))
        XCTAssertEqual(thumb.pointSize, CGSize(width: DeckChipThumbnail.minWidth, height: 56))
        XCTAssertEqual(thumb.image.width, 84)
        XCTAssertEqual(thumb.image.height, 112)
    }

    func testAnImageSmallerThanTheChipStillFillsIt() throws {
        let thumb = try XCTUnwrap(DeckChipThumbnail.render(source(png(width: 40, height: 30)), scale: 2))
        XCTAssertEqual(thumb.pointSize, CGSize(width: 75, height: 56))
        XCTAssertEqual(thumb.image.width, 150)
        XCTAssertEqual(thumb.image.height, 112)
    }

    func testAPastedImagesThumbnailIsMadeOnceForEachScreenScale() async throws {
        let chip = DeckPastedImages.shared.add(png(width: 1600, height: 1000))
        defer { DeckPastedImages.shared.remove([chip.id]) }
        let first = await DeckChipThumbnail.make(.pasted(chip.id), scale: 2)
        let again = await DeckChipThumbnail.make(.pasted(chip.id), scale: 2)
        let other = await DeckChipThumbnail.make(.pasted(chip.id), scale: 1)
        let a = try XCTUnwrap(first), b = try XCTUnwrap(again), c = try XCTUnwrap(other)
        XCTAssertTrue(a.image === b.image)
        XCTAssertEqual(a.image.height, 112)
        XCTAssertEqual(c.image.height, 56)
        let missing = await DeckChipThumbnail.make(.pasted("pasted-gone.png"), scale: 2)
        XCTAssertNil(missing)
    }
}
