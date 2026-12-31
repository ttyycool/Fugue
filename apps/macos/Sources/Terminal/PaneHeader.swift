import AppKit
import SwiftUI

private enum PaneHeaderSymbols {
    // Lazily share immutable configured symbols across panes; each native view
    // still supplies its own theme tint. No renderer is warmed ahead of input.
    private static var images: [String: NSImage] = [:]
    static func image(_ name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "\(name):\(size):\(weight.rawValue)"
        if let image = images[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        if let image { images[key] = image }
        return image
    }
}

enum PaneHeaderActionID: Hashable {
    case splitRight, splitDown, floatPane, dockPane, zoomPane, restorePane, minimizeFloating, closePane
}

struct PaneHeaderCommand: Identifiable {
    let id: PaneHeaderActionID
    let symbol: String
    let label: String
    var toolTip: ShortcutTip? = nil
    let enabled: Bool
    var selected = false
    let action: () -> Void
    var admitted: () -> Bool = { true }
}

/// Keep header text, truncation and command paint in AppKit. SwiftUI still owns
/// the card's geometry/lifecycle animation and its existing drag/menu overlays.
struct PaneHeader: NSViewRepresentable {
    let paneID: UUID
    let paneStyle: WorkspacePaneStyle
    let title: String
    let path: String
    let exited: Int?
    let symbol: String
    let foreground: NSColor
    let secondary: NSColor
    var actionInk: NSColor? = nil
    let opacity: Double
    let showsActions: Bool
    var revealsActionsOnHover = false
    let status: ProgramStatus?
    let commands: [PaneHeaderCommand]
    let eligible: () -> Bool
    let focus: () -> Void
    var doubleClick: (() -> Void)? = nil
    var commandsAdmitted: () -> Bool = { true }
    var background: NSColor?
    var presentationRevision: UInt64 = 0
    var visible = true
    var floating = false
    var tabStyle: WorkspaceTabStyle = .above
    var chrome = PaneHeaderChromeInsets()
    var chromeSpring: Spring? = nil
    var program: String?
    var tipPalette = ShortcutTipPalette.system(dark: false)
    var accent: NSColor = .controlAccentColor

