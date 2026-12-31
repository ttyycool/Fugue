import AppKit
import SwiftUI

struct PaneDockAnchor {
    let divider: UUID
    let axis: SplitAxis
    let ratio: Double
    let before: Bool
    let siblings: [UUID]
}

struct FloatingPaneGroup: Identifiable {
    /// A layer of a server-hosted tab keeps the server's layer id (`window.set_floating`).
    var id = UUID()
    var layout: PaneLayout
    // Window-local fractions of the floating canvas; resize/restyle never
    // accumulates rounding from the last painted frame.
    var unitFrame: NSRect
    /// A minimized layer keeps its panes running, bounds and stack position;
    /// it is simply not drawn and focus never rests in it.
    var minimized = false
    init(layout: PaneLayout, frame: NSRect, bounds: NSRect) {
        self.layout = layout
        unitFrame = FloatingGeometry.normalized(frame, in: bounds)
    }
}

extension PaneLayout {
    func dockAnchor(for pane: UUID) -> PaneDockAnchor? {
        guard case .split(let divider, let axis, let ratio, let first, let second) = self else { return nil }
        if first == .terminal(pane) {
            return PaneDockAnchor(divider: divider, axis: axis, ratio: ratio, before: true, siblings: second.panes)
        }
        if second == .terminal(pane) {
            return PaneDockAnchor(divider: divider, axis: axis, ratio: ratio, before: false, siblings: first.panes)
        }
        return first.dockAnchor(for: pane) ?? second.dockAnchor(for: pane)
    }

    func restoring(_ pane: UUID, anchor: PaneDockAnchor) -> PaneLayout? {
        let surviving = Set(anchor.siblings).intersection(panes)
        guard !surviving.isEmpty else { return nil }
        return inserting(pane, anchor: anchor, siblings: surviving)
    }

    private func inserting(_ pane: UUID, anchor: PaneDockAnchor, siblings: Set<UUID>) -> PaneLayout {
        if case .split(let id, let axis, let ratio, let first, let second) = self {
            if siblings.isSubset(of: Set(first.panes)) {
                return .split(id, axis, ratio, first.inserting(pane, anchor: anchor, siblings: siblings), second)
            }
            if siblings.isSubset(of: Set(second.panes)) {
                return .split(id, axis, ratio, first, second.inserting(pane, anchor: anchor, siblings: siblings))
            }
        }
        return .split(anchor.divider, anchor.axis, anchor.ratio,
                      anchor.before ? .terminal(pane) : self, anchor.before ? self : .terminal(pane))
    }
}

enum FloatingGeometry {
    static func bounds(in layout: NSRect, outerInset: CGFloat) -> NSRect {
        let inset = max(0, 4 - outerInset)
        return layout.insetBy(dx: min(inset, layout.width / 2), dy: min(inset, layout.height / 2))
    }
    static func normalized(_ frame: NSRect, in bounds: NSRect) -> NSRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return NSRect(x: (frame.minX - bounds.minX) / bounds.width,
                      y: (frame.minY - bounds.minY) / bounds.height,
                      width: frame.width / bounds.width, height: frame.height / bounds.height)
    }
    static func aligned(_ frame: NSRect, scale: CGFloat) -> NSRect {
        let scale = scale.isFinite ? max(1, scale) : 2
        let left = (frame.minX * scale).rounded() / scale, top = (frame.minY * scale).rounded() / scale
        let right = (frame.maxX * scale).rounded() / scale, bottom = (frame.maxY * scale).rounded() / scale
        return NSRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }
    static func resolved(_ unit: NSRect, in bounds: NSRect) -> NSRect {
        NSRect(x: bounds.minX + unit.minX * bounds.width, y: bounds.minY + unit.minY * bounds.height,
               width: unit.width * bounds.width, height: unit.height * bounds.height)
    }
    static func projected(_ unit: NSRect, in bounds: NSRect, minimum: NSSize, scale: CGFloat) -> NSRect {
        aligned(clamped(resolved(unit, in: bounds), in: bounds, minimum: minimum), scale: scale)
    }
    static func corners(for pane: NSRect, in group: NSRect) -> RectangleCornerRadii {
        let left = abs(pane.minX - group.minX) < 0.5, right = abs(pane.maxX - group.maxX) < 0.5
        let top = abs(pane.minY - group.minY) < 0.5, bottom = abs(pane.maxY - group.maxY) < 0.5
        return RectangleCornerRadii(topLeading: left && top ? 10 : 0,
            bottomLeading: left && bottom ? 10 : 0, bottomTrailing: right && bottom ? 10 : 0,
            topTrailing: right && top ? 10 : 0)
    }
    static func initial(source: NSRect, bounds: NSRect, minimum: NSSize) -> NSRect {
        let height = min(source.height, bounds.height * 0.6)
        return clamped(NSRect(x: source.minX, y: source.midY - height / 2,
                              width: source.width, height: height), in: bounds, minimum: minimum)
    }
    static func clamped(_ frame: NSRect, in bounds: NSRect, minimum: NSSize) -> NSRect {
        // A resize may cross zero; CGRect's standardized dimensions would grow it again.
        let width = min(bounds.width, max(minimum.width, frame.size.width))
        let height = min(bounds.height, max(minimum.height, frame.size.height))
        return NSRect(x: min(max(bounds.minX, frame.origin.x), bounds.maxX - width),
                      y: min(max(bounds.minY, frame.origin.y), bounds.maxY - height), width: width, height: height)
    }
}

