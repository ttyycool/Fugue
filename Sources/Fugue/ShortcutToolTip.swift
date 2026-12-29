import AppKit
import Combine
import SwiftUI

/// Build 1758 replaces system tooltips on window chrome with its own
/// ShortcutToolTip: a small themed card that names the command and shows its
/// shortcut in a keycap. It appears about 0.75 s after the pointer settles on
/// a control, immediately when the pointer moves on from a tip that was just
/// showing, fades out quickly on exit, and sits centered 5 pt below the
/// control — above it for the sidebar footer, or when below is off screen.
struct ShortcutTip: Equatable {
    var title: String
    var shortcut: String = ""
    /// Show tips below a control; the sidebar footer asks for above.
    var above = false

    init(_ title: String, shortcut: String = "", above: Bool = false) {
        self.title = title
        self.shortcut = shortcut
        self.above = above
    }

    /// The live binding for `actionID`, or `fallback` before shortcuts load.
    init(_ title: String, actionID: String, fallback: String, controller: ShortcutController?, above: Bool = false) {
        let live = controller?.sequence(for: actionID).map(\.label).joined(separator: " ") ?? fallback
        self.init(title, shortcut: live, above: above)
    }
}

struct ShortcutTipPalette: Equatable {
    var background: UInt32
    var text: UInt32

    init(background: UInt32, text: UInt32) {
        self.background = background
        self.text = text
    }

    init(theme: TerminalTheme) {
        self.init(background: theme.colors.raisedSurface, text: theme.colors.secondary)
    }

    static func system(dark: Bool) -> ShortcutTipPalette {
        dark ? ShortcutTipPalette(background: 0x2c2c2e, text: 0xa3a3a5) : ShortcutTipPalette(background: 0xfbfbfb, text: 0x6e6e70)
    }
}

private struct ShortcutTipPaletteKey: EnvironmentKey {
    static let defaultValue: ShortcutTipPalette? = nil
}

private struct ChromeHoverForegroundKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    /// Theme colors for native chrome tips under a workspace window.
    var shortcutTipPalette: ShortcutTipPalette? {
        get { self[ShortcutTipPaletteKey.self] }
        set { self[ShortcutTipPaletteKey.self] = newValue }
    }
    /// The theme foreground a chrome icon brightens to while hovered.
    var chromeHoverForeground: Color? {
        get { self[ChromeHoverForegroundKey.self] }
        set { self[ChromeHoverForegroundKey.self] = newValue }
    }
}

struct ShortcutTipView: View {
    let tip: ShortcutTip
    let palette: ShortcutTipPalette
    /// Build 1758 sizes every tip to an even width (all measured tips are even),
    /// which keeps a centred tip on whole points; nil draws the natural width.
    var width: CGFloat? = nil

    /// The natural content width rounded up to an even number of points.
    static func width(for tip: ShortcutTip, palette: ShortcutTipPalette) -> CGFloat {
        let natural = NSHostingView(rootView: ShortcutTipView(tip: tip, palette: palette)).fittingSize.width
        return 2 * ceil(natural / 2)
    }

    var body: some View {
        let text = Color(hex: palette.text)
        HStack(spacing: 7) {
            Text(L(tip.title))
                .font(.system(size: 11))
                .lineLimit(1)
                .fixedSize()
            if !tip.shortcut.isEmpty {
                Text(tip.shortcut)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .frame(height: 17)
                    .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(text.opacity(0.22), lineWidth: 1))
            }
        }
        .foregroundStyle(text)
        .padding(.leading, 10)
        .padding(.trailing, tip.shortcut.isEmpty ? 10 : 6.5)
        .fixedSize()
        .frame(width: width, height: ShortcutToolTipController.height)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hex: palette.background)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
        .fixedSize()
        .accessibilityHidden(true)
    }
}

enum ShortcutTipPlacement {
    static let gap: CGFloat = 5
    static let screenMargin: CGFloat = 4

