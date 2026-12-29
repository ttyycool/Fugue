import AppKit
import CoreText
import FugueFoundation

enum TerminalCustomGlyphs {
    static let cacheCapacity = 256

    static func bundledSymbolsFontURL(
        resourceBundle: Bundle? = FugueResources.bundle,
        mainResourceURL: URL? = Bundle.main.resourceURL
    ) -> URL? {
        let candidates: [URL?] = [
            resourceBundle?.url(forResource: "SymbolsNerdFont-Regular.ttf", withExtension: "lzfse", subdirectory: "SymbolFonts"),
            mainResourceURL?.appendingPathComponent("Fugue_Fugue.bundle/SymbolFonts/SymbolsNerdFont-Regular.ttf.lzfse"),
            resourceBundle?.url(forResource: "SymbolsNerdFont-Regular", withExtension: "ttf", subdirectory: "SymbolFonts"),
            mainResourceURL?.appendingPathComponent("Fugue_Fugue.bundle/SymbolFonts/SymbolsNerdFont-Regular.ttf")
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static let bundledSymbolsFontDescriptor: CTFontDescriptor? = {
        guard let url = bundledSymbolsFontURL(), let raw = try? Data(contentsOf: url) else { return nil }
        let fontData: Data
        if url.pathExtension == "lzfse" {
            guard let decoded = CompressedResource.decompressLZFSE(raw) else { return nil }
            fontData = decoded
        } else {
            fontData = raw
        }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor] else {
            return nil
        }
        return descriptors.first
    }()

    static func ensureBundledSymbolsFontRegistered() {
        // Font data is lazily decompressed on first `bundledSymbolsFont(size:)` call.
    }

    static func bundledSymbolsFont(size: CGFloat) -> NSFont? {
        if let descriptor = bundledSymbolsFontDescriptor {
            return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
        }
        if let font = NSFont(name: "SymbolsNF", size: size) {
            return font
        }
        let ct = CTFontCreateWithName("SymbolsNF" as CFString, size, nil)
        if (CTFontCopyPostScriptName(ct) as String) == "SymbolsNF" {
            return ct as NSFont
        }
        return nil
    }

    static func isCustomSprite(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x2580...0x259F).contains(v) || (0xE0B0...0xE0BF).contains(v) || v == 0xE0D2 || v == 0xE0D4
    }

