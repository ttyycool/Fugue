import AppKit
import XCTest
@testable import Fugue

final class TextStyleTests: XCTestCase {
    func testCachedStylesMatchNativeFontResolutionAndDecorations() throws {
        _ = NSApplication.shared
        for size in [CGFloat(11), 14, 28] {
            let font = TerminalMetrics(fontSize: size).font
            let cache = TerminalTextStyles(font: font, fontSize: size)
            for symbol in [false, true] {
                let base = symbol ? TerminalTextStyles.defaultSymbolFont(size: size, fallback: font) : font
                for flags in 0..<16 {
                    var traits: NSFontTraitMask = []
                    if flags & 1 != 0 { traits.insert(.boldFontMask) }
                    if flags & 2 != 0 { traits.insert(.italicFontMask) }
                    let expected = traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
                    let color = NSColor(rgb: 0x123456).withAlphaComponent(0.55)
                    let attributes = cache.attributes(symbol: symbol, bold: flags & 1 != 0, italic: flags & 2 != 0,
                                                      foreground: color, underline: flags & 4 != 0, strike: flags & 8 != 0)
                    XCTAssertEqual(try XCTUnwrap(attributes[.font] as? NSFont), expected)
                    XCTAssertEqual(attributes[.foregroundColor] as? NSColor, color)
                    XCTAssertEqual(attributes[.underlineStyle] as? Int, flags & 4 != 0 ? 1 : nil)
                    XCTAssertEqual(attributes[.strikethroughStyle] as? Int, flags & 8 != 0 ? 1 : nil)
                }
            }
            XCTAssertEqual(cache.count, 32)
            XCTAssertEqual(cache.resolvedFontCount, 8)
        }
    }

    func testRepeatingStylesReuseEntriesAndTrueColorOutputStaysBounded() throws {
        _ = NSApplication.shared
        let font = TerminalMetrics(fontSize: 14).font
        let cache = TerminalTextStyles(font: font, fontSize: 14)
        XCTAssertEqual(cache.resolvedFontCount, 0, "Empty panes must not resolve unused font variants")
        for _ in 0..<6000 {
            _ = cache.attributes(symbol: false, bold: true, italic: false,
                                 foreground: NSColor(rgb: 0x123456), underline: false, strike: false)
        }
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.resolvedFontCount, 1)
        for color in 0..<2000 {
            let foreground = NSColor(rgb: UInt32(color))
            let attributes = cache.attributes(symbol: false, bold: false, italic: false,
                                              foreground: foreground, underline: false, strike: false)
            XCTAssertEqual(attributes[.foregroundColor] as? NSColor, foreground)
            XCTAssertEqual(attributes[.font] as? NSFont, font)
            XCTAssertLessThanOrEqual(cache.count, TerminalTextStyles.capacity)
        }
        XCTAssertEqual(cache.resolvedFontCount, 2, "Evicting styles must not re-resolve their fonts")
    }
}
