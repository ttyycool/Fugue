import AppKit
import SwiftUI

/// The terminal's window chrome, copied so Deck's sidebar lines up with it pixel for pixel
/// (`WindowControls`, `ChromeButton`, `FugueCustomSymbols` and `TabSidebarGeometry` in
/// apps/macos/Sources/Terminal).
enum DeckWindowChromeGeometry {
    /// The traffic lights' first centre, and the centre line of the toolbar row.
    static let controlsCenter = NSPoint(x: 25, y: 25)
    /// The sidebar toggle's 30 × 26 frame, after the traffic lights.
    static let sidebarToggleX: CGFloat = 91.75
    /// Where the tab list starts: the band above it is title bar.
    static let sectionTop: CGFloat = 49
    /// The sidebar's top buttons, from the right edge: New Tab, Command Palette, then the third.
    static let slotOffsets: [CGFloat] = [24, 54.25, 84.25]
    static let footerHorizontalInset: CGFloat = 9
    static let footerBottomInset: CGFloat = 10

    /// The terminal's pane header in its sidebar layout (comfortable `PaneStyleGeometry`): the
    /// pane starts 8 pt below the window top (`topInset`), its header row is 36 pt
    /// (`PaneGeometry.headerHeight`) and centres its content 1 pt above the row's middle
    /// (`headerContentOffset`), so on the traffic lights' line, 25 pt down. Deck's conversation
    /// header and the inspector's tab row sit there; the 8 pt above them are title bar.
    static let headerTop: CGFloat = 8
    static let headerHeight: CGFloat = 36
    static let headerContentOffset: CGFloat = -1
    static var headerBottom: CGFloat { headerTop + headerHeight }
    static var headerCenterY: CGFloat { headerTop + headerHeight / 2 + headerContentOffset }
}

extension View {
    /// Lays a top row out as the terminal's pane header (`DeckWindowChromeGeometry.header*`):
    /// a 36 pt row whose middle is 25 pt below the window top, in a 44 pt band.
    func deckHeaderRow() -> some View {
        frame(height: DeckWindowChromeGeometry.headerHeight)
            .padding(.top, DeckWindowChromeGeometry.headerTop + DeckWindowChromeGeometry.headerContentOffset)
            .padding(.bottom, -DeckWindowChromeGeometry.headerContentOffset)
    }
}

/// Puts the window's traffic lights where the terminal puts them: the first centred at
/// `center`, 23 pt apart, kept inside AppKit's own title bar view so their hover and the
/// zoom menu keep working (the terminal's `TrafficLightHost`).
struct DeckWindowControls: NSViewRepresentable {
    let center: NSPoint
    func makeNSView(context: Context) -> DeckTrafficLightHost { DeckTrafficLightHost() }
    func updateNSView(_ view: DeckTrafficLightHost, context: Context) {
        view.center = center
        view.attachAndPosition()
    }
}