    static func isPUA(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0xE000...0xF8FF).contains(v) || (0xF0000...0xFFFFD).contains(v) || (0x100000...0x10FFFD).contains(v)
    }

    static func containsPUA(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isPUA)
    }

    static func isIsolatedCell(_ text: String) -> Bool {
        text.unicodeScalars.contains { isCustomSprite($0) || isPUA($0) }
    }

    /// Matches Ghostty's `noMinContrast`: terminal graphics glyphs (box drawing,
    /// block elements, legacy computing, and Powerline dividers) must preserve
    /// their exact requested RGB so dividers seamlessly join adjacent cell fills.
    static func disablesMinimumContrast(_ text: String) -> Bool {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x2500...0x259F).contains(v)
            || (0xE0B0...0xE0D7).contains(v)
            || (0x1FB00...0x1FBFF).contains(v)
            || (0x1CC00...0x1CEBF).contains(v)
    }

    /// Draws cell-exact procedural geometry in `TerminalView`'s flipped coordinate space
    /// (`minY` = top of cell, `maxY` = bottom of cell).
    static func drawSprite(
        _ text: String,
        in rect: NSRect,
        color: NSColor,
        strokeThickness: CGFloat
    ) -> Bool {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return false }
        let v = scalar.value
        if (0xE0B0...0xE0BF).contains(v) || v == 0xE0D2 || v == 0xE0D4 {
            return drawPowerline(v, in: rect, color: color, thickness: max(1, strokeThickness))
        }
        if (0x2580...0x259F).contains(v) {
            return drawBlockElement(v, in: rect, color: color)
        }
        return false
    }

    private static func drawPowerline(_ cp: UInt32, in rect: NSRect, color: NSColor, thickness: CGFloat) -> Bool {
        let minX = rect.minX, maxX = rect.maxX, midY = rect.midY
        let minY = rect.minY, maxY = rect.maxY
        let w = rect.width, h = rect.height
        let k: CGFloat = (sqrt(2.0) - 1.0) * 4.0 / 3.0
        let r = min(w, h / 2)

        switch cp {
        case 0xE0B0: // 
            fillPolygon([(minX, minY), (maxX, midY), (minX, maxY)], color: color)
        case 0xE0B2: // 
            fillPolygon([(maxX, minY), (minX, midY), (maxX, maxY)], color: color)
        case 0xE0B8: // 
            fillPolygon([(minX, minY), (maxX, maxY), (minX, maxY)], color: color)
        case 0xE0BA: // 
            fillPolygon([(maxX, minY), (maxX, maxY), (minX, maxY)], color: color)
        case 0xE0BC: // 
            fillPolygon([(minX, minY), (maxX, minY), (minX, maxY)], color: color)
        case 0xE0BE: // 
            fillPolygon([(minX, minY), (maxX, minY), (maxX, maxY)], color: color)
        case 0xE0B1: // 
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: minX, y: minY))
                path.line(to: NSPoint(x: maxX, y: midY))
                path.line(to: NSPoint(x: minX, y: maxY))
            }
        case 0xE0B3: // 
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: maxX, y: minY))
                path.line(to: NSPoint(x: minX, y: midY))
                path.line(to: NSPoint(x: maxX, y: maxY))
            }
        case 0xE0B9, 0xE0BF: // , 
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: minX, y: minY))
                path.line(to: NSPoint(x: maxX, y: maxY))
            }
        case 0xE0BB, 0xE0BD: // , 
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: maxX, y: minY))
                path.line(to: NSPoint(x: minX, y: maxY))
            }
        case 0xE0B4: // 
            let path = NSBezierPath()
            path.move(to: NSPoint(x: minX, y: minY))
            path.curve(
                to: NSPoint(x: minX + r, y: minY + r),
                controlPoint1: NSPoint(x: minX + r * k, y: minY),
                controlPoint2: NSPoint(x: minX + r, y: minY + r - r * k)
            )
            path.line(to: NSPoint(x: minX + r, y: maxY - r))
            path.curve(
                to: NSPoint(x: minX, y: maxY),
                controlPoint1: NSPoint(x: minX + r, y: maxY - r + r * k),
                controlPoint2: NSPoint(x: minX + r * k, y: maxY)
            )
            path.close()
            color.setFill()
            path.fill()
        case 0xE0B6: // 
            let path = NSBezierPath()
            path.move(to: NSPoint(x: maxX, y: minY))
            path.curve(
                to: NSPoint(x: maxX - r, y: minY + r),
                controlPoint1: NSPoint(x: maxX - r * k, y: minY),
                controlPoint2: NSPoint(x: maxX - r, y: minY + r - r * k)
            )
            path.line(to: NSPoint(x: maxX - r, y: maxY - r))
            path.curve(
                to: NSPoint(x: maxX, y: maxY),
                controlPoint1: NSPoint(x: maxX - r, y: maxY - r + r * k),
                controlPoint2: NSPoint(x: maxX - r * k, y: maxY)
            )
            path.close()
            color.setFill()
            path.fill()
        case 0xE0B5: // 
            let insetR = max(0, r - thickness / 2)
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: minX, y: minY + thickness / 2))
                path.curve(
                    to: NSPoint(x: minX + insetR, y: minY + thickness / 2 + insetR),
                    controlPoint1: NSPoint(x: minX + insetR * k, y: minY + thickness / 2),
                    controlPoint2: NSPoint(x: minX + insetR, y: minY + thickness / 2 + insetR * (1 - k))
                )
                path.line(to: NSPoint(x: minX + insetR, y: maxY - thickness / 2 - insetR))
                path.curve(
                    to: NSPoint(x: minX, y: maxY - thickness / 2),
                    controlPoint1: NSPoint(x: minX + insetR, y: maxY - thickness / 2 - insetR * (1 - k)),
                    controlPoint2: NSPoint(x: minX + insetR * k, y: maxY - thickness / 2)
                )
            }
        case 0xE0B7: // 
            let insetR = max(0, r - thickness / 2)
            strokeClipped(in: rect, color: color, lineWidth: thickness) { path in
                path.move(to: NSPoint(x: maxX, y: minY + thickness / 2))
                path.curve(
                    to: NSPoint(x: maxX - insetR, y: minY + thickness / 2 + insetR),
                    controlPoint1: NSPoint(x: maxX - insetR * k, y: minY + thickness / 2),
                    controlPoint2: NSPoint(x: maxX - insetR, y: minY + thickness / 2 + insetR * (1 - k))
                )
                path.line(to: NSPoint(x: maxX - insetR, y: maxY - thickness / 2 - insetR))
                path.curve(
                    to: NSPoint(x: maxX, y: maxY - thickness / 2),
                    controlPoint1: NSPoint(x: maxX - insetR, y: maxY - thickness / 2 - insetR * (1 - k)),
                    controlPoint2: NSPoint(x: maxX - insetR * k, y: maxY - thickness / 2)
                )
            }
        case 0xE0D2: // 
            let halfGap = thickness / 2
            fillPolygon([(minX, minY), (maxX, minY), (rect.midX, midY - halfGap), (minX, midY - halfGap)], color: color)
            fillPolygon([(minX, maxY), (maxX, maxY), (rect.midX, midY + halfGap), (minX, midY + halfGap)], color: color)
        case 0xE0D4: // 
            let halfGap = thickness / 2
            fillPolygon([(maxX, minY), (minX, minY), (rect.midX, midY - halfGap), (maxX, midY - halfGap)], color: color)
            fillPolygon([(maxX, maxY), (minX, maxY), (rect.midX, midY + halfGap), (maxX, midY + halfGap)], color: color)
        default:
            return false
        }
        return true
    }

    private static func drawBlockElement(_ cp: UInt32, in rect: NSRect, color: NSColor) -> Bool {
        let minX = rect.minX, minY = rect.minY, w = rect.width, h = rect.height
        color.setFill()
        switch cp {
        case 0x2580: // ▀ Upper half
            NSRect(x: minX, y: minY, width: w, height: h * 0.5).fill()
        case 0x2581...0x2587: // ▁..▇ Lower 1/8..7/8
            let frac = CGFloat(cp - 0x2580) / 8.0
            NSRect(x: minX, y: rect.maxY - h * frac, width: w, height: h * frac).fill()
        case 0x2588: // █ Full block
            rect.fill()
        case 0x2589...0x258F: // ▉..▏ Left 7/8..1/8
            let frac = CGFloat(0x2590 - cp) / 8.0
            NSRect(x: minX, y: minY, width: w * frac, height: h).fill()
        case 0x2590: // ▐ Right half
            NSRect(x: minX + w * 0.5, y: minY, width: w * 0.5, height: h).fill()
        case 0x2591: // ░ Light shade
            color.withAlphaComponent(color.alphaComponent * 0.25).setFill()
            rect.fill()
        case 0x2592: // ▒ Medium shade
            color.withAlphaComponent(color.alphaComponent * 0.5).setFill()
            rect.fill()
        case 0x2593: // ▓ Dark shade
            color.withAlphaComponent(color.alphaComponent * 0.75).setFill()
            rect.fill()
        case 0x2594: // ▔ Upper 1/8
            NSRect(x: minX, y: minY, width: w, height: h / 8.0).fill()
        case 0x2595: // ▕ Right 1/8
            NSRect(x: rect.maxX - w / 8.0, y: minY, width: w / 8.0, height: h).fill()
        case 0x2596...0x259F: // Quadrants (bit0=UL, bit1=UR, bit2=LL, bit3=LR)
            let masks: [UInt8] = [0b0100, 0b1000, 0b0001, 0b1101, 0b1001, 0b0111, 0b1011, 0b0010, 0b0110, 0b1110]
            let mask = masks[Int(cp - 0x2596)]
            let hw = w * 0.5, hh = h * 0.5
            if (mask & 0b0001) != 0 { NSRect(x: minX, y: minY, width: hw, height: hh).fill() }
            if (mask & 0b0010) != 0 { NSRect(x: minX + hw, y: minY, width: hw, height: hh).fill() }
            if (mask & 0b0100) != 0 { NSRect(x: minX, y: minY + hh, width: hw, height: hh).fill() }
            if (mask & 0b1000) != 0 { NSRect(x: minX + hw, y: minY + hh, width: hw, height: hh).fill() }
        default:
            return false
        }
        return true
    }

    private static func fillPolygon(_ points: [(CGFloat, CGFloat)], color: NSColor) {
        guard let first = points.first else { return }
        let path = NSBezierPath()
        path.move(to: NSPoint(x: first.0, y: first.1))
        for point in points.dropFirst() {
            path.line(to: NSPoint(x: point.0, y: point.1))
        }
        path.close()
        color.setFill()
        path.fill()
    }

    private static func strokeClipped(in rect: NSRect, color: NSColor, lineWidth: CGFloat, build: (NSBezierPath) -> Void) {
        NSGraphicsContext.saveGraphicsState()
        rect.clip()
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .butt
        path.lineJoinStyle = .miter
        build(path)
        color.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class TerminalPUAIconRenderer {
    static let shared = TerminalPUAIconRenderer()

    private struct Key: Hashable {
        let scalar: UInt32
        let primaryPostScriptName: String
        let fontSizeBits: UInt
        let fallbacks: [String]
    }

    private struct ResolvedGlyph {
        let font: CTFont
        let glyph: CGGlyph
        let boundingBox: CGRect
    }

    private var cache = BoundedCache<Key, ResolvedGlyph?>(capacity: TerminalCustomGlyphs.cacheCapacity)

    func draw(
        _ text: String,
        in rect: NSRect,
        cellWidthCount: Int,
        trailingSpaceAvailable: Bool,
        primaryFont: NSFont,
        fallbackPostScriptNames: [String],
        color: NSColor,
        context: CGContext
    ) -> Bool {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
              TerminalCustomGlyphs.isPUA(scalar) else { return false }
        let size = primaryFont.pointSize
        let key = Key(
            scalar: scalar.value,
            primaryPostScriptName: primaryFont.fontName,
            fontSizeBits: size.bitPattern,
            fallbacks: fallbackPostScriptNames
        )
        let resolved: ResolvedGlyph?
        if let cached = cache[key] {
            resolved = cached
        } else {
            let computed = Self.resolve(scalar: scalar, primaryFont: primaryFont, fallbackPostScriptNames: fallbackPostScriptNames)
            cache.set(computed, for: key)
            resolved = computed
        }
        guard let resolved, resolved.boundingBox.width > 0, resolved.boundingBox.height > 0 else {
            return false
        }

        let bbox = resolved.boundingBox
        let faceHeight = max(1, primaryFont.ascender - primaryFont.descender)
        let iconSingleHeight = (2 * primaryFont.capHeight + faceHeight) / 3
        let targetHeight = iconSingleHeight * 0.88
        let multiCell = cellWidthCount > 1 || trailingSpaceAvailable
        let singleCellWidth = rect.width / CGFloat(max(1, cellWidthCount))
        let maxWidth = multiCell ? singleCellWidth * 1.84 : singleCellWidth * 0.95
        let scale = min(1.0, min(maxWidth / bbox.width, targetHeight / bbox.height))
        let scaledWidth = bbox.width * scale

        // Mirror Ghostty's `.center1` horizontal alignment: center within the first
        // cell when narrow, or left-align at `rect.minX` when extending into a trailing space.
        let targetLeftX: CGFloat
        if cellWidthCount > 1 {
            targetLeftX = rect.minX + max(0, (rect.width - scaledWidth) / 2)
        } else {
            targetLeftX = rect.minX + max(0, (singleCellWidth - scaledWidth) / 2)
        }

        let tx = targetLeftX - scale * bbox.minX
        let ty = rect.midY + scale * bbox.midY

        context.saveGState()
        context.translateBy(x: tx, y: ty)
        context.scaleBy(x: scale, y: -scale)
        context.textMatrix = .identity
        context.setFillColor(color.cgColor)
        var glyph = resolved.glyph
        var position = CGPoint.zero
        CTFontDrawGlyphs(resolved.font, &glyph, &position, 1, context)
        context.restoreGState()
        return true
    }

    private static func resolve(
        scalar: UnicodeScalar,
        primaryFont: NSFont,
        fallbackPostScriptNames: [String]
    ) -> ResolvedGlyph? {
        TerminalCustomGlyphs.ensureBundledSymbolsFontRegistered()
        let size = primaryFont.pointSize
        var candidates: [CTFont] = [primaryFont as CTFont]
        for name in fallbackPostScriptNames {
            if let font = NSFont(name: name, size: size) {
                candidates.append(font as CTFont)
            }
        }
        if let symbols = TerminalCustomGlyphs.bundledSymbolsFont(size: size) {
            candidates.append(symbols as CTFont)
        }
        if let adwaita = NSFont(name: "AdwaitaMonoNF", size: size) {
            candidates.append(adwaita as CTFont)
        }

        let utf16 = Array(String(scalar).utf16)
        for ctFont in candidates {
            var chars = utf16
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            guard CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count),
                  let glyph = glyphs.first, glyph != 0 else { continue }
            var bbox = CGRect.zero
            var g = glyph
            CTFontGetBoundingRectsForGlyphs(ctFont, .default, &g, &bbox, 1)
            if bbox.width > 0, bbox.height > 0 {
                return ResolvedGlyph(font: ctFont, glyph: glyph, boundingBox: bbox)
            }
        }
        return nil
    }
}
