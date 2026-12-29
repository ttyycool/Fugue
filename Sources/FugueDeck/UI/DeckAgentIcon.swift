import AppKit
import SwiftUI

/// Official Coding Agent brands whose vector PDF marks are bundled under `AgentGlyphs/`.
public enum DeckAgentBrand: String, CaseIterable, Hashable, Sendable {
    case claude
    case codex
    case trae
    case antigravity
    /// A process literally named `grok`. Cursor's CLI, which calls itself "Grok Build", draws Cursor's.
    case grok
    case cursor
    case gemini

    public var pdfFileName: String {
        switch self {
        case .claude: return "claude.pdf"
        case .codex: return "codex.pdf"
        case .trae: return "trae.pdf"
        case .antigravity: return "antigravity.pdf"
        case .grok: return "grok.pdf"
        case .cursor: return "cursor.pdf"
        case .gemini: return "gemini.pdf"
        }
    }

    public var fallbackSFSymbol: String {
        switch self {
        case .claude: return "wand.and.stars"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .trae: return "bolt.fill"
        case .antigravity: return "sparkles"
        case .grok: return "sparkles.rectangle.stack"
        case .cursor: return "cursorarrow.rays"
        case .gemini: return "sparkle"
        }
    }

    public init(preset: DeckAgentPreset) {
        switch preset {
        case .claude: self = .claude
        case .codex: self = .codex
        case .trae: self = .trae
        case .agy: self = .antigravity
        case .cursor: self = .cursor
        }
    }

    public init?(agentName: String) {
        let low = agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty else { return nil }
        if low.contains("claude") { self = .claude; return }
        if low.contains("codex") || low.contains("openai") { self = .codex; return }
        if low.contains("trae") { self = .trae; return }
        if low.contains("antigravity") || low == "agy" || low.contains("(agy)") || low.hasPrefix("agy ") {
            self = .antigravity
            return
        }
        if low.contains("cursor") || low.contains("grok build") || low.contains("grok-build") { self = .cursor; return }
        if low == "grok" || low.hasPrefix("grok ") || low.hasSuffix("/grok") { self = .grok; return }
        if low.contains("gemini") { self = .gemini; return }
        return nil
    }
}

public enum DeckAgentIconStyle: Equatable, Hashable, Sendable {
    /// Rounded square tile matching the other program tiles.
    case tile
    /// Clean inline brand mark without tile background chrome.
    case glyph
}