final class DeckTrafficLightHost: NSView {
    var center = NSPoint(x: 25, y: 25)
    private var observed: [NSButton] = []
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var positioning = false
    private var positioningRetryScheduled = false
    private var nativeButtonX: [CGFloat]?
    private var nativeTitlebarHeight: NSNumber?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    /// Only positions the buttons; clicks go to the views below.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachAndPosition()
        DispatchQueue.main.async { [weak self] in self?.attachAndPosition() }
    }

    override func layout() {
        super.layout()
        attachAndPosition()
    }

    func attachAndPosition() {
        guard !positioning else {
            if !positioningRetryScheduled {
                positioningRetryScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.positioningRetryScheduled = false
                    self?.attachAndPosition()
                }
            }
            return
        }
        guard let window, let root = window.contentView else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard buttons.count == 3 else { return }
        if nativeButtonX == nil { nativeButtonX = buttons.map(\.frame.minX) }
        if nativeTitlebarHeight == nil, let themeFrame = root.superview,
           themeFrame.responds(to: NSSelectorFromString("customTitlebarHeight")) {
            nativeTitlebarHeight = themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber
        }
        positioning = true
        defer { positioning = false }
        if observedWindow !== window || !zip(buttons, observed).allSatisfy({ $0 === $1 }) || observed.count != buttons.count {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            observed = buttons
            observedWindow = window
            for button in buttons {
                button.postsFrameChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.attachAndPosition() }
                })
            }
            for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.attachAndPosition() }
                })
            }
        }

        // Full screen: AppKit's toolbar window holds the buttons; give them back AppKit's layout.
        if let titlebarView = buttons[0].superview, titlebarView.window !== window {
            if let themeFrame = root.superview, let native = nativeTitlebarHeight,
               (themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber) != native {
                themeFrame.setValue(native, forKey: "customTitlebarHeight")
                themeFrame.layoutSubtreeIfNeeded()
            }
            if window.responds(to: NSSelectorFromString("standardWindowButtonGroupOffset")),
               (window.value(forKey: "standardWindowButtonGroupOffset") as? NSValue)?.sizeValue != .zero {
                window.setValue(NSValue(size: .zero), forKey: "standardWindowButtonGroupOffset")
            }
            for (index, button) in buttons.enumerated() {
                let x = nativeButtonX?[index] ?? 7 + CGFloat(index) * 20
                let origin = NSPoint(x: x, y: (titlebarView.bounds.height - button.frame.height) / 2)
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
            return
        }
        guard let titlebarView = buttons[0].superview, let themeFrame = root.superview else { return }
        // The terminal raises the title bar to twice the centre (50 pt). Deck keeps it above the
        // bottom of its 44 pt top band (`DeckPalette.topChromeHeight`): a SwiftUI scroll view
        // whose top meets the title bar's edge extends up under it, and the conversation then
        // drew over its own title row.
        let titlebarHeight = max(28.0, min(center.y * 2.0, 40))
        var titlebarChanged = false
        if themeFrame.responds(to: NSSelectorFromString("customTitlebarHeight")),
           themeFrame.responds(to: NSSelectorFromString("setCustomTitlebarHeight:")) {
            let current = (themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber)?.doubleValue
            if current != Double(titlebarHeight) {
                themeFrame.setValue(titlebarHeight, forKey: "customTitlebarHeight")
                titlebarChanged = true
            }
        }
        if window.responds(to: NSSelectorFromString("standardWindowButtonGroupOffset")),
           window.responds(to: NSSelectorFromString("setStandardWindowButtonGroupOffset:")) {
            let target = NSSize(width: center.x - 16.0, height: (titlebarHeight * 0.5) - center.y)
            if (window.value(forKey: "standardWindowButtonGroupOffset") as? NSValue)?.sizeValue != target {
                window.setValue(NSValue(size: target), forKey: "standardWindowButtonGroupOffset")
                titlebarChanged = true
            }
        }
        if titlebarChanged {
            themeFrame.layoutSubtreeIfNeeded()
            titlebarView.layoutSubtreeIfNeeded()
        }
        var moved = false
        for (index, button) in buttons.enumerated() {
            let rootPoint = NSPoint(x: center.x + CGFloat(index) * 23.0,
                                    y: root.isFlipped ? center.y : (root.bounds.height - center.y))
            let target = titlebarView.convert(rootPoint, from: root)
            let origin = NSPoint(x: target.x - button.frame.width * 0.5, y: target.y - button.frame.height * 0.5)
            if abs(button.frame.origin.x - origin.x) > 0.001 || abs(button.frame.origin.y - origin.y) > 0.001 {
                button.setFrameOrigin(origin)
                moved = true
            }
        }
        if titlebarChanged || moved {
            let updateMouseTracking = NSSelectorFromString("_updateMouseTracking")
            if themeFrame.responds(to: updateMouseTracking) { _ = themeFrame.perform(updateMouseTracking) }
            titlebarView.updateTrackingAreas()
            buttons.forEach { $0.updateTrackingAreas() }
            themeFrame.updateTrackingAreas()
        }
    }
}

/// The terminal's chrome button: a bare glyph in a 30 pt hit area. `.circle` washes a 28 pt
/// circle under the pointer, `.plain` only darkens the glyph.
struct DeckChromeButton: View {
    enum Hover { case circle, plain }

