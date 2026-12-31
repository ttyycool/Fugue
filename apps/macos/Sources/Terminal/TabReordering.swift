import AppKit
import Combine
import SwiftUI

/// Where releasing a dragged tab moves it, other than within its own session: a slot in another
/// session, or a new session of the window (`session` is nil; the space under the sidebar's list).
struct TabDropTarget: Equatable {
    let session: UUID?
    /// Position among that session's tabs.
    let index: Int
    static let newSession = TabDropTarget(session: nil, index: 0)
    /// How long the pointer rests on a collapsed session before it opens to show its slots.
    static let springLoadDelay: TimeInterval = 0.6
}

/// The slot a dragged tab would take (`WorkspaceSessionStore.tabDropTarget`), observed by the
/// views that mark it: the line between rows, the session's highlight, the New Session row.
final class TabDropIndicator: ObservableObject {
    @Published var target: TabDropTarget?
}

struct TabReorderState: Equatable {
    let token: UUID
    let tab: UUID
    let originalOrder: [UUID]
    let style: WorkspaceTabStyle
    let revision: UInt64
    let origin: NSPoint
    let frame: NSRect
    let slots: [NSRect]
    var point: NSPoint
    var order: [UUID]
    var dragging = false
    var settling = false
    var detaching = false
    /// Over a slot of another session: the tab leaves its strip as a capsule, not as a window card.
    var floating = false
    var nativePreview = false

    var vertical: Bool { style.isSidebar }
    var previewFrame: NSRect {
        frame.offsetBy(dx: vertical ? TabLiftGeometry.crossAxisOffset(point.x - origin.x, sidebar: true) : point.x - origin.x,
                       dy: vertical ? point.y - origin.y : TabLiftGeometry.crossAxisOffset(point.y - origin.y))
    }
    var translatedFrame: NSRect { frame.offsetBy(dx: point.x - origin.x, dy: point.y - origin.y) }
    /// How far the tab has been pulled away from its strip. Across the axis it is the
    /// pointer's offset; in the sidebar, Build 1853 also lifts a tab pulled along the
    /// axis past its session's first or last slot (probed: 65 pt stays, 75 pt lifts).
    func liftDistance(at point: NSPoint) -> CGFloat {
        let across = vertical ? point.x - origin.x : point.y - origin.y
        guard vertical, let first = slots.map(\.midY).min(), let last = slots.map(\.midY).max() else { return across }
        let center = frame.midY + point.y - origin.y
        return hypot(across, max(0, first - center, center - last))
    }
}

/// What the window's views draw from a tab drag (`WorkspaceView`): the order the strip shows,
/// which row is lifted, and the ghost while no native preview window stands in for it. The
/// pointer's position is in it only for that ghost: it changes on every pointer move, and the
/// window's content used to be rendered again on each one (tens of milliseconds per move with
/// ten sessions in the sidebar), which made dragging a tab lag.
struct TabReorderPresentation: Equatable {
    let tab: UUID
    let style: WorkspaceTabStyle
    let revision: UInt64
    let originalOrder: [UUID]
    let order: [UUID]
    let dragging: Bool
    let settling: Bool
    /// Where the views draw the lifted tab; nil while a native preview window shows it.
    let ghostFrame: NSRect?

    init(_ state: TabReorderState) {
        tab = state.tab; style = state.style; revision = state.revision
        originalOrder = state.originalOrder; order = state.order
        dragging = state.dragging; settling = state.settling
        ghostFrame = state.dragging && !state.nativePreview ? state.previewFrame : nil
    }

    func displayOrder(_ shown: [UUID]) -> [UUID] {
        guard dragging, Set(shown) == Set(originalOrder), shown.count == originalOrder.count else { return shown }
        return order
    }
}