    func makeNSView(context: Context) -> PaneHeaderView { PaneHeaderView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PaneHeaderView, context: Context) -> CGSize? {
        // The enclosing card owns both width and header height. Native fitting
        // must not choose a different width during its geometry animation.
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func updateNSView(_ view: PaneHeaderView, context: Context) { view.configure(self) }
    static func dismantleNSView(_ view: PaneHeaderView, coordinator: ()) { view.retirePresentation() }
}

final class PaneHeaderView: NSView {
    static let moveSymbol = "arrow.up.and.down.and.arrow.left.and.right"
    private let titleCapsule = NSView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")
    private let exit = NSTextField(labelWithString: "")
    private var buttons: [PaneHeaderActionID: PaneHeaderButton] = [:]
    private var configuration: PaneHeader?
    private var contentCenterY: CGFloat = 0
    private(set) var iconSlotMinX: CGFloat = 0
    private var hoverTracking: NSTrackingArea?
    private(set) var presentedChrome = PaneHeaderChromeInsets()
    private var chromeAnimationStart = PaneHeaderChromeInsets()
    private var chromeAnimationTarget = PaneHeaderChromeInsets()
    private var chromeAnimationStartTime: TimeInterval = 0
    private var chromeAnimationSpring: Spring?
    private var chromeAnimationTimer: Timer?
    private var menuEndObserver: NSObjectProtocol?
    private(set) var headerHovered = false {
        didSet { if headerHovered != oldValue { syncActionButtonVisibility() } }
    }
    /// Build 1758: the pointer over the title shows its move handle — a soft
    /// capsule around icon, title and path, with the move glyph as the icon.
    private(set) var titleHovered = false {
        didSet { if titleHovered != oldValue { applyTitleHover(); reserveWindowMovement(titleHovered) } }
    }
    /// Like tab rows, the hovered title keeps the window still so dragging it
    /// moves the pane instead of starting a title-bar window drag.
    private func reserveWindowMovement(_ reserve: Bool) {
        if reserve, let window { WindowMovementReservation.reserve(window, by: self) }
        else { WindowMovementReservation.release(by: self) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { endAllHover(); reserveWindowMovement(false) }
        if newWindow == nil {
            stopChromeAnimation()
            if let menuEndObserver { NotificationCenter.default.removeObserver(menuEndObserver); self.menuEndObserver = nil }
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let menuEndObserver { NotificationCenter.default.removeObserver(menuEndObserver); self.menuEndObserver = nil }
        if window != nil {
            menuEndObserver = NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.reconcileHoverWithPointer()
            }
        }
    }
    deinit {
        stopChromeAnimation()
        if let menuEndObserver { NotificationCenter.default.removeObserver(menuEndObserver) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pane header")
        titleCapsule.wantsLayer = true
        titleCapsule.layer?.cornerCurve = .continuous
        titleCapsule.isHidden = true
        titleCapsule.setAccessibilityElement(false)
        addSubview(titleCapsule)
        icon.imageScaling = .scaleNone
        for (field, size) in [(title, CGFloat(12)), (path, 11), (exit, 10)] {
            field.font = .systemFont(ofSize: size)
            field.maximumNumberOfLines = 1
            field.cell?.wraps = false; field.cell?.isScrollable = false
            field.lineBreakMode = field === path ? .byTruncatingMiddle : .byTruncatingTail
            addSubview(field)
        }
        path.setAccessibilityLabel("Working directory")
        addSubview(icon)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        if chromeAnimationSpring != nil { stepChromeAnimation() }
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }
    var presentationEligible: Bool { configuration?.visible == true && configuration?.eligible() == true }
    var effectiveShowsActions: Bool { configuration?.showsActions == true || (configuration?.revealsActionsOnHover == true && headerHovered) }
    var commandsEligible: Bool { presentationEligible && effectiveShowsActions && configuration?.commandsAdmitted() == true }
    var paneID: UUID? { configuration?.paneID }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard presentationEligible else { return nil }
        let hit = super.hitTest(point)
        // Labels, icon and hover capsule do not intercept the existing native header drag overlay.
        return hit is NSTextField || hit is NSImageView || hit === titleCapsule ? self : hit
    }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }
    override func mouseDown(with event: NSEvent) {
        guard presentationEligible else { return }
        configuration?.focus()
        // Baseline: the icon and title are the pane's move handle (double-click does nothing);
        // the rest of the header is title bar.
        if event.clickCount == 2, !titleRegion.contains(convert(event.locationInWindow, from: nil)) { configuration?.doubleClick?() }
    }
    /// The icon, title and path: the "Move … pane" handle, drawn as a 22 pt
    /// capsule on hover. Everything else in the header is title bar.
    var titleRegion: NSRect {
        guard configuration != nil, !icon.frame.isEmpty else { return .zero }
        var end = title.frame.maxX - 2
        if !path.stringValue.isEmpty, path.frame.width > 4 { end = path.frame.maxX - 2 }
        let minX = iconSlotMinX - 6
        return NSRect(x: minX, y: contentCenterY - 11, width: max(0, end + 7 - minX), height: 22)
    }
    func receivesPointerHover(at windowPoint: NSPoint) -> Bool {
        guard presentationEligible, !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha else { return false }
        guard bounds.contains(convert(windowPoint, from: nil)) else { return false }
        guard let window else { return true }
        if window.attachedSheet != nil || NSApp.modalWindow != nil { return false }
        if let model = (window as? WorkspaceWindow)?.model,
           model.isClosed || model.showPalette || model.showActivity || model.showSessionPopup ||
           model.settingsBlocksInput || model.pathBrowser != nil || model.error != nil {
            return false
        }
        if let root = window.contentView {
            let superPoint = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
            if let hit = root.hitTest(superPoint), !allowsPointerHit(hit) {
                return false
            }
        }
        return true
    }

    private func allowsPointerHit(_ hit: NSView) -> Bool {
        if hit === self || hit.isDescendant(of: self) { return true }
        if let paneID {
            if let move = hit as? PaneMoveView, move.paneID == paneID { return true }
            if let floating = hit as? FloatingPointerView, !floating.resizing, floating.paneID == paneID { return true }
        }
        if hit is RightClickMenuCatcherView { return true }
        return false
    }

