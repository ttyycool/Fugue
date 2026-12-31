import AppKit
import SwiftUI

struct SidebarResizeHandle: NSViewRepresentable {
    let model: WorkspaceModel
    func makeNSView(context: Context) -> SidebarResizeView { SidebarResizeView(model: model) }
    func updateNSView(_ view: SidebarResizeView, context: Context) { view.validateDrag() }
}

/// Use window coordinates: this view moves with every width update.
final class SidebarResizeView: NSView {
    private weak var model: WorkspaceModel?
    private var revision: UInt64?
    private var style: WorkspaceTabStyle?
    private var keyMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var liveResizeHold: (hold: TerminalGridHold, token: UUID)?
    private(set) var dragging = false

    init(model: WorkspaceModel) {
        self.model = model
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize sidebar")
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: NSApp, queue: .main) { [weak self] _ in self?.endDrag() })
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        if let hold = liveResizeHold { hold.hold.endLiveResize(hold.token) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        observers.forEach(NotificationCenter.default.removeObserver)
    }
    private var eligible: Bool {
        guard let model, let window, window === model.window else { return false }
        return model.tabStyle.isSidebar && model.sidebarVisible &&
            model.chromeControlsAdmitted(style: model.tabStyle, revision: model.paneGeometryRevision)
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { eligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !eligible || super.isAccessibilityHidden() }
    override func resetCursorRects() { if eligible { addCursorRect(bounds, cursor: .resizeLeftRight) } }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { endDrag() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Scope focus loss to this window without making the handle first responder.
        observers.dropFirst().forEach(NotificationCenter.default.removeObserver)
        if observers.count > 1 { observers.removeSubrange(1...) }
        if let window {
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main) { [weak self] _ in self?.endDrag() })
        }
    }
    override func viewDidHide() { super.viewDidHide(); endDrag() }
    func validateDrag() {
        guard dragging else { return }
        if !eligible || model?.paneGeometryRevision != revision || model?.tabStyle != style { endDrag() }
    }
    private func endLiveResizeHold() {
        guard let hold = liveResizeHold else { return }
        liveResizeHold = nil
        hold.hold.endLiveResize(hold.token)
    }
    private func endDrag() {
        if dragging { model?.persistSidebarWidth() }
        dragging = false; revision = nil; style = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        endLiveResizeHold()
    }
    override func mouseDown(with event: NSEvent) {
        endDrag()
        guard eligible, event.window === window, let model else { return }
        dragging = true; revision = model.paneGeometryRevision; style = model.tabStyle
        if !model.smoothTerminalResizing {
            let hold = model.terminalGridHold
            liveResizeHold = (hold, hold.beginLiveResize())
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.dragging, event.window === self.window, event.keyCode == 53 else { return event }
            self.endDrag(); return nil
        }
    }
    override func mouseDragged(with event: NSEvent) {
        validateDrag()
        guard dragging, event.window === window, let model, let window else { return }
        let x = window.contentView?.convert(event.locationInWindow, from: nil).x ?? event.locationInWindow.x
        let width = style == .left ? x : (window.contentView?.bounds.width ?? 0) - x
        var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
        withTransaction(transaction) { _ = model.resizeSidebar(to: width, persist: false) }
        revision = model.paneGeometryRevision
        window.contentView?.layoutSubtreeIfNeeded()
    }
    override func mouseUp(with event: NSEvent) { mouseDragged(with: event); endDrag() }
    override func accessibilityValue() -> Any? { model?.sidebarWidth }
    override func accessibilityMinValue() -> Any? { TabSidebarGeometry.widthRange.lowerBound }
    override func accessibilityMaxValue() -> Any? { model?.maximumSidebarWidth }
    override func accessibilityPerformIncrement() -> Bool { adjustAccessibility(10) }
    override func accessibilityPerformDecrement() -> Bool { adjustAccessibility(-10) }
    private func adjustAccessibility(_ amount: CGFloat) -> Bool {
        guard eligible, let model else { return false }
        var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
        return withTransaction(transaction) { model.resizeSidebar(to: model.sidebarWidth + amount) }
    }
}