/// The model's order changes only on a valid release. Preview and cancellation
/// never replace tabs, terminal views, input documents or PTYs.
final class TabReorderController: ObservableObject {
    /// The drag as the input follows it, the pointer included. Not published: views observe
    /// `presentation`, which changes only when what they draw does.
    private(set) var state: TabReorderState? {
        didSet {
            let next = state.map(TabReorderPresentation.init)
            if next != presentation { presentation = next }
        }
    }
    @Published private(set) var presentation: TabReorderPresentation?
    @Published private(set) var hoveredTab: UUID?
    func hover(_ tab: UUID?) { if hoveredTab != tab { hoveredTab = tab } }
    func nativePreview(_ visible: Bool) {
        guard var value = state, value.nativePreview != visible else { return }
        value.nativePreview = visible; state = value
    }
    static let threshold: CGFloat = 5
    var moving: Bool { state?.dragging == true }
    func displayOrder(_ order: [UUID]) -> [UUID] { presentation?.displayOrder(order) ?? order }
    func press(tab: UUID, order: [UUID], frames: [UUID: NSRect], point: NSPoint, style: WorkspaceTabStyle, revision: UInt64) -> Bool {
        guard Set(order).count == order.count, order.contains(tab), let frame = frames[tab],
              frame.width > 0, frame.height > 0, order.allSatisfy({ frames[$0] != nil }) else { return false }
        state = TabReorderState(token: UUID(), tab: tab, originalOrder: order, style: style, revision: revision,
            origin: point, frame: frame, slots: order.compactMap { frames[$0] }, point: point, order: order)
        return true
    }
    func move(to point: NSPoint, detaching: Bool = false, floating: Bool = false) {
        guard var value = state, !value.settling else { return }
        value.point = point
        if !value.dragging, hypot(point.x - value.origin.x, point.y - value.origin.y) < Self.threshold { return }
        value.dragging = true
        value.detaching = detaching && !floating
        value.floating = floating
        if detaching || floating { value.order = value.originalOrder; state = value; return }
        let center = value.vertical ? value.previewFrame.midY : value.previewFrame.midX
        let centers = value.slots.map { value.vertical ? $0.midY : $0.midX }
        guard var index = value.order.firstIndex(of: value.tab), centers.indices.contains(index) else {
            clear()
            return
        }
        // Midpoints between neighbouring slots retain the grip when reversing direction.
        while index + 1 < centers.count, center > (centers[index] + centers[index + 1]) / 2 { index += 1 }
        while index > 0, center < (centers[index] + centers[index - 1]) / 2 { index -= 1 }
        var order = value.originalOrder.filter { $0 != value.tab }
        order.insert(value.tab, at: min(index, order.count))
        value.order = order
        state = value
    }
    func settle(cancelled: Bool, duration: TimeInterval) {
        guard var value = state else { return }
        guard value.dragging else { clear(); return }
        value.order = cancelled ? value.originalOrder : value.order
        guard let index = value.order.firstIndex(of: value.tab), value.slots.indices.contains(index) else {
            clear()
            return
        }
        let target = value.slots[index]
        value.point = NSPoint(x: value.origin.x + target.minX - value.frame.minX,
                              y: value.origin.y + target.minY - value.frame.minY)
        value.settling = true
        value.detaching = false
        value.floating = false
        state = value
        let token = value.token
        if duration <= 0 { clear(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            if self?.state?.token == token { self?.clear() }
        }
    }
    func clear() { if state != nil { state = nil } }
    func setStateForTesting(_ next: TabReorderState?) { state = next }
}

extension WorkspaceModel {
    @discardableResult func applyTabOrder(_ order: [UUID]) -> Bool { reorderTabs(order) }
}

/// A mouse-down the tab strip's event monitor has acted on and still hands to AppKit, so the
/// click activates an inactive Fugue (see `TabReorderInput.startMonitoring`). The strip's views
/// let it pass instead of starting a press of their own.
enum TabStripHandledPress {
    private static var marked: (type: NSEvent.EventType, window: Int, number: Int, timestamp: TimeInterval)?

    static func mark(_ event: NSEvent) {
        marked = (event.type, event.windowNumber, event.eventNumber, event.timestamp)
    }

    /// True, once, for the marked event.
    static func take(_ event: NSEvent) -> Bool {
        guard let marked, marked.type == event.type, marked.window == event.windowNumber,
              marked.number == event.eventNumber, marked.timestamp == event.timestamp else { return false }
        self.marked = nil
        return true
    }
}

/// Native event monitors select on press, before SwiftUI Button tracking.
/// Close, modified clicks and right-click menus retain their existing routes.
final class TabReorderInput {
    private weak var strip: NativeTabStripView?
    private weak var model: WorkspaceModel?
    private var style: WorkspaceTabStyle = .above
    private var revision: UInt64 = 0
    private var capture: UUID?
    private var hoveringTab = false
    private var monitor: Any?
    private var interruption: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var pressLocation = NSPoint.zero
    private var sessionPressLocation = NSPoint.zero
    private var lastPoint = NSPoint.zero
    private var lastTick = 0.0
    private var tearoffPreview: TabTearoffPreview?
    /// The slot under the pointer, published to the window that owns it so its strip can show it.
    private var drop: (store: WorkspaceSessionStore, target: TabDropTarget)?
    private var springLoad: Timer?
    private weak var retiringPreview: TabTearoffPreview?
    private var middleClickTab: UUID?
    private var clickOnlySelection = false
    /// A press on a session header: a click collapses the session, a drag reorders sessions.
    private var sessionPress: UUID?
    /// A press on another session's tab: select it and pick it up in one gesture,
    /// so the drag starts once this strip shows that session.
    private var pendingPress: (tab: UUID, location: NSPoint)?
    let hoverCard = TabHoverCardController()
    /// Where the pointer is in `window`, or nil when it is not over that window (another
    /// window covers the spot, or the window is hidden). Tests stand in for the pointer.
    static var pointerInWindow: (NSWindow) -> NSPoint? = { window in
        guard window.isVisible, window.alphaValue > 0,
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return nil }
        return window.mouseLocationOutsideOfEventStream
    }
    /// A window point on no strip, for a pointer that is not over the strip's window.
    private static let offWindow = NSPoint(x: -1_000_000, y: -1_000_000)
    var tearoffPreviewFrame: NSRect? { tearoffPreview?.frame }
    var tearoffPreviewWindowNumber: Int? { tearoffPreview?.windowNumber }
    var tearoffExpansion: Double? { tearoffPreview?.expansionProgress }