    private func endAllHover() {
        headerHovered = false
        titleHovered = false
        for button in buttons.values where button.hovering {
            button.endHover()
        }
    }

    func reconcileHoverWithPointer() {
        let anyButtonHovered = buttons.values.contains(where: \.hovering)
        guard headerHovered || titleHovered || anyButtonHovered else { return }
        guard let window else {
            endAllHover()
            return
        }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        if !receivesPointerHover(at: windowPoint) {
            endAllHover()
            return
        }
        if titleHovered, !titleRegion.contains(convert(windowPoint, from: nil)) {
            titleHovered = false
        }
        for button in buttons.values where button.hovering {
            if !button.bounds.contains(button.convert(windowPoint, from: nil)) {
                button.endHover()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        // Build 1853 shows the move handle over a background window's title too.
        var options: NSTrackingArea.Options = [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect]
        // A replaced area never reports its exit; hover and handle follow where the pointer is.
        if headerHovered {
            if let window, receivesPointerHover(at: window.mouseLocationOutsideOfEventStream) {
                options.insert(.assumeInside)
            } else {
                headerHovered = false
            }
        }
        if titleHovered {
            if let window, receivesPointerHover(at: window.mouseLocationOutsideOfEventStream),
               titleRegion.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                options.insert(.assumeInside)
            } else {
                titleHovered = false
            }
        }
        let next = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        hoverTracking = next; addTrackingArea(next)
    }
    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event); super.mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { headerHovered = false; titleHovered = false }
    override func viewDidHide() { super.viewDidHide(); endAllHover() }
    private func updateHover(_ event: NSEvent) {
        let eligible: Bool
        if event.windowNumber != 0 {
            eligible = receivesPointerHover(at: event.locationInWindow)
        } else {
            eligible = presentationEligible && !isHiddenOrHasHiddenAncestor && hasVisibleEffectiveAlpha &&
                bounds.contains(convert(event.locationInWindow, from: nil))
        }
        guard eligible else {
            headerHovered = false
            titleHovered = false
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        headerHovered = true
        titleHovered = NSEvent.pressedMouseButtons == 0 && titleRegion.contains(point)
        if titleHovered { reserveWindowMovement(true) }
    }
    private func syncActionButtonVisibility() {
        guard let value = configuration else { return }
        let activeIDs = Set(value.commands.map(\.id))
        let shouldShow = effectiveShowsActions
        for (id, button) in buttons {
            let shouldHide = !activeIDs.contains(id) || !shouldShow
            if button.isHidden != shouldHide { button.isHidden = shouldHide }
        }
        applyHeaderAppearance()
    }
    private func applyHeaderAppearance() {
        guard let value = configuration else { return }
        let contentAlpha = CGFloat(value.opacity)
        let splitHoverOpacity = headerHovered && effectiveShowsActions && contentAlpha < 1
        let targetSelfAlpha: CGFloat = splitHoverOpacity ? 1 : contentAlpha
        let targetChildAlpha: CGFloat = splitHoverOpacity ? contentAlpha : 1
        if alphaValue != targetSelfAlpha { alphaValue = targetSelfAlpha }
        let targetBG = splitHoverOpacity
            ? value.background?.withAlphaComponent(contentAlpha).cgColor
            : value.background?.cgColor
        if layer?.backgroundColor != targetBG {
            layer?.backgroundColor = targetBG
        }
        for contentView in [titleCapsule, icon, title, path, exit] as [NSView] {
            if contentView.alphaValue != targetChildAlpha {
                contentView.alphaValue = targetChildAlpha
            }
        }
    }
    private func processImage(for value: PaneHeader) -> NSImage? {
        value.program.flatMap { ProgramIconCatalog.headerImage(for: $0) } ?? PaneHeaderSymbols.image(value.symbol, size: 12, weight: .regular)
    }
    private func applyTitleHover() {
        guard let value = configuration else { titleCapsule.isHidden = true; return }
        titleCapsule.isHidden = !titleHovered
        titleCapsule.layer?.backgroundColor = (value.actionInk ?? value.foreground).withAlphaComponent(0.04).cgColor
        let image = titleHovered ? PaneHeaderSymbols.image(Self.moveSymbol, size: 12, weight: .medium) : processImage(for: value)
        if icon.image !== image { icon.image = image }
        needsLayout = true
    }
    /// The title region of a pane's docked header, in window coordinates.
    static func header(for paneID: UUID, in window: NSWindow?) -> PaneHeaderView? {
        guard let root = window?.contentView else { return nil }
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let header = view as? PaneHeaderView, header.paneID == paneID, header.presentationEligible { return header }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
    static func titleRegion(for paneID: UUID, in window: NSWindow?) -> NSRect? {
        header(for: paneID, in: window).map { $0.convert($0.titleRegion, to: nil) }
    }
    /// What the pane's drag chip shows: the header's title and path in its inks.
    var dragLabel: (title: String, path: String, foreground: NSColor, secondary: NSColor)? {
        configuration.map { ($0.title, $0.path, $0.foreground, $0.secondary) }
    }
    /// A pane drag carries the pointer away without exit events; the next move re-hovers.
    func endTitleHover() { titleHovered = false }

    /// What the header says about a program that ended: its exit code, or only that it exited
    /// when the code is unknown (-1: a program handed from one PTY holder to another, or adopted
    /// after a crash of the server, ends without its status being seen).
    static func exitLabel(_ code: Int?) -> String {
        guard let code else { return "" }
        return code == -1 ? L("Exited") : "Exited \(code)"
    }

    func configure(_ value: PaneHeader) {
        let previous = configuration
        if previous?.paneID != value.paneID || previous?.presentationRevision != value.presentationRevision || previous?.floating != value.floating {
            for button in buttons.values { button.isHidden = true; button.removeFromSuperview() }
            buttons.removeAll()
        }
        configuration = value
        isHidden = !value.visible
        if previous?.paneID != value.paneID { setAccessibilityIdentifier("fugue-pane-header-" + value.paneID.uuidString) }
        applyHeaderAppearance()
        if title.stringValue != value.title { title.stringValue = value.title }
        if path.stringValue != value.path { path.stringValue = value.path }
        if previous == nil || previous?.exited != value.exited {
            exit.stringValue = Self.exitLabel(value.exited)
            exit.isHidden = value.exited == nil
        }
        if title.textColor != value.foreground { title.textColor = value.foreground }
        if path.textColor != value.secondary { path.textColor = value.secondary; exit.textColor = value.secondary }
        if path.toolTip != value.path { path.toolTip = value.path }
        if !value.visible || !value.eligible() || !value.commandsAdmitted() { endAllHover() }
        let headerImage = titleHovered ? PaneHeaderSymbols.image(Self.moveSymbol, size: 12, weight: .medium) : processImage(for: value)
        if icon.image !== headerImage { icon.image = headerImage }
        if titleHovered { titleCapsule.layer?.backgroundColor = (value.actionInk ?? value.foreground).withAlphaComponent(0.04).cgColor }
        if icon.contentTintColor != value.foreground { icon.contentTintColor = value.foreground }
        for command in value.commands {
            let button: PaneHeaderButton
            if let existing = buttons[command.id] { button = existing }
            else {
                button = PaneHeaderButton(commandID: command.id, ownerPaneID: value.paneID)
                button.target = self; button.action = #selector(performCommand(_:))
                buttons[command.id] = button; addSubview(button)
            }
            // Build 1758 draws header actions at 11 pt medium (measured glyph boxes match exactly).
            let image = PaneHeaderSymbols.image(command.symbol, size: PaneGeometry.headerActionSymbolSize, weight: .medium)
            if button.image !== image { button.image = image }
            button.baseTint = value.actionInk ?? value.foreground
            button.tip = command.toolTip ?? ShortcutTip(command.label)
            button.tipPalette = value.tipPalette
            button.accent = value.accent
            button.hoverTint = value.actionInk ?? value.foreground
            if button.accessibilityLabel() != command.label { button.setAccessibilityLabel(command.label) }
            if button.isEnabled != command.enabled { button.isEnabled = command.enabled }
            button.selected = command.selected
            let state: NSControl.StateValue = command.selected ? .on : .off
            if button.state != state { button.state = state }
        }
        syncActionButtonVisibility()
        // Build 1853 pane headers carry no program status (probed Working, Blocked and Done);
        // the tab row and the Activity list show it.
        // Sidebar visibility toggles bump `presentationRevision` to retire stale buttons
        // and drag gestures, but the same visible header still animates its chrome insets
        // smoothly alongside the sidebar spring.
        let sameHeaderIdentity = previous != nil && previous?.paneID == value.paneID &&
            previous?.visible == value.visible &&
            previous?.floating == value.floating && previous?.tabStyle == value.tabStyle &&
            previous?.paneStyle == value.paneStyle
        if !sameHeaderIdentity || value.chromeSpring == nil {
            stopChromeAnimation()
            presentedChrome = value.chrome
            chromeAnimationTarget = value.chrome
        } else if value.chrome != chromeAnimationTarget, let spring = value.chromeSpring {
            startChromeAnimation(to: value.chrome, spring: spring)
        }
        if previous == nil || previous?.paneID != value.paneID || previous?.title != value.title || previous?.path != value.path ||
            previous?.program != value.program || previous?.symbol != value.symbol ||
            previous?.exited != value.exited || previous?.commands.map(\.id) != value.commands.map(\.id) ||
            previous?.status?.state != value.status?.state || previous?.paneStyle != value.paneStyle || previous?.floating != value.floating ||
            previous?.tabStyle != value.tabStyle || previous?.chrome != value.chrome { needsLayout = true }
    }

    private func startChromeAnimation(to target: PaneHeaderChromeInsets, spring: Spring) {
        if chromeAnimationSpring != nil { stepChromeAnimation() }
        chromeAnimationStart = presentedChrome
        chromeAnimationTarget = target
        chromeAnimationStartTime = CACurrentMediaTime()
        chromeAnimationSpring = spring
        if chromeAnimationTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                self?.stepChromeAnimation()
            }
            RunLoop.main.add(timer, forMode: .common)
            chromeAnimationTimer = timer
        }
    }