    /// All rectangles are in screen coordinates (origin bottom-left).
    static func frame(size: NSSize, anchor: NSRect, above: Bool = false, screen: NSRect?) -> NSRect {
        var x = (anchor.midX - size.width / 2).rounded()
        let below = anchor.minY - gap - size.height, over = anchor.maxY + gap
        var y = above ? over : below
        if let screen {
            x = min(max(screen.minX + screenMargin, x), screen.maxX - screenMargin - size.width)
            if !above, below < screen.minY { y = over }
            if above, over + size.height > screen.maxY { y = below }
        }
        return NSRect(x: x, y: y.rounded(), width: size.width, height: size.height)
    }
}

final class ShortcutToolTipController {
    static let shared = ShortcutToolTipController()
    static let height: CGFloat = 28
    static var initialDelay: TimeInterval = 0.72
    static var warmDelay: TimeInterval = 0.05
    static var warmWindow: TimeInterval = 0.5
    static var fadeDuration: TimeInterval = 0.1

    private(set) var panel: NSPanel?
    private(set) weak var owner: NSView?
    private(set) var tip: ShortcutTip?
    private(set) var isVisible = false
    private var palette = ShortcutTipPalette.system(dark: false)
    private var anchor: () -> NSRect = { .zero }
    private var timer: Timer?
    private var verifyPointerOnPresent = false
    private var lastHidden: Date?
    private var monitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    /// The pointer settled on `view`. `anchor` returns the control's hover
    /// shape in the view's coordinates.
    func hover(_ view: NSView, tip: ShortcutTip, palette: ShortcutTipPalette,
               appearedUnderPointer: Bool = false, verifyPointerOnPresent: Bool = false,
               anchor: @escaping () -> NSRect) {
        guard !tip.title.isEmpty else { return }
        if let window = view.window, !canHover(in: window) { return }
        timer?.invalidate(); timer = nil
        self.verifyPointerOnPresent = appearedUnderPointer || verifyPointerOnPresent
        let wasVisible = isVisible
        owner = view
        self.tip = tip
        self.palette = palette
        self.anchor = anchor
        installMonitor(for: view.window)
        if wasVisible {
            present()
            return
        }
        let warm = lastHidden.map { Date().timeIntervalSince($0) < Self.warmWindow } ?? false
        timer = Timer.scheduledTimer(withTimeInterval: warm ? Self.warmDelay : Self.initialDelay, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.present()
        }
    }

    /// Refresh the text of a tip owned by `view` without restarting its delay.
    func update(_ view: NSView, tip: ShortcutTip, palette: ShortcutTipPalette) {
        guard owner === view, self.tip != tip || self.palette != palette else { return }
        self.tip = tip
        self.palette = palette
        if isVisible { present() }
    }

    func exit(_ view: NSView) {
        guard owner === view else { return }
        hide(animated: true)
    }

    func dismiss() { hide(animated: false) }

    private func canHover(in window: NSWindow) -> Bool {
        if window.attachedSheet != nil || NSApp.modalWindow != nil {
            return false
        }
        if let workspace = window as? WorkspaceWindow,
           workspace.model.isClosed || workspace.model.showPalette || workspace.model.showActivity || workspace.model.showSessionPopup ||
           workspace.model.pathBrowser != nil || workspace.model.error != nil ||
           (workspace.model.showSettings && workspace.model.settingsBlocksInput) {
            return false
        }
        if NSApp.activationPolicy() == .regular, !(NSApp.isActive && window.isKeyWindow) {
            return false
        }
        return true
    }

    private func canPresent(in window: NSWindow) -> Bool {
        window.isVisible && canHover(in: window)
    }