    init(strip: NativeTabStripView) { self.strip = strip }
    deinit { stopMonitoring() }
    func configure(model: WorkspaceModel?, style: WorkspaceTabStyle, revision: UInt64) {
        self.model = model; self.style = style; self.revision = revision
        if let state = model?.tabDragging.state, let model,
           state.style != model.tabStyle || state.revision != model.paneGeometryRevision ||
            Set(state.originalOrder) != Set(model.tabs.map(\.id)) ||
            (!state.settling && state.originalOrder != model.tabs.map(\.id)) {
            model.tabDragging.clear(); abort()
        }
        if capture != nil, !validCapture { abort() }
        if model?.tabDragging.state == nil { dismissTearoffPreview(includingRetirement: false) }
        if model != nil, strip?.window != nil, monitor == nil { startMonitoring() }
        if model == nil { abort(); stopMonitoring() }
        else { geometryChanged() }
    }
    func attach() {
        abort(); stopMonitoring()
        if model != nil, strip?.window != nil { startMonitoring() }
    }
    func detach() { abort(); stopMonitoring() }
    private var admitted: Bool {
        guard let strip, let model, let window = strip.window, window === model.window,
              !strip.isHiddenOrHasHiddenAncestor, strip.hasVisibleEffectiveAlpha else { return false }
        return model.tabControlsAdmitted(style: style, revision: revision)
    }
    /// Horizontal tabs stay interactive enough to dismiss an open Activity popover on click
    /// without surrendering the titlebar band to WindowServer window dragging.
    private var admittedForActivityPopoverDismissal: Bool {
        guard let strip, let model, model.showActivity, !style.isSidebar,
              let window = strip.window, window === model.window,
              !strip.isHiddenOrHasHiddenAncestor else { return false }
        return model.tabControlsAdmitted(style: style, revision: revision, allowActivityPopover: true)
    }
    /// Session headers only need the chrome to take input, read at the model's current layout.
    private var headerAdmitted: Bool {
        guard let strip, let model, let window = strip.window, window === model.window, strip.vertical,
              !strip.isHiddenOrHasHiddenAncestor, model.sidebarVisible else { return false }
        return model.chromeControlsAdmitted(style: style, revision: model.paneGeometryRevision)
    }
    private var validCapture: Bool {
        guard admitted, let state = model?.tabDragging.state else { return false }
        return state.token == capture && state.style == style && state.revision == revision &&
            (state.settling || model?.tabs.map(\.id) == state.originalOrder)
    }
    private func startMonitoring() {
        // Hover over the tab strip is delivered by `NativeTabStripView`'s view-scoped
        // `NSTrackingArea` (`mouseEntered`/`mouseMoved`/`mouseExited`), so keep `.mouseMoved`
        // out of the window-wide local event monitor to avoid waking on every terminal pointer move.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .otherMouseDown, .otherMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return event }
            let handled = self.handle(event)
            if handled,
               (event.type == .leftMouseDown || event.type == .otherMouseDown),
               let window = self.strip?.window as? WorkspaceWindow,
               event.window === window {
                // A click into an inactive Fugue must still reach NSWindow, whose mouse-down
                // handling (WorkspaceWindow.sendEvent, then AppKit's) activates the app at once.
                // Returning nil and calling NSApp.activate here lost the activation whenever the
                // button came up before it landed, which a tab switch (layout and focus work in
                // `handle`) made likely: Fugue came to the front but stayed inactive, and no key
                // press reached a terminal until the user switched away and back. `handle` has
                // acted on the press; the strip's views let it pass.
                if !TerminalView.appIsActive() {
                    if NSApp.activationPolicy() != .regular, !window.isKeyWindow, window.isVisible {
                        window.makeKeyAndOrderFront(nil)
                    }
                    TabStripHandledPress.mark(event)
                    return event
                }
                // Fugue is active. Returning nil from an AppKit local event monitor bypasses
                // NSWindow._handleMouseDownEvent, so make the clicked WorkspaceWindow key and sync
                // focus here.
                if !window.isKeyWindow, NSApp.activationPolicy() == .regular || window.isVisible {
                    window.makeKeyAndOrderFront(nil)
                }
                if window.isKeyWindow {
                    window.model.updateWindowActivity(active: true)
                }
            }
            return handled ? nil : event
        }
        // A menu or a focus change can swallow the exit; the row's Close follows the pointer.
        interruption = HoverInterruptionCenter.shared.reset.sink { [weak self] in self?.reconcileHover() }
        for (name, object) in [(NSApplication.didResignActiveNotification, NSApp as AnyObject?),
                               (NSWindow.didResignKeyNotification, strip?.window as AnyObject?),
                               (NSWindow.didMoveNotification, strip?.window as AnyObject?),
                               (NSWindow.didResizeNotification, strip?.window as AnyObject?),
                               (NSWindow.willCloseNotification, strip?.window as AnyObject?),
                               (NSWindow.didMiniaturizeNotification, strip?.window as AnyObject?)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in self?.abort() })
        }
    }
    private func stopMonitoring() {
        interruption = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        timer?.invalidate(); timer = nil
        middleClickTab = nil
        hoverCard.dismissImmediately()
        releaseWindowMovement()
    }
    private func reserveWindowMovement(_ window: NSWindow) { WindowMovementReservation.reserve(window, by: self) }
    private func releaseWindowMovement() { WindowMovementReservation.release(by: self) }
    func abort() {
        publishDrop(nil)
        clickOnlySelection = false
        pendingPress = nil
        endSessionPress()
        dismissTearoffPreview()
        middleClickTab = nil
        hoverCard.dismissImmediately()
        if capture == model?.tabDragging.state?.token { model?.tabDragging.clear() }
        capture = nil; timer?.invalidate(); timer = nil; releaseWindowMovement()
    }
    func exitHover() { reconcileHover() }
    /// AppKit can end every tracking area's hover in the window although the pointer never
    /// moved, around a click that selects a row. Hover follows where the pointer is.
    func reconcileHover() {
        guard capture == nil, !clickOnlySelection else { return }
        if let strip, let window = strip.window, let point = Self.pointerInWindow(window),
           strip.contentView.bounds.contains(strip.contentView.convert(point, from: nil)) {
            hover(at: point, allowsHoverCard: PaneHeaderButton.appIsActive(), allowNewHoverCard: false)
            return
        }
        hoveringTab = false
        if model?.tabDragging.moving != true { model?.tabDragging.hover(nil) }
        hoverCard.updateHover(tabID: nil, screenRect: .zero, style: style, window: strip?.window, model: model ?? strip?.contextModel)
        releaseWindowMovement()
    }
    func geometryChanged() {
        guard capture == nil, !clickOnlySelection else { return }
        if let window = strip?.window, window.isVisible {
            // Layout updates can retarget or dismiss an active hover card, but must not arm a
            // brand-new hover card timer under a stationary pointer.
            hover(at: Self.pointerInWindow(window) ?? Self.offWindow, allowsHoverCard: PaneHeaderButton.appIsActive(), allowNewHoverCard: false)
        }
        else { hoveringTab = false; model?.tabDragging.hover(nil); hoverCard.dismissImmediately(); releaseWindowMovement() }
    }
    func hover(at point: NSPoint, allowsHoverCard: Bool = true, allowNewHoverCard: Bool = true) {
        guard let strip, let window = strip.window else { return }
        if model == nil {
            // A filtered or Activity sidebar does not reorder, but Build 1758 still
            // shows the tab card under the pointer.
            guard allowsHoverCard, let context = strip.contextModel, window === context.window,
                  !strip.isHiddenOrHasHiddenAncestor, strip.hasVisibleEffectiveAlpha,
                  context.tabControlsAdmitted(style: style, revision: revision),
                  strip.contentView.bounds.contains(strip.contentView.convert(point, from: nil)),
                  let tab = strip.tab(at: strip.documentPoint(point)),
                  strip.tabCloseFrames[tab]?.contains(strip.documentPoint(point)) != true,
                  (allowNewHoverCard || hoverCard.presentedTabID != nil || hoverCard.hoveredTabID == tab),
                  let frame = strip.tabFrames[tab], let screen = screenRect(frame, in: strip) else {
                hoverCard.updateHover(tabID: nil, screenRect: .zero, style: style, window: window, model: strip.contextModel)
                return
            }
            let owner = strip.tabSessionIDs[tab].flatMap { context.sessionStore.session(for: $0) } ?? context
            hoverCard.updateHover(tabID: tab, screenRect: screen, style: style, window: window, model: owner)
            return
        }
        let insideBounds = strip.contentView.bounds.contains(strip.contentView.convert(point, from: nil))
        let inside = admitted && insideBounds
        let docPoint = strip.documentPoint(point)
        let tab = inside ? strip.tab(at: docPoint) : nil
        let overPopoverDismissTab = !inside && admittedForActivityPopoverDismissal && insideBounds && strip.tab(at: docPoint) != nil
        hoveringTab = tab != nil || overPopoverDismissTab
        if model?.tabDragging.moving != true { model?.tabDragging.hover(tab) }
        // Build 1758 folds the tab card while the pointer is on the row's Close button.
        let overClose = tab.flatMap { strip.tabCloseFrames[$0] }?.contains(docPoint) == true
        let canUpdateCard = tab.map { allowNewHoverCard || hoverCard.presentedTabID != nil || hoverCard.hoveredTabID == $0 } ?? false
        if capture == nil, allowsHoverCard, canUpdateCard, !overClose, let tab, let frame = strip.tabFrames[tab], let screen = screenRect(frame, in: strip) {
            let ownerModel = strip.tabSessionIDs[tab].flatMap { model?.sessionStore.session(for: $0) } ?? model
            hoverCard.updateHover(tabID: tab, screenRect: screen, style: style, window: window, model: ownerModel)
        } else {
            hoverCard.updateHover(tabID: nil, screenRect: .zero, style: style, window: window, model: model)
        }
        if capture != nil || clickOnlySelection || hoveringTab { reserveWindowMovement(window) }
        else { releaseWindowMovement() }
    }
    @discardableResult func handle(_ event: NSEvent) -> Bool {
        guard let strip, event.window === strip.window else { return false }
        if event.type == .mouseMoved { hover(at: event.locationInWindow, allowsHoverCard: PaneHeaderButton.appIsActive()); return false }
        if (event.type == .leftMouseDown || (event.type == .otherMouseDown && event.buttonNumber == 2)),
           let workspaceWindow = strip.window as? WorkspaceWindow,
           workspaceWindow.attachedSheet == nil, NSApp.modalWindow == nil,
           let activeModel = strip.contextModel ?? model,
           activeModel.window === workspaceWindow,
           activeModel.settingsBlocksInput,
           strip.contentView.bounds.contains(strip.contentView.convert(event.locationInWindow, from: nil)) {
            activeModel.clearSettingsInputBlock()
        }
        if event.type == .otherMouseDown, event.buttonNumber == 2 {
            if let activeModel = strip.contextModel ?? model, activeModel.isInlineRenamingSession,
               !activeModel.isPointInsideSidebarSessionRenameField(windowPoint: event.locationInWindow) {
                activeModel.commitInlineSessionRename(restoringTerminalFocus: false)
            }
            return strip.beginMiddleClick(at: event.locationInWindow)
        }
        if event.type == .otherMouseUp, event.buttonNumber == 2 {
            return strip.completeMiddleClick(at: event.locationInWindow)
        }
        if event.type == .keyDown {
            hoverCard.dismissImmediately()
            guard capture != nil, event.keyCode == 53 else { return false }
            finish(cancelled: true); return true
        }
        if event.type == .leftMouseDown,
           strip.contentView.bounds.contains(strip.contentView.convert(event.locationInWindow, from: nil)),
           let activeModel = strip.contextModel ?? model, activeModel.isInlineRenamingSession {
            let docPoint = strip.documentPoint(event.locationInWindow)
            let insideField = activeModel.isPointInsideSidebarSessionRenameField(windowPoint: event.locationInWindow)
            let insideEditedHeader: Bool = {
                guard let editID = activeModel.sessionStore.editingSessionID,
                      let editHeader = strip.sessionHeaderFrames[editID] else { return false }
                return editHeader.contains(docPoint) && docPoint.x < editHeader.maxX - SidebarGroupHeaderGeometry.trailingControlsWidth
            }()
            if insideField || insideEditedHeader {
                return false
            }
            activeModel.commitInlineSessionRename(restoringTerminalFocus: true)
        }
        if clickOnlySelection {
            switch event.type {
            case .leftMouseDragged:
                return true
            case .leftMouseUp:
                clickOnlySelection = false
                if strip.window != nil {
                    hover(at: event.locationInWindow, allowsHoverCard: PaneHeaderButton.appIsActive())
                } else {
                    releaseWindowMovement()
                }
                return true
            default:
                break
            }
        }
        if sessionPress != nil, let result = handleSessionPress(event) { return result }
        // Session names stay live when every session is collapsed (tab controls are not),
        // so a second click, or a double-click, can expand what the first collapsed.
        if event.type == .leftMouseDown, headerAdmitted,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           strip.contentView.bounds.contains(strip.contentView.convert(event.locationInWindow, from: nil)) {
            let point = strip.documentPoint(event.locationInWindow)
            if strip.tab(at: point) == nil, beginSessionPress(at: point, event: event) { hoverCard.dismissImmediately(); return true }
        }
        if event.type == .leftMouseDown {
            hoverCard.dismissImmediately()
            let dismissingPopover = !admitted && admittedForActivityPopoverDismissal
            guard (admitted || dismissingPopover),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  strip.contentView.bounds.contains(strip.contentView.convert(event.locationInWindow, from: nil)),
                  let model else { return false }
            let point = strip.documentPoint(event.locationInWindow)
            guard !strip.tabCloseFrames.values.contains(where: { $0.insetBy(dx: -3, dy: -4).contains(point) }) else {
                if dismissingPopover { model.showActivity = false }
                return false
            }
            guard let tab = strip.tab(at: point) else {
                return dismissingPopover ? false : beginSessionPress(at: point, event: event)
            }
            abort()
            if dismissingPopover || (style.isSidebar && model.isSidebarActivityTransitioning) {
                if dismissingPopover { model.showActivity = false }
                selectTabImmediately(tab, in: model, strip: strip)
                clickOnlySelection = true
                if let window = strip.window { reserveWindowMovement(window) }
                return true
            }
            if let ownerID = strip.tabSessionIDs[tab], ownerID != model.controlID {
                model.selectTabInSession(sessionID: ownerID, tabID: tab)
                pendingPress = (tab, event.locationInWindow)
                if let window = strip.window { reserveWindowMovement(window) }
                return true
            }
            return pressTab(tab, at: event.locationInWindow)
        }
        if let pending = pendingPress, capture == nil {
            switch event.type {
            case .leftMouseUp:
                pendingPress = nil
                if hoveringTab, let window = strip.window { reserveWindowMovement(window) } else { releaseWindowMovement() }
                return true
            case .leftMouseDragged:
                guard hypot(event.locationInWindow.x - pending.location.x,
                            event.locationInWindow.y - pending.location.y) >= TabReorderController.threshold else { return true }
                guard let model, model.tabs.contains(where: { $0.id == pending.tab }),
                      strip.tabSessionIDs[pending.tab].map({ $0 == model.controlID }) ?? true else { return true }
                pendingPress = nil
                guard pressTab(pending.tab, at: pending.location) else { return true }
            default: break
            }
        }
        guard capture != nil else { return false }
        guard validCapture else { abort(); return true }
        lastPoint = event.locationInWindow
        if event.type == .leftMouseDragged {
            if model?.tabDragging.state?.dragging != true {
                guard hypot(lastPoint.x - pressLocation.x, lastPoint.y - pressLocation.y) >= TabReorderController.threshold else {
                    return true
                }
                reanchorPressIfNeeded()
            }
            updateDrag()
            if capture != nil { startAutoscroll() }
            strip.window?.contentView?.layoutSubtreeIfNeeded(); return true
        }
        if event.type == .leftMouseUp {
            guard model?.tabDragging.state?.dragging == true else {
                finish(cancelled: false)
                return true
            }
            updateDrag()
            if let model, let state = model.tabDragging.state, state.dragging, let drop {
                // Release capture first, as for a tear-off: the move may close this strip's session.
                abort()
                if let session = drop.target.session {
                    if let destination = drop.store.session(for: session), !destination.isClosed,
                       model.moveTab(state.tab, to: destination, at: drop.target.index) { destination.selectSession(destination.controlID) }
                } else if let host = drop.store.sessions.first(where: { !$0.isClosed }) {
                    model.moveTabToNewSession(state.tab, in: host)
                }
                return true
            }
            if let model, let state = model.tabDragging.state, state.dragging, state.detaching,
               let window = strip.window, let preview = tearoffPreview {
                let card = preview.targetCardFrame
                let placement = TabPresentationPlacement(pointer: NSPoint(x: card.midX, y: card.midY),
                    sourceSize: window.frame.size, previewHeight: preview.cardSize.height)
                // Release capture before the destination becomes key: resign-key
                // notifications must not cancel a partially committed handoff.
                tearoffPreview = nil; abort()
                if let destination = model.tearOffTab(state.tab, placement: placement) { retiringPreview = preview; preview.retireAfterPresentation(in: destination) }
                else { preview.close() }
                return true
            }
            let point = strip.documentPoint(lastPoint), state = model?.tabDragging.state
            let cross = state.map { $0.liftDistance(at: point) } ?? .infinity
            let position = strip.contentView.convert(lastPoint, from: nil), bounds = strip.contentView.bounds
            let alongAxis = style.isSidebar ? position.y >= bounds.minY && position.y < bounds.maxY : position.x >= bounds.minX && position.x < bounds.maxX
            let inside = !TabLiftGeometry.detaches(at: cross, style: style) && alongAxis
            finish(cancelled: !inside); return true
        }
        return false
    }
    private func selectTabImmediately(_ tab: UUID, in model: WorkspaceModel, strip: NativeTabStripView) {
        if let ownerID = strip.tabSessionIDs[tab], ownerID != model.controlID {
            model.selectTabInSession(sessionID: ownerID, tabID: tab)
        } else if model.selectedTab != tab {
            model.selectTab(tab)
        } else {
            model.restoreTerminalFocusIfUnfocused()
        }
    }
    private func reanchorPressIfNeeded() {
        guard let strip, let model, let state = model.tabDragging.state, !state.dragging else { return }
        let currentOrigin = strip.documentPoint(pressLocation)
        let currentFrames = strip.tabFrames
        let expectedSlots = state.originalOrder.compactMap { currentFrames[$0] }
        guard hypot(currentOrigin.x - state.origin.x, currentOrigin.y - state.origin.y) > 0.01 ||
              currentFrames[state.tab] != state.frame ||
              expectedSlots != state.slots else { return }
        if model.tabDragging.press(tab: state.tab, order: model.tabs.map(\.id), frames: currentFrames,
                                   point: currentOrigin, style: style, revision: revision) {
            capture = model.tabDragging.state?.token
        }
    }
    private func pressTab(_ tab: UUID, at location: NSPoint) -> Bool {
        guard let strip, let model, admitted else { return false }
        guard model.tabDragging.press(tab: tab, order: model.tabs.map(\.id), frames: strip.tabFrames,
            point: strip.documentPoint(location), style: style, revision: revision) else { return false }
        capture = model.tabDragging.state?.token; pressLocation = location; lastPoint = location
        if let window = strip.window { reserveWindowMovement(window) }
        if model.selectedTab != tab { model.selectTab(tab) }
        else { model.restoreTerminalFocusIfUnfocused() }
        return true
    }
    /// Baseline: the session name (not its New Tab / Collapse buttons) is both a
    /// collapse toggle and the handle that reorders sessions.
    private func beginSessionPress(at point: NSPoint, event: NSEvent) -> Bool {
        guard let strip, let model, strip.vertical, capture == nil,
              let (session, header) = strip.sessionHeaderFrames.first(where: { $0.value.contains(point) }),
              point.x < header.maxX - SidebarGroupHeaderGeometry.trailingControlsWidth,
              !editingText(in: header, session: session, strip: strip, event: event) else { return false }
        abort()
        let frames = strip.sessionGroupFrames
        let order = frames.sorted { $0.value.minY < $1.value.minY }.map(\.key)
        model.sessionDragging.press(session: session, order: order, frames: frames, at: point)
        sessionPress = session; sessionPressLocation = event.locationInWindow; lastPoint = event.locationInWindow
        if let window = strip.window { reserveWindowMovement(window) }
        return true
    }
    /// An inline rename keeps its clicks.
    private func editingText(in header: NSRect, session: UUID, strip: NativeTabStripView, event: NSEvent) -> Bool {
        if (strip.contextModel ?? model)?.sessionStore.editingSessionID == session { return true }
        guard let editor = strip.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              editor.isDescendant(of: strip) else { return false }
        return strip.documentRect(fromWindow: editor.convert(editor.bounds, to: nil)).intersects(header)
    }
    private func handleSessionPress(_ event: NSEvent) -> Bool? {
        guard let session = sessionPress, let strip else { return nil }
        guard let model, headerAdmitted, model.sessionDragging.state?.session == session else { endSessionPress(); return nil }
        switch event.type {
        case .leftMouseDragged:
            lastPoint = event.locationInWindow
            guard !model.isSidebarActivityTransitioning else { return true }
            if model.sessionDragging.state?.dragging != true,
               hypot(lastPoint.x - sessionPressLocation.x, lastPoint.y - sessionPressLocation.y) < SessionDragGeometry.threshold {
                return true
            }
            if model.sessionDragging.move(to: strip.documentPoint(lastPoint), at: event.timestamp) { startSessionAutoscroll() }
            return true
        case .leftMouseUp:
            let state = model.sessionDragging.state
            if state?.dragging == true, let state {
                if state.order != state.originalOrder { model.applySessionOrder(state.order) }
            } else {
                model.toggleSessionCollapsed(session); model.restoreTerminalFocus()
            }
            endSessionPress(animated: true)
            return true
        default:
            return nil
        }
    }
    private func endSessionPress(animated: Bool = false) {
        guard sessionPress != nil else { return }
        sessionPress = nil
        timer?.invalidate(); timer = nil
        if let model {
            let animation = model.animationStyle.animation(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            if animated, let animation { withAnimation(animation) { model.sessionDragging.end() } }
            else { model.sessionDragging.end() }
        }
        if hoveringTab, let window = strip?.window { reserveWindowMovement(window) } else { releaseWindowMovement() }
    }
    private func finish(cancelled: Bool) {
        publishDrop(nil)
        guard validCapture, let model, let state = model.tabDragging.state else { abort(); return }
        timer?.invalidate(); timer = nil
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let spring = model.animationStyle.spring(reduceMotion: reduce)
        let duration = spring?.settlingDuration(target: 1, epsilon: 0.001) ?? 0
        let targetOrder = cancelled ? state.originalOrder : state.order
        guard let index = targetOrder.firstIndex(of: state.tab), state.slots.indices.contains(index) else {
            abort()
            return
        }
        if let strip, let target = screenRect(state.slots[index], in: strip) {
            retiringPreview = tearoffPreview
            tearoffPreview?.settle(to: target, duration: duration)
            tearoffPreview = nil
        } else { dismissTearoffPreview() }
        model.tabDragging.settle(cancelled: cancelled, duration: duration)
        if state.dragging, !cancelled { _ = model.applyTabOrder(state.order) }
        capture = nil
        if hoveringTab, let window = strip?.window { reserveWindowMovement(window) } else { releaseWindowMovement() }
    }
    func documentScrolled() {
        guard validCapture, model?.tabDragging.state?.dragging == true, model?.tabDragging.state?.settling == false else { return }
        updateDrag()
    }
    private func updateDrag() {
        guard let strip, let model else { return }
        guard let initial = model.tabDragging.state else { return }
        let point = strip.documentPoint(lastPoint)
        let distance = initial.liftDistance(at: point)
        let viewportPoint = strip.contentView.convert(lastPoint, from: nil), bounds = strip.contentView.bounds
        let beyondAxis = initial.vertical ? viewportPoint.y < bounds.minY || viewportPoint.y >= bounds.maxY :
            viewportPoint.x < bounds.minX || viewportPoint.x >= bounds.maxX
        let outside = TabLiftGeometry.detaches(at: distance, style: style) || beyondAxis
        // A slot of another session wins over pulling the tab out into a window.
        let target = initial.dragging || hypot(lastPoint.x - pressLocation.x, lastPoint.y - pressLocation.y) >= TabReorderController.threshold
            ? dropTarget(moving: initial.tab, from: model) : nil
        publishDrop(target)
        let detaching = target == nil && outside && model.canTearOffTab(initial.tab)
        model.tabDragging.move(to: point, detaching: detaching, floating: target != nil)
        guard let state = model.tabDragging.state else {
            abort()
            return
        }
        guard state.dragging, let window = strip.window,
              let capsule = screenRect(state.previewFrame, in: strip), let translated = screenRect(state.translatedFrame, in: strip) else { return }
        if tearoffPreview == nil { tearoffPreview = TabTearoffPreview(model: model, source: window, capsule: capsule) }
        model.tabDragging.nativePreview(tearoffPreview != nil)
        // Over another session the capsule stays under the pointer; the strip's elastic pull is for its own rows.
        tearoffPreview?.follow(capsule: state.floating ? translated : capsule, cardCenter: NSPoint(x: translated.midX, y: translated.midY), detaching: detaching)
    }
    /// The slot under the pointer in the frontmost Fugue window there, or nil over the tab's own
    /// session, over anything that is not a tab strip, or over a strip that takes no tab input.
    private func dropTarget(moving tab: UUID, from source: WorkspaceModel) -> (store: WorkspaceSessionStore, target: TabDropTarget)? {
        guard let window = strip?.window else { return nil }
        let screen = window.convertPoint(toScreen: lastPoint)
        guard let front = (NSApp?.orderedWindows ?? []).first(where: { ($0 as? WorkspaceWindow)?.isVisible == true && $0.frame.contains(screen) }) as? WorkspaceWindow,
              let root = front.contentView else { return nil }
        let local = front.convertPoint(fromScreen: screen)
        // The window's strips in view order, the first that gives a slot. Searched without
        // collecting them (this runs on every pointer move, and listing every strip of the
        // window's view tree each time was a tenth of a move's cost); nothing under a hidden
        // view can be a visible strip.
        func slot(under view: NSView) -> (store: WorkspaceSessionStore, target: TabDropTarget)? {
            guard !view.isHidden else { return nil }
            if let candidate = view as? NativeTabStripView {
                guard !candidate.isHiddenOrHasHiddenAncestor,
                      candidate.contentView.bounds.contains(candidate.contentView.convert(local, from: nil)) else { return nil }
                return candidate.tabInput.dropTarget(at: candidate.documentPoint(local), moving: tab, from: source)
            }
            for subview in view.subviews {
                if let found = slot(under: subview) { return found }
            }
            return nil
        }
        return slot(under: root)
    }
    /// The slot a tab from `source` would take at this point of this strip's document.
    func dropTarget(at point: NSPoint, moving tab: UUID, from source: WorkspaceModel) -> (store: WorkspaceSessionStore, target: TabDropTarget)? {
        guard admitted, let strip, let model, !model.isClosed else { return nil }
        let store = model.sessionStore
        if strip.vertical {
            let gap = SessionDragGeometry.gap / 2
            guard let session = strip.sessionGroupFrames.first(where: { $0.value.insetBy(dx: 0, dy: -gap).contains(point) })?.key else {
                // Under the last session: a new session of this window. From this window that needs
                // a tab to leave behind, or the session would only be renamed.
                guard let bottom = strip.sessionGroupFrames.values.map(\.maxY).max(), point.y > bottom + gap,
                      source.sessionStore !== store || source.tabs.count > 1 else { return nil }
                return (store, .newSession)
            }
            guard session != source.controlID, let owner = store.session(for: session), !owner.isClosed else { return nil }
            let rows = owner.tabs.compactMap { strip.tabSessionIDs[$0.id] == session ? strip.tabFrames[$0.id] : nil }
            let index = model.isSessionCollapsed(session) || rows.count != owner.tabs.count ? owner.tabs.count
                : rows.filter { $0.midY < point.y }.count
            return (store, TabDropTarget(session: session, index: index))
        }
        // An Above strip shows one session: its window's current one.
        guard model !== source else { return nil }
        let rows = model.tabs.compactMap { strip.tabFrames[$0.id] }
        guard rows.count == model.tabs.count else { return nil }
        return (store, TabDropTarget(session: model.controlID, index: rows.filter { $0.midX < point.x }.count))
    }
    private func publishDrop(_ next: (store: WorkspaceSessionStore, target: TabDropTarget)?) {
        if let drop, drop.store !== next?.store, drop.store.tabDropTarget != nil { drop.store.tabDropTarget = nil }
        if let next, next.store.tabDropTarget != next.target { next.store.tabDropTarget = next.target }
        let sameSession = drop?.store === next?.store && drop?.target.session == next?.target.session
        drop = next
        guard !sameSession || next == nil else { return }
        springLoad?.invalidate(); springLoad = nil
        // Resting on a collapsed session opens it, so the tab can be placed among its rows.
        guard let next, let session = next.target.session, next.store.isCollapsed(session) else { return }
        let timer = Timer(timeInterval: TabDropTarget.springLoadDelay, repeats: false) { [weak self, weak store = next.store] _ in
            guard let self, let store, self.drop?.store === store, self.drop?.target.session == session else { return }
            store.setCollapsed(false, for: session)
            store.session(for: session)?.sidebarGroupCollapsed = false
        }
        RunLoop.main.add(timer, forMode: .common); springLoad = timer
    }
    private func screenRect(_ rect: NSRect, in strip: NativeTabStripView) -> NSRect? {
        guard let window = strip.window else { return nil }
        var local = rect
        if !strip.host.isFlipped { local.origin.y = strip.host.bounds.height - rect.maxY }
        return window.convertToScreen(strip.host.convert(local, to: nil))
    }
    private func dismissTearoffPreview(includingRetirement: Bool = true) {
        tearoffPreview?.close(); tearoffPreview = nil
        if includingRetirement { retiringPreview?.close(); retiringPreview = nil }
    }
    /// Points per second to scroll while the pointer is within 30 pt of the strip's ends.
    private func edgeScrollVelocity(_ strip: NativeTabStripView) -> CGFloat {
        let point = strip.contentView.convert(lastPoint, from: nil), bounds = strip.contentView.bounds
        let coordinate = strip.vertical ? point.y - bounds.minY : point.x - bounds.minX
        let length = strip.vertical ? bounds.height : bounds.width
        let edge: CGFloat = 30
        return coordinate < edge ? -min(1, (edge - coordinate) / edge) * 420 :
            coordinate > length - edge ? min(1, (coordinate - length + edge) / edge) * 420 : 0
    }
    /// A lifted session scrolls a long sidebar the way a dragged tab does.
    private func startSessionAutoscroll() {
        guard timer == nil, model?.sessionDragging.lifted != nil else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.sessionAutoscroll() }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func sessionAutoscroll() {
        guard let strip, let model, sessionPress != nil, model.sessionDragging.lifted != nil else {
            timer?.invalidate(); timer = nil; return
        }
        let now = ProcessInfo.processInfo.systemUptime, elapsed = min(0.05, now - lastTick); lastTick = now
        let point = strip.contentView.convert(lastPoint, from: nil), bounds = strip.contentView.bounds
        let coordinate = strip.contentView.isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        let velocity = coordinate < 0 ? -SessionDragGeometry.autoscrollSpeed(overshoot: -coordinate) :
            SessionDragGeometry.autoscrollSpeed(overshoot: coordinate - bounds.height)
        guard velocity != 0 else { return }
        strip.scrollForTabDrag(velocity * elapsed)
        model.sessionDragging.move(to: strip.documentPoint(lastPoint))
    }
    private func startAutoscroll() {
        guard timer == nil, model?.tabDragging.moving == true else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.autoscroll() }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func autoscroll() {
        guard validCapture, let strip, model?.tabDragging.state?.settling == false else { abort(); return }
        if model?.tabDragging.state?.detaching == true { return }
        let now = ProcessInfo.processInfo.systemUptime, elapsed = min(0.05, now - lastTick); lastTick = now
        let velocity = edgeScrollVelocity(strip)
        if velocity != 0 {
            strip.scrollForTabDrag(velocity * elapsed)
            updateDrag()
            strip.window?.contentView?.layoutSubtreeIfNeeded()
        }
    }
}