    private func stopChromeAnimation() {
        chromeAnimationTimer?.invalidate()
        chromeAnimationTimer = nil
        chromeAnimationSpring = nil
    }

    private func stepChromeAnimation(now: TimeInterval = CACurrentMediaTime()) {
        guard let spring = chromeAnimationSpring else { return }
        let elapsed = max(0, now - chromeAnimationStartTime)
        let duration = spring.settlingDuration(target: 1.0, epsilon: 0.001)
        if elapsed >= duration {
            stopChromeAnimation()
            if presentedChrome != chromeAnimationTarget {
                presentedChrome = chromeAnimationTarget
                needsLayout = true
            }
            return
        }
        let progress = CGFloat(spring.value(target: 1.0, time: elapsed))
        let next = PaneHeaderChromeInsets(
            leading: max(0, chromeAnimationStart.leading + (chromeAnimationTarget.leading - chromeAnimationStart.leading) * progress),
            trailing: max(0, chromeAnimationStart.trailing + (chromeAnimationTarget.trailing - chromeAnimationStart.trailing) * progress)
        )
        if abs(next.leading - presentedChrome.leading) > 0.05 || abs(next.trailing - presentedChrome.trailing) > 0.05 {
            presentedChrome = next
            needsLayout = true
        }
    }

    func retirePresentation() {
        stopChromeAnimation()
        configuration = nil
        endAllHover()
    }

