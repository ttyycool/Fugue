import AppKit
import SwiftUI

// Dragging a tab row in the sidebar, as the terminal's sidebar does (`TabReordering.swift`): a
// press and a 5 pt pull lift the row; along its session the other rows make room, over another
// session of the same server that session is outlined and a line marks the slot (a collapsed
// one opens after 0.6 s), under the host's last session the tab starts a new session, and Esc
// or a release outside the sidebar puts it back. The tab moves on the server (window.move,
// session.reorder_windows), whose events bring the change to every client. There is one Deck
// window, so a tab pulled out of the list does not tear off into a window of its own: released
// there, it goes back.
//
// The drag lives in the view (`DeckTabDragController`); the store is written once, on release.

/// One tab of a session group as a drag sees it: a Fugue window and its rows (a tab split into
/// agent panes has a row per pane).
struct DeckTabDragUnit: Equatable {
    var windowID: String
    var rowKeys: [String]
}

/// A session group of the sidebar, top to bottom as listed.
struct DeckTabDragGroup: Equatable {
    var hostID: String
    var sessionID: String
    /// The server the session's tabs run on: the remote host this Mac's server keeps the
    /// session for (`host_id`), else empty. A tab moves only among the sessions of its server.
    var route: String
    var collapsed: Bool
    /// Its tabs Deck lists, in order (shell tabs Deck leaves out are not among them).
    var units: [DeckTabDragUnit]
    /// Every window the session has on its server, shells included.
    var windowCount: Int

    var key: String { "\(hostID)::\(sessionID)" }
}

/// The list's frames (in `DeckTabDragController.space`), by row key, group key and host id.
struct DeckTabDragFrames {
    var rows: [String: CGRect] = [:]
    var groups: [String: CGRect] = [:]
    var hosts: [String: CGRect] = [:]

    func frame(of unit: DeckTabDragUnit) -> CGRect? {
        let frames = unit.rowKeys.compactMap { rows[$0] }
        guard frames.count == unit.rowKeys.count, let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }
}

/// Where a released tab goes other than along its own session.
enum DeckTabDropTarget: Equatable {
    /// Into another session, before its `index`-th listed tab (at the end past the last).
    case session(hostID: String, sessionID: String, index: Int)
    /// A new session of the host.
    case newSession(hostID: String)
}

/// What a release does.
enum DeckTabDragOutcome: Equatable {
    case cancel
    /// The session's listed tabs in this order.
    case reorder(hostID: String, sessionID: String, windowIDs: [String])
    /// Into another session, before `beforeWindowID` (one of its listed tabs), or after its
    /// last listed tab when nil.
    case move(hostID: String, sessionID: String, windowID: String, toSessionID: String, before: String?, after: String?)
    case newSession(hostID: String, sessionID: String, windowID: String)
}

enum DeckTabDragGeometry {
    /// The terminal's `TabReorderController.threshold`.
    static let threshold: CGFloat = 5
    /// The terminal's sidebar tear-off distance (`TabLiftGeometry`, 67 pt): pulled further from
    /// its session with no slot under it, the tab would leave; Deck puts it back.
    static let detachDistance: CGFloat = 67
    /// Half the gap between session groups: a group takes the pointer this far above and below.
    static var groupSlack: CGFloat { DeckSidebarGeometry.groupGap / 2 }
    /// The terminal's spring-loaded sessions (`TabDropTarget.springLoadDelay`).
    static let springLoadDelay: TimeInterval = 0.6

    /// The terminal's sidebar pull across the list (`TabLiftGeometry.crossAxisOffset`).
    static func crossAxisOffset(_ distance: CGFloat) -> CGFloat {
        let magnitude = abs(distance)
        let value = min(magnitude, magnitude * 0.27 + 8.25)
        return distance < 0 ? -value : value
    }

    /// The slot a tab whose centre is at `center` takes among `slots` (their centres, in the
    /// original order), from `index`: midpoints between neighbours keep the grip when the pointer
    /// turns back (the terminal's `TabReorderController.move`).
    static func reorderIndex(center: CGFloat, slots: [CGFloat], from index: Int) -> Int {
        guard !slots.isEmpty else { return 0 }
        var index = min(max(0, index), slots.count - 1)
        while index + 1 < slots.count, center > (slots[index] + slots[index + 1]) / 2 { index += 1 }
        while index > 0, center < (slots[index] + slots[index - 1]) / 2 { index -= 1 }
        return index
    }

