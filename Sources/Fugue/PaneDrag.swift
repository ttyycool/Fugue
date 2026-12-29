import AppKit
import SwiftUI

struct PaneDragPayload: Codable, Equatable {
    static let type = NSPasteboard.PasteboardType("local.fugue.pane")
    let token: UUID
    let tab: UUID
    let pane: UUID
}

enum PaneDropPlacement: String, CaseIterable {
    case swap, left, right, up, down
    var direction: PaneDirection? {
        switch self {
        case .swap: return nil
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }
    static func at(_ point: NSPoint, in rect: NSRect) -> Self? {
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { return nil }
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        let edges: [(Self, CGFloat)] = [(.left, x), (.right, 1 - x), (.up, y), (.down, 1 - y)]
        guard let nearest = edges.min(by: { $0.1 < $1.1 }), nearest.1 < 0.25 else { return .swap }
        return nearest.0
    }
    func previewFrame(in target: NSRect) -> NSRect {
        var rect = target.insetBy(dx: min(PaneDropPreviewStyle.inset, max(0, target.width) / 2),
                                  dy: min(PaneDropPreviewStyle.inset, max(0, target.height) / 2))
        switch self {
        case .swap: break
        case .left: rect.size.width /= 2
        case .right: rect.origin.x += rect.width / 2; rect.size.width /= 2
        case .up: rect.size.height /= 2
        case .down: rect.origin.y += rect.height / 2; rect.size.height /= 2
        }
        return rect
    }
}

enum PaneDropPreviewStyle {
    static let inset: CGFloat = 4
    static let cornerRadius: CGFloat = 8
    static let fillOpacity = 0.25
    static let strokeWidth: CGFloat = 2
}

struct PaneDropPreview: Equatable {
    let pane: UUID
    let placement: PaneDropPlacement
    let destination: UUID
    let rect: NSRect
}

// Kept in-process only; the pasteboard payload remains UUIDs, never query text.
struct PaneDragInput {
    let pane: UUID
    let query: String
    let selection: NSRange
}
private struct PaneDragSessionRecord {
    let token: UUID
    let input: PaneDragInput?
}

final class PaneDragController: ObservableObject {
    @Published private(set) var payload: PaneDragPayload?
    @Published private(set) var preview: PaneDropPreview?
    private(set) var input: PaneDragInput?
    private(set) var latestToken: UUID?
    #if DEBUG
    private(set) var nativeBegins = 0
    private(set) var nativeEnds = 0
    private(set) var nativeLastOperation: UInt?
    func nativeBegan() { nativeBegins += 1 }
    func nativeEnded(_ operation: NSDragOperation) {
        nativeEnds += 1; nativeLastOperation = operation.rawValue
    }
    #endif
    func begin(_ payload: PaneDragPayload, input: PaneDragInput? = nil) {
        self.input = input; latestToken = payload.token
        self.payload = payload; preview = nil
    }
    func hover(_ preview: PaneDropPreview) { if self.preview != preview { self.preview = preview } }
    func clearPreview() { if preview != nil { preview = nil } }
    func leave(_ destination: UUID) { if preview?.destination == destination { preview = nil } }
    func end(_ token: UUID? = nil) {
        guard token == nil || payload?.token == token else { return }
        if token == nil { latestToken = nil }
        payload = nil; preview = nil; input = nil
    }
}

extension WorkspaceModel {
    func presentedPaneFrame(_ id: UUID) -> NSRect? {
        guard let root = window?.contentView, let view = panes[id]?.view, view.window === window else { return nil }
        let body = view.convert(view.bounds, to: root)
        let top = root.isFlipped ? body.minY : root.bounds.height - body.maxY
        let header = headerHeight(for: id)
        return NSRect(x: body.minX, y: top - header,
                      width: body.width, height: body.height + header)
    }
    func canUseDockedPaneHeader(_ id: UUID) -> Bool {
        guard showsPaneHeaders, !isClosed, !settingsBlocksInput, !showPalette, !showActivity, error == nil, pathBrowser == nil,
              zoomed == nil, let tab = currentTab,
              tab.layout.panes.contains(id),
              let window, window.attachedSheet == nil, NSApp.modalWindow == nil,
              let view = panes[id]?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
        return true
    }
    func canDragPane(_ id: UUID) -> Bool { canUseDockedPaneHeader(id) && (currentTab?.layout.panes.count ?? 0) > 1 }
    private func canExtractDraggedPane(_ payload: PaneDragPayload) -> Bool {
        guard !isClosed, !settingsBlocksInput, !showPalette, !showActivity, error == nil, pathBrowser == nil,
              zoomed == nil, let window, window.attachedSheet == nil, NSApp.modalWindow == nil,
              let sourceTab = tabs.first(where: { $0.id == payload.tab }),
              sourceTab.layout.panes.contains(payload.pane),
              sourceTab.paneIDs.count > 1,
              panes[payload.pane] != nil else { return false }
        return true
    }
    func selectTabForPaneSpringLoad(_ id: UUID) {
        guard let payload = paneDragging.payload, canExtractDraggedPane(payload),
              tabs.contains(where: { $0.id == id }), selectedTab != id else { return }
        paneDragging.clearPreview()
        preservingPaneDragAcrossTabSwitch = true
        defer { preservingPaneDragAcrossTabSwitch = false }
        selectedTab = id
        zoomed = nil
        if let pane = focusedPane { requestFocus(pane) }
    }
    func canDropPaneOnTabStrip(_ payload: PaneDragPayload, destinationTab: UUID?) -> Bool {
        guard paneDragging.payload == payload, canExtractDraggedPane(payload) else { return false }
        if let destinationTab, destinationTab != payload.tab {
            return tabs.contains(where: { $0.id == destinationTab && !$0.paneIDs.contains(payload.pane) })
        }
        return true
    }
    @discardableResult
    func dropPaneOnTabStrip(_ payload: PaneDragPayload, destinationTab: UUID?) -> Bool {
        // The server's session takes the move too (`WorkspaceServerPaneMoves`).
        let before = tabs
        defer { syncPaneMovesToServer(from: before) }
        guard canDropPaneOnTabStrip(payload, destinationTab: destinationTab),
              let sourceIndex = tabs.firstIndex(where: { $0.id == payload.tab }),
              let remaining = tabs[sourceIndex].removingPane(payload.pane, autobalance: autobalanceSplits, keeping: resizedDividers),
              let moved = panes[payload.pane] else { return false }
        let input = paneDragging.input
        paneDragging.end(payload.token)
        if let destinationTab, destinationTab != payload.tab,
           let destIndex = tabs.firstIndex(where: { $0.id == destinationTab }) {
            var receiver = tabs[destIndex]
            let anchor = receiver.focused
            let insertion = PaneLayout.split(UUID(), .columns, 0.5, .terminal(anchor), .terminal(payload.pane))
            if receiver.layout.panes.contains(anchor) {
                let candidate = autobalanceSplits ? receiver.layout.replacing(anchor, with: insertion).balanced(keeping: resizedDividers) : receiver.layout.replacing(anchor, with: insertion)
                let minimum = PaneGeometry.contentSize(for: candidate, fontSize: fontSize, backingScale: backingScale, typography: typography, paneStyle: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible, sidebarWidth: sidebarWidth)
                let size = viewportSize()
                if minimum.width <= size.width && minimum.height <= size.height {
                    receiver.layout = candidate
                    receiver.focused = payload.pane
                    var updated = tabs
                    updated[sourceIndex] = remaining
                    updated[destIndex] = receiver
                    tabs = updated
                    selectedTab = destinationTab
                    zoomed = nil
                    requestFocus(moved)
                    return true
                }
            }
        }
        var updated = tabs
        updated[sourceIndex] = remaining
        let created = WorkspaceTab(layout: .terminal(payload.pane), focused: payload.pane)
        updated.append(created)
        tabs = updated
        selectedTab = created.id
        zoomed = nil
        restorePaneDragFocus(input)
        requestFocus(moved)
        return true
    }
    func beginPaneDrag(_ id: UUID) -> PaneDragPayload? {
        guard canDragPane(id), let tab = selectedTab else { return nil }
        let payload = PaneDragPayload(token: UUID(), tab: tab, pane: id)
        var input: PaneDragInput?
        if let active = focusedPane, active.searchOpen,
           let editor = active.searchBar?.field.currentEditor() as? NSTextView,
           window?.firstResponder === editor, !editor.hasMarkedText(), editor.string.utf16.elementsEqual(active.searchQuery.utf16) {
            input = PaneDragInput(pane: active.id, query: editor.string, selection: editor.selectedRange())
        }
        paneDragging.begin(payload, input: input)
        return payload
    }
    func restorePaneDragFocus(_ input: PaneDragInput? = nil) {
        guard let active = focusedPane, let window else { return }
        if active.searchOpen {
            if let editor = active.searchBar?.field.currentEditor(), window.firstResponder === editor { return }
        } else if let view = active.view, window.firstResponder === view { return }
        restoreTerminalFocus()
        guard let input, focusedPane === active, input.pane == active.id, active.searchOpen,
              active.searchQuery.utf16.elementsEqual(input.query.utf16),
              let editor = active.searchBar?.field.currentEditor() as? NSTextView,
              window.firstResponder === editor, !editor.hasMarkedText(), editor.string.utf16.elementsEqual(input.query.utf16) else { return }
        let count = (editor.string as NSString).length, range = input.selection
        if range.location <= count, range.length <= count - range.location { editor.setSelectedRange(range) }
    }
    func finishPaneDragSession(_ token: UUID, input: PaneDragInput?) {
        guard paneDragging.latestToken == token else { return }
        paneDragging.end(token)
        restorePaneDragFocus(input)
    }
    private func dropLayout(_ payload: PaneDragPayload, target: UUID, placement: PaneDropPlacement) -> PaneLayout? {
        guard paneDragging.payload == payload, payload.pane != target, let tab = currentTab else { return nil }
        let candidate: PaneLayout
        if selectedTab == payload.tab {
            guard canDragPane(payload.pane), canDragPane(target) else { return nil }
            if let direction = placement.direction {
                guard let reduced = tab.layout.removing(payload.pane) else { return nil }
                let source = PaneLayout.terminal(payload.pane), destination = PaneLayout.terminal(target)
                let split = PaneLayout.split(UUID(), direction.axis, 0.5,
                    direction.insertsBefore ? source : destination, direction.insertsBefore ? destination : source)
                let layout = reduced.replacing(target, with: split)
                candidate = autobalanceSplits ? layout.balanced(keeping: resizedDividers) : layout
            } else { candidate = tab.layout.swapping(payload.pane, target) }
        } else {
            guard canExtractDraggedPane(payload), canUseDockedPaneHeader(target), !tab.paneIDs.contains(payload.pane) else { return nil }
            let direction = placement.direction ?? .right
            let source = PaneLayout.terminal(payload.pane), destination = PaneLayout.terminal(target)
            let split = PaneLayout.split(UUID(), direction.axis, 0.5,
                direction.insertsBefore ? source : destination, direction.insertsBefore ? destination : source)
            let layout = tab.layout.replacing(target, with: split)
            candidate = autobalanceSplits ? layout.balanced(keeping: resizedDividers) : layout
        }
        let minimum = PaneGeometry.contentSize(for: candidate, fontSize: fontSize, backingScale: backingScale, typography: typography, paneStyle: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible)
        guard let bounds = window?.contentView?.bounds, minimum.width <= bounds.width,
              minimum.height <= bounds.height else { return nil }
        return candidate
    }
    func paneDropPlacement(_ payload: PaneDragPayload, target: UUID, point: NSPoint, frame: NSRect? = nil) -> PaneDropPlacement? {
        guard let rect = frame ?? paneFrames().first(where: { $0.id == target })?.rect,
              let placement = PaneDropPlacement.at(point, in: rect),
              dropLayout(payload, target: target, placement: placement) != nil else { return nil }
        return placement
    }
    func paneDropFrame(_ payload: PaneDragPayload, target: UUID, placement: PaneDropPlacement) -> NSRect? {
        dropLayout(payload, target: target, placement: placement)?.frames(in: layoutBounds(),
            leafMinimum: minimumPaneSize, gutter: paneGeometry.gutter).first(where: { $0.id == payload.pane })?.rect
    }
    func paneDropPreviewFrame(_ payload: PaneDragPayload, target: UUID, placement: PaneDropPlacement) -> NSRect? {
        guard dropLayout(payload, target: target, placement: placement) != nil,
              let frame = presentedPaneFrame(target) else { return nil }
        // Highlight the current target region, even when removing the
        // source means the committed layout will occupy a different rectangle.
        return placement.previewFrame(in: frame)
    }
    @discardableResult
    func dropPane(_ payload: PaneDragPayload, target: UUID, placement: PaneDropPlacement) -> Bool {
        let before = tabs
        defer { syncPaneMovesToServer(from: before) }
        guard let layout = dropLayout(payload, target: target, placement: placement),
              let sourceIndex = tabs.firstIndex(where: { $0.id == payload.tab }),
              let destIndex = tabs.firstIndex(where: { $0.id == selectedTab }) else { return false }
        let input = paneDragging.input
        if sourceIndex == destIndex {
            paneDragging.end(payload.token)
            tabs[destIndex].layout = layout
            restorePaneDragFocus(input)
            return true
        }
        guard let remaining = tabs[sourceIndex].removingPane(payload.pane, autobalance: autobalanceSplits, keeping: resizedDividers) else { return false }
        paneDragging.end(payload.token)
        var updated = tabs
        updated[sourceIndex] = remaining
        updated[destIndex].layout = layout
        updated[destIndex].focused = payload.pane
        tabs = updated
        if let moved = panes[payload.pane] { requestFocus(moved) }
        return true
    }
}

// Native bodies and headers require a live local source and session token.
final class PaneDropDestination {
    let id = UUID()
    private weak var model: WorkspaceModel?
    private var sequence: Int?
    static func containsPane(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.types?.contains(PaneDragPayload.type) == true
    }
    private func proposal(_ sender: NSDraggingInfo, view: NSView, pane: UUID) -> (WorkspaceModel, PaneDragPayload, PaneDropPlacement)? {
        guard sender.draggingSourceOperationMask.contains(.move),
              let source = sender.draggingSource as? PaneMoveView,
              let window = view.window as? WorkspaceWindow,
              sender.draggingDestinationWindow === window, source.model === window.model,
              let data = sender.draggingPasteboard.data(forType: PaneDragPayload.type), data.count < 512,
              let payload = try? JSONDecoder().decode(PaneDragPayload.self, from: data), payload.pane == source.paneID,
              source.window === window || (source.window == nil && window.model.paneDragging.payload == payload && payload.tab != window.model.selectedTab),
              let root = window.contentView else { return nil }
        guard !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let terminal = view as? TerminalView, window.model.panes[pane]?.view !== terminal { return nil }
        let location = root.convert(sender.draggingLocation, from: nil)
        let point = NSPoint(x: location.x, y: root.isFlipped ? location.y : root.bounds.height - location.y)
        guard let rect = window.model.presentedPaneFrame(pane),
              let placement = window.model.paneDropPlacement(payload, target: pane, point: point, frame: rect) else { return nil }
        return (window.model, payload, placement)
    }
    func update(_ sender: NSDraggingInfo, view: NSView, pane: UUID) -> NSDragOperation {
        guard let (model, payload, placement) = proposal(sender, view: view, pane: pane),
              let rect = model.paneDropPreviewFrame(payload, target: pane, placement: placement) else { leave(sender); return [] }
        self.model = model
        sequence = sender.draggingSequenceNumber
        model.paneDragging.hover(PaneDropPreview(pane: pane, placement: placement, destination: id, rect: rect))
        return .move
    }
    func prepare(_ sender: NSDraggingInfo, view: NSView, pane: UUID) -> Bool { proposal(sender, view: view, pane: pane) != nil }
    func perform(_ sender: NSDraggingInfo, view: NSView, pane: UUID) -> Bool {
        guard let (model, payload, placement) = proposal(sender, view: view, pane: pane) else { leave(sender); return false }
        return model.dropPane(payload, target: pane, placement: placement)
    }
    func leave(_ sender: NSDraggingInfo? = nil) {
        if let sender, sequence != sender.draggingSequenceNumber { return }
        model?.paneDragging.leave(id); model = nil; sequence = nil
    }
}

struct PaneDropPreviewView: View {
    @ObservedObject var controller: PaneDragController
    let origin: NSPoint
    var body: some View {
        GeometryReader { _ in
            if let preview = controller.preview {
                let rect = preview.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                RoundedRectangle(cornerRadius: PaneDropPreviewStyle.cornerRadius).fill(Color.accentColor.opacity(PaneDropPreviewStyle.fillOpacity))
                    .overlay(RoundedRectangle(cornerRadius: PaneDropPreviewStyle.cornerRadius).strokeBorder(Color.accentColor, lineWidth: PaneDropPreviewStyle.strokeWidth))
                    .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
            }
        }.allowsHitTesting(false)
    }
}

struct PaneMoveHandle: NSViewRepresentable {
    let model: WorkspaceModel
    let paneID: UUID
    func makeNSView(context: Context) -> PaneMoveView { PaneMoveView(model: model, paneID: paneID) }
    func updateNSView(_ view: PaneMoveView, context: Context) {
        view.model = model
        view.moveElement.setAccessibilityLabel(L(format: "Move %@ pane", model.panes[paneID]?.title ?? "terminal"))
    }
}

final class PaneMoveAccessibilityElement: NSAccessibilityElement {
    weak var owner: PaneMoveView?
    override func accessibilityFrame() -> NSRect { owner?.titleRegionOnScreen ?? .zero }
    override func accessibilityParent() -> Any? { owner }
    override func isAccessibilityElement() -> Bool { true }
}

final class PaneMoveView: NSView, NSDraggingSource {
    weak var model: WorkspaceModel?
    let paneID: UUID
    private var press: NSEvent?
    private var sessions: [ObjectIdentifier: PaneDragSessionRecord] = [:]
    private let destination = PaneDropDestination()
    private var applicationObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?
    init(model: WorkspaceModel, paneID: UUID) {
        self.model = model; self.paneID = paneID
        super.init(frame: .zero)
        registerForDraggedTypes([PaneDragPayload.type])
        setAccessibilityElement(true); setAccessibilityRole(.button)
        applicationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: NSApp, queue: .main) { [weak self] _ in self?.press = nil }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        if let applicationObserver { NotificationCenter.default.removeObserver(applicationObserver) }
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
    }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    var presentationEligible: Bool { model?.canUseDockedPaneHeader(paneID) == true && window === model?.window }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard let model, model.canUseDockedPaneHeader(paneID), window === model.window else { return false }
        model.focus(paneID); return true
    }
    /// Baseline: only the icon and title move the pane; the rest of the header is title bar.
    private func inTitle(_ event: NSEvent) -> Bool {
        PaneHeaderView.titleRegion(for: paneID, in: window)?.contains(event.locationInWindow) ?? true
    }
    // Build 1853 keeps the arrow over the move handle (the capsule and move glyph are
    // the only hint), so this view sets no cursor of its own.
    /// Build 1758 exposes "Move … pane" as a button over the title capsule only.
    /// SwiftUI reports a hosted view by its layout frame, so the handle is a
    /// child element whose frame follows the capsule.
    lazy var moveElement: PaneMoveAccessibilityElement = {
        let element = PaneMoveAccessibilityElement()
        element.owner = self
        element.setAccessibilityRole(.button)
        element.setAccessibilityParent(self)
        return element
    }()
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { titleRegionOnScreen == nil ? [] : [moveElement] }
    var titleRegionOnScreen: NSRect? {
        guard let window, let region = PaneHeaderView.titleRegion(for: paneID, in: window), !region.isEmpty else { return nil }
        return window.convertToScreen(region)
    }
    /// Layout identity when the press began; a drag starts only while it still holds.
    /// Read from the model, since SwiftUI need not re-render the handle after a split.
    private var pressLayout: (style: WorkspacePaneStyle, revision: UInt64)?
    override func mouseDown(with event: NSEvent) {
        press = presentationEligible ? event : nil
        pressLayout = model.map { ($0.paneStyle, $0.paneGeometryRevision) }
    }
    override func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        guard accessibilityPerformPress() else { return }
        if event.clickCount == 2, !inTitle(press), let window, window === model?.window {
            TitlebarDoubleClick.perform(window)
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let pressLayout, model?.paneStyle == pressLayout.style, model?.paneGeometryRevision == pressLayout.revision else { press = nil; return }
        guard let press, hypot(event.locationInWindow.x - press.locationInWindow.x,
                              event.locationInWindow.y - press.locationInWindow.y) >= 4,
              let model, let window = self.window, window === model.window,
              let root = window.contentView else { return }
        if !inTitle(press) {
            // The rest of the header is title bar.
            self.press = nil
            if press.clickCount == 1 { window.performDrag(with: press) }
            return
        }
        // Baseline: the title is the pane's move handle; with a single pane, dragging it does nothing.
        if !model.canDragPane(paneID) { self.press = nil; return }
        let header = PaneHeaderView.header(for: paneID, in: window)
        let label = header?.dragLabel
        let chip = PaneDragChip(program: model.panes[paneID]?.programName ?? "zsh", title: label?.title ?? "terminal",
            path: label?.path ?? "", foreground: label?.foreground ?? .labelColor, secondary: label?.secondary ?? .secondaryLabelColor,
            dark: model.dark)
        let rect = chip.frame(pointer: root.convert(press.locationInWindow, from: nil), flipped: root.isFlipped)
        let image = chip.image()
        guard let payload = model.beginPaneDrag(paneID) else { self.press = nil; return }
        guard let data = try? JSONEncoder().encode(payload) else {
            model.paneDragging.end(payload.token); self.press = nil; return
        }
        let board = NSPasteboardItem(); board.setData(data, forType: PaneDragPayload.type)
        let item = NSDraggingItem(pasteboardWriter: board)
        // The header is much shorter than the pane. Start from the root so AppKit does not
        // clip the pane image to the handle; the original press retains the grip.
        item.setDraggingFrame(rect, contents: image)
        self.press = nil
        header?.endTitleHover()
        let input = model.paneDragging.input
        let session = root.beginDraggingSession(with: [item], event: press, source: self)
        sessions[ObjectIdentifier(session)] = PaneDragSessionRecord(token: payload.token, input: input)
        #if DEBUG
        model.paneDragging.nativeBegan()
        #endif
        session.draggingFormation = .none
        session.animatesToStartingPositionsOnCancelOrFail = true
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard let record = sessions.removeValue(forKey: ObjectIdentifier(session)) else { return }
        #if DEBUG
        model?.paneDragging.nativeEnded(operation)
        #endif
        model?.finishPaneDragSession(record.token, input: record.input)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        press = nil; destination.leave()
        if newWindow !== window {
            for record in sessions.values {
                if newWindow == nil, let model, !model.isClosed,
                   model.paneDragging.payload?.token == record.token,
                   model.paneDragging.payload?.tab != model.selectedTab {
                    continue
                }
                model?.paneDragging.end(record.token)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main) { [weak self] _ in self?.press = nil }
        }
    }
    override func viewDidHide() { press = nil; super.viewDidHide() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { destination.update(sender, view: self, pane: paneID) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { destination.update(sender, view: self, pane: paneID) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { destination.prepare(sender, view: self, pane: paneID) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { destination.perform(sender, view: self, pane: paneID) }
    override func draggingExited(_ sender: NSDraggingInfo?) { destination.leave(sender) }
    override func draggingEnded(_ sender: NSDraggingInfo) { destination.leave(sender) }
}

/// Show a dragged pane as a small capsule beside the pointer: the program tile, then
/// the title and path (13 pt), on a light plate with a grey rim and a soft shadow.
/// Measured on Build 1853: 129 × 30 pt for "zsh ~/repos", top-left 12 pt right of and
/// 11 pt below the pointer.
struct PaneDragChip {
    static let height: CGFloat = 30
    static let leading: CGFloat = 12, tile: CGFloat = 24, tileGap: CGFloat = 9, trailing: CGFloat = 12
    static let pointerOffset = CGSize(width: 12, height: 11)
    /// Room around the capsule for its shadow.
    static let margin: CGFloat = 12
    let program: String
    let title: String
    let path: String
    let foreground: NSColor
    let secondary: NSColor
    let dark: Bool

    private var text: NSAttributedString {
        let font = NSFont.systemFont(ofSize: 13)
        let value = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: foreground])
        if !path.isEmpty {
            value.append(NSAttributedString(string: " " + path, attributes: [.font: font, .foregroundColor: secondary]))
        }
        return value
    }
    var capsuleSize: NSSize {
        NSSize(width: (Self.leading + Self.tile + Self.tileGap + ceil(text.size().width) + Self.trailing).rounded(), height: Self.height)
    }
    /// The image's frame in the dragging view, with the capsule placed off the pointer.
    func frame(pointer: NSPoint, flipped: Bool) -> NSRect {
        let size = capsuleSize
        let y = flipped ? pointer.y + Self.pointerOffset.height : pointer.y - Self.pointerOffset.height - size.height
        return NSRect(x: pointer.x + Self.pointerOffset.width, y: y, width: size.width, height: size.height)
            .insetBy(dx: -Self.margin, dy: -Self.margin)
    }
    func image() -> NSImage {
        let size = capsuleSize, margin = Self.margin
        return NSImage(size: NSSize(width: size.width + margin * 2, height: size.height + margin * 2), flipped: false) { _ in
            let capsule = NSRect(x: margin, y: margin, width: size.width, height: size.height)
            let shape = NSBezierPath(roundedRect: capsule, xRadius: size.height / 2, yRadius: size.height / 2)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setShadow(offset: CGSize(width: 0, height: -3), blur: 10,
                color: NSColor.black.withAlphaComponent(dark ? 0.45 : 0.22).cgColor)
            (dark ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1) : NSColor(srgbRed: 234 / 255, green: 236 / 255, blue: 237 / 255, alpha: 1)).setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            let rim = NSBezierPath(roundedRect: capsule.insetBy(dx: 0.25, dy: 0.25), xRadius: size.height / 2 - 0.25, yRadius: size.height / 2 - 0.25)
            rim.lineWidth = 0.5
            (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor(srgbRed: 158 / 255, green: 156 / 255, blue: 160 / 255, alpha: 1)).setStroke()
            rim.stroke()
            let tileRect = NSRect(x: capsule.minX + Self.leading, y: capsule.midY - Self.tile / 2, width: Self.tile, height: Self.tile)
            // Tiles carry a one-point rim outside their nominal square, as in the sidebar.
            if let tile = ProgramIconCatalog.tile(for: program, side: Self.tile + 2, dark: dark) {
                tile.draw(in: tileRect.insetBy(dx: -1, dy: -1))
            }
            let text = self.text, textSize = text.size()
            text.draw(at: NSPoint(x: tileRect.maxX + Self.tileGap, y: capsule.midY - textSize.height / 2))
            return true
        }
    }
}
