import AppKit
import SwiftUI

struct TabStripBranchGeometry: Equatable {
    var selectedID: UUID?
    var selectedFrame: CGRect?
    var groupHeaderFrame: CGRect?
    var sessionHeaderFrames: [UUID: CGRect] = [:]
    var sessionGroupFrames: [UUID: CGRect] = [:]
    var tabFrames: [UUID: CGRect] = [:]
    var tabSessionIDs: [UUID: UUID] = [:]
    var closeFrames: [UUID: CGRect] = [:]

    mutating func merge(_ next: TabStripBranchGeometry) {
        if next.selectedID != nil { selectedID = next.selectedID; selectedFrame = next.selectedFrame }
        if let groupHeaderFrame = next.groupHeaderFrame { self.groupHeaderFrame = groupHeaderFrame }
        sessionHeaderFrames.merge(next.sessionHeaderFrames) { _, next in next }
        sessionGroupFrames.merge(next.sessionGroupFrames) { _, next in next }
        tabFrames.merge(next.tabFrames) { _, next in next }
        tabSessionIDs.merge(next.tabSessionIDs) { _, next in next }
        closeFrames.merge(next.closeFrames) { _, next in next }
    }
}

struct TabStripContentGeometry: Equatable {
    var width: CGFloat = 0
    var height: CGFloat = 0
    var branches: [Int: TabStripBranchGeometry] = [:]

    init(
        width: CGFloat = 0,
        height: CGFloat = 0,
        branchTag: Int = 0,
        selectedID: UUID? = nil,
        selectedFrame: CGRect? = nil,
        groupHeaderFrame: CGRect? = nil,
        sessionHeaderFrames: [UUID: CGRect] = [:],
        sessionGroupFrames: [UUID: CGRect] = [:],
        tabFrames: [UUID: CGRect] = [:],
        tabSessionIDs: [UUID: UUID] = [:],
        closeFrames: [UUID: CGRect] = [:]
    ) {
        self.width = width
        self.height = height
        let entry = TabStripBranchGeometry(
            selectedID: selectedID,
            selectedFrame: selectedFrame,
            groupHeaderFrame: groupHeaderFrame,
            sessionHeaderFrames: sessionHeaderFrames,
            sessionGroupFrames: sessionGroupFrames,
            tabFrames: tabFrames,
            tabSessionIDs: tabSessionIDs,
            closeFrames: closeFrames
        )
        if entry != TabStripBranchGeometry() {
            self.branches = [branchTag: entry]
        }
    }

    func branch(_ tag: Int) -> TabStripBranchGeometry {
        branches[tag] ?? TabStripBranchGeometry()
    }

    var selectedID: UUID? { branch(0).selectedID }
    var selectedFrame: CGRect? { branch(0).selectedFrame }
    var groupHeaderFrame: CGRect? { branch(0).groupHeaderFrame }
    var sessionHeaderFrames: [UUID: CGRect] { branch(0).sessionHeaderFrames }
    var sessionGroupFrames: [UUID: CGRect] { branch(0).sessionGroupFrames }
    var tabFrames: [UUID: CGRect] { branch(0).tabFrames }
    var tabSessionIDs: [UUID: UUID] { branch(0).tabSessionIDs }
    var closeFrames: [UUID: CGRect] { branch(0).closeFrames }
}

struct TabStripContentGeometryKey: PreferenceKey {
    static let defaultValue = TabStripContentGeometry()
    static func reduce(value: inout TabStripContentGeometry, nextValue: () -> TabStripContentGeometry) {
        let next = nextValue()
        if next.width > 0 { value.width = next.width }
        if next.height > 0 { value.height = next.height }
        for (tag, entry) in next.branches {
            value.branches[tag, default: TabStripBranchGeometry()].merge(entry)
        }
    }
}