/// Renders official Coding Agent vector PDF glyphs from `AgentGlyphs/` with exact aspect ratio
/// preservation and brand colors/gradients matching `ProgramIcon.swift`.
public enum DeckAgentIconRenderer {
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var glyphs: [DeckAgentBrand: NSImage] = [:]
        var rendered: [String: NSImage] = [:]
    }

    private struct GradientSpec {
        let angle: CGFloat
        let stops: [(location: CGFloat, color: NSColor)]
    }

    private struct TileColors {
        let top: NSColor
        let middle: NSColor
        let bottom: NSColor
        let foreground: NSColor
        let isOriginalArtwork: Bool
        let foregroundGradients: [GradientSpec]
        let needsDarkBorder: Bool
    }

    private static let cache = Cache()

    private static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    private static let antigravityGradients: [GradientSpec] = [
        GradientSpec(angle: 90, stops: [
            (0.00, srgb(0x4282F6, alpha: 1.0)),
            (0.45, srgb(0x5A83CB, alpha: 1.0)),
            (0.72, srgb(0x8A8C66, alpha: 1.0)),
            (1.00, srgb(0xCB942C, alpha: 1.0)),
        ]),
        GradientSpec(angle: 0, stops: [
            (0.00, srgb(0x57A27D, alpha: 0.60)),
            (0.50, srgb(0x7F7F90, alpha: 0.00)),
            (1.00, srgb(0xB96643, alpha: 0.60)),
        ]),
    ]

    private static let geminiGradients: [GradientSpec] = [
        GradientSpec(angle: 0, stops: [
            (0.00, srgb(0xF2C25A, alpha: 1.0)),
            (0.50, srgb(0x8A6FB0, alpha: 1.0)),
            (1.00, srgb(0x4688F4, alpha: 1.0)),
        ]),
        GradientSpec(angle: 90, stops: [
            (0.00, srgb(0x45B07F, alpha: 1.0)),
            (0.42, srgb(0x45B07F, alpha: 0.0)),
            (0.58, srgb(0xD8504F, alpha: 0.0)),
            (1.00, srgb(0xD8504F, alpha: 1.0)),
        ]),
    ]

    private static func tileColors(for brand: DeckAgentBrand) -> TileColors {
        switch brand {
        case .claude:
            return TileColors(
                top: srgb(0xDF8F71), middle: srgb(0xD46E48), bottom: srgb(0xCE6842),
                foreground: srgb(0xFFFFFF), isOriginalArtwork: false,
                foregroundGradients: [], needsDarkBorder: false
            )
        case .codex:
            return TileColors(
                top: srgb(0xF9F9F9), middle: srgb(0xF6F6F6), bottom: srgb(0xF0F0F0),
                foreground: srgb(0x1C1C1C), isOriginalArtwork: false,
                foregroundGradients: [], needsDarkBorder: true
            )
        case .trae:
            return TileColors(
                top: srgb(0x2E3331), middle: srgb(0x0C0E0D), bottom: srgb(0x080909),
                foreground: srgb(0x32F08C), isOriginalArtwork: false,
                foregroundGradients: [], needsDarkBorder: true
            )
        case .antigravity:
            return TileColors(
                top: srgb(0xFAFBFB), middle: srgb(0xF8F8F7), bottom: srgb(0xF2F2F1),
                foreground: srgb(0x8C896B), isOriginalArtwork: false,
                foregroundGradients: antigravityGradients, needsDarkBorder: false
            )
        case .grok:
            return TileColors(
                top: srgb(0x363636), middle: srgb(0x000000), bottom: srgb(0x000000),
                foreground: srgb(0xFFFFFF), isOriginalArtwork: false,
                foregroundGradients: [], needsDarkBorder: true
            )
        case .cursor:
            return TileColors(
                top: srgb(0xF9F9F7), middle: srgb(0xF6F6F2), bottom: srgb(0xF0F0EC),
                foreground: srgb(0x474740), isOriginalArtwork: true,
                foregroundGradients: [], needsDarkBorder: false
            )
        case .gemini:
            return TileColors(
                top: srgb(0xFAFAFA), middle: srgb(0xF8F8F8), bottom: srgb(0xF2F2F2),
                foreground: srgb(0x787294), isOriginalArtwork: false,
                foregroundGradients: geminiGradients, needsDarkBorder: false
            )
        }
    }

    private static func glyphBaseColor(for brand: DeckAgentBrand, isDark: Bool) -> NSColor {
        switch brand {
        case .claude:
            return isDark ? srgb(0xE6835C) : srgb(0xC95B34)
        case .codex:
            return isDark ? srgb(0xF3F4F6) : srgb(0x18181B)
        case .trae:
            return isDark ? srgb(0x32F08C) : srgb(0x0F9D58)
        case .antigravity:
            return srgb(0x8C896B)
        case .grok:
            return isDark ? srgb(0xF5F5F5) : srgb(0x111111)
        case .cursor:
            return srgb(0x474740)
        case .gemini:
            return srgb(0x787294)
        }
    }

    private static func loadGlyphPDF(for brand: DeckAgentBrand) -> NSImage? {
        cache.lock.lock()
        if let hit = cache.glyphs[brand] {
            cache.lock.unlock()
            return hit
        }
        cache.lock.unlock()

        guard let url = DeckResources.bundle?.url(
            forResource: brand.pdfFileName,
            withExtension: nil,
            subdirectory: "AgentGlyphs"
        ),
        let img = NSImage(contentsOf: url),
        img.size.width > 0, img.size.height > 0 else {
            return nil
        }

        cache.lock.lock()
        cache.glyphs[brand] = img
        cache.lock.unlock()
        return img
    }

    public static func image(
        for brand: DeckAgentBrand,
        style: DeckAgentIconStyle,
        size: CGFloat,
        isDark: Bool
    ) -> NSImage? {
        let clampedSide = max(8, size)
        let key = "\(brand.rawValue):\(style == .tile ? "tile" : "glyph"):\(Int((clampedSide * 10).rounded())):\(isDark)"

        cache.lock.lock()
        if let hit = cache.rendered[key] {
            cache.lock.unlock()
            return hit
        }
        cache.lock.unlock()

        guard let glyph = loadGlyphPDF(for: brand) else {
            return nil
        }

        let image: NSImage
        switch style {
        case .tile:
            image = renderTileImage(brand: brand, glyph: glyph, side: clampedSide, isDark: isDark)
        case .glyph:
            image = renderInlineGlyphImage(brand: brand, glyph: glyph, side: clampedSide, isDark: isDark)
        }

        cache.lock.lock()
        if cache.rendered.count > 256 {
            cache.rendered.removeAll(keepingCapacity: true)
        }
        cache.rendered[key] = image
        cache.lock.unlock()
        return image
    }

    private static func drawTintedGlyph(
        _ glyph: NSImage,
        in rect: NSRect,
        solidColor: NSColor,
        gradients: [GradientSpec],
        isOriginalArtwork: Bool
    ) {
        if isOriginalArtwork {
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return
        }

        guard let ctx = NSGraphicsContext.current else {
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return
        }

        ctx.saveGraphicsState()
        ctx.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)

        glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
        solidColor.setFill()
        rect.fill(using: .sourceIn)

        if !gradients.isEmpty {
            ctx.compositingOperation = .sourceAtop
            for spec in gradients {
                let colors = spec.stops.map(\.color)
                let locs = spec.stops.map(\.location)
                if colors.count >= 2 {
                    let nsGrad = locs.withUnsafeBufferPointer { buf in
                        NSGradient(colors: colors, atLocations: buf.baseAddress, colorSpace: .sRGB)
                    }
                    nsGrad?.draw(in: rect, angle: spec.angle)
                }
            }
        }

        ctx.cgContext.endTransparencyLayer()
        ctx.restoreGraphicsState()
    }

    private static func aspectFitRect(for glyphSize: NSSize, inside box: NSRect) -> NSRect {
        let gw = max(glyphSize.width, 1)
        let gh = max(glyphSize.height, 1)
        let factor = min(box.width / gw, box.height / gh)
        let w = gw * factor
        let h = gh * factor
        return NSRect(
            x: box.midX - w / 2.0,
            y: box.midY - h / 2.0,
            width: w,
            height: h
        )
    }

    private static func renderTileImage(
        brand: DeckAgentBrand,
        glyph: NSImage,
        side: CGFloat,
        isDark: Bool
    ) -> NSImage {
        let colors = tileColors(for: brand)
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let scale = side / 24.0
            let outer = bounds.insetBy(dx: 0.75 * scale, dy: 0.75 * scale)
            let radius = 5.4 * scale
            let outerShape = NSBezierPath(roundedRect: outer, xRadius: radius, yRadius: radius)

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setShadow(
                offset: CGSize(width: 0, height: -0.45 * scale),
                blur: 0.9 * scale,
                color: NSColor.black.withAlphaComponent(isDark ? 0.34 : 0.14).cgColor
            )
            (isDark ? srgb(0x1A1E21) : NSColor.white).setFill()
            outerShape.fill()
            NSGraphicsContext.restoreGraphicsState()

            if isDark {
                (colors.needsDarkBorder
                    ? NSColor.white.withAlphaComponent(0.16)
                    : NSColor.black.withAlphaComponent(0.55)
                ).setStroke()
            } else {
                srgb(0xC7C8CB).setStroke()
            }
            outerShape.lineWidth = 0.7 * scale
            outerShape.stroke()

            let inset = (isDark ? 0.65 : 0.90) * scale
            let inner = outer.insetBy(dx: inset, dy: inset)
            let innerRadius = max(2.0, radius - inset * 0.75)
            let face = NSBezierPath(roundedRect: inner, xRadius: innerRadius, yRadius: innerRadius)

            NSGraphicsContext.saveGraphicsState()
            face.addClip()
            if let gradient = NSGradient(
                colors: [colors.bottom, colors.middle, colors.top],
                atLocations: [0.0, 0.55, 1.0],
                colorSpace: .sRGB
            ) {
                gradient.draw(in: inner, angle: 90)
            }
            if let shine = NSGradient(
                starting: NSColor.white.withAlphaComponent(0.0),
                ending: NSColor.white.withAlphaComponent(isDark ? 0.08 : 0.18)
            ) {
                shine.draw(
                    in: NSRect(x: inner.minX, y: inner.midY, width: inner.width, height: inner.height / 2.0),
                    angle: 90
                )
            }
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(isDark ? 0.18 : 0.72).setStroke()
            face.lineWidth = 0.6 * scale
            face.stroke()

            // Fit vector artwork strictly proportionally inside a centered glyph box so non-square marks
            // like TRAE (480x343) never stretch or clip.
            let maxGlyphBox = NSRect(
                x: bounds.midX - (side * 0.58) / 2.0,
                y: bounds.midY - (side * 0.52) / 2.0,
                width: side * 0.58,
                height: side * 0.52
            )
            let glyphRect = aspectFitRect(for: glyph.size, inside: maxGlyphBox)
            drawTintedGlyph(
                glyph,
                in: glyphRect,
                solidColor: colors.foreground,
                gradients: colors.foregroundGradients,
                isOriginalArtwork: colors.isOriginalArtwork
            )
            return true
        }
    }

    private static func renderInlineGlyphImage(
        brand: DeckAgentBrand,
        glyph: NSImage,
        side: CGFloat,
        isDark: Bool
    ) -> NSImage {
        let colors = tileColors(for: brand)
        let solid = glyphBaseColor(for: brand, isDark: isDark)
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let maxBox = bounds.insetBy(dx: side * 0.08, dy: side * 0.08)
            let glyphRect = aspectFitRect(for: glyph.size, inside: maxBox)
            drawTintedGlyph(
                glyph,
                in: glyphRect,
                solidColor: solid,
                gradients: colors.foregroundGradients,
                isOriginalArtwork: colors.isOriginalArtwork
            )
            return true
        }
    }

    /// Matching dark/light Terminal squircle tile (`#585B5E -> #2B2E32 -> #272A2E` with `#7BE78D` `>_`)
    /// matching `ProgramIcon.terminal` so plain shell tabs look seamless next to AI agent tiles.
    public static func terminalTileImage(size: CGFloat = 20, isDark: Bool = true) -> NSImage {
        let side = max(12, min(64, size))
        let cacheKey = "terminal|tile|\(Int(round(side * 2)))|\(isDark ? "d" : "l")"
        cache.lock.lock()
        if let existing = cache.rendered[cacheKey] {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let scale = side / 24.0
            let outer = bounds.insetBy(dx: 0.75 * scale, dy: 0.75 * scale)
            let radius = 5.4 * scale
            let outerShape = NSBezierPath(roundedRect: outer, xRadius: radius, yRadius: radius)

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setShadow(
                offset: CGSize(width: 0, height: -0.45 * scale),
                blur: 0.9 * scale,
                color: NSColor.black.withAlphaComponent(isDark ? 0.34 : 0.14).cgColor
            )
            (isDark ? srgb(0x1A1E21) : NSColor.white).setFill()
            outerShape.fill()
            NSGraphicsContext.restoreGraphicsState()

            (isDark ? NSColor.white.withAlphaComponent(0.14) : srgb(0xC7C8CB)).setStroke()
            outerShape.lineWidth = 0.7 * scale
            outerShape.stroke()

            let inset = (isDark ? 0.65 : 0.90) * scale
            let inner = outer.insetBy(dx: inset, dy: inset)
            let innerRadius = max(2.0, radius - inset * 0.75)
            let face = NSBezierPath(roundedRect: inner, xRadius: innerRadius, yRadius: innerRadius)

            NSGraphicsContext.saveGraphicsState()
            face.addClip()
            if let gradient = NSGradient(
                colors: [srgb(0x585B5E), srgb(0x2B2E32), srgb(0x272A2E)],
                atLocations: [0.0, 0.48, 1.0],
                colorSpace: .sRGB
            ) {
                gradient.draw(in: inner, angle: 90)
            }
            NSGraphicsContext.restoreGraphicsState()

            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setStrokeColor(srgb(0x7BE78D).cgColor)
                ctx.setLineWidth(max(1.25, side * 0.095))
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)

                // Note: NSImage flipped:false has origin bottom-left
                let topY = inner.minY + inner.height * 0.66
                let midY = inner.minY + inner.height * 0.50
                let botY = inner.minY + inner.height * 0.34

                let chevron = CGMutablePath()
                chevron.move(to: CGPoint(x: inner.minX + inner.width * 0.24, y: topY))
                chevron.addLine(to: CGPoint(x: inner.minX + inner.width * 0.44, y: midY))
                chevron.addLine(to: CGPoint(x: inner.minX + inner.width * 0.24, y: botY))
                ctx.addPath(chevron)
                ctx.strokePath()

                let underscore = CGMutablePath()
                underscore.move(to: CGPoint(x: inner.minX + inner.width * 0.50, y: botY))
                underscore.addLine(to: CGPoint(x: inner.minX + inner.width * 0.75, y: botY))
                ctx.addPath(underscore)
                ctx.strokePath()
                ctx.restoreGState()
            }
            return true
        }

        cache.lock.lock()
        cache.rendered[cacheKey] = img
        cache.lock.unlock()
        return img
    }
}