enum FloatingResizeEdge: String, CaseIterable, Equatable {
    case bottomTrailing
    case topLeading
    case topTrailing
    case bottomLeading
    case top
    case bottom
    case leading
    case trailing

    static let cornerSize: CGFloat = 16
    static let edgeThickness: CGFloat = 8
    static let edgeOutset: CGFloat = 4

    var resizesLeading: Bool { self == .leading || self == .topLeading || self == .bottomLeading }
    var resizesTrailing: Bool { self == .trailing || self == .topTrailing || self == .bottomTrailing }
    var resizesTop: Bool { self == .top || self == .topLeading || self == .topTrailing }
    var resizesBottom: Bool { self == .bottom || self == .bottomLeading || self == .bottomTrailing }

    func handleFrame(for groupRect: NSRect) -> NSRect {
        let corner = Self.cornerSize
        let halfCorner = corner * 0.5
        let thickness = Self.edgeThickness
        let outset = Self.edgeOutset
        let horizontalSpan = max(0, groupRect.width - corner)
        let verticalSpan = max(0, groupRect.height - corner)
        switch self {
        case .top:
            return NSRect(x: groupRect.minX + halfCorner, y: groupRect.minY - outset, width: horizontalSpan, height: thickness)
        case .bottom:
            return NSRect(x: groupRect.minX + halfCorner, y: groupRect.maxY - outset, width: horizontalSpan, height: thickness)
        case .leading:
            return NSRect(x: groupRect.minX - outset, y: groupRect.minY + halfCorner, width: thickness, height: verticalSpan)
        case .trailing:
            return NSRect(x: groupRect.maxX - outset, y: groupRect.minY + halfCorner, width: thickness, height: verticalSpan)
        case .topLeading:
            return NSRect(x: groupRect.minX - halfCorner, y: groupRect.minY - halfCorner, width: corner, height: corner)
        case .topTrailing:
            return NSRect(x: groupRect.maxX - halfCorner, y: groupRect.minY - halfCorner, width: corner, height: corner)
        case .bottomLeading:
            return NSRect(x: groupRect.minX - halfCorner, y: groupRect.maxY - halfCorner, width: corner, height: corner)
        case .bottomTrailing:
            return NSRect(x: groupRect.maxX - halfCorner, y: groupRect.maxY - halfCorner, width: corner, height: corner)
        }
    }

    var cursor: NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch self {
            case .top: position = .top
            case .bottom: position = .bottom
            case .leading: position = .left
            case .trailing: position = .right
            case .topLeading: position = .topLeft
            case .topTrailing: position = .topRight
            case .bottomLeading: position = .bottomLeft
            case .bottomTrailing: position = .bottomRight
            }
            return NSCursor.frameResize(position: position, directions: .all)
        }
        switch self {
        case .top, .bottom:
            return .resizeUpDown
        case .leading, .trailing:
            return .resizeLeftRight
        case .topLeading, .topTrailing, .bottomLeading, .bottomTrailing:
            return .crosshair
        }
    }

    static let managedCursors: [NSCursor] = allCases.map(\.cursor)
}