    /// The slot under `point` for a tab of `source` (the terminal's `dropTarget(at:)`, vertical):
    /// nil over the tab's own session, over a session of another server, and anywhere else.
    static func dropTarget(
        at point: CGPoint, source: DeckTabDragGroup, groups: [DeckTabDragGroup], frames: DeckTabDragFrames
    ) -> DeckTabDropTarget? {
        let slack = groupSlack
        if let group = groups.first(where: { frames.groups[$0.key]?.insetBy(dx: 0, dy: -slack).contains(point) == true }) {
            guard group.key != source.key, group.hostID == source.hostID, group.route == source.route else { return nil }
            let rows = group.units.compactMap { frames.frame(of: $0) }
            let index = group.collapsed || rows.count != group.units.count
                ? group.units.count
                : rows.filter { $0.midY < point.y }.count
            return .session(hostID: group.hostID, sessionID: group.sessionID, index: index)
        }
        // Under the host's last session: a new session there. It needs a tab to leave behind,
        // or the session would only change its name.
        guard source.windowCount > 1,
              let bottom = groups.filter({ $0.hostID == source.hostID }).compactMap({ frames.groups[$0.key]?.maxY }).max(),
              point.y > bottom + slack,
              frames.hosts[source.hostID].map({ point.x >= $0.minX && point.x < $0.maxX }) ?? true else { return nil }
        // Not past the next host's header.
        if let next = frames.hosts.filter({ $0.key != source.hostID && $0.value.minY >= bottom }).map(\.value.minY).min(),
           point.y > next + DeckSidebarGeometry.hostHeaderHeight {
            return nil
        }
        return .newSession(hostID: source.hostID)
    }

    /// The listed tabs in `order`, placed among all of the session's windows: the windows Deck
    /// does not list (shell tabs) keep their places.
    static func completedWindowOrder(listed order: [String], all: [String]) -> [String] {
        let listed = Set(order)
        let positions = all.indices.filter { listed.contains(all[$0]) }
        guard positions.count == order.count else { return all }
        var result = all
        for (slot, id) in zip(positions, order) { result[slot] = id }
        return result
    }

    /// The server's index for a tab dropped before `before` (one of the destination's windows),
    /// else after `after`; nil (its end) when neither is there.
    static func serverIndex(before: String?, after: String?, all: [String]) -> Int? {
        if let before, let index = all.firstIndex(of: before) { return index }
        if let after, let index = all.firstIndex(of: after) { return index + 1 }
        return nil
    }
}

/// A drag from press to release (the terminal's `TabReorderState`), in list coordinates.
struct DeckTabDragState: Equatable {
    let source: DeckTabDragGroup
    let unit: DeckTabDragUnit
    let origin: CGPoint
    /// The dragged tab's frame at the press.
    let frame: CGRect
    /// The source session's tabs' frames at the press, in the original order.
    let slots: [CGRect]
    var point: CGPoint
    var order: [String]
    var dragging = false
    /// Pulled away from its session with no slot under it, or out of the sidebar: released
    /// there it goes back.
    var detached = false
    var target: DeckTabDropTarget?
    /// Over another session: its listed tab the dragged one would go before, or after (past its
    /// last); both nil for a session that lists none.
    var targetBefore: String?
    var targetAfter: String?

    var originalOrder: [String] { source.units.map(\.windowID) }

    init?(source: DeckTabDragGroup, windowID: String, at point: CGPoint, frames: DeckTabDragFrames) {
        guard let unit = source.units.first(where: { $0.windowID == windowID }) else { return nil }
        let slots = source.units.compactMap { frames.frame(of: $0) }
        guard slots.count == source.units.count, let frame = frames.frame(of: unit), frame.height > 0 else { return nil }
        self.source = source
        self.unit = unit
        self.origin = point
        self.frame = frame
        self.slots = slots
        self.point = point
        self.order = source.units.map(\.windowID)
    }

    /// How far the tab has been pulled from its session: across the list, and along it past the
    /// first or last slot (the terminal's `liftDistance`).
    func liftDistance(at point: CGPoint) -> CGFloat {
        let across = point.x - origin.x
        guard let first = slots.map(\.midY).min(), let last = slots.map(\.midY).max() else { return across }
        let center = frame.midY + point.y - origin.y
        return hypot(across, max(0, first - center, center - last))
    }