    private func present() {
        guard let view = owner, let window = view.window, canPresent(in: window), let tip,
              !view.isHiddenOrHasHiddenAncestor, view.hasVisibleEffectiveAlpha else { hide(animated: false); return }
        if let tracker = view as? ShortcutTipTrackingView, !tracker.trackingEnabled {
            hide(animated: false); return
        }
        if let header = (view as? PaneHeaderButton)?.superview as? PaneHeaderView, !header.presentationEligible {
            hide(animated: false); return
        }
        // Real tracking-area entries and controls that appeared under the pointer can miss their
        // mouseExited when layout shifts, menus open, or windows move. Re-verify the live pointer
        // before showing the delayed panel so a stationary cursor never spawns a ghost tip.
        if verifyPointerOnPresent {
            let windowPoint = window.mouseLocationOutsideOfEventStream
            guard view.bounds.contains(view.convert(windowPoint, from: nil)) else {
                hide(animated: false); return
            }
            if let header = (view as? PaneHeaderButton)?.superview as? PaneHeaderView,
               !header.receivesPointerHover(at: windowPoint) {
                hide(animated: false); return
            }
        }
        let width = ShortcutTipView.width(for: tip, palette: palette)
        let host = NSHostingView(rootView: ShortcutTipView(tip: tip, palette: palette, width: width))
        let size = NSSize(width: width, height: Self.height)
        let anchorRect = window.convertToScreen(view.convert(anchor(), to: nil))
        let frame = ShortcutTipPlacement.frame(size: size, anchor: anchorRect, above: tip.above, screen: window.screen?.visibleFrame)
        let panel = self.panel ?? makePanel()
        panel.contentView = host
        panel.setFrame(frame, display: true)
        panel.appearance = window.effectiveAppearance
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        // Order relative to the owning window instead of `orderFront(nil)`: calling
        // `orderFront(nil)` on a child window lifts its parent WorkspaceWindow above
        // sibling windows such as WorkspaceSettingsWindow.
        if !isVisible {
            panel.alphaValue = 0
            panel.order(.above, relativeTo: window.windowNumber)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.fadeDuration
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.order(.above, relativeTo: window.windowNumber)
        }
        isVisible = true
    }

    private final class ShortcutTipPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private func makePanel() -> NSPanel {
        let panel = ShortcutTipPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.setAccessibilityElement(false)
        self.panel = panel
        return panel
    }

    private func hide(animated: Bool) {
        timer?.invalidate(); timer = nil
        removeMonitor()
        owner = nil
        tip = nil
        guard isVisible, let panel else { isVisible = false; return }
        isVisible = false
        lastHidden = Date()
        let retire = { [weak self, weak panel] in
            guard let self, let panel, !self.isVisible else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Self.fadeDuration
                panel.animator().alphaValue = 0
            }, completionHandler: retire)
        } else {
            panel.alphaValue = 0
            retire()
        }
    }

    private func installMonitor(for window: NSWindow?) {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
                self?.dismiss()
                return event
            }
        }
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers.removeAll()
        let center = NotificationCenter.default
        windowObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.dismiss()
        })
        windowObservers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.dismiss()
        })
        if let window {
            windowObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                self?.dismiss()
            })
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers.removeAll()
    }
}

extension NSView {
    /// Rejects views hidden via `isHidden`, `alphaValue == 0`, or an ancestor SwiftUI `.opacity(0)` layer.
    var hasVisibleEffectiveAlpha: Bool {
        var current: NSView? = self
        while let view = current {
            if view.isHidden || view.alphaValue <= 0.01 { return false }
            current = view.superview
        }
        var currentLayer = layer
        let stopLayer = window?.contentView?.layer?.superlayer
        while let layer = currentLayer, layer !== stopLayer {
            if layer.isHidden || layer.opacity <= 0.01 { return false }
            currentLayer = layer.superlayer
        }
        return true
    }
}

/// Broadcasts AppKit interruptions (menus, app deactivation, key-window loss) so SwiftUI
/// `.onHover` states never stay stuck when AppKit drops a `mouseExited` event.
final class HoverInterruptionCenter {
    static let shared = HoverInterruptionCenter()
    let reset = PassthroughSubject<Void, Never>()
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSMenu.didBeginTrackingNotification,
            NSMenu.didEndTrackingNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didResignKeyNotification
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.reset.send()
            })
        }
    }
}

private struct ResetHoverOnInterruptionModifier: ViewModifier {
    @Binding var hovering: Bool
    var onReset: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .onDisappear {
                if hovering {
                    hovering = false
                    onReset?()
                }
            }
            .onReceive(HoverInterruptionCenter.shared.reset) {
                if hovering {
                    hovering = false
                    onReset?()
                }
            }
    }
}

extension View {
    func resetHoverOnInterruption(_ hovering: Binding<Bool>, onReset: (() -> Void)? = nil) -> some View {
        modifier(ResetHoverOnInterruptionModifier(hovering: hovering, onReset: onReset))
    }
}