    let symbol: DeckSidebarSymbols.Symbol
    let help: String
    var hover: Hover = .circle
    var selected = false
    let palette: DeckPalette
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            DeckSymbolImage(name: symbol.name, size: symbol.size, weight: symbol.weight)
                // On, as the terminal's: the ink colour on a 12 % wash, not the accent.
                .foregroundStyle(selected || hovering ? palette.chromeInk : palette.chromeIcon)
                .frame(width: 30, height: 30)
                .background {
                    if hover == .circle {
                        Circle().fill(palette.chromeInk.opacity(selected ? 0.12 : hovering ? 0.075 : 0))
                            .frame(width: 28, height: 28)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .deckHelp(help)
        .accessibilityLabel(help)
    }
}

extension DeckPalette {
    /// The terminal's `chromeIcon` and `chromeInk`: toolbar glyphs at rest and under the pointer.
    var chromeInk: Color { fg }
    var chromeIcon: Color { fg.opacity(0.7) }
}

/// SF Symbols plus the terminal's drawn `custom.globe.badge.plus` (Add Remote Host).
struct DeckSymbolImage: View {
    static let globeBadgePlus = "custom.globe.badge.plus"
    let name: String
    var size: CGFloat = 13
    var weight: Font.Weight = .regular

    var body: some View {
        if name == Self.globeBadgePlus {
            Image(nsImage: Self.globeBadgePlusImage(pointSize: size, bold: weight == .medium || weight == .semibold))
                .renderingMode(.template)
                .interpolation(.high)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size * 1.18, height: size * 1.18)
        } else {
            Image(systemName: name).font(.system(size: size, weight: weight))
        }
    }

    /// The terminal's `FugueCustomSymbols.makeGlobeBadgePlusImage`.
    static func globeBadgePlusImage(pointSize: CGFloat, bold: Bool) -> NSImage {
        let side = max(12, ceil(pointSize * 1.22))
        let strokeScale: CGFloat = bold ? 1.04 : 1.0
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width, rect.height)
            let ox = (rect.width - s) * 0.5, oy = (rect.height - s) * 0.5
            let p: (CGFloat, CGFloat) -> CGPoint = { x, y in CGPoint(x: ox + x * s, y: oy + y * s) }
            let c = p(0.535, 0.545)
            let r = s * 0.365
            ctx.saveGState()
            let globe = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(max(1.0, s * 0.056 * strokeScale))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokeEllipse(in: globe)
            ctx.addEllipse(in: globe)
            ctx.clip()
            ctx.move(to: CGPoint(x: c.x - r, y: c.y)); ctx.addLine(to: CGPoint(x: c.x + r, y: c.y))
            ctx.move(to: CGPoint(x: c.x, y: c.y - r)); ctx.addLine(to: CGPoint(x: c.x, y: c.y + r))
            ctx.strokePath()
            ctx.strokeEllipse(in: CGRect(x: c.x - r * 0.5, y: c.y - r, width: r, height: r * 2))
            let latOffset = r * 0.48, latCurve = r * 0.16, latHalfW = r * 0.94
            ctx.move(to: CGPoint(x: c.x - latHalfW, y: c.y + latOffset + latCurve * 0.75))
            ctx.addQuadCurve(to: CGPoint(x: c.x + latHalfW, y: c.y + latOffset + latCurve * 0.75),
                             control: CGPoint(x: c.x, y: c.y + latOffset - latCurve * 1.15))
            ctx.move(to: CGPoint(x: c.x - latHalfW, y: c.y - latOffset - latCurve * 0.75))
            ctx.addQuadCurve(to: CGPoint(x: c.x + latHalfW, y: c.y - latOffset - latCurve * 0.75),
                             control: CGPoint(x: c.x, y: c.y - latOffset + latCurve * 1.15))
            ctx.strokePath()
            ctx.restoreGState()
            let b = p(0.285, 0.275)
            let knockout = s * 0.258, badge = s * 0.204
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(x: b.x - knockout, y: b.y - knockout, width: knockout * 2, height: knockout * 2))
            ctx.restoreGState()
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: CGRect(x: b.x - badge, y: b.y - badge, width: badge * 2, height: badge * 2))
            let arm = badge * 0.5
            ctx.setBlendMode(.clear)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(max(1.0, badge * 0.24 * strokeScale))
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: b.x - arm, y: b.y)); ctx.addLine(to: CGPoint(x: b.x + arm, y: b.y))
            ctx.move(to: CGPoint(x: b.x, y: b.y - arm)); ctx.addLine(to: CGPoint(x: b.x, y: b.y + arm))
            ctx.strokePath()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }
}
