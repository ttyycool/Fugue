import AppKit
import SwiftUI

/// The tooltip Fugue's terminal mode shows on its chrome (`ShortcutToolTip.swift` in Fugue): a
/// small card naming the command, its shortcut in a keycap, centred 5 pt below the control. It
/// appears about 0.7 s after the pointer settles, at once when the pointer moves on from a tip
/// that was just showing, and fades out quickly. Deck is a separate target, so it has its own copy.
struct DeckTip: Equatable {
    var title: String
    var shortcut: String = ""
    /// Multi-line hover card lines (non-empty for multi-line cards such as account quota reset
    /// countdowns; empty for the classic single-line 28 pt command/shortcut pill).
    var lines: [String] = []
    /// Preferred vertical placement relative to the anchor (`false` = below, `true` = above).
    var above: Bool = false

    var isMultiLineCard: Bool { !lines.isEmpty }

    var isEmpty: Bool {
        if isMultiLineCard {
            return lines.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        return title.isEmpty
    }

    /// "关闭当前标签页 (⌘W)" as the title and the shortcut in its keycap. Only a trailing key
    /// combination counts; any other bracket stays in the title.
    init(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [(" (", ")"), ("（", "）")] {
            guard trimmed.hasSuffix(close), let range = trimmed.range(of: open, options: .backwards) else { continue }
            let inner = String(trimmed[range.upperBound..<trimmed.index(before: trimmed.endIndex)])
            if Self.isKeyCombination(inner) {
                title = String(trimmed[..<range.lowerBound])
                shortcut = inner
                return
            }
        }
        title = trimmed
    }

    init(_ title: String, shortcut: String = "", above: Bool = false) {
        self.title = title
        self.shortcut = shortcut
        self.above = above
    }

    /// Multi-line card built from newline-separated text. Returns `nil` when empty.
    static func multiline(_ text: String, above: Bool = false) -> DeckTip? {
        let parts = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = parts.first else { return nil }
        return DeckTip(title: first, shortcut: "", lines: parts, above: above)
    }

    private init(title: String, shortcut: String, lines: [String], above: Bool) {
        self.title = title
        self.shortcut = shortcut
        self.lines = lines
        self.above = above
    }

    private static func isKeyCombination(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 12 else { return false }
        if s.contains(where: { "⌘⇧⌥⌃".contains($0) }) { return true }
        return ["Enter", "Esc", "Tab", "Shift+Enter", "Space"].contains(s)
    }
}

struct DeckTipColors: Equatable {
    let background: Color
    let text: Color
    let primaryText: Color
    let bodyText: Color
    let border: Color

    // Fugue's system palette for tips outside a themed workspace.
    static func system(dark: Bool) -> DeckTipColors {
        dark
            ? .init(
                background: Color(red: 0x2c / 255, green: 0x2c / 255, blue: 0x2e / 255),
                text: Color(red: 0xa3 / 255, green: 0xa3 / 255, blue: 0xa5 / 255),
                primaryText: Color(red: 0xea / 255, green: 0xea / 255, blue: 0xee / 255),
                bodyText: Color(red: 0xc8 / 255, green: 0xc8 / 255, blue: 0xce / 255),
                border: Color.white.opacity(0.12)
            )
            : .init(
                background: Color(red: 0xfb / 255, green: 0xfb / 255, blue: 0xfb / 255),
                text: Color(red: 0x6e / 255, green: 0x6e / 255, blue: 0x70 / 255),
                primaryText: Color(red: 0x1d / 255, green: 0x1d / 255, blue: 0x1f / 255),
                bodyText: Color(red: 0x42 / 255, green: 0x42 / 255, blue: 0x45 / 255),
                border: Color.black.opacity(0.12)
            )
    }
}

struct DeckTipView: View {
    let tip: DeckTip
    let colors: DeckTipColors
    var fixedSize: NSSize? = nil

    static func size(for tip: DeckTip, colors: DeckTipColors) -> NSSize {
        let natural = NSHostingView(rootView: DeckTipView(tip: tip, colors: colors)).fittingSize
        let width = 2 * ceil(natural.width / 2)
        let height = tip.isMultiLineCard ? ceil(natural.height) : DeckTipController.height
        return NSSize(width: width, height: height)
    }