struct NativeTabStrip<Content: View>: NSViewRepresentable {
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @Environment(\.workspaceWindowActive) private var windowActive
    @Environment(\.shellIconTheme) private var shellIconTheme
    var selectedID: UUID?
    var dark: Bool
    var tabOrder: [UUID] = []
    var vertical = false
    var selectionRevealInset: CGFloat = 0
    var edgeFadeWidth: CGFloat = 0
    var dragModel: WorkspaceModel?
    var contextModel: WorkspaceModel?
    var tabStyle: WorkspaceTabStyle = .above
    var geometryRevision: UInt64 = 0
    var activeBranchTag: Int = 0
    @ViewBuilder var content: () -> Content
    func makeNSView(context: Context) -> NativeTabStripView { NativeTabStripView() }
    func updateNSView(_ view: NativeTabStripView, context: Context) {
        view.setVertical(vertical)
        view.setSelectionRevealInset(selectionRevealInset)
        view.setEdgeFadeWidth(edgeFadeWidth)
        view.select(selectedID, order: tabOrder)
        view.setActiveBranchTag(activeBranchTag)
        view.configureReordering(model: dragModel, style: tabStyle, revision: geometryRevision)
        view.configureContextMenu(model: contextModel ?? dragModel, style: tabStyle)
        // Replacing `rootView` drops insertion and removal transitions (rows vanished in
        // one frame); publishing into a stable root keeps them running.
        view.content.view = AnyView(content()
            .fixedSize(horizontal: !vertical, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: vertical ? .infinity : nil, alignment: .topLeading)
            .coordinateSpace(name: "workspace-tab-document")
            .foregroundStyle(TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance).foreground)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.workspaceTheme, selectedTheme)
            .environment(\.workspaceInterface, interfaceAppearance)
            .environment(\.workspaceWindowActive, windowActive)
            .environment(\.shellIconTheme, shellIconTheme)
            .onPreferenceChange(TabStripContentGeometryKey.self) { [weak view] geometry in view?.updateGeometry(geometry) })
    }
}

/// The window's title bar double-click action ("Double-click a window's title bar
/// to …" in System Settings). Build 1758 performs it from every title-bar-like
/// surface: the empty top of the sidebar or toolbar and the empty part of pane headers.
enum TitlebarDoubleClick {
    /// Replaced by tests to observe the action without resizing windows.
    static var perform: (NSWindow) -> Void = { TabStripHostingView.performTitlebarDoubleClick(on: $0) }
}

/// Empty title-bar chrome behind the sidebar's and toolbar's controls (the
/// window drag area): dragging moves the window and a double-click performs the
/// title bar action. Controls drawn above it keep their own clicks.
struct TitlebarDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> TitlebarDragView { TitlebarDragView() }
    func updateNSView(_ view: TitlebarDragView, context: Context) {}
}

final class TitlebarDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }
    override func mouseDown(with event: NSEvent) {
        if TabStripHandledPress.take(event) { return }
        guard let window, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
            super.mouseDown(with: event); return
        }
        if event.clickCount == 2 { TitlebarDoubleClick.perform(window) } else { window.performDrag(with: event) }
    }
}

/// The strip's content, observed by a root view that never changes. Assigning
/// `NSHostingView.rootView` applies the new tree without running transitions.
final class TabStripContent: ObservableObject {
    @Published var view = AnyView(EmptyView())
}
struct TabStripRoot: View {
    @ObservedObject var content: TabStripContent
    var body: some View { content.view }
}