    mutating func move(to point: CGPoint, groups: [DeckTabDragGroup], frames: DeckTabDragFrames, sidebarWidth: CGFloat) {
        self.point = point
        if !dragging, hypot(point.x - origin.x, point.y - origin.y) < DeckTabDragGeometry.threshold { return }
        dragging = true
        let inSidebar = point.x >= 0 && point.x < sidebarWidth
        target = inSidebar ? DeckTabDragGeometry.dropTarget(at: point, source: source, groups: groups, frames: frames) : nil
        targetBefore = nil
        targetAfter = nil
        if case .session(let hostID, let sessionID, let index)? = target,
           let group = groups.first(where: { $0.hostID == hostID && $0.sessionID == sessionID }) {
            if index < group.units.count { targetBefore = group.units[index].windowID } else { targetAfter = group.units.last?.windowID }
        }
        detached = target == nil && (!inSidebar || abs(liftDistance(at: point)) > DeckTabDragGeometry.detachDistance - 1)
        if target != nil || detached {
            order = originalOrder
            return
        }
        let center = frame.midY + point.y - origin.y
        let current = order.firstIndex(of: unit.windowID) ?? 0
        let index = DeckTabDragGeometry.reorderIndex(center: center, slots: slots.map(\.midY), from: current)
        var next = originalOrder.filter { $0 != unit.windowID }
        next.insert(unit.windowID, at: min(index, next.count))
        order = next
    }

    var outcome: DeckTabDragOutcome {
        guard dragging, !detached else { return .cancel }
        switch target {
        case .session(_, let sessionID, _)?:
            return .move(hostID: source.hostID, sessionID: source.sessionID, windowID: unit.windowID,
                         toSessionID: sessionID, before: targetBefore, after: targetAfter)
        case .newSession?:
            return .newSession(hostID: source.hostID, sessionID: source.sessionID, windowID: unit.windowID)
        case nil:
            return order == originalOrder ? .cancel
                : .reorder(hostID: source.hostID, sessionID: source.sessionID, windowIDs: order)
        }
    }

    /// Where the dragged tab is drawn: along its session it slides with the pointer and leans a
    /// little across (the terminal's elastic pull); away from it, it follows the pointer.
    var previewFrame: CGRect {
        let dy = point.y - origin.y, dx = point.x - origin.x
        if target != nil || detached { return frame.offsetBy(dx: dx, dy: dy) }
        return frame.offsetBy(dx: DeckTabDragGeometry.crossAxisOffset(dx), dy: dy)
    }

    /// Each source row's offset for the current order: the rows below or above the slot the tab
    /// moves to make room for it.
    var rowOffsets: [String: CGFloat] {
        guard let top = slots.map(\.minY).min() else { return [:] }
        let heights = Dictionary(uniqueKeysWithValues: zip(originalOrder, slots.map(\.height)))
        let starts = Dictionary(uniqueKeysWithValues: zip(originalOrder, slots.map(\.minY)))
        var y = top
        var offsets: [String: CGFloat] = [:]
        for id in order {
            guard let unit = source.units.first(where: { $0.windowID == id }), let start = starts[id] else { continue }
            let shift = y - start
            if shift != 0 { for key in unit.rowKeys { offsets[key] = shift } }
            y += heights[id] ?? 0
        }
        return offsets
    }
}

/// What the dragged tab's capsule shows.
struct DeckTabDragPreviewContent: Equatable {
    var title: String
    var programName: String
    var agentName: String
}

/// The part of a drag the rows draw: it changes when the tab crosses a slot or enters a
/// session, not on every pointer move.
struct DeckTabDragLayout: Equatable {
    var sourceKey: String
    /// Rows not drawn in place (the dragged tab's, while its capsule is up or it is on its way
    /// to another session).
    var hidden: Set<String>
    var offsets: [String: CGFloat]
    var target: DeckTabDropTarget?
    /// The row the slot line is drawn on, above it or (past the last) below it.
    var lineRow: String?
    var lineBelow = false
    /// The capsule; nil once it has settled.
    var preview: DeckTabDragPreviewContent?
}