    var body: some View {
        if tip.isMultiLineCard {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(tip.lines.enumerated()), id: \.offset) { index, line in
                    let isHeader = index == 0 && tip.lines.count > 1
                    let isFooter = index == tip.lines.count - 1 && tip.lines.count >= 3
                    Text(line)
                        .font(.system(size: isFooter ? 10.2 : 11, weight: isHeader ? .semibold : .regular))
                        .foregroundStyle(
                            isHeader
                                ? colors.primaryText
                                : (isFooter ? colors.text : colors.bodyText)
                        )
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .fixedSize()
            .frame(width: fixedSize?.width, height: fixedSize?.height, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(colors.background))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(colors.border, lineWidth: 0.75))
            .fixedSize()
            .accessibilityHidden(true)
        } else {
            HStack(spacing: 7) {
                Text(tip.title)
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
                        .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(colors.text.opacity(0.22), lineWidth: 1))
                }
            }
            .foregroundStyle(colors.text)
            .padding(.leading, 10)
            .padding(.trailing, tip.shortcut.isEmpty ? 10 : 6.5)
            .fixedSize()
            .frame(width: fixedSize?.width, height: DeckTipController.height)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(colors.background))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
            .fixedSize()
            .accessibilityHidden(true)
        }
    }
}

enum DeckTipPlacement {
    static let gap: CGFloat = 5
    static let screenMargin: CGFloat = 4

    /// Places a tip panel centered horizontally on `anchor`, preferring `above` or below and
    /// flipping/clamping to keep the panel inside `screen` (screen coordinates, bottom-left origin).
    static func frame(size: NSSize, anchor: NSRect, above: Bool = false, screen: NSRect?) -> NSRect {
        var x = (anchor.midX - size.width / 2).rounded()
        let below = anchor.minY - gap - size.height
        let over = anchor.maxY + gap
        var y = above ? over : below
        if let screen {
            x = min(max(screen.minX + screenMargin, x), screen.maxX - screenMargin - size.width)
            if !above, below < screen.minY { y = over }
            if above, over + size.height > screen.maxY { y = below }
        }
        return NSRect(x: x, y: y.rounded(), width: size.width, height: size.height)
    }
}

final class DeckTipController {
    static let shared = DeckTipController()
    static let height: CGFloat = 28
    static var initialDelay: TimeInterval = 0.72
    static var warmDelay: TimeInterval = 0.05
    static var warmWindow: TimeInterval = 0.5
    static var fadeDuration: TimeInterval = 0.1

    private(set) var panel: NSPanel?
    private(set) weak var owner: NSView?
    private(set) var tip: DeckTip?
    private var tipProvider: (() -> DeckTip?)?
    private var refreshInterval: TimeInterval?
    private var colors = DeckTipColors.system(dark: false)
    private(set) var isVisible = false
    private var timer: Timer?
    private var liveRefreshTimer: Timer?
    private var scheduledRefreshInterval: TimeInterval?
    private var lastHidden: Date?
    private var monitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    func hover(
        _ view: NSView,
        tip: DeckTip?,
        tipProvider: (() -> DeckTip?)? = nil,
        refreshInterval: TimeInterval? = nil,
        colors: DeckTipColors
    ) {
        let initialTip = tipProvider?() ?? tip
        guard let initialTip, !initialTip.isEmpty else { return }
        timer?.invalidate(); timer = nil
        liveRefreshTimer?.invalidate(); liveRefreshTimer = nil
        scheduledRefreshInterval = nil
        let wasVisible = isVisible
        owner = view
        self.tip = initialTip
        self.tipProvider = tipProvider
        self.refreshInterval = refreshInterval
        self.colors = colors
        installMonitor(for: view.window)
        if wasVisible { present(); return }
        let warm = lastHidden.map { Date().timeIntervalSince($0) < Self.warmWindow } ?? false
        timer = Timer.scheduledTimer(withTimeInterval: warm ? Self.warmDelay : Self.initialDelay, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.present()
        }
    }

    func update(
        _ view: NSView,
        tip: DeckTip?,
        tipProvider: (() -> DeckTip?)? = nil,
        refreshInterval: TimeInterval? = nil,
        colors: DeckTipColors
    ) {
        guard owner === view else { return }
        self.tipProvider = tipProvider
        self.refreshInterval = refreshInterval
        let nextTip = tipProvider?() ?? tip
        guard let nextTip, !nextTip.isEmpty else {
            hide(animated: false)
            return
        }
        let changed = self.tip != nextTip || self.colors != colors
        self.tip = nextTip
        self.colors = colors
        if isVisible {
            if changed { present() } else { scheduleLiveRefreshIfNeeded() }
        }
    }

