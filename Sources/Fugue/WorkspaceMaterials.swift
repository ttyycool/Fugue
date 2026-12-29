import AppKit
import SwiftUI

struct WorkspaceInterfaceAppearance: Codable, Equatable {
    enum Style: String, Codable, CaseIterable {
        case classic, glass
        var label: String { rawValue.capitalized }
    }
    var format = "fugue-interface-appearance-v1"
    var style: Style = .classic
    var tintWithTheme = true
    var paneGlass = false
    static let standard = Self()
    static let didChange = Notification.Name("FugueInterfaceAppearanceDidChange")
    var isGlass: Bool { style == .glass }
    // Names observed from the installed 1696 Interface controls, not used as a
    // persistence dependency on the original preferences domain.
    var referenceMode: String {
        isGlass ? (tintWithTheme ? "blendTheme" : "modern") : (tintWithTheme ? "useTheme" : "system")
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "interfaceAppearance"),
            let value = try? JSONDecoder().decode(Self.self, from: data), value.format == standard.format
        else { return standard }
        return value
    }
    var jsonObject: [String: Any] {
        ["format": format, "style": style.rawValue, "tintWithTheme": tintWithTheme, "paneGlass": paneGlass]
    }
    // A contrast reference, not a replacement for dynamic native material paint.
    func neutralPaneRGB(dark: Bool) -> UInt32 {
        if dark { return paneGlass ? 0x1b1b1d : 0x303033 }
        return tintWithTheme ? 0xf8f8fa : 0xfbfbfb
    }
}

private struct WorkspaceWindowActiveKey: EnvironmentKey { static let defaultValue = true }
private struct WorkspaceInterfaceKey: EnvironmentKey { static let defaultValue = WorkspaceInterfaceAppearance.standard }
extension EnvironmentValues {
    var workspaceWindowActive: Bool {
        get { self[WorkspaceWindowActiveKey.self] }
        set { self[WorkspaceWindowActiveKey.self] = newValue }
    }
    var workspaceInterface: WorkspaceInterfaceAppearance {
        get { self[WorkspaceInterfaceKey.self] }
        set { self[WorkspaceInterfaceKey.self] = newValue }
    }
}

#if DEBUG
    /// In-process timings for the leased sample operation. This records only our
    /// own decoration work, never samples another process or user document.
    enum WorkspaceMaterialDiagnostics {
        static var recording = false
        private static var work: [String: (count: Int, total: Double, maximum: Double)] = [:]
        static func begin() {
            work = [:]
            recording = true
        }
        static func record(_ name: String, since start: Double) {
            guard recording else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let old = work[name] ?? (0, 0, 0)
            work[name] = (old.count + 1, old.total + elapsed, max(old.maximum, elapsed))
        }
        static func finish() -> [String: Any] {
            recording = false
            return work.mapValues {
                ["count": $0.count, "totalDuration": $0.total, "maxDuration": $0.maximum] as [String: Any]
            }
        }
    }
#endif

enum WorkspaceMaterialRole: String, Equatable {
    case window, pane, tab, compactSheet, floatingBackdrop, floatingSheet, floatingPane
}
struct WorkspaceMaterialSurface: NSViewRepresentable {
    let appearance: WorkspaceInterfaceAppearance
    let role: WorkspaceMaterialRole
    let dark: Bool
    let tint: UInt32
    var radius: CGFloat = 0
    var focused = true
    var paneStyle: WorkspacePaneStyle = .comfortable
    var corners: RectangleCornerRadii?
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindowActive) private var active
    func makeNSView(context: Context) -> WorkspaceMaterialView { WorkspaceMaterialView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WorkspaceMaterialView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func updateNSView(_ view: WorkspaceMaterialView, context: Context) {
        view.configure(
            appearance: appearance, role: role, dark: dark, tint: tint, radius: radius, theme: theme, active: active,
            focused: focused, paneStyle: paneStyle, corners: corners)
    }
}

struct FloatingMaterialPane {
    let id: UUID
    let rect: NSRect
    let corners: RectangleCornerRadii
    let focused: Bool
    var terminal: TerminalPane? = nil
}

