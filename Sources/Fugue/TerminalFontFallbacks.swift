import AppKit
import CoreText

enum TerminalFontFallbacks {
    static func features(on font: NSFont, ligatures: Bool) -> NSFont {
        guard !ligatures else { return font }
        let features: [[NSFontDescriptor.FeatureKey: Int]] = [
            [.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector],
            [.typeIdentifier: kLigaturesType, .selectorIdentifier: kCommonLigaturesOffSelector]
        ]
        return NSFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: features]), size: font.pointSize) ?? font
    }
    static func applying(to font: NSFont, names: [String]) -> NSFont {
        guard !names.isEmpty else { return font }
        TerminalCustomGlyphs.ensureBundledSymbolsFontRegistered()
        let traits = NSFontManager.shared.traits(of: font).intersection([.boldFontMask, .italicFontMask])
        var seen: Set<String> = [font.fontName]
        var descriptors = names.compactMap { name -> NSFontDescriptor? in
            guard seen.insert(name).inserted, let base = NSFont(name: name, size: font.pointSize) else { return nil }
            let resolved = traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
            return resolved.fontDescriptor
        }
        if seen.insert("SymbolsNF").inserted, let symbols = TerminalCustomGlyphs.bundledSymbolsFont(size: font.pointSize) {
            let resolved = traits.isEmpty ? symbols : NSFontManager.shared.convert(symbols, toHaveTrait: traits)
            descriptors.append(resolved.fontDescriptor)
        }
        return NSFont(descriptor: font.fontDescriptor.addingAttributes([.cascadeList: descriptors]), size: font.pointSize) ?? font
    }
    static func covers(_ text: String, font: NSFont) -> Bool {
        let characters = Array(text.utf16)
        guard !characters.isEmpty else { return true }
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        return CTFontGetGlyphsForCharacters(font as CTFont, characters, &glyphs, characters.count)
    }
}