    func exit(_ view: NSView) {
        guard owner === view else { return }
        hide(animated: true)
    }

    func dismiss() {
        hide(animated: false)
    }

    /// Re-evaluates `tipProvider` while visible and redraws the panel only when content changed.
    func refreshLiveTip() {
        guard isVisible, let provider = tipProvider else { return }
        guard let nextTip = provider(), !nextTip.isEmpty else {
            hide(animated: false)
            return
        }
        if nextTip != tip {
            tip = nextTip
            present()
        }
    }

    private func scheduleLiveRefreshIfNeeded() {
        guard isVisible, tipProvider != nil, let interval = refreshInterval, interval > 0 else {
            liveRefreshTimer?.invalidate(); liveRefreshTimer = nil
            scheduledRefreshInterval = nil
            return
        }
        if liveRefreshTimer != nil && scheduledRefreshInterval == interval { return }
        liveRefreshTimer?.invalidate(); liveRefreshTimer = nil
        scheduledRefreshInterval = interval
        liveRefreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshLiveTip()
        }
    }

    private func present() {
        guard let view = owner, let window = view.window, window.isVisible,
              !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else {
            hide(animated: false)
            return
        }
        let resolvedTip = tipProvider?() ?? tip
        guard let tip = resolvedTip, !tip.isEmpty else {
            hide(animated: false)
            return
        }
        self.tip = tip
        let size = DeckTipView.size(for: tip, colors: colors)
        let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
        let frame = DeckTipPlacement.frame(size: size, anchor: anchor, above: tip.above, screen: window.screen?.visibleFrame)
        let panel = self.panel ?? makePanel()
        panel.contentView = NSHostingView(rootView: DeckTipView(tip: tip, colors: colors, fixedSize: size))
        panel.setFrame(frame, display: true)
        panel.appearance = window.effectiveAppearance
        if !isVisible {
            panel.alphaValue = 0
        }
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        if !isVisible {
            panel.order(.above, relativeTo: window.windowNumber)
            if Self.fadeDuration > 0 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.fadeDuration
                    panel.animator().alphaValue = 1
                }
            } else {
                panel.alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.order(.above, relativeTo: window.windowNumber)
        }
        isVisible = true
        scheduleLiveRefreshIfNeeded()
    }

    private final class TipPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private func makePanel() -> NSPanel {
        let panel = TipPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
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
        liveRefreshTimer?.invalidate(); liveRefreshTimer = nil
        scheduledRefreshInterval = nil
        removeMonitor()
        owner = nil
        tip = nil
        tipProvider = nil
        refreshInterval = nil
        guard isVisible, let panel else { isVisible = false; return }
        isVisible = false
        lastHidden = Date()
        let retire = { [weak self, weak panel] in
            guard let self, let panel, !self.isVisible else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        if animated && Self.fadeDuration > 0 {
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
                self?.hide(animated: false)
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

/// A pointer-transparent view over the control that drives the shared tip.
final class DeckTipTrackingView: NSView {
    var tip: DeckTip? { didSet { refresh() } }
    var tipProvider: (() -> DeckTip?)? { didSet { refresh() } }
    var refreshInterval: TimeInterval? { didSet { refresh() } }
    var colors = DeckTipColors.system(dark: false) { didSet { refresh() } }
    private var tracking: NSTrackingArea?
    private var isConfiguring = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // macOS 14+ defaults `clipsToBounds` to `false`, which makes `visibleRect` expand to the
        // nearest clipping ancestor (e.g. the entire window or popover) instead of this view's
        // bounds. Clipping keeps `.inVisibleRect` tracking strictly bounded to the overlaid control
        // (and clipped by any enclosing scroll view).
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func configure(
        tip: DeckTip?,
        tipProvider: (() -> DeckTip?)?,
        refreshInterval: TimeInterval?,
        colors: DeckTipColors
    ) {
        isConfiguring = true
        self.colors = colors
        self.refreshInterval = refreshInterval
        self.tipProvider = tipProvider
        self.tip = tip
        isConfiguring = false
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !clipsToBounds { clipsToBounds = true }
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        tracking = next
        addTrackingArea(next)
    }

    private func containsPointer(for event: NSEvent) -> Bool {
        let activeRect = visibleRect
        guard !activeRect.isEmpty else { return false }
        guard event.windowNumber != 0 else { return true }
        // `NSRect.contains` is half-open (`[minX, maxX) x [minY, maxY)`), which drops entries from
        // the top or right edges (`y == maxY` or `x == maxX`) and subpixel Retina crossings.
        let hitRect = activeRect.insetBy(dx: -1, dy: -1)
        if hitRect.contains(convert(event.locationInWindow, from: nil)) {
            return true
        }
        if let window,
           hitRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            return true
        }
        return false
    }

    override func mouseEntered(with event: NSEvent) {
        guard NSEvent.pressedMouseButtons == 0, !isHiddenOrHasHiddenAncestor else { return }
        guard containsPointer(for: event) else { return }
        let resolved = tipProvider?() ?? tip
        guard let resolved, !resolved.isEmpty else { return }
        DeckTipController.shared.hover(
            self,
            tip: resolved,
            tipProvider: tipProvider,
            refreshInterval: refreshInterval,
            colors: colors
        )
    }

    override func mouseExited(with event: NSEvent) { DeckTipController.shared.exit(self) }

    override func viewDidHide() {
        super.viewDidHide()
        DeckTipController.shared.exit(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { DeckTipController.shared.exit(self) }
        super.viewWillMove(toWindow: newWindow)
    }

    private func refresh() {
        guard !isConfiguring, DeckTipController.shared.owner === self else { return }
        DeckTipController.shared.update(
            self,
            tip: tip,
            tipProvider: tipProvider,
            refreshInterval: refreshInterval,
            colors: colors
        )
    }
}

private struct DeckTipTracker: NSViewRepresentable {
    let tip: DeckTip?
    let tipProvider: (() -> DeckTip?)?
    let refreshInterval: TimeInterval?
    let colors: DeckTipColors

    init(
        tip: DeckTip?,
        tipProvider: (() -> DeckTip?)? = nil,
        refreshInterval: TimeInterval? = nil,
        colors: DeckTipColors
    ) {
        self.tip = tip
        self.tipProvider = tipProvider
        self.refreshInterval = refreshInterval
        self.colors = colors
    }

    func makeNSView(context: Context) -> DeckTipTrackingView {
        let view = DeckTipTrackingView()
        view.configure(tip: tip, tipProvider: tipProvider, refreshInterval: refreshInterval, colors: colors)
        return view
    }

    func updateNSView(_ view: DeckTipTrackingView, context: Context) {
        view.configure(tip: tip, tipProvider: tipProvider, refreshInterval: refreshInterval, colors: colors)
    }
}

private struct DeckTipModifier: ViewModifier {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The card holds one short line, as in the terminal. Longer text (a path, a quote, a
        // description) keeps the system tooltip, which wraps.
        if trimmed.isEmpty {
            content
        } else if trimmed.count > 48 || trimmed.contains("\n") {
            content.help(trimmed)
        } else {
            content.overlay(
                DeckTipTracker(tip: DeckTip(parsing: trimmed), colors: .system(dark: colorScheme == .dark))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
        }
    }
}

private struct DeckLiveTipModifier: ViewModifier {
    let above: Bool
    let refreshInterval: TimeInterval
    let textProvider: () -> String
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.overlay(
            DeckTipTracker(
                tip: nil,
                tipProvider: { DeckTip.multiline(textProvider(), above: above) },
                refreshInterval: refreshInterval,
                colors: .system(dark: colorScheme == .dark)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
    }
}

extension View {
    /// The terminal mode's tooltip card: "关闭当前标签页 (⌘W)" shows the title with ⌘W in a keycap.
    func deckHelp(_ text: String) -> some View {
        modifier(DeckTipModifier(text: text))
    }

    /// Multi-line hover card driven by `DeckTipController` (`NSTrackingArea` + floating `NSPanel`).
    /// Recomputes `text` on hover presentation and periodically while visible so live countdowns
    /// never freeze at view-open time.
    func deckLiveHelp(
        above: Bool = false,
        refreshInterval: TimeInterval = 1.0,
        text: @escaping () -> String
    ) -> some View {
        modifier(DeckLiveTipModifier(above: above, refreshInterval: refreshInterval, textProvider: text))
    }

    /// The pointing-hand cursor over a link, where the OS supports asking for it.
    @ViewBuilder
    func deckLinkPointer() -> some View {
        if #available(macOS 15, *) {
            self.pointerStyle(.link)
        } else {
            self
        }
    }
}