final class TabStripHostingView: NSHostingView<TabStripRoot> {
    weak var strip: NativeTabStripView?
    // WindowServer may start titlebar dragging before local event monitors can
    // consume the press. Reserve the native surface, including the lifted row.
    override var mouseDownCanMoveWindow: Bool { false }
    static func performTitlebarDoubleClick(
        on window: NSWindow,
        actionPreference: String? = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
    ) {
        switch actionPreference {
        case "None":
            return
        case "Minimize":
            window.miniaturize(nil)
        default:
            window.zoom(nil)
        }
    }
    override func mouseDown(with event: NSEvent) {
        if TabStripHandledPress.take(event) { return }
        if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           strip?.startsWindowDrag(at: event.locationInWindow) == true, let window {
            if event.clickCount == 2 {
                TitlebarDoubleClick.perform(window)
            } else {
                window.performDrag(with: event)
            }
        } else { super.mouseDown(with: event) }
    }
    override func otherMouseDown(with event: NSEvent) {
        if TabStripHandledPress.take(event) { return }
        if event.buttonNumber == 2, strip?.beginMiddleClick(at: event.locationInWindow) == true { return }
        super.otherMouseDown(with: event)
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, strip?.completeMiddleClick(at: event.locationInWindow) == true { return }
        super.otherMouseUp(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        strip?.contextMenu(for: event)
    }
}

final class NativeTabStripView: NSScrollView {
    let content = TabStripContent()
    lazy var host = TabStripHostingView(rootView: TabStripRoot(content: content))
    private(set) var vertical = false
    private var selectedID: UUID?
    private var selectedIndex: Int?
    private var displayedOrder: [UUID] = []
    private var activeBranchTag: Int = 0
    private var lastRawGeometry: TabStripContentGeometry?
    func tab(at point: NSPoint) -> UUID? {
        if let selectedID, tabFrames[selectedID]?.contains(point) == true { return selectedID }
        return displayedOrder.reversed().first { tabFrames[$0]?.contains(point) == true }
    }
    private var selectedFrame: CGRect?
    private(set) var selectionRevealInset: CGFloat = 0
    private(set) var edgeFadeWidth: CGFloat = 0
    private let edgeMask = CAGradientLayer()
    private var selectionWasVisible = false
    private var pendingReveal = false
    private var automaticScroll = false
    private var viewportSize = NSSize.zero
    private var measuredContentSize = NSSize.zero
    private var scrollPosition: CGFloat = 0
    private var clipBounds = NSRect.zero
    private var clipObserver: NSObjectProtocol?
    private(set) var groupHeaderFrame: NSRect?
    private(set) var sessionHeaderFrames: [UUID: NSRect] = [:]
    private(set) var sessionGroupFrames: [UUID: NSRect] = [:]
    private(set) var tabFrames: [UUID: NSRect] = [:]
    private(set) var tabSessionIDs: [UUID: UUID] = [:]
    private(set) var tabCloseFrames: [UUID: NSRect] = [:]
    private var reordering = false
    private(set) var acceptsTabInput = false
    private(set) weak var contextModel: WorkspaceModel?
    private var contextStyle: WorkspaceTabStyle = .above
    private var middleClickCandidate: UUID?
    private var springLoadTargetTab: UUID?
    private var springLoadTimer: Timer?
    static let springLoadDelay: TimeInterval = 0.42
    private var tabTracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tabTracking { removeTrackingArea(tabTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); tabTracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha else { return }
        tabInput.hover(at: event.locationInWindow, allowsHoverCard: PaneHeaderButton.appIsActive())
    }
    override func mouseExited(with event: NSEvent) {
        tabInput.exitHover()
    }
    override func mouseMoved(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, hasVisibleEffectiveAlpha else { super.mouseMoved(with: event); return }
        tabInput.hover(at: event.locationInWindow, allowsHoverCard: PaneHeaderButton.appIsActive())
        super.mouseMoved(with: event)
    }
    override var mouseDownCanMoveWindow: Bool { false }
    func startsWindowDrag(at point: NSPoint) -> Bool {
        acceptsTabInput && !vertical && !tabFrames.values.contains(where: { $0.contains(documentPoint(point)) })
    }
    lazy var tabInput = TabReorderInput(strip: self)
    func configureReordering(model: WorkspaceModel?, style: WorkspaceTabStyle, revision: UInt64) {
        acceptsTabInput = model != nil
        let active = model?.tabDragging.state != nil
        if reordering && !active { pendingReveal = true }
        reordering = active
        tabInput.configure(model: model, style: style, revision: revision)
    }
    func configureContextMenu(model: WorkspaceModel?, style: WorkspaceTabStyle) {
        contextModel = model
        contextStyle = style
    }
    func iconPane(at docPoint: NSPoint, in tabID: UUID, model: WorkspaceModel, style: WorkspaceTabStyle) -> UUID? {
        guard let tab = model.tabs.first(where: { $0.id == tabID }), tab.paneIDs.count > 1,
              let frame = tabFrames[tabID] else { return nil }
        let icons = model.iconPaneIDs(for: tab)
        guard icons.count > 1 else { return nil }
        let prominent = !style.isSidebar && model.paneStyle == .comfortable
        let inset: CGFloat = prominent ? 12 : 10
        let slotWidth = ProgramIconStackGeometry.slotWidth(count: icons.count, prominent: prominent)
        let localX = docPoint.x - (frame.minX + inset)
        guard localX >= 0, localX <= slotWidth else { return nil }
        let side: CGFloat = prominent ? 22 : 18
        let layers = ProgramIconStackGeometry.layers(count: icons.count, prominent: prominent)
        for layer in layers where layer.index < icons.count {
            let width = side * layer.scale
            if localX >= layer.offset && localX <= layer.offset + width {
                return icons[layer.index]
            }
        }
        return nil
    }
    func contextMenu(for event: NSEvent) -> NSMenu? {
        guard let model = contextModel, !model.isClosed, !model.settingsBlocksInput,
              !model.showPalette, model.pathBrowser == nil, model.error == nil,
              model.window?.attachedSheet == nil, NSApp.modalWindow == nil else { return nil }
        if model.showActivity { model.showActivity = false }
        let docPoint = documentPoint(event.locationInWindow)
        if (!vertical || model.sidebarVisible), let tabID = tab(at: docPoint) {
            let sessionID = tabSessionIDs[tabID]
            let owner = sessionID.flatMap { model.sessionStore.session(for: $0) }
                ?? model.sessionStore.sessions.first(where: { $0.tabs.contains(where: { $0.id == tabID }) })
                ?? model
            let paneID = iconPane(at: docPoint, in: tabID, model: owner, style: contextStyle)
            return WorkspaceContextMenuBuilder.makeTabMenu(
                model: model,
                tabID: tabID,
                style: contextStyle,
                paneID: paneID,
                sessionID: sessionID
            )
        }
        if vertical {
            if let hitSessionID = sessionHeaderFrames.first(where: { $0.value.contains(docPoint) })?.key {
                return WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: model, sessionID: hitSessionID)
            }
            if let headerFrame = groupHeaderFrame, headerFrame.contains(docPoint) {
                return WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: model)
            }
        }
        return WorkspaceContextMenuBuilder.makeBackgroundMenu(model: model, style: contextStyle)
    }
    @discardableResult
    func beginMiddleClick(at windowPoint: NSPoint) -> Bool {
        guard let model = contextModel, !model.isClosed, !model.settingsBlocksInput,
              !model.showPalette, model.pathBrowser == nil, model.error == nil,
              window === model.window, !isHiddenOrHasHiddenAncestor,
              contentView.bounds.contains(contentView.convert(windowPoint, from: nil)),
              (!vertical || model.sidebarVisible),
              let tabID = tab(at: documentPoint(windowPoint)) else {
            middleClickCandidate = nil
            return false
        }
        tabInput.hoverCard.dismissImmediately()
        middleClickCandidate = tabID
        return true
    }
    @discardableResult
    func completeMiddleClick(at windowPoint: NSPoint) -> Bool {
        defer { middleClickCandidate = nil }
        guard let candidate = middleClickCandidate,
              let model = contextModel, !model.isClosed, !model.settingsBlocksInput,
              !model.showPalette, model.pathBrowser == nil, model.error == nil,
              window === model.window, !isHiddenOrHasHiddenAncestor,
              contentView.bounds.contains(contentView.convert(windowPoint, from: nil)),
              (!vertical || model.sidebarVisible),
              tab(at: documentPoint(windowPoint)) == candidate else {
            return false
        }
        model.requestClose(.tab(candidate)) { [weak model] in model?.closeTabInAnySession(candidate) }
        return true
    }
    func cancelSpringLoad() {
        springLoadTimer?.invalidate(); springLoadTimer = nil
        springLoadTargetTab = nil
    }
    private func paneDropProposal(_ sender: NSDraggingInfo) -> (model: WorkspaceModel, payload: PaneDragPayload, hoveredTab: UUID?)? {
        guard sender.draggingSourceOperationMask.contains(.move),
              let source = sender.draggingSource as? PaneMoveView,
              let window = self.window as? WorkspaceWindow,
              sender.draggingDestinationWindow === window, source.window === window,
              let model = contextModel, source.model === model, window.model === model,
              !isHiddenOrHasHiddenAncestor,
              let data = sender.draggingPasteboard.data(forType: PaneDragPayload.type), data.count < 512,
              let payload = try? JSONDecoder().decode(PaneDragPayload.self, from: data),
              payload.pane == source.paneID,
              model.paneDragging.payload == payload else { return nil }
        let docPoint = documentPoint(sender.draggingLocation)
        let hovered = (!vertical || !model.effectiveSidebarGroupCollapsed) ? tab(at: docPoint) : nil
        guard model.canDropPaneOnTabStrip(payload, destinationTab: hovered) else { return nil }
        return (model, payload, hovered)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let proposal = paneDropProposal(sender) else {
            cancelSpringLoad()
            return []
        }
        if let hovered = proposal.hoveredTab, hovered != proposal.model.selectedTab {
            if springLoadTargetTab != hovered {
                springLoadTimer?.invalidate()
                springLoadTargetTab = hovered
                let model = proposal.model
                springLoadTimer = Timer.scheduledTimer(withTimeInterval: Self.springLoadDelay, repeats: false) { [weak self, weak model] _ in
                    guard let self, let model else { return }
                    self.springLoadTimer = nil
                    guard self.springLoadTargetTab == hovered else { return }
                    model.selectTabForPaneSpringLoad(hovered)
                }
            }
        } else {
            cancelSpringLoad()
        }
        return .move
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        paneDropProposal(sender) != nil
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        cancelSpringLoad()
        guard let proposal = paneDropProposal(sender) else { return false }
        return proposal.model.dropPaneOnTabStrip(proposal.payload, destinationTab: proposal.hoveredTab)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        cancelSpringLoad()
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        cancelSpringLoad()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tabInput.attach() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { tabInput.detach(); cancelSpringLoad(); middleClickCandidate = nil }
        super.viewWillMove(toWindow: newWindow)
    }
    func documentPoint(_ windowPoint: NSPoint) -> NSPoint {
        let point = host.convert(windowPoint, from: nil)
        return NSPoint(x: point.x, y: host.isFlipped ? point.y : host.bounds.height - point.y)
    }
    func documentRect(fromWindow rect: NSRect) -> NSRect {
        let a = documentPoint(rect.origin), b = documentPoint(NSPoint(x: rect.maxX, y: rect.maxY))
        return NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
    func scrollForTabDrag(_ movement: CGFloat) {
        pendingReveal = false; selectionWasVisible = false
        scroll(to: logicalOffset(contentView.bounds) + movement)
    }

    init() {
        super.init(frame: .zero)
        host.strip = self
        registerForDraggedTypes([PaneDragPayload.type])
        drawsBackground = false; borderType = .noBorder
        automaticallyAdjustsContentInsets = false; contentInsets = NSEdgeInsets()
        host.safeAreaRegions = []
        horizontalScrollElasticity = .none; verticalScrollElasticity = .none
        documentView = host
        contentView.postsBoundsChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: contentView, queue: nil) { [weak self] _ in self?.clipDidScroll() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        cancelSpringLoad()
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
    }

    private var viewportLength: CGFloat { vertical ? contentView.bounds.height : contentView.bounds.width }
    private func logicalOffset(_ bounds: NSRect) -> CGFloat {
        vertical ? (host.isFlipped ? bounds.minY : host.frame.height - bounds.maxY) : bounds.minX
    }
    private var selectedVisible: Bool {
        guard let frame = selectedFrame, viewportLength > 0 else { return false }
        let start = logicalOffset(contentView.bounds), minimum = (vertical ? frame.minY : frame.minX) - selectionRevealInset
        let maximum = (vertical ? frame.maxY : frame.maxX) + selectionRevealInset
        return minimum >= start - 1 && maximum <= start + viewportLength + 1
    }
    func setVertical(_ value: Bool) {
        guard vertical != value else { return }
        vertical = value; measuredContentSize = .zero; selectedFrame = nil
        pendingReveal = true; selectionWasVisible = false; scrollPosition = 0
    }
    func setSelectionRevealInset(_ value: CGFloat) {
        let value = value.isFinite ? max(0, value) : 0
        guard value != selectionRevealInset else { return }
        selectionRevealInset = value; pendingReveal = true; selectionWasVisible = false
    }
    func setEdgeFadeWidth(_ value: CGFloat) {
        let value = value.isFinite ? max(0, value) : 0
        guard value != edgeFadeWidth else { return }
        edgeFadeWidth = value
        if value > 0 { wantsLayer = true }
        updateEdgeFade()
    }
    private struct EdgeFadeSignature: Equatable { let width: CGFloat; let edgeWidth: CGFloat; let leading: Bool; let trailing: Bool }
    private var lastEdgeFadeSignature: EdgeFadeSignature?
    private func updateEdgeFade() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let offset = logicalOffset(contentView.bounds)
        let overflow = host.frame.width - contentView.bounds.width
        let leading = offset > 0.5, trailing = overflow - offset > 0.5
        guard !vertical, edgeFadeWidth > 0, bounds.width > 0, leading || trailing else {
            lastEdgeFadeSignature = nil
            layer?.mask = nil
            return
        }
        let signature = EdgeFadeSignature(width: bounds.width, edgeWidth: edgeFadeWidth, leading: leading, trailing: trailing)
        edgeMask.frame = bounds
        if signature != lastEdgeFadeSignature {
            lastEdgeFadeSignature = signature
            let fraction = min(0.5, edgeFadeWidth / bounds.width)
            var stops: [(CGFloat, CGFloat)] = []
            for i in 0...8 {
                let t = CGFloat(i) / 8, alpha = t * t * (3 - 2 * t)
                stops.append((t * fraction, leading ? alpha : 1))
            }
            for i in 0...8 {
                let t = CGFloat(i) / 8, alpha = t * t * (3 - 2 * t)
                stops.append((1 - fraction + t * fraction, trailing ? 1 - alpha : 1))
            }
            edgeMask.startPoint = CGPoint(x: 0, y: 0.5); edgeMask.endPoint = CGPoint(x: 1, y: 0.5)
            edgeMask.locations = stops.map { NSNumber(value: Double($0.0)) }
            edgeMask.colors = stops.map { NSColor.black.withAlphaComponent($0.1).cgColor }
        }
        if layer?.mask !== edgeMask { layer?.mask = edgeMask }
    }
    func select(_ id: UUID?, order: [UUID] = []) {
        displayedOrder = order
        let index = id.flatMap { order.firstIndex(of: $0) }
        guard id != selectedID || index != selectedIndex else { return }
        selectedID = id; selectedIndex = index; selectedFrame = nil
        pendingReveal = !reordering; selectionWasVisible = false
    }
    func setActiveBranchTag(_ tag: Int) {
        guard activeBranchTag != tag else { return }
        activeBranchTag = tag
        groupHeaderFrame = nil
        sessionHeaderFrames = [:]
        sessionGroupFrames = [:]
        tabFrames = [:]
        tabSessionIDs = [:]
        tabCloseFrames = [:]
        selectedFrame = nil
        if let lastRawGeometry { updateGeometry(lastRawGeometry) }
        if tabFrames.isEmpty { tabInput.geometryChanged() }
    }
    func updateGeometry(_ geometry: TabStripContentGeometry) {
        lastRawGeometry = geometry
        let active = geometry.branch(activeBranchTag)
        guard active.selectedID == selectedID, geometry.width > 0 else { return }
        let wasAutomatic = automaticScroll
        automaticScroll = true
        defer { automaticScroll = wasAutomatic; clipBounds = contentView.bounds }
        groupHeaderFrame = active.groupHeaderFrame
        sessionHeaderFrames = active.sessionHeaderFrames
        sessionGroupFrames = active.sessionGroupFrames
        tabFrames = active.tabFrames; tabSessionIDs = active.tabSessionIDs; tabCloseFrames = active.closeFrames
        measuredContentSize = NSSize(width: geometry.width, height: geometry.height)
        selectedFrame = active.selectedFrame
        updateDocumentFrame()
        if selectedID == nil { scroll(to: 0); pendingReveal = false; selectionWasVisible = false }
        else if selectedFrame != nil, viewportLength > 0 {
            if !reordering && (pendingReveal || selectionWasVisible) { revealSelection(trailing: pendingReveal) }
            else { scroll(to: scrollPosition) }
            pendingReveal = false; selectionWasVisible = selectedVisible
        }
        tabInput.geometryChanged()
    }
    private func updateDocumentFrame() {
        let size = NSSize(width: vertical ? contentView.bounds.width : max(contentView.bounds.width, measuredContentSize.width),
                          height: vertical ? max(contentView.bounds.height, measuredContentSize.height) : contentView.bounds.height)
        if host.frame.size != size { host.setFrameSize(size) }
    }
    override func layout() {
        let wasAutomatic = automaticScroll; automaticScroll = true
        defer { automaticScroll = wasAutomatic; clipBounds = contentView.bounds }
        super.layout(); updateViewport()
    }
    private func updateViewport() {
        guard viewportSize != contentView.bounds.size else { return }
        viewportSize = contentView.bounds.size; updateDocumentFrame()
        if !reordering, selectionWasVisible || pendingReveal, selectedFrame != nil { revealSelection(trailing: pendingReveal) }
        else { scroll(to: scrollPosition) }
        if selectedFrame != nil, viewportLength > 0 { pendingReveal = false; selectionWasVisible = selectedVisible }
        tabInput.geometryChanged()
    }
    override func setFrameSize(_ newSize: NSSize) {
        let wasAutomatic = automaticScroll; automaticScroll = true
        defer { automaticScroll = wasAutomatic; clipBounds = contentView.bounds }
        super.setFrameSize(newSize); updateViewport()
    }
    /// Brings the selected tab into view. Across the top, a newly selected tab is placed at the
    /// trailing edge. In the sidebar it only comes just into view: a row already wholly on screen
    /// leaves the list where it is (putting every new selection at the bottom edge scrolled the
    /// list under the pointer on each click), one off screen comes in at the nearer edge, a
    /// session's first row brought in from above with its session's header.
    private func revealSelection(trailing: Bool = false) {
        guard let frame = selectedFrame, viewportLength > 0 else { return }
        var minimum = (vertical ? frame.minY : frame.minX) - selectionRevealInset
        let maximum = (vertical ? frame.maxY : frame.maxX) + selectionRevealInset
        if trailing && !vertical { scroll(to: maximum - viewportLength); return }
        if vertical, let id = selectedID, let session = tabSessionIDs[id], let header = sessionHeaderFrames[session],
           header.maxY <= frame.minY + 0.5, frame.minY - header.maxY < 8, maximum - header.minY <= viewportLength {
            minimum = min(minimum, header.minY)
        }
        var start = logicalOffset(contentView.bounds)
        if maximum > start + viewportLength { start = maximum - viewportLength }
        if minimum < start { start = minimum }
        scroll(to: start)
    }
    private func scroll(to offset: CGFloat) {
        let maximum = max(0, (vertical ? host.frame.height : host.frame.width) - viewportLength)
        let offset = min(maximum, max(0, offset))
        let point = vertical ? NSPoint(x: 0, y: host.isFlipped ? offset : maximum - offset) : NSPoint(x: offset, y: 0)
        contentView.scroll(to: point); reflectScrolledClipView(contentView)
        scrollPosition = logicalOffset(contentView.bounds)
        updateEdgeFade()
    }
    private func clipDidScroll() {
        let current = contentView.bounds
        if !automaticScroll {
            if current.size == clipBounds.size, current.origin != clipBounds.origin { pendingReveal = false; selectionWasVisible = selectedVisible }
            scrollPosition = logicalOffset(current)
        }
        clipBounds = current
        updateEdgeFade()
    }
    override func scrollWheel(with event: NSEvent) {
        let delta = vertical ? event.scrollingDeltaY : event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
        let movement = event.hasPreciseScrollingDeltas ? delta : delta * 20
        pendingReveal = false; scroll(to: logicalOffset(contentView.bounds) - movement); selectionWasVisible = selectedVisible
        tabInput.documentScrolled()
    }
}