/// Official Coding Agent vector icon view backed by `DeckAgentIconRenderer`.
public struct DeckAgentIconView: View {
    public let brand: DeckAgentBrand?
    public let fallbackSymbol: String
    public let style: DeckAgentIconStyle
    public let size: CGFloat
    public let palette: DeckPalette

    public init(
        brand: DeckAgentBrand,
        style: DeckAgentIconStyle = .glyph,
        size: CGFloat = 15,
        palette: DeckPalette
    ) {
        self.brand = brand
        self.fallbackSymbol = brand.fallbackSFSymbol
        self.style = style
        self.size = size
        self.palette = palette
    }

    public init(
        preset: DeckAgentPreset,
        style: DeckAgentIconStyle = .glyph,
        size: CGFloat = 15,
        palette: DeckPalette
    ) {
        let b = DeckAgentBrand(preset: preset)
        self.brand = b
        self.fallbackSymbol = b.fallbackSFSymbol
        self.style = style
        self.size = size
        self.palette = palette
    }

    public init(
        agentName: String,
        style: DeckAgentIconStyle = .glyph,
        size: CGFloat = 15,
        palette: DeckPalette
    ) {
        if let b = DeckAgentBrand(agentName: agentName) {
            self.brand = b
            self.fallbackSymbol = b.fallbackSFSymbol
        } else {
            self.brand = nil
            let low = agentName.lowercased()
            self.fallbackSymbol = (low.contains("zsh") || low.contains("bash") || low == "shell")
                ? "terminal"
                : "bubble.left.and.text.bubble.right"
        }
        self.style = style
        self.size = size
        self.palette = palette
    }

    public var body: some View {
        Group {
            if let brand,
               let nsImg = DeckAgentIconRenderer.image(for: brand, style: style, size: size, isDark: palette.isDark) {
                Image(nsImage: nsImg)
                    .interpolation(.high)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if style == .tile {
                Image(nsImage: DeckAgentIconRenderer.terminalTileImage(size: size, isDark: palette.isDark))
                    .interpolation(.high)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.72, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            }
        }
        .frame(width: size, height: size)
    }
}