/// Keep child blend planes in the same native backdrop context as the sheet.
struct WorkspaceFloatingMaterialSurface: NSViewRepresentable {
    let appearance: WorkspaceInterfaceAppearance
    let dark: Bool
    let tint: UInt32
    let panes: [FloatingMaterialPane]
    var animationStyle: WorkspaceAnimationStyle = .off
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindowActive) private var active
    func makeNSView(context: Context) -> WorkspaceFloatingMaterialView { WorkspaceFloatingMaterialView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WorkspaceFloatingMaterialView, context: Context) -> CGSize?
    {
        // Pure background geometry comes from the canvas. Asking AppKit to fit
        // native Glass descendants needlessly walks their constraint engines.
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func updateNSView(_ view: WorkspaceFloatingMaterialView, context: Context) {
        view.configure(
            appearance: appearance, dark: dark, tint: tint, theme: theme, active: active, panes: panes,
            animationStyle: animationStyle, reduceMotion: reduceMotion)
    }
}

final class WorkspaceFloatingMaterialView: NSView {
    private let groupShadow = CALayer()
    private let shadowMask = CAShapeLayer()
    private let backdrop = WorkspaceMaterialView(), sheet = WorkspaceMaterialView()
    private var children: [UUID: WorkspaceMaterialView] = [:]
    private var panes: [FloatingMaterialPane] = []
    private var retiring: [UUID: (pane: TerminalPane, cleanup: DispatchWorkItem)] = [:]
    private var geometryObserver: NSObjectProtocol?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityHidden() -> Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        groupShadow.shadowColor = NSColor.black.cgColor
        groupShadow.shadowOpacity = 0.14
        groupShadow.shadowRadius = 16
        groupShadow.shadowOffset = CGSize(width: 0, height: 5)
        shadowMask.fillRule = .evenOdd
        groupShadow.mask = shadowMask
        layer?.addSublayer(groupShadow)
        addSubview(backdrop)
        addSubview(sheet)
        geometryObserver = NotificationCenter.default.addObserver(
            forName: TerminalView.materialGeometryDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let view = note.object as? TerminalView,
                self.panes.contains(where: { $0.id == view.pane.id }) || self.retiring[view.pane.id] != nil
            else { return }
            self.reapDetachedMaterials()
            self.synchronizeChildGeometry()
        }
    }
    deinit {
        if let geometryObserver { NotificationCenter.default.removeObserver(geometryObserver) }
        for entry in retiring.values { entry.cleanup.cancel() }
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    func configure(
        appearance: WorkspaceInterfaceAppearance, dark: Bool, tint: UInt32, theme: WorkspaceTheme?, active: Bool,
        panes: [FloatingMaterialPane], animationStyle: WorkspaceAnimationStyle = .off, reduceMotion: Bool = false
    ) {
        let previous = self.panes
        self.panes = panes
        backdrop.configure(
            appearance: appearance, role: .floatingBackdrop, dark: dark, tint: tint, radius: 10, theme: theme,
            active: active)
        sheet.configure(
            appearance: appearance, role: .floatingSheet, dark: dark, tint: tint, radius: 10, theme: theme,
            active: active, focused: false)
        let ids = Set(panes.map(\.id))
        for id in Array(children.keys) where !ids.contains(id) && retiring[id] == nil {
            if let pane = previous.first(where: { $0.id == id })?.terminal, pane.isClosed,
                let view = pane.view, view.window != nil, view.window === window,
                let opacity = animationStyle.layerAnimation(
                    keyPath: "opacity", from: 1, to: 0, reduceMotion: reduceMotion),
                let scale = animationStyle.layerAnimation(
                    keyPath: "transform.scale", from: 1, to: 0.9, reduceMotion: reduceMotion),
                let child = children[id], let layer = child.layer
            {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let frame = layer.frame
                layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                layer.frame = frame
                layer.opacity = 0
                layer.transform = CATransform3DMakeScale(0.9, 0.9, 1)
                layer.add(opacity, forKey: "fugue.close-opacity")
                layer.add(scale, forKey: "fugue.close-scale")
                CATransaction.commit()
                let cleanup = DispatchWorkItem { [weak self] in self?.finishRetirement(id) }
                retiring[id] = (pane, cleanup)
                DispatchQueue.main.asyncAfter(deadline: .now() + opacity.duration + 1.0 / 60, execute: cleanup)
            } else {
                children.removeValue(forKey: id)?.removeFromSuperview()
            }
        }
        for pane in panes {
            let child = children[pane.id] ?? WorkspaceMaterialView()
            #if DEBUG
                child.debugPaneID = pane.id
            #endif
            if child.superview == nil {
                children[pane.id] = child
                addSubview(child)
            }
            child.configure(
                appearance: appearance, role: .floatingPane, dark: dark, tint: tint, radius: 0, theme: theme,
                active: active, focused: pane.focused, corners: pane.corners)
        }
        // the exiting host is above the live layout while its sibling grows.
        for id in retiring.keys {
            if let child = children[id] { addSubview(child, positioned: .above, relativeTo: nil) }
        }
        needsLayout = true
    }
    private func finishRetirement(_ id: UUID) {
        guard let entry = retiring.removeValue(forKey: id) else { return }
        entry.cleanup.cancel()
        children.removeValue(forKey: id)?.removeFromSuperview()
    }
    private func reapDetachedMaterials() {
        for id in Array(retiring.keys) {
            if let pane = retiring[id]?.pane, pane.view == nil || pane.view?.window !== window { finishRetirement(id) }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeChildGeometry()
    }
    private func synchronizeChildGeometry() {
        #if DEBUG
            let start = ProcessInfo.processInfo.systemUptime
            defer { WorkspaceMaterialDiagnostics.record("material.follow", since: start) }
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for pane in panes {
            var rect = pane.rect
            if let window, let view = pane.terminal?.view, view.window === window, view.bounds.width > 0,
                view.bounds.height > 0
            {
                // Extend the body in its own coordinates before converting.
                // New cards scale independently of the shared group on entry;
                // adding a canvas-space header would leave paint above them.
                let body = view.bounds
                let card = NSRect(
                    x: body.minX, y: body.minY - PaneGeometry.headerHeight,
                    width: body.width, height: body.height + PaneGeometry.headerHeight)
                rect = view.convert(card, to: self)
            }
            if let child = children[pane.id], child.frame != rect { child.frame = rect }
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        groupShadow.frame = bounds
        groupShadow.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
        // Shadow geometry is independent of native Glass contents. Its interior
        // is masked out instead of rasterizing the effect subtree for a shadow.
        let padding: CGFloat = 64
        shadowMask.frame = bounds.insetBy(dx: -padding, dy: -padding)
        let ring = CGMutablePath()
        ring.addRect(CGRect(origin: .zero, size: shadowMask.frame.size))
        ring.addRoundedRect(in: bounds.offsetBy(dx: padding, dy: padding), cornerWidth: 10, cornerHeight: 10)
        shadowMask.path = ring
        if backdrop.frame != bounds { backdrop.frame = bounds }
        if sheet.frame != bounds { sheet.frame = bounds }
        synchronizeChildGeometry()
    }
}

/// Decorations stay below foreground content; only panes/tabs use native Glass.
/// The window uses the source HUD/under-window visual material and paint stack.
final class WorkspaceMaterialView: NSView {
    #if DEBUG
        let debugIdentity = UUID()
        var debugPaneID: UUID?
    #endif
    private struct Configuration: Equatable {
        let appearance: WorkspaceInterfaceAppearance
        let role: WorkspaceMaterialRole
        let dark: Bool
        let tint: UInt32
        let radius: CGFloat
        let theme: WorkspaceTheme?
        let active, focused: Bool
        let paneStyle: WorkspacePaneStyle
        let corners: [CGFloat]?
    }
    private var configuration: Configuration?
    private var effect: NSVisualEffectView?
    private var liquid: NSView?
    private let shadowPlane = NSView()
    private var shadowShapes: [CALayer] = []
    private let backdropPlane = NSView(), tintPlane = NSView(), fillPlane = NSView(), strokePlane = NSView()
    private let backdropShape = CAShapeLayer(), tintShape = CAShapeLayer(), fillShape = CAShapeLayer()
    private var strokeShapes: [CAShapeLayer] = []
    private var recipe = WorkspaceMaterialRecipe()
    private(set) var materialKind = "none"
    var materialRole: String { configuration?.role.rawValue ?? "unconfigured" }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func isAccessibilityHidden() -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for plane in [shadowPlane, backdropPlane, tintPlane, fillPlane, strokePlane] {
            plane.wantsLayer = true
            addSubview(plane)
        }
        backdropPlane.layer?.addSublayer(backdropShape)
        tintPlane.layer?.addSublayer(tintShape)
        fillPlane.layer?.addSublayer(fillShape)
        setAccessibilityIdentifier("fugue-native-material")
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    private func paint(_ shape: CAShapeLayer, _ value: WorkspaceMaterialPaint?) {
        shape.fillColor = value?.color.cgColor
        shape.opacity = Float(value?.opacity ?? 0)
        shape.compositingFilter = nil
    }
    func configure(
        appearance: WorkspaceInterfaceAppearance, role: WorkspaceMaterialRole, dark: Bool, tint: UInt32,
        radius: CGFloat, theme: WorkspaceTheme? = nil, active: Bool = true, focused: Bool = true,
        paneStyle: WorkspacePaneStyle = .comfortable, corners: RectangleCornerRadii? = nil
    ) {
        #if DEBUG
            let start = ProcessInfo.processInfo.systemUptime
            defer { WorkspaceMaterialDiagnostics.record("material.configure", since: start) }
        #endif
        let next = Configuration(
            appearance: appearance, role: role, dark: dark, tint: tint, radius: radius, theme: theme, active: active,
            focused: focused, paneStyle: paneStyle,
            corners: corners.map { [$0.topLeading, $0.bottomLeading, $0.bottomTrailing, $0.topTrailing] })
        guard configuration != next else { return }
        configuration = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let visible = appearance.isGlass || !appearance.tintWithTheme || !active
        isHidden = !visible
        recipe =
            visible
            ? WorkspaceMaterialRecipes.recipe(
                appearance: appearance, role: role, dark: dark, active: active, focused: focused, paneStyle: paneStyle,
                theme: theme) : WorkspaceMaterialRecipe()
        if recipe.liquid {
            if #available(macOS 26.0, *), LiquidGlassSupport.isAvailable {
            } else {
                recipe.liquid = false
                recipe.nativeMaterial = role == .pane || role == .floatingSheet ? .contentBackground : .popover
            }
        }
        self.appearance = NSAppearance(
            named: recipe.vibrant ? (dark ? .vibrantDark : .vibrantLight) : (dark ? .darkAqua : .aqua))
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        if visible, let material = recipe.nativeMaterial {
            liquid?.removeFromSuperview()
            if effect == nil {
                let view = NSVisualEffectView()
                view.state = .followsWindowActiveState
                view.isEmphasized = false
                view.wantsLayer = true
                effect = view
            }
            effect?.material = material
            effect?.blendingMode = role == .pane ? .withinWindow : .behindWindow
            if let effect, effect.superview == nil { addSubview(effect, positioned: .below, relativeTo: backdropPlane) }
            materialKind = "visualEffect"
        } else if visible && recipe.liquid, #available(macOS 26.0, *), LiquidGlassSupport.isAvailable {
            effect?.removeFromSuperview()
            if liquid == nil {
                liquid = LiquidGlassSupport.makeView()
            }
            if let liquid, liquid.superview == nil { addSubview(liquid, positioned: .above, relativeTo: backdropPlane) }
            if let liquid { LiquidGlassSupport.setTintColor(recipe.tint, on: liquid) }
            materialKind = "liquidGlass"
        } else {
            effect?.removeFromSuperview()
            liquid?.removeFromSuperview()
            materialKind = visible ? "paint" : "none"
        }
        paint(backdropShape, recipe.backdrop)
        paint(fillShape, recipe.fill)
        backdropPlane.layer?.compositingFilter = recipe.backdrop?.compositingFilter
        fillPlane.layer?.compositingFilter = recipe.fill?.compositingFilter
        paint(
            tintShape,
            role == .window || role == .floatingBackdrop
                ? recipe.tint.map { WorkspaceMaterialPaint(color: $0, opacity: 1, blend: nil) } : nil)
        while strokeShapes.count > recipe.strokes.count { strokeShapes.removeLast().removeFromSuperlayer() }
        while strokeShapes.count < recipe.strokes.count {
            let shape = CAShapeLayer()
            shape.fillColor = nil
            strokeShapes.append(shape)
            strokePlane.layer?.addSublayer(shape)
        }
        for (shape, stroke) in zip(strokeShapes, recipe.strokes) {
            shape.strokeColor = stroke.paint.color.cgColor
            shape.opacity = Float(stroke.paint.opacity)
            shape.compositingFilter = stroke.paint.compositingFilter
            shape.lineWidth = stroke.width
        }
        while shadowShapes.count > recipe.shadows.count { shadowShapes.removeLast().removeFromSuperlayer() }
        while shadowShapes.count < recipe.shadows.count {
            let shape = CALayer()
            shadowShapes.append(shape)
            shadowPlane.layer?.addSublayer(shape)
        }
        for (shape, shadow) in zip(shadowShapes, recipe.shadows) {
            shape.shadowColor = shadow.color.cgColor
            shape.shadowOpacity = Float(shadow.opacity)
            shape.shadowRadius = shadow.blur
            shape.shadowOffset = shadow.offset
        }
        needsLayout = true
    }
    override func layout() {
        #if DEBUG
            let start = ProcessInfo.processInfo.systemUptime
            defer { WorkspaceMaterialDiagnostics.record("material.layout", since: start) }
        #endif
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let radius = min(configuration?.radius ?? 0, bounds.width / 2, bounds.height / 2)
        for plane in [shadowPlane, backdropPlane, tintPlane, fillPlane, strokePlane] {
            if plane.frame != bounds { plane.frame = bounds }
        }
        if let effect, effect.superview === self {
            if effect.frame != bounds { effect.frame = bounds }
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = radius > 0
        }
        if let liquid, liquid.superview === self {
            if liquid.frame != bounds { liquid.frame = bounds }
            if #available(macOS 26.0, *) {
                LiquidGlassSupport.setCornerRadius(radius, on: liquid)
            }
        }
        var path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if let c = configuration?.corners {
            let shape = UnevenRoundedRectangle(
                cornerRadii: RectangleCornerRadii(
                    topLeading: c[0], bottomLeading: c[1], bottomTrailing: c[2], topTrailing: c[3]), style: .continuous
            ).path(in: bounds).cgPath
            // SwiftUI shapes use top-down coordinates; this AppKit plane does not.
            var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.minY + bounds.maxY)
            path = isFlipped ? shape : (shape.copy(using: &flip) ?? shape)
        }
        for (shape, shadow) in zip(shadowShapes, recipe.shadows) {
            shape.frame = bounds
            shape.shadowPath = path
            let padding = max(2, shadow.blur * 4 + abs(shadow.offset.width) + abs(shadow.offset.height))
            let maskFrame = bounds.insetBy(dx: -padding, dy: -padding)
            let mask =
                (shape.mask as? CAShapeLayer)
                ?? {
                    let layer = CAShapeLayer()
                    layer.fillRule = .evenOdd
                    shape.mask = layer
                    return layer
                }()
            mask.frame = maskFrame
            let ring = CGMutablePath()
            ring.addRect(CGRect(origin: .zero, size: maskFrame.size))
            ring.addRoundedRect(
                in: bounds.offsetBy(dx: padding, dy: padding), cornerWidth: radius, cornerHeight: radius)
            mask.path = ring
        }
        for shape in [backdropShape, tintShape, fillShape] {
            shape.frame = bounds
            shape.path = path
        }
        for (shape, stroke) in zip(strokeShapes, recipe.strokes) {
            let inset: CGFloat =
                stroke.alignment == "inside" ? stroke.width / 2 : stroke.alignment == "outside" ? -stroke.width / 2 : 0
            shape.frame = bounds
            shape.path = CGPath(
                roundedRect: bounds.insetBy(dx: inset, dy: inset), cornerWidth: max(0, radius - inset),
                cornerHeight: max(0, radius - inset), transform: nil)
        }
    }
}