/// One sidebar's tab drag. The rows, the outline and the capsule each read only what they draw:
/// the capsule its frame on every move, the rest `layout`. Nothing is written to the store until
/// the release, apart from opening a collapsed session the tab rests on.
@MainActor @Observable
final class DeckTabDragController {
    nonisolated static let space = "deck-sidebar-tabs"

    private(set) var layout: DeckTabDragLayout?
    private(set) var previewFrame: CGRect = .zero

    /// Frames reported by the list; read on press and on each move, never drawn from.
    @ObservationIgnored var frames = DeckTabDragFrames()
    /// The visible part of the list, in list coordinates.
    @ObservationIgnored var viewport: CGRect = .infinite
    @ObservationIgnored private(set) var state: DeckTabDragState?
    @ObservationIgnored private var groups: [DeckTabDragGroup] = []
    @ObservationIgnored private var width: CGFloat = 0
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var springLoad: Timer?
    @ObservationIgnored private var springSession: String?
    /// Esc ended the drag: the rest of the gesture is ignored.
    @ObservationIgnored private var ignoringGesture = false
    @ObservationIgnored private var token = UUID()

    /// The sidebar's session groups as listed now, and its width.
    @ObservationIgnored var snapshot: () -> (groups: [DeckTabDragGroup], width: CGFloat) = { ([], 0) }
    /// Opens a collapsed session the tab rests on.
    @ObservationIgnored var openSession: (_ hostID: String, _ sessionID: String) -> Void = { _, _ in }
    /// Carries out a release; the drag's look stays until it returns.
    @ObservationIgnored var perform: (DeckTabDragOutcome) async -> Void = { _ in }

    var isDragging: Bool { state?.dragging == true }

    // MARK: Gesture

    func gestureChanged(windowID: String, groupKey: String, start: CGPoint, location: CGPoint, preview: DeckTabDragPreviewContent) {
        guard !ignoringGesture else { return }
        if state == nil {
            guard begin(windowID: windowID, groupKey: groupKey, at: start, preview: preview) else { return }
        }
        update(to: location)
    }

    func gestureEnded(location: CGPoint) {
        if ignoringGesture { ignoringGesture = false; return }
        guard state != nil else { return }
        let outcome = end(at: location)
        guard outcome != .cancel else { return }
        let mine = token
        Task { @MainActor in
            await perform(outcome)
            // In the same turn as the store's change: the rows go from the drag's look to the
            // new order in one frame.
            if token == mine { layout = nil }
        }
    }

    /// The gesture went away without a release (the window closed, the view left).
    func gestureReset() {
        ignoringGesture = false
        if state != nil { cancel() }
    }

    // MARK: Drag