/// A pointer-transparent tracker that drives the shared tip for the view it
/// overlays. The tip anchors to a `shape`-sized rectangle centred on the view.
final class ShortcutTipTrackingView: NSView {
    var tip: ShortcutTip? { didSet { refresh() } }
    var palette = ShortcutTipPalette.system(dark: false) { didSet { refresh() } }
    var shape: NSSize?
    var trackingEnabled = true {
        didSet {
            guard trackingEnabled != oldValue else { return }
            if !trackingEnabled { ShortcutToolTipController.shared.exit(self) }
            updateTrackingAreas()
        }
    }
    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        guard trackingEnabled else { return }
        let next = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        tracking = next
        addTrackingArea(next)
    }

    override func mouseEntered(with event: NSEvent) {
        guard trackingEnabled, let tip, NSEvent.pressedMouseButtons == 0,
              !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha else { return }
        if event.windowNumber != 0, !bounds.contains(convert(event.locationInWindow, from: nil)) { return }
        ShortcutToolTipController.shared.hover(
            self, tip: tip, palette: palette,
            verifyPointerOnPresent: event.trackingNumber != 0
        ) { [weak self] in self?.anchorRect ?? .zero }
    }

    override func mouseExited(with event: NSEvent) { ShortcutToolTipController.shared.exit(self) }

    override func viewDidHide() {
        super.viewDidHide()
        ShortcutToolTipController.shared.exit(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { ShortcutToolTipController.shared.exit(self) }
        super.viewWillMove(toWindow: newWindow)
    }

    /// A control that appears under a resting pointer (the filter capsule
    /// replacing its icon) starts its tip, without a move.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.trackingEnabled, let window = self.window, NSApp.isActive, window.isKeyWindow, let tip = self.tip,
                  !self.isHiddenOrHasHiddenAncestor, self.hasVisibleEffectiveAlpha,
                  ShortcutToolTipController.shared.owner == nil, NSEvent.pressedMouseButtons == 0,
                  self.bounds.contains(self.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
            ShortcutToolTipController.shared.hover(self, tip: tip, palette: self.palette, appearedUnderPointer: true) { [weak self] in self?.anchorRect ?? .zero }
        }
    }

    var anchorRect: NSRect {
        guard let shape else { return bounds }
        return NSRect(x: bounds.midX - shape.width / 2, y: bounds.midY - shape.height / 2, width: shape.width, height: shape.height)
    }

    private func refresh() {
        guard let tip else { ShortcutToolTipController.shared.exit(self); return }
        ShortcutToolTipController.shared.update(self, tip: tip, palette: palette)
    }
}

struct ShortcutTipTracker: NSViewRepresentable {
    let tip: ShortcutTip?
    let palette: ShortcutTipPalette
    var shape: NSSize? = nil
    var enabled: Bool = true

    func makeNSView(context: Context) -> ShortcutTipTrackingView {
        let view = ShortcutTipTrackingView()
        view.shape = shape
        view.palette = palette
        view.tip = tip
        view.trackingEnabled = enabled
        return view
    }

    func updateNSView(_ view: ShortcutTipTrackingView, context: Context) {
        view.shape = shape
        if view.palette != palette { view.palette = palette }
        if view.tip != tip { view.tip = tip }
        if view.trackingEnabled != enabled { view.trackingEnabled = enabled }
    }
}

extension View {
    /// Attach a native shortcut tip. Uses the workspace theme palette when
    /// one is in the environment.
    func shortcutTip(_ tip: ShortcutTip?, shape: NSSize? = nil, enabled: Bool = true) -> some View {
        modifier(ShortcutTipModifier(tip: tip, shape: shape, enabled: enabled))
    }
}

private struct ShortcutTipModifier: ViewModifier {
    let tip: ShortcutTip?
    let shape: NSSize?
    let enabled: Bool
    @Environment(\.shortcutTipPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.overlay(ShortcutTipTracker(tip: tip, palette: palette ?? .system(dark: colorScheme == .dark), shape: shape, enabled: enabled).allowsHitTesting(false).accessibilityHidden(true))
    }
}