/// Bridges macOS 26 `NSGlassEffectView` so binaries compiled against older SDKs (e.g. Xcode 16.1 /
/// macOS 15.1 SDK on CI runners) still compile cleanly and resolve native Liquid Glass at runtime
/// on macOS 26+.
enum LiquidGlassSupport {
    private static var dynamicViewClass: NSView.Type? {
        NSClassFromString("NSGlassEffectView") as? NSView.Type
    }

    static var isAvailable: Bool {
        guard #available(macOS 26.0, *) else { return false }
        #if compiler(>=6.2)
        return true
        #else
        return dynamicViewClass != nil
        #endif
    }

    static func isGlassEffectView(_ view: NSView) -> Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return view is NSGlassEffectView
        }
        return false
        #else
        guard let glassClass = dynamicViewClass else { return false }
        return view.isKind(of: glassClass)
        #endif
    }

    @MainActor
    static func makeView() -> NSView? {
        guard #available(macOS 26.0, *) else { return nil }
        #if compiler(>=6.2)
        let view = NSGlassEffectView()
        view.contentView = NSView()
        view.style = .regular
        return view
        #else
        return makeDynamicView()
        #endif
    }

    @MainActor
    static func setTintColor(_ color: NSColor?, on view: NSView) {
        guard #available(macOS 26.0, *) else { return }
        #if compiler(>=6.2)
        (view as? NSGlassEffectView)?.tintColor = color
        #else
        setDynamicTintColor(color, on: view)
        #endif
    }

    @MainActor
    static func setCornerRadius(_ radius: CGFloat, on view: NSView) {
        guard #available(macOS 26.0, *) else { return }
        #if compiler(>=6.2)
        if let glass = view as? NSGlassEffectView, glass.cornerRadius != radius {
            glass.cornerRadius = radius
        }
        #else
        setDynamicCornerRadius(radius, on: view)
        #endif
    }

    @MainActor
    static func makeDynamicView() -> NSView? {
        guard let glassClass = dynamicViewClass else { return nil }
        let view = glassClass.init(frame: .zero)
        if view.responds(to: NSSelectorFromString("setContentView:")) {
            view.setValue(NSView(), forKey: "contentView")
        }
        if view.responds(to: NSSelectorFromString("setStyle:")) {
            // NSGlassEffectViewStyleRegular == 0
            view.setValue(NSNumber(value: 0), forKey: "style")
        }
        return view
    }

    @MainActor
    static func setDynamicTintColor(_ color: NSColor?, on view: NSView) {
        guard let glassClass = dynamicViewClass, view.isKind(of: glassClass) else { return }
        guard view.responds(to: NSSelectorFromString("setTintColor:")) else { return }
        view.setValue(color, forKey: "tintColor")
    }

    @MainActor
    static func setDynamicCornerRadius(_ radius: CGFloat, on view: NSView) {
        guard let glassClass = dynamicViewClass, view.isKind(of: glassClass) else { return }
        guard view.responds(to: NSSelectorFromString("cornerRadius")),
              view.responds(to: NSSelectorFromString("setCornerRadius:")) else { return }
        let current = (view.value(forKey: "cornerRadius") as? NSNumber).map { CGFloat($0.doubleValue) }
        if current != radius {
            view.setValue(NSNumber(value: Double(radius)), forKey: "cornerRadius")
        }
    }
}
