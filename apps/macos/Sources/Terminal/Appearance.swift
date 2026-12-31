import AppKit
import SwiftUI
import CTerminal

enum WorkspaceColorScheme: String, CaseIterable {
    case auto, light, dark

    func resolvedDark(systemDark: Bool) -> Bool {
        switch self {
        case .auto: return systemDark
        case .light: return false
        case .dark: return true
        }
    }
}

enum WorkspaceAnimationStyle: String, CaseIterable {
    case snappy, natural, off

    var label: String { rawValue.capitalized }
    func allowsMotion(reduceMotion: Bool) -> Bool { self != .off && !reduceMotion }

    // Reference app 1696 has a critically damped Snappy spring and separate
    // Natural layout/chrome springs. See the independent binary fixture.
    func spring(chrome: Bool = false, reduceMotion: Bool = false) -> Spring? {
        guard allowsMotion(reduceMotion: reduceMotion) else { return nil }
        switch self {
        case .snappy: return Spring(mass: 1, stiffness: 800, damping: 56.568542494923804)
        case .natural: return Spring(mass: 1, stiffness: 340, damping: chrome ? 31.346451154795815 : 28.95)
        case .off: return nil
        }
    }
    func animation(chrome: Bool = false, reduceMotion: Bool) -> Animation? {
        spring(chrome: chrome, reduceMotion: reduceMotion).map { .interpolatingSpring($0) }
    }
    func layerAnimation(keyPath:String,from:Double,to:Double,reduceMotion:Bool)->CASpringAnimation? {
        guard let spring=spring(reduceMotion:reduceMotion)else{return nil}
        let animation=CASpringAnimation(keyPath:keyPath)
        animation.mass=spring.mass;animation.stiffness=spring.stiffness;animation.damping=spring.damping
        animation.fromValue=from;animation.toValue=to
        animation.duration=spring.settlingDuration(target:1,epsilon:0.001)
        return animation
    }
}

enum WorkspacePaneStyle: String, CaseIterable {
    case comfortable, compact
    var label: String { rawValue.capitalized }
    var geometry: PaneStyleGeometry { PaneStyleGeometry(style: self) }
}

enum WorkspaceTabStyle: String, CaseIterable {
    case above, left, right
    var label: String { self == .above ? "Above" : self == .left ? "Left Side" : "Right Side" }
    var isSidebar: Bool { self != .above }
}

enum InactivePaneFade: String, CaseIterable {
    case none, surface, content, surfaceAndContent

    var label: String {
        switch self {
        case .none: return "Off"
        case .surface: return "Surface"
        case .content: return "Content"
        case .surfaceAndContent: return "Surface & Content"
        }
    }
    var fadesSurface: Bool { self == .surface || self == .surfaceAndContent }
    var fadesContent: Bool { self == .content || self == .surfaceAndContent }
}

