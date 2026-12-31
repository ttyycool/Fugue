import AppKit

/// Fugue's own mark — flowing ribbons converging into an arrow — drawn as a menu bar template
/// image. The Terminal app's mark ends the arrow with a `_` prompt cursor; the server has no
/// prompt of its own, so its mark leaves the cursor out (2026-12-12). A stopped server shows the
/// mark at 40 %.
///
/// The mark is wider than tall, like the app icon's (2026-12-15): long ribbons run into the
/// arrow, about 18 x 12.5 pt of ink in a 20 x 18 pt image, centred. Dropping the cursor had left
/// an almost square mark 16 pt tall, taller and heavier than the menu bar's other icons.
public enum FugueMarkIcon {
    /// The image's size in points. Its height leaves the ink vertically centred in the bar.
    public static let menuBarSize = NSSize(width: 20, height: 18)
    /// The box the mark's ink is fitted into, centred in the image.
    static let inkBox = CGRect(x: 1.0, y: 2.75, width: 18.0, height: 12.5)

    public static func menuBarImage(running: Bool) -> NSImage {
        let image = NSImage(size: menuBarSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // One transparency layer, so the dimmed mark has no darker stroke crossings.
            ctx.saveGState()
            ctx.setAlpha(running ? 1.0 : 0.40)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            drawMark(in: ctx, rect: inkBox, color: .black)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = running ? "Fugue Server running" : "Fugue Server stopped"
        return image
    }

    /// The artwork's strokes, in its own units with y pointing down (about 21 x 15).
    private static let strokes: [(path: CGPath, width: CGFloat)] = {
        let top = CGMutablePath()
        top.move(to: CGPoint(x: 1.0, y: 2.4))
        top.addCurve(to: CGPoint(x: 15.8, y: 5.4), control1: CGPoint(x: 6.4, y: 0.2), control2: CGPoint(x: 11.0, y: 5.4))

        let mid = CGMutablePath()
        mid.move(to: CGPoint(x: 2.6, y: 7.6))
        mid.addCurve(to: CGPoint(x: 17.6, y: 7.5), control1: CGPoint(x: 7.8, y: 6.4), control2: CGPoint(x: 12.8, y: 8.2))

        let bottom = CGMutablePath()
        bottom.move(to: CGPoint(x: 4.0, y: 13.0))
        bottom.addCurve(to: CGPoint(x: 15.8, y: 9.6), control1: CGPoint(x: 9.2, y: 13.8), control2: CGPoint(x: 11.8, y: 9.6))

        let arrow = CGMutablePath()
        arrow.move(to: CGPoint(x: 14.6, y: 1.8))
        arrow.addLine(to: CGPoint(x: 19.8, y: 7.5))
        arrow.addLine(to: CGPoint(x: 14.6, y: 13.2))

        return [(top, 2.25), (mid, 2.1), (bottom, 2.25), (arrow, 2.55)]
    }()

    /// The artwork's inked bounds, round caps and joins included.
    private static let artworkBounds: CGRect = strokes.reduce(CGRect.null) { bounds, stroke in
        bounds.union(stroke.path.copy(strokingWithWidth: stroke.width, lineCap: .round, lineJoin: .round, miterLimit: 10)
            .boundingBoxOfPath)
    }

    /// Draws the mark as large as fits in `rect`, centred in it.
    static func drawMark(in ctx: CGContext, rect: CGRect, color: NSColor) {
        let art = artworkBounds
        let s = min(rect.width / art.width, rect.height / art.height)
        // Artwork y points down, the context's up.
        var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: s, y: -s)
            .translatedBy(x: -art.midX, y: -art.midY)

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(color.cgColor)
        for stroke in strokes {
            guard let path = stroke.path.copy(using: &transform) else { continue }
            ctx.setLineWidth(stroke.width * s)
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}
