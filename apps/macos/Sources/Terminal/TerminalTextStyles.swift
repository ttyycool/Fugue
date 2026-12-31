import AppKit
import FugueFoundation

final class TerminalTextStyles {
    static let capacity = 512
    private struct SharedKey: Hashable {
        let fontName: String
        let fontSizeBits: UInt
        let fallbackNames: [String]
        let ligatures: Bool
        let synthesis: FontStyleSynthesis
    }
    private static let sharedCache = LockedLRUCache<SharedKey, TerminalTextStyles>(capacity: 32)

    static func shared(
        font: NSFont,
        fontSize: CGFloat,
        fallbackNames: [String] = [],
        ligatures: Bool = true,
        synthesis: FontStyleSynthesis = .always
    ) -> TerminalTextStyles {
        let key = SharedKey(
            fontName: font.fontName,
            fontSizeBits: fontSize.bitPattern,
            fallbackNames: fallbackNames,
            ligatures: ligatures,
            synthesis: synthesis
        )
        if let existing = sharedCache.value(for: key) { return existing }
        let styles = TerminalTextStyles(
            font: font,
            fontSize: fontSize,
            fallbackNames: fallbackNames,
            ligatures: ligatures,
            synthesis: synthesis
        )
        sharedCache.set(styles, for: key)
        return styles
    }

    static func defaultSymbolFont(size: CGFloat, fallback: NSFont) -> NSFont {
        TerminalCustomGlyphs.bundledSymbolsFont(size: size) ?? fallback
    }

    struct ResolvedFontStyle {
        let font: NSFont
        let fakeBold: Bool
        let fakeItalic: Bool
    }

    private struct Key: Hashable {
        var fontIndex: Int
        var foreground: NSColor
        var underline: Bool
        var strike: Bool
    }
    private let font: NSFont
    private let fontSize: CGFloat
    private let fallbackNames: [String]
    private let ligatures: Bool
    private let synthesis: FontStyleSynthesis
    private var synthetic: [Int: (bold: Bool, italic: Bool)] = [:]
    private var primaryCoverage = BoundedCache<String, Bool>(capacity: 256)
    private lazy var symbolFont = Self.defaultSymbolFont(size: fontSize, fallback: font)
    private var fonts: [Int: NSFont] = [:]
    private var resolvedFontStyles: [ResolvedFontStyle?] = Array(repeating: nil, count: 8)
    private var styles = BoundedCache<Key, [NSAttributedString.Key: Any]>(capacity: capacity)
    var count: Int { styles.count }
    var resolvedFontCount: Int { fonts.count }

    init(font: NSFont, fontSize: CGFloat, fallbackNames: [String] = [], ligatures: Bool = true, synthesis: FontStyleSynthesis = .always) {
        self.font = font
        self.fontSize = fontSize
        self.fallbackNames = fallbackNames
        self.ligatures = ligatures
        self.synthesis = synthesis
    }

    private func resolvedFont(_ index: Int) -> NSFont {
        if let cached = fonts[index] { return cached }
        let base = index >= 4 ? symbolFont : font
        let bold = index & 1 != 0 && synthesis.drawsBold, italic = index & 2 != 0 && synthesis.drawsItalic
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        let styled = traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
        let actual = NSFontManager.shared.traits(of: styled)
        let fakeBold = bold && synthesis.fakesMissingStyles && !actual.contains(.boldFontMask)
        let fakeItalic = italic && synthesis.fakesMissingStyles && !actual.contains(.italicFontMask)
        synthetic[index] = (fakeBold, fakeItalic)
        let resolved = TerminalFontFallbacks.features(on: TerminalFontFallbacks.applying(to: styled, names: fallbackNames), ligatures: ligatures)
        fonts[index] = resolved
        if index >= 0 && index < resolvedFontStyles.count {
            resolvedFontStyles[index] = ResolvedFontStyle(font: resolved, fakeBold: fakeBold, fakeItalic: fakeItalic)
        }
        return resolved
    }

    private func needsDefaultSymbolFont(for text: String) -> Bool {
        guard fallbackNames.isEmpty else { return false }
        // Fast UTF-8 byte scan: printable ASCII runs can never contain PUA scalars (U+E000...U+F8FF).
        var hasNonASCII = false
        for byte in text.utf8 where byte >= 0x80 {
            hasNonASCII = true
            break
        }
        guard hasNonASCII else { return false }
        let pua = text.unicodeScalars.contains { (0xe000...0xf8ff).contains($0.value) }
        guard pua else { return false }
        if let value = primaryCoverage[text] { return !value }
        let covered = TerminalFontFallbacks.covers(text, font: font)
        primaryCoverage.set(covered, for: text)
        return !covered
    }

    /// Lightweight font + synthetic bold/italic resolution without building `[NSAttributedString.Key: Any]`.
    func resolveFontAndStyle(text: String, bold: Bool, italic: Bool) -> ResolvedFontStyle {
        let symbol = needsDefaultSymbolFont(for: text)
        let index = (symbol ? 4 : 0) + (bold ? 1 : 0) + (italic ? 2 : 0)
        if let cached = resolvedFontStyles[index] { return cached }
        let resolved = resolvedFont(index)
        let fake = synthetic[index] ?? (false, false)
        let style = ResolvedFontStyle(font: resolved, fakeBold: fake.bold, fakeItalic: fake.italic)
        resolvedFontStyles[index] = style
        return style
    }

    func attributes(text: String, bold: Bool, italic: Bool, foreground: NSColor,
                    underline: Bool, strike: Bool) -> [NSAttributedString.Key: Any] {
        return attributes(symbol: needsDefaultSymbolFont(for: text), bold: bold, italic: italic,
                          foreground: foreground, underline: underline, strike: strike)
    }

    func attributes(symbol: Bool, bold: Bool, italic: Bool, foreground: NSColor,
                    underline: Bool, strike: Bool) -> [NSAttributedString.Key: Any] {
        let index = (symbol ? 4 : 0) + (bold ? 1 : 0) + (italic ? 2 : 0)
        let key = Key(fontIndex: index, foreground: foreground, underline: underline, strike: strike)
        if let attributes = styles[key] { return attributes }
        var attributes: [NSAttributedString.Key: Any] = [.font: resolvedFont(index), .foregroundColor: foreground, .ligature: ligatures ? 1 : 0]
        // Missing faces are faked: a filled stroke for bold, a slant for italic.
        if let fake = synthetic[index] {
            if fake.bold { attributes[.strokeWidth] = -3.0; attributes[.strokeColor] = foreground }
            if fake.italic { attributes[.obliqueness] = 0.2 }
        }
        if underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        // True-color output can contain an unbounded sequence of distinct styles.
        styles.set(attributes, for: key)
        return attributes
    }
}