    @discardableResult
    func begin(windowID: String, groupKey: String, at point: CGPoint, preview: DeckTabDragPreviewContent) -> Bool {
        let (groups, width) = snapshot()
        guard let source = groups.first(where: { $0.key == groupKey }),
              let state = DeckTabDragState(source: source, windowID: windowID, at: point, frames: frames) else { return false }
        self.groups = groups
        self.width = width
        self.state = state
        token = UUID()
        previewFrame = state.frame
        layout = DeckTabDragLayout(sourceKey: groupKey, hidden: [], offsets: [:], preview: preview)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let code = event.keyCode
                return MainActor.assumeIsolated { self.takesKey(code) } ? nil : event
            }
        }
        return true
    }

    /// Esc during a drag puts the tab back; the rest of the gesture is ignored. Other keys pass.
    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        takesKey(event.keyCode) ? nil : event
    }

    private func takesKey(_ keyCode: UInt16) -> Bool {
        guard keyCode == 53, state != nil else { return false }
        cancel(fromKey: true)
        return true
    }

    func update(to point: CGPoint) {
        guard var state else { return }
        state.move(to: point, groups: groups, frames: frames, sidebarWidth: width)
        if state.dragging, !viewport.contains(CGPoint(x: max(0, min(point.x, width - 1)), y: point.y)) {
            // Above or below the visible list: as out of the sidebar.
            state.target = nil
            state.targetBefore = nil
            state.targetAfter = nil
            state.detached = true
            state.order = state.originalOrder
        }
        self.state = state
        guard state.dragging else { return }
        if previewFrame != state.previewFrame { previewFrame = state.previewFrame }
        let next = layoutFor(state)
        if layout != next { layout = next }
        springLoadIfNeeded(state.target)
    }

    /// The release: what it does, the rows left as they will be drawn after it.
    func end(at point: CGPoint) -> DeckTabDragOutcome {
        update(to: point)
        guard let state else { return .cancel }
        let outcome = state.outcome
        stopTracking()
        self.state = nil
        let motion = DeckSidebarGeometry.motion
        switch outcome {
        case .cancel:
            settle(to: state.frame, offsets: [:], motion: motion)
        case .reorder:
            // The rows, the dragged one too, stay where they were dropped until the store has
            // the new order.
            let offsets = state.rowOffsets
            let shift = state.unit.rowKeys.first.flatMap { offsets[$0] } ?? 0
            settle(to: state.frame.offsetBy(dx: 0, dy: shift), offsets: offsets, motion: motion)
        case .move, .newSession:
            // The tab shows where it lands once the server has moved it.
            layout = DeckTabDragLayout(sourceKey: state.source.key, hidden: Set(state.unit.rowKeys), offsets: [:])
        }
        return outcome
    }

    func cancel() { cancel(fromKey: false) }

    private func cancel(fromKey: Bool) {
        guard let state else { return }
        stopTracking()
        self.state = nil
        if fromKey { ignoringGesture = true }
        settle(to: state.frame, offsets: [:], motion: DeckSidebarGeometry.motion)
    }

    /// The capsule glides to `frame` and gives way to the row.
    private func settle(to frame: CGRect, offsets: [String: CGFloat], motion: Animation?) {
        let mine = UUID()
        token = mine
        guard var current = layout else { return }
        current.target = nil
        current.lineRow = nil
        if let motion {
            withAnimation(motion) {
                previewFrame = frame
                current.offsets = offsets
                layout = current
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, self.token == mine else { return }
                self.layout = offsets.isEmpty ? nil : self.layout.map { var held = $0; held.preview = nil; held.hidden = []; return held }
            }
        } else {
            layout = offsets.isEmpty ? nil : DeckTabDragLayout(sourceKey: current.sourceKey, hidden: [], offsets: offsets)
        }
    }

    private func stopTracking() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        springLoad?.invalidate()
        springLoad = nil
        springSession = nil
    }

    private func layoutFor(_ state: DeckTabDragState) -> DeckTabDragLayout {
        var next = DeckTabDragLayout(
            sourceKey: state.source.key, hidden: Set(state.unit.rowKeys),
            offsets: state.target == nil && !state.detached ? state.rowOffsets : [:],
            target: state.target, preview: layout?.preview
        )
        if case .session(let hostID, let sessionID, let index)? = state.target,
           let group = groups.first(where: { $0.hostID == hostID && $0.sessionID == sessionID }),
           !group.collapsed, !group.units.isEmpty {
            if index < group.units.count {
                next.lineRow = group.units[index].rowKeys.first
            } else {
                next.lineRow = group.units[group.units.count - 1].rowKeys.last
                next.lineBelow = true
            }
        }
        return next
    }

    /// Resting on a collapsed session opens it, so the tab can go among its rows.
    private func springLoadIfNeeded(_ target: DeckTabDropTarget?) {
        var key: String?
        if case .session(let hostID, let sessionID, _)? = target,
           groups.contains(where: { $0.hostID == hostID && $0.sessionID == sessionID && $0.collapsed }) {
            key = "\(hostID)::\(sessionID)"
        }
        guard key != springSession else { return }
        springLoad?.invalidate()
        springLoad = nil
        springSession = key
        guard let key, case .session(let hostID, let sessionID, _)? = target else { return }
        let timer = Timer(timeInterval: DeckTabDragGeometry.springLoadDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.springSession == key, self.state != nil else { return }
                self.openSession(hostID, sessionID)
                if let index = self.groups.firstIndex(where: { $0.key == key }) { self.groups[index].collapsed = false }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        springLoad = timer
    }
}

/// The drag's part of a tab row: its frame for the drag, its place while the others make room,
/// the slot line, and the gesture.
struct DeckTabDragRow: ViewModifier {
    let controller: DeckTabDragController
    let rowKey: String
    let windowID: String
    let groupKey: String
    let preview: DeckTabDragPreviewContent
    let palette: DeckPalette

    @GestureState private var pressed = false