struct FloatingPointerHandle: NSViewRepresentable {
    var resizeEdge: FloatingResizeEdge? = nil
    var paneID: UUID? = nil
    var groupID: UUID?
    var focus: () -> Void = {}
    var doubleClick: (() -> Void)? = nil
    var presentationEligible: () -> Bool = { true }
    var paneStyle: WorkspacePaneStyle = .comfortable
    var geometryRevision: UInt64 = 0
    var drag: (NSSize) -> NSSize
    func makeNSView(context: Context) -> FloatingPointerView {
        let view = FloatingPointerView(resizeEdge: resizeEdge, groupID: groupID, focus: focus, drag: drag)
        view.paneID = paneID
        view.doubleClick = doubleClick
        view.presentationEligible = presentationEligible
        view.paneStyle = paneStyle
        view.geometryRevision = geometryRevision
        return view
    }
    func updateNSView(_ view: FloatingPointerView, context: Context) {
        view.resizeEdge = resizeEdge
        view.paneID = paneID
        view.groupID = groupID; view.focus = focus; view.doubleClick = doubleClick; view.drag = drag
        view.presentationEligible = presentationEligible
        view.paneStyle = paneStyle
        view.geometryRevision = geometryRevision
    }
}

final class FloatingPointerView: NSView {
    var resizeEdge: FloatingResizeEdge? {
        didSet {
            guard resizeEdge != oldValue else { return }
            setAccessibilityLabel(resizing ? "Resize floating panes" : "Move floating panes")
            window?.invalidateCursorRects(for: self)
        }
    }
    var resizing: Bool { resizeEdge != nil }
    var pointerCursor: NSCursor { resizeEdge?.cursor ?? .arrow }
    var paneID: UUID?
    var groupID: UUID?
    var focus: () -> Void
    var doubleClick: (() -> Void)?
    var drag: (NSSize) -> NSSize
    var presentationEligible: () -> Bool = { true }
    private var previous: NSPoint?
    private var trackingAreaRef: NSTrackingArea?
    private var liveResizeHold: (hold: TerminalGridHold, token: UUID)?
    var paneStyle: WorkspacePaneStyle = .comfortable { didSet { if paneStyle != oldValue { cancelDrag() } } }
    var geometryRevision: UInt64 = 0 { didSet { if geometryRevision != oldValue { cancelDrag() } } }
    private var applicationObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?

    init(resizeEdge: FloatingResizeEdge?, groupID: UUID? = nil, focus: @escaping () -> Void, drag: @escaping (NSSize) -> NSSize) {
        self.resizeEdge = resizeEdge; self.groupID = groupID; self.focus = focus; self.drag = drag
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel(resizeEdge != nil ? "Resize floating panes" : "Move floating panes")
        applicationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in self?.cancelDrag() }
    }
    convenience init(resizing: Bool, groupID: UUID? = nil, focus: @escaping () -> Void, drag: @escaping (NSSize) -> NSSize) {
        self.init(resizeEdge: resizing ? .bottomTrailing : nil, groupID: groupID, focus: focus, drag: drag)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        if let hold = liveResizeHold { hold.hold.endLiveResize(hold.token) }
        if let applicationObserver { NotificationCenter.default.removeObserver(applicationObserver) }
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
    }
    private func endLiveResizeHold() {
        guard let hold = liveResizeHold else { return }
        liveResizeHold = nil
        hold.hold.endLiveResize(hold.token)
    }
    private func cancelDrag() {
        previous = nil
        endLiveResizeHold()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { cancelDrag() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if superview != nil, newSuperview !== superview { cancelDrag() }
        super.viewWillMove(toSuperview: newSuperview)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in self?.cancelDrag()
            }
        }
    }
    override func viewDidHide() { super.viewDidHide(); cancelDrag() }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible() ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible() || super.isAccessibilityHidden() }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) {
        guard presentationEligible() else { return }
        pointerCursor.set()
    }
    override func resetCursorRects() {
        if presentationEligible() { addCursorRect(bounds, cursor: pointerCursor) }
    }
    override func mouseDown(with event: NSEvent) {
        cancelDrag()
        guard presentationEligible() else { return }
        pointerCursor.set()
        focus(); previous = event.locationInWindow
        if resizing, let model = (window as? WorkspaceWindow)?.model, !model.smoothTerminalResizing {
            let hold = model.terminalGridHold
            liveResizeHold = (hold, hold.beginLiveResize())
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard presentationEligible() else { cancelDrag(); return }
        guard let previous else { return }
        pointerCursor.set()
        let current = event.locationInWindow
        let applied = drag(NSSize(width: current.x - previous.x, height: previous.y - current.y))
        // Retain clamped overshoot and finish native layout within each pointer event.
        self.previous = NSPoint(x: previous.x + applied.width, y: previous.y - applied.height)
        if applied != .zero { window?.contentView?.layoutSubtreeIfNeeded() }
    }
    override func mouseUp(with event: NSEvent) {
        let hadPress = previous != nil
        mouseDragged(with: event)
        cancelDrag()
        TerminalView.resetChromeCursorIfNeeded(in: window, at: event.locationInWindow, modifiers: event.modifierFlags)
        if hadPress, !resizing, event.clickCount == 2, presentationEligible() {
            doubleClick?()
        }
    }
}