struct TerminalTheme {
    var colors: WorkspaceThemeRoles
    let paneStyle: WorkspacePaneStyle
    let floating: Bool
    /// Resolved catalog identifier used lazily by `accentSolid` so constructing a
    /// `TerminalTheme` on cold start in sRGB mode does not parse `display-p3.json`.
    private let catalogID: String
    init(dark: Bool, theme: WorkspaceTheme? = nil, themeID: String? = nil, interface: WorkspaceInterfaceAppearance = .standard, paneStyle: WorkspacePaneStyle = .comfortable, floating: Bool = false) {
        colors = theme?.resolvedRoles ?? WorkspaceThemes.roles(id: themeID, dark: dark); self.paneStyle = paneStyle; self.floating = floating
        catalogID = theme?.id ?? themeID ?? ThemeDefaults.defaultID(dark: dark)
        if interface.isGlass || !interface.tintWithTheme {
            let neutral = interface.neutralPaneRGB(dark: dark)
            colors.windowSurface = dark ? 0x242426 : 0xececee
            colors.chrome = colors.windowSurface
            colors.selectedTabSurface = dark ? 0x3a3a3c : 0xfafafa
            colors.horizontalTabTrack = dark ? 0x303032 : 0xe5e5e7
            colors.horizontalTabDivider = dark ? 0x48484a : 0xd4d4d6
            colors.horizontalTabStrokeOuter = colors.horizontalTabDivider; colors.horizontalTabStrokeInner = colors.horizontalTabDivider
            if interface.isGlass {
                colors.background = neutral; colors.inactiveSurface = neutral
                colors.compactInactiveSurface = neutral; colors.compactInactiveHeaderSurface = neutral
                colors.floatingInactiveSurface = neutral; colors.border = dark ? 0x424244 : 0xdedee1
            }
            if !interface.tintWithTheme {
                colors.foreground = dark ? 0xf2f2f2 : 0x282828
                colors.secondary = dark ? 0xa3a3a5 : 0x777779
                colors.tertiary = dark ? 0x777779 : 0x969698
            }
        }

    }
    var background: Color { Color(hex: colors.background) }
    var chrome: Color { Color(hex: colors.chrome) }
    /// Draw the window surface like its chrome ink: the colour's Display P3
    /// components read as sRGB (#F1EEF5 shows as (240,238,244), measured in Build 1853).
    var windowSurface: Color { Color(nsColor: TerminalTheme.chromeInk(colors.windowSurface)) }
    var foreground: Color { Color(hex: colors.foreground) }
    var inactiveSurface: Color { Color(hex: floating ? colors.floatingInactiveSurface : paneStyle == .compact ? colors.compactInactiveSurface : colors.inactiveSurface) }
    var inactiveHeaderSurfaceRGB: UInt32 { floating ? colors.floatingInactiveSurface : paneStyle == .compact ? colors.compactInactiveHeaderSurface : colors.inactiveSurface }
    var contentTintRGB: UInt32 { floating || paneStyle == .compact ? colors.windowSurface : colors.inactiveSurface }
    var contentTint: Color { Color(hex: contentTintRGB) }
    var border: Color { Color(hex: colors.border) }
    var surface: Color { Color(hex: colors.surface) }
    var raisedSurface: Color { Color(hex: colors.raisedSurface) }
    var selectedTabSurface: Color { Color(hex: colors.selectedTabSurface) }
    var horizontalTabTrack: Color { Color(hex: colors.horizontalTabTrack) }
    var horizontalTabDivider: Color { Color(hex: colors.horizontalTabDivider) }
    var horizontalTabStrokeOuter: Color { Color(hex: colors.horizontalTabStrokeOuter) }
    var horizontalTabStrokeInner: Color { Color(hex: colors.horizontalTabStrokeInner) }
    var secondary: Color { Color(hex: colors.secondary) }
    /// The ink Build 1758 gives chrome glyphs: the theme foreground's Display P3
    /// components taken as sRGB (measured: (61,56,76) where text is (63,55,77)).
    var chromeInkColor: NSColor { TerminalTheme.chromeInk(colors.foreground) }
    var chromeInk: Color { Color(nsColor: chromeInkColor) }
    /// Idle chrome icons (toolbar, footer, Close) are that ink at 70 %.
    var chromeIcon: Color { chromeInk.opacity(0.7) }
    static func chromeInk(_ rgb: UInt32) -> NSColor {
        let srgb = NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
        guard let p3 = srgb.usingColorSpace(.displayP3) else { return srgb }
        return NSColor(srgbRed: p3.redComponent, green: p3.greenComponent, blue: p3.blueComponent, alpha: 1)
    }
    var tertiary: Color { Color(hex: colors.tertiary) }
    /// The catalog's Display P3 accent, when the theme's accent is its cursor
    /// color. Build 1758 fills selections with it unclipped ((117,91,188) where the
    /// sRGB hex shows (117,92,185)). Loaded lazily so sRGB cold start avoids parsing `display-p3.json`.
    var accentSolid: Color {
        if colors.accentSolid == colors.cursor,
           let p3 = TerminalDisplayP3Catalog.entries[catalogID]?.roles["cursor"] {
            return Color(.displayP3, red: p3[0], green: p3[1], blue: p3[2])
        }
        return Color(hex: colors.accentSolid)
    }
    var accentOnSolid: Color { Color(hex: colors.accentOnSolid) }

    static func headerDark(background: UInt32) -> Bool {
        func channel(_ shift: UInt32) -> Double {
            let v = Double((background >> shift) & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        return luminance < 0.179
    }
}

struct PanePresentation {
    let faded: Bool
    let contentOpacity: Double
    let showsActions: Bool
    private let floating: Bool
    var contentTintOpacity: Double {
        // Floating decorations rasterize the tint in an 8-bit offscreen buffer.
        // Quantize content alpha once, then complement it: rounding 0.3 on its
        // own produces 77/255 instead of the matching 76/255 for 0.7 content.
        floating ? 1 - (contentOpacity * 255).rounded() / 255 : 1 - contentOpacity
    }

    init(focused: Bool, windowActive: Bool, fade: InactivePaneFade, fadeInactiveWindows: Bool,
         dark: Bool = false, paneStyle: WorkspacePaneStyle = .comfortable, floating: Bool = false, interface: WorkspaceInterfaceAppearance = .standard) {
        self.floating = floating
        let inactive = !focused || (!windowActive && fadeInactiveWindows)
        faded = inactive && fade.fadesSurface
        let contentFaded = inactive && fade.fadesContent
        if (interface.isGlass || (!windowActive && fadeInactiveWindows)) && contentFaded {
            contentOpacity=WorkspaceMaterialRecipes.contentOpacity(appearance:interface,dark:dark,active:windowActive || !fadeInactiveWindows,focused:focused,paneStyle:floating && interface.isGlass ? .compact:paneStyle)
        }else{contentOpacity = contentFaded ? (floating || dark || paneStyle == .compact ? 0.7 : 0.6) : 1}
        // Reserve the same space whether visible or not; focus changes cannot move hit targets.
        showsActions = focused
    }
}

struct WorkspaceAppearanceProbe: NSViewRepresentable {
    let model: WorkspaceModel
    func makeNSView(context: Context) -> WorkspaceAppearanceView { WorkspaceAppearanceView(model: model) }
    func updateNSView(_ view: WorkspaceAppearanceView, context: Context) {
        guard view.model !== model else { return }
        view.model = model
        DispatchQueue.main.async { [weak view, weak model] in
            guard let view, let model, view.model === model else { return }
            view.refresh()
        }
    }
}

final class WorkspaceAppearanceView: NSView {
    weak var model: WorkspaceModel?
    private var observers: [NSObjectProtocol] = []

    init(model: WorkspaceModel) {
        self.model = model
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit { removeObservers() }

    private func removeObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: NSApplication.shared, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
        refresh()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
    func refresh() {
        // Read the application, not the view's forced scheme, to avoid a manual/Auto feedback loop.
        model?.refreshSystemAppearance()
        model?.updateWindowActivity(active: window?.isKeyWindow == true && NSApplication.shared.isActive)
    }
}