    func body(content: Content) -> some View {
        let layout = controller.layout
        let offset = layout?.offsets[rowKey] ?? 0
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DeckTabDragController.space)) } action: { frame in
                controller.frames.rows[rowKey] = frame
            }
            .onDisappear { controller.frames.rows[rowKey] = nil }
            .overlay {
                if layout?.lineRow == rowKey {
                    let below = layout?.lineBelow == true
                    Capsule().fill(palette.accent)
                        .frame(height: 2)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: below ? .bottom : .top)
                        .offset(y: below ? 1 : -1)
                        .allowsHitTesting(false)
                }
            }
            .offset(y: offset)
            .animation(DeckSidebarGeometry.motion, value: offset)
            .opacity(layout?.hidden.contains(rowKey) == true ? 0 : 1)
            // Ahead of the row's own `Button`: as a plain `.gesture` the button held every mouse
            // event until the release, and the whole drag then ran at once (nothing moved while
            // dragging, then the list jumped). A press with no 5 pt pull fails the drag at the
            // release and the button's click goes through.
            .highPriorityGesture(
                DragGesture(minimumDistance: DeckTabDragGeometry.threshold, coordinateSpace: .named(DeckTabDragController.space))
                    .updating($pressed) { _, pressed, _ in pressed = true }
                    .onChanged { value in
                        controller.gestureChanged(windowID: windowID, groupKey: groupKey, start: value.startLocation,
                                                  location: value.location, preview: preview)
                    }
                    .onEnded { value in controller.gestureEnded(location: value.location) }
            )
            .onChange(of: pressed) { _, pressed in
                if !pressed { DispatchQueue.main.async { controller.gestureReset() } }
            }
    }
}

/// A session group's frame for the drag, and its outline while a tab would go into it.
struct DeckTabDropOutline: View {
    let controller: DeckTabDragController
    let groupKey: String
    let palette: DeckPalette

    var body: some View {
        let targeted: Bool = {
            if case .session(let hostID, let sessionID, _)? = controller.layout?.target { return "\(hostID)::\(sessionID)" == groupKey }
            return false
        }()
        Color.clear
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DeckTabDragController.space)) } action: { frame in
                controller.frames.groups[groupKey] = frame
            }
            .onDisappear { controller.frames.groups[groupKey] = nil }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.accent.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
                        .padding(.horizontal, 4)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Under a host's last session while a tab held there would start a session of its own.
struct DeckNewSessionDropSlot: View {
    let controller: DeckTabDragController
    let hostID: String
    let palette: DeckPalette

    var body: some View {
        if controller.layout?.target == .newSession(hostID: hostID) {
            Text("新建会话")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.accent.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                .padding(.horizontal, 4)
                .padding(.top, DeckSidebarGeometry.groupGap)
                .allowsHitTesting(false)
        }
    }
}

/// The dragged tab's capsule, over the list.
struct DeckTabDragCapsule: View {
    let controller: DeckTabDragController
    let palette: DeckPalette

    var body: some View {
        if let preview = controller.layout?.preview {
            let frame = controller.previewFrame
            HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                DeckProgramTileView(
                    program: DeckProgramTile.tileProgram(programName: preview.programName, agentName: preview.agentName),
                    side: DeckSidebarGeometry.iconSide, palette: palette
                )
                Text(preview.title)
                    .font(.system(size: DeckSidebarGeometry.titleSize))
                    .foregroundStyle(palette.fg)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, DeckSidebarGeometry.rowLeading)
            .padding(.trailing, DeckSidebarGeometry.rowTrailing)
            .frame(height: DeckSidebarGeometry.rowHeight)
            .background(Capsule().fill(palette.raisedBg))
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.5))
            .shadow(color: .black.opacity(palette.isDark ? 0.45 : 0.16), radius: 8, y: 3)
            .padding(.horizontal, DeckSidebarGeometry.rowInset)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// `DeckTabDragRow` on a row that can be dragged (a `windowID`), nothing on one that cannot
/// (pinned and Activity rows, a filtered list, a row being renamed).
struct DeckTabDragRowIfAny: ViewModifier {
    let controller: DeckTabDragController
    let rowKey: String
    let windowID: String?
    let groupKey: String
    let preview: DeckTabDragPreviewContent
    let palette: DeckPalette

    func body(content: Content) -> some View {
        if let windowID {
            content.modifier(DeckTabDragRow(controller: controller, rowKey: rowKey, windowID: windowID,
                                            groupKey: groupKey, preview: preview, palette: palette))
        } else {
            content
        }
    }
}