    override func layout() {
        super.layout()
        guard let value = configuration else { return }
        let height = bounds.height, size = PaneGeometry.headerControlSize, spacing = PaneGeometry.headerControlSpacing
        let geometry = PaneStyleGeometry(style: value.paneStyle, floating: value.floating, tabStyle: value.tabStyle)
        var effectiveChrome = chromeAnimationSpring != nil ? presentedChrome : value.chrome
        if (chromeAnimationSpring != nil || (!value.floating && value.tabStyle.isSidebar)),
           let root = window?.contentView, bounds.width > 0 {
            let frameInRoot = root.convert(bounds, from: self)
            let topY = root.isFlipped ? frameInRoot.minY : (root.bounds.height - frameInRoot.maxY)
            let inTitlebarBand = ChromeTitlebarMetrics.isInTitlebarBand(
                headerTopY: topY,
                style: value.paneStyle,
                contentOffset: geometry.headerContentOffset
            )
            if chromeAnimationSpring != nil || inTitlebarBand {
                let liveLeading = ChromeTitlebarMetrics.leadingInset(
                    headerMinX: frameInRoot.minX,
                    style: value.paneStyle,
                    dragLeading: geometry.headerDragLeading,
                    includeLeftToggle: value.tabStyle == .left
                )
                effectiveChrome.leading = max(effectiveChrome.leading, liveLeading)
                if value.tabStyle == .right {
                    let liveTrailing = ChromeTitlebarMetrics.liveTrailingInset(
                        headerMaxX: frameInRoot.maxX,
                        containerWidth: root.bounds.width
                    )
                    effectiveChrome.trailing = max(effectiveChrome.trailing, liveTrailing)
                }
            }
        }
        let centerY = height / 2 + geometry.headerContentOffset
        let commandsWidth = CGFloat(value.commands.count) * (size + spacing) - spacing
        let commandsX = max(0, bounds.width - PaneGeometry.headerControlTrailing - effectiveChrome.trailing - commandsWidth)
        for (index, command) in value.commands.enumerated() {
            guard let button = buttons[command.id] else { continue }
            button.frame = NSRect(x: commandsX + CGFloat(index) * (size + spacing), y: centerY - size / 2, width: size, height: size)
        }
        let leading = geometry.headerLeading + effectiveChrome.leading
        let textEnd = max(leading, commandsX - 7 - 5)
        contentCenterY = centerY
        iconSlotMinX = leading
        // Keep the title and path still on hover: the move glyph takes the
        // resting icon's slot, centred in it.
        let restingWidth = value.program != nil ? 14 : (processImage(for: value)?.size.width ?? 14)
        let usesProgramIcon = value.program != nil && !titleHovered
        let iconSize = usesProgramIcon ? NSSize(width: 14, height: 14) : (icon.image?.size ?? NSSize(width: 14, height: 12))
        icon.imageScaling = usesProgramIcon ? .scaleProportionallyDown : .scaleNone
        icon.frame = NSRect(x: leading + (restingWidth - iconSize.width) / 2, y: centerY - iconSize.height / 2,
                            width: iconSize.width, height: iconSize.height)
        var x = leading + restingWidth + 7
        func measured(_ field: NSTextField) -> CGFloat {
            ceil((field.stringValue as NSString).size(withAttributes: [.font: field.font!]).width)
        }
        func place(_ field: NSTextField, width: CGFloat) {
            let h = field.intrinsicContentSize.height
            // Label cells inset their glyphs by two points on each side.
            field.frame = NSRect(x: x - 2, y: centerY - h / 2, width: max(0, width) + 4, height: h)
            x += max(0, width) + 7
        }
        let exitWidth = value.exited == nil ? 0 : measured(exit) + 7
        let available = max(0, textEnd - x - exitWidth)
        let titleWidth = min(measured(title), max(0, available * 0.6))
        place(title, width: titleWidth)
        place(path, width: min(measured(path), max(0, textEnd - x - exitWidth)))
        if value.exited != nil { place(exit, width: min(measured(exit), max(0, textEnd - x))) }
        let capsule = titleRegion
        titleCapsule.frame = capsule
        titleCapsule.layer?.cornerRadius = capsule.height / 2
    }
    func admits(_ sender: PaneHeaderButton) -> Bool {
        guard commandsEligible, let value = configuration, sender.ownerPaneID == value.paneID,
              sender.superview === self, buttons[sender.commandID] === sender,
              let command = value.commands.first(where: { $0.id == sender.commandID }),
              command.enabled, command.admitted() else { return false }
        return true
    }
    @objc private func performCommand(_ sender: PaneHeaderButton) {
        guard admits(sender), let command = configuration?.commands.first(where: { $0.id == sender.commandID }) else { return }
        command.action()
    }
}

final class PaneHeaderButton: NSButton {
    /// Build 1758 paints header actions in the theme foreground at 35 % (52 %
    /// under the pointer); a disabled action keeps under a fifth of that.
    /// Build 1853 (pixel-measured against an enabled action in the same header): a disabled
    /// action keeps about a fifth of the enabled glyph's contrast. AppKit's own disabled
    /// dimming is turned off so it does not halve this again.
    static let disabledOpacity: CGFloat = 0.2
    static let idleTintAlpha: CGFloat = 0.35
    static let hoverTintAlpha: CGFloat = 0.5
    var baseTint: NSColor = .secondaryLabelColor { didSet { applyTint() } }
    private func applyTint() {
        let tint = selected ? accent.withAlphaComponent(Self.selectedTintAlpha * (isEnabled ? 1 : Self.disabledOpacity))
            : baseTint.withAlphaComponent((hovering ? Self.hoverTintAlpha : Self.idleTintAlpha) * (isEnabled ? 1 : Self.disabledOpacity))
        if contentTintColor != tint { contentTintColor = tint }
    }
    let commandID: PaneHeaderActionID
    let ownerPaneID: UUID
    var selected = false { didSet { if selected != oldValue { needsDisplay = true; applyTint() } } }
    /// Build 1758 paints a toggled-on action (Dock Pane) in the theme accent.
    var accent: NSColor = .controlAccentColor { didSet { if accent != oldValue { needsDisplay = true; applyTint() } } }
    static let selectedTintAlpha: CGFloat = 0.77
    /// Build 1853 shows no tip while it is in the background (the wash still shows).
    static var appIsActive: () -> Bool = { NSApp.isActive }
    var tip: ShortcutTip? { didSet { if tip != oldValue, let tip { ShortcutToolTipController.shared.update(self, tip: tip, palette: tipPalette) } } }
    var tipPalette = ShortcutTipPalette.system(dark: false)
    var hoverTint: NSColor = .labelColor { didSet { if hoverTint != oldValue { needsDisplay = true } } }
    private(set) var hovering = false { didSet { if hovering != oldValue { applyTint() } } }
    private var tracking: NSTrackingArea?
    override var isEnabled: Bool {
        didSet {
            if isEnabled != oldValue { applyTint() }
        }
    }
    var presentationEligible: Bool {
        (superview as? PaneHeaderView)?.admits(self) == true && !isHiddenOrHasHiddenAncestor && isEnabled
    }
    override var acceptsFirstResponder: Bool { presentationEligible && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { presentationEligible && super.canBecomeKeyView }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }
    init(commandID: PaneHeaderActionID, ownerPaneID: UUID) {
        self.commandID = commandID; self.ownerPaneID = ownerPaneID
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false; imagePosition = .imageOnly; focusRingType = .none
        setButtonType(.momentaryChange)
        // After setButtonType, which resets it.
        (cell as? NSButtonCell)?.imageDimsWhenDisabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // Build 1853 washes a hovered action in a background window as well (without its tip).
        var options: NSTrackingArea.Options = [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect]
        // A replaced area never reports its exit (a split slides the button away from
        // the pointer while it re-tracks), so the hover follows where the pointer is.
        if hovering {
            if pointerInside { options.insert(.assumeInside) } else { endHover() }
        }
        let next = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        tracking = next; addTrackingArea(next)
    }
    private var pointerInside: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha else { return false }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        if let header = superview as? PaneHeaderView, !header.receivesPointerHover(at: windowPoint) {
            return false
        }
        return bounds.contains(convert(windowPoint, from: nil))
    }
    func endHover() {
        hovering = false; needsDisplay = true
        WindowMovementReservation.release(by: self)
        ShortcutToolTipController.shared.exit(self)
    }
    override func viewDidHide() { super.viewDidHide(); if hovering { endHover() } }
    /// Holds end when the app or window loses focus; the next move takes them back.
    override func mouseMoved(with event: NSEvent) {
        if hovering, let window { WindowMovementReservation.reserve(window, by: self) }
        super.mouseMoved(with: event)
    }
    /// Keep the wash and tip on a disabled action; only its glyph fades.
    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha,
              (superview as? PaneHeaderView)?.presentationEligible ?? true else { return }
        if event.windowNumber != 0 {
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            if let header = superview as? PaneHeaderView, !header.receivesPointerHover(at: event.locationInWindow) { return }
        }
        hovering = true; needsDisplay = true
        // Pressing an action in the title-bar band never drags the window.
        if let window { WindowMovementReservation.reserve(window, by: self) }
        if let tip, NSEvent.pressedMouseButtons == 0, Self.appIsActive() {
            ShortcutToolTipController.shared.hover(
                self, tip: tip, palette: tipPalette,
                verifyPointerOnPresent: event.trackingNumber != 0
            ) { [weak self] in self?.bounds ?? .zero }
        }
    }
    override func mouseExited(with event: NSEvent) { endHover() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { ShortcutToolTipController.shared.exit(self) }
        if newWindow !== window { hovering = false; WindowMovementReservation.release(by: self) }
        super.viewWillMove(toWindow: newWindow)
    }
    /// A new pane enters with a scale transition, which leaves this view on a fractional backing
    /// scale for a while (1.8 at first, 1.9999996 near the end). The button cell lays its symbol out
    /// on that grid and squashes or crops it, and the layer keeps that drawing until the next draw.
    /// So a scaled button draws a bitmap it renders at the window's own scale, which only softens
    /// the glyph, and draws again shortly after until it is drawn at exactly full scale. A hidden
    /// button (another pane took focus) cannot draw, so it draws again when it is shown.
    static let scaledRedrawDelay: TimeInterval = 0.1
    static let scaledRedrawLimit = 30
    private var scaledRedrawsLeft = PaneHeaderButton.scaledRedrawLimit
    private var scaledRedrawPending = false
    private(set) var lastDrawnScaled = false
    /// Exact on purpose: a spring ends a hair under full scale, and a draw there still crops.
    var isDrawnScaled: Bool { convert(bounds, to: nil).size != bounds.size }
    @discardableResult
    func redrawLaterIfScaled() -> Bool {
        lastDrawnScaled = isDrawnScaled
        guard lastDrawnScaled else { scaledRedrawsLeft = Self.scaledRedrawLimit; return false }
        guard !scaledRedrawPending, scaledRedrawsLeft > 0 else { return false }
        scaledRedrawPending = true; scaledRedrawsLeft -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scaledRedrawDelay) { [weak self] in
            guard let self else { return }
            self.scaledRedrawPending = false
            self.needsDisplay = true
        }
        return true
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        if lastDrawnScaled { scaledRedrawsLeft = Self.scaledRedrawLimit; needsDisplay = true }
    }
    /// The button drawn at the window's own backing scale, whatever scale its ancestors are at.
    /// It places and tints the glyph itself, because the cell lays it out on the view's scaled grid.
    func fullScaleImage() -> CGImage? {
        let scale = window?.backingScaleFactor ?? 2
        let width = Int((bounds.width * scale).rounded(.up)), height = Int((bounds.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let space = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        if isFlipped { context.translateBy(x: 0, y: bounds.height); context.scaleBy(x: 1, y: -1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: isFlipped)
        drawWash()
        if let image {
            func onPixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            let glyph = NSRect(x: onPixel(bounds.midX - image.size.width / 2), y: onPixel(bounds.midY - image.size.height / 2),
                               width: image.size.width, height: image.size.height)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            image.draw(in: glyph, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            (contentTintColor ?? .labelColor).setFill()
            glyph.fill(using: .sourceIn)
            context.endTransparencyLayer()
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
    override func draw(_ dirtyRect: NSRect) {
        redrawLaterIfScaled()
        guard lastDrawnScaled, let image = fullScaleImage() else { drawWash(); super.draw(dirtyRect); return }
        NSImage(cgImage: image, size: bounds.size).draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1,
                                                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
    /// Build 1758: a 22 pt circular wash behind a hovered or toggled control.
    private func drawWash() {
        guard selected || hovering else { return }
        (selected ? accent.withAlphaComponent(0.06) : hoverTint.withAlphaComponent(0.04)).setFill()
        let side = min(bounds.width, bounds.height)
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)).fill()
    }
}