/// Minimized floating windows wait as capsules at the bottom-right of the pane
/// canvas (Build 1758: 176×30, 12 pt from the canvas edges). A capsule shows the
/// layer's last-focused program and title; clicking it ("Show <title>") returns
/// the layer to normal and focuses it.
struct FloatingTaskbar: View {
    struct Item: Identifiable {
        let id: UUID
        let panes: [TerminalPane]
    }
    let items: [Item]
    let dark: Bool
    let glass: Bool
    var shortcut: String = "⌥⌘M"
    let restore: (UUID) -> Void
    var body: some View {
        HStack(spacing: 8) {
            ForEach(items) { item in
                FloatingTaskbarCapsule(item: item, dark: dark, glass: glass, shortcut: shortcut) { restore(item.id) }
                    .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .padding(.trailing, 12).padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minimized floating windows")
        .accessibilityIdentifier("fugue-floating-taskbar")
    }
}

private struct FloatingTaskbarCapsule: View {
    let item: FloatingTaskbar.Item
    let dark: Bool
    let glass: Bool
    var shortcut = "⌥⌘M"
    let restore: () -> Void
    @State private var hovered = false
    private var title: String {
        item.panes.first.map { $0.title + ($0.displayPath.isEmpty ? "" : " " + $0.displayPath) } ?? "floating window"
    }
    var body: some View {
        Button(action: restore) {
            HStack(spacing: 8) {
                ProgramIconStack(panes: Array(item.panes.prefix(1)), count: 1, dark: dark)
                FloatingTaskbarCapsuleLabel(pane: item.panes.first)
                Spacer(minLength: 0)
            }
            .padding(.leading, 10).padding(.trailing, 12).frame(width: 176, height: 30)
            .background {
                Capsule().fill(glass ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(Color(nsColor: dark ? .controlBackgroundColor : .white)))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                    .shadow(color: .black.opacity(dark ? 0.3 : 0.1), radius: 6, y: 2)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Build 1758: the capsule swells slightly under the pointer and tips "Show … ⌥⌘M".
        .scaleEffect(hovered ? 1.03 : 1)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
        .resetHoverOnInterruption($hovered)
        .shortcutTip(ShortcutTip(L(format: "Show %@", title), shortcut: shortcut))
        .accessibilityLabel(L(format: "Show %@", title))
    }
}

private struct FloatingTaskbarCapsuleLabel: View {
    let pane: TerminalPane?
    var body: some View {
        if let pane { Observed(pane: pane) } else { Text("Floating Window").font(.system(size: 13)) }
    }
    private struct Observed: View {
        @ObservedObject var pane: TerminalPane
        var body: some View {
            (Text(verbatim: pane.title).foregroundColor(.primary) + Text(verbatim: pane.displayPath.isEmpty ? "" : " " + pane.displayPath).foregroundColor(.secondary))
                .font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
        }
    }
}
