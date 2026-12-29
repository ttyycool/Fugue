import AppKit
import SwiftUI

/// Custom template vector symbols matching the `custom.*` SF Symbol extensions
/// (such as `custom.globe.badge.plus` for Add Remote Host).
enum FugueCustomSymbols {
    static let globeBadgePlus = "custom.globe.badge.plus"

    static func isCustom(_ name: String) -> Bool {
        name == globeBadgePlus
    }

    /// Returns a crisp template `NSImage` for either a custom symbol name or a standard SF Symbol.
    static func nsImage(named name: String, pointSize: CGFloat = 14, weight: NSFont.Weight = .regular) -> NSImage? {
        if name == globeBadgePlus {
            return makeGlobeBadgePlusImage(pointSize: pointSize, weight: weight)
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    /// Draws the `custom.globe.badge.plus` template glyph: an SF-style globe with a
    /// solid circular `+` badge and knockout ring at the bottom-left.
    static func makeGlobeBadgePlusImage(pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage {
        let side = max(12, ceil(pointSize * 1.22))
        let size = NSSize(width: side, height: side)
        let strokeScale: CGFloat = {
            switch weight {
            case .bold, .heavy, .black: return 1.18
            case .semibold: return 1.10
            case .medium: return 1.04
            case .light, .thin, .ultraLight: return 0.90
            default: return 1.0
            }
        }()
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width, rect.height)
            let ox = (rect.width - s) * 0.5
            let oy = (rect.height - s) * 0.5
            let p: (CGFloat, CGFloat) -> CGPoint = { x, y in CGPoint(x: ox + x * s, y: oy + y * s) }

            let globeCenter = p(0.535, 0.545)
            let globeR = s * 0.365
            let lineWidth = max(1.0, s * 0.056 * strokeScale)

            // 1. Draw the SF-style globe clipped inside its outer circle
            ctx.saveGState()
            let globeRect = CGRect(
                x: globeCenter.x - globeR,
                y: globeCenter.y - globeR,
                width: globeR * 2,
                height: globeR * 2
            )
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // Outer ring
            ctx.strokeEllipse(in: globeRect)

            // Clip internal grid lines to the globe interior
            ctx.addEllipse(in: globeRect)
            ctx.clip()

            // Horizontal equator & vertical central meridian
            ctx.move(to: CGPoint(x: globeCenter.x - globeR, y: globeCenter.y))
            ctx.addLine(to: CGPoint(x: globeCenter.x + globeR, y: globeCenter.y))
            ctx.move(to: CGPoint(x: globeCenter.x, y: globeCenter.y - globeR))
            ctx.addLine(to: CGPoint(x: globeCenter.x, y: globeCenter.y + globeR))
            ctx.strokePath()

            // Curved meridians (vertical ellipse)
            let meridianRx = globeR * 0.50
            let meridianRect = CGRect(
                x: globeCenter.x - meridianRx,
                y: globeCenter.y - globeR,
                width: meridianRx * 2,
                height: globeR * 2
            )
            ctx.strokeEllipse(in: meridianRect)

            // Upper & lower curved latitude parallels (curved away from equator like SF `globe`)
            let latOffset = globeR * 0.48
            let latCurve = globeR * 0.16
            let latHalfW = globeR * 0.94

            ctx.move(to: CGPoint(x: globeCenter.x - latHalfW, y: globeCenter.y + latOffset + latCurve * 0.75))
            ctx.addQuadCurve(
                to: CGPoint(x: globeCenter.x + latHalfW, y: globeCenter.y + latOffset + latCurve * 0.75),
                control: CGPoint(x: globeCenter.x, y: globeCenter.y + latOffset - latCurve * 1.15)
            )
            ctx.move(to: CGPoint(x: globeCenter.x - latHalfW, y: globeCenter.y - latOffset - latCurve * 0.75))
            ctx.addQuadCurve(
                to: CGPoint(x: globeCenter.x + latHalfW, y: globeCenter.y - latOffset - latCurve * 0.75),
                control: CGPoint(x: globeCenter.x, y: globeCenter.y - latOffset + latCurve * 1.15)
            )
            ctx.strokePath()
            ctx.restoreGState()

            // 2. Knockout ring at bottom-left for the badge
            let badgeCenter = p(0.285, 0.275)
            let knockoutR = s * 0.258
            let badgeR = s * 0.204

            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(
                x: badgeCenter.x - knockoutR,
                y: badgeCenter.y - knockoutR,
                width: knockoutR * 2,
                height: knockoutR * 2
            ))
            ctx.restoreGState()

            // 3. Solid circular badge
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: CGRect(
                x: badgeCenter.x - badgeR,
                y: badgeCenter.y - badgeR,
                width: badgeR * 2,
                height: badgeR * 2
            ))

            // 4. Cutout `+` inside the badge
            let plusArm = badgeR * 0.50
            let plusWidth = max(1.0, badgeR * 0.24 * strokeScale)
            ctx.setBlendMode(.clear)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(plusWidth)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: badgeCenter.x - plusArm, y: badgeCenter.y))
            ctx.addLine(to: CGPoint(x: badgeCenter.x + plusArm, y: badgeCenter.y))
            ctx.move(to: CGPoint(x: badgeCenter.x, y: badgeCenter.y - plusArm))
            ctx.addLine(to: CGPoint(x: badgeCenter.x, y: badgeCenter.y + plusArm))
            ctx.strokePath()
            ctx.restoreGState()

            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Drop-in SwiftUI replacement for `Image(systemName:)` that renders both SF Symbols
/// and native custom template symbols such as `custom.globe.badge.plus`.
struct FugueSymbolImage: View {
    let name: String
    var size: CGFloat = 13
    var weight: Font.Weight = .regular

    private var nsWeight: NSFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }

    var body: some View {
        if FugueCustomSymbols.isCustom(name),
           let image = FugueCustomSymbols.nsImage(named: name, pointSize: size, weight: nsWeight) {
            Image(nsImage: image)
                .renderingMode(.template)
                .interpolation(.high)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size * 1.18, height: size * 1.18)
        } else {
            Image(systemName: name)
                .font(.system(size: size, weight: weight))
        }
    }
}
