import AppKit
import SwiftUI

// Dragging a session (group) header in Deck's sidebar, as the terminal's sidebar does
// (`SessionDragging.swift` / `TabReordering.swift`): a press on the session name and a 5 pt pull
// lift the whole session group onto a rounded card that follows the pointer vertically, sibling
// sessions in the same host section make room as its leading edge crosses their midpoint, Esc puts
// it back, and releasing commits the new order once through the server (`session.reorder`).
//
// Like `DeckSidebarTabDrag`, the drag lives in a view-local `@Observable` controller so moving the
// pointer updates only the lifted group's offset while sibling rows react only when the slot order
// changes.

/// A visible session group as a session drag sees it, top to bottom in its host section.
struct DeckSessionDragGroup: Equatable {
    var hostID: String
    var sessionID: String

    var key: String { "\(hostID)::\(sessionID)" }
}

/// What releasing a dragged session does.
enum DeckSessionDragOutcome: Equatable {
    case cancel
    /// The host's listed sessions in this new order (session IDs).
    case reorder(hostID: String, sessionIDs: [String])
}

enum DeckSessionDragGeometry {
    /// Matches the terminal's `SessionDragGeometry.threshold`.
    static let threshold: CGFloat = 5
    static var gap: CGFloat { DeckSidebarGeometry.groupGap }
    static let cardOutset: CGFloat = 3
    static let cardCornerRadius: CGFloat = 16

    struct Layout: Equatable {
        /// Group keys in the new visual order.
        var order: [String]
        /// Offset from the dragged group's original `minY` to its slot in `order`.
        var draggedSlotOffset: CGFloat
        /// Per-group vertical offsets for all non-dragged groups relative to their original frames.
        var siblingOffsets: [String: CGFloat]
    }

    /// Computes the new group order and vertical offsets when the dragged group's top is at `top`.
    /// Matches `SessionDragGeometry.layout`: a dragged group passes a neighbour once its leading
    /// edge crosses that neighbour's midpoint.
    static func layout(
        groupKey: String,
        order: [String],
        frames: [String: CGRect],
        top: CGFloat
    ) -> Layout {
        guard let dragged = frames[groupKey], let start = order.firstIndex(of: groupKey) else {
            return Layout(order: order, draggedSlotOffset: 0, siblingOffsets: [:])
        }
        let others = order.filter { $0 != groupKey }
        var index = 0
        for (position, id) in others.enumerated() {
            guard let frame = frames[id] else { continue }
            let above = position < start
            if above ? top > frame.midY : top + dragged.height > frame.midY {
                index = position + 1
            }
        }
        var next = others
        next.insert(groupKey, at: index)

        let first = order.compactMap { frames[$0]?.minY }.min() ?? dragged.minY
        var y = first
        var siblingOffsets: [String: CGFloat] = [:]
        var draggedSlotOffset: CGFloat = 0
        for id in next {
            guard let frame = frames[id] else { continue }
            let shift = y - frame.minY
            if id == groupKey {
                draggedSlotOffset = shift
            } else if shift != 0 {
                siblingOffsets[id] = shift
            }
            y += frame.height + gap
        }
        return Layout(order: next, draggedSlotOffset: draggedSlotOffset, siblingOffsets: siblingOffsets)
    }
}

/// Pure drag state from press to release, in `DeckTabDragController.space` coordinates.
struct DeckSessionDragState: Equatable {
    let hostID: String
    let groupKey: String
    let sessionID: String
    let originalOrder: [String]
    let sessionIDByKey: [String: String]
    let frames: [String: CGRect]
    let origin: CGPoint
    var point: CGPoint
    var dragging = false
    var order: [String]
    var siblingOffsets: [String: CGFloat] = [:]
    var draggedSlotOffset: CGFloat = 0

    init?(groupKey: String, groups: [DeckSessionDragGroup], frames: [String: CGRect], at point: CGPoint) {
        guard let source = groups.first(where: { $0.key == groupKey }) else { return nil }
        let hostGroups = groups.filter { $0.hostID == source.hostID }
        let order = hostGroups.map(\.key)
        guard order.count > 1,
              order.allSatisfy({ frames[$0] != nil }),
              let dragged = frames[groupKey], dragged.height > 0 else {
            return nil
        }
        self.hostID = source.hostID
        self.groupKey = groupKey
        self.sessionID = source.sessionID
        self.originalOrder = order
        self.sessionIDByKey = Dictionary(uniqueKeysWithValues: hostGroups.map { ($0.key, $0.sessionID) })
        self.frames = frames
        self.origin = point
        self.point = point
        self.order = order
    }

    /// Vertical translation of the lifted group from its original layout position.
    var liftedOffset: CGFloat { point.y - origin.y }

    mutating func move(to point: CGPoint) {
        self.point = point
        if !dragging {
            guard hypot(point.x - origin.x, point.y - origin.y) >= DeckSessionDragGeometry.threshold else { return }
            dragging = true
        }
        guard let dragged = frames[groupKey] else { return }
        let computed = DeckSessionDragGeometry.layout(
            groupKey: groupKey,
            order: originalOrder,
            frames: frames,
            top: dragged.minY + (point.y - origin.y)
        )
        order = computed.order
        siblingOffsets = computed.siblingOffsets
        draggedSlotOffset = computed.draggedSlotOffset
    }

    var outcome: DeckSessionDragOutcome {
        guard dragging, order != originalOrder else { return .cancel }
        let ids = order.compactMap { sessionIDByKey[$0] }
        guard ids.count == order.count else { return .cancel }
        return .reorder(hostID: hostID, sessionIDs: ids)
    }

    /// Offsets of every group (dragged group included) in the final settled order.
    var settledOffsets: [String: CGFloat] {
        var result = siblingOffsets
        if draggedSlotOffset != 0 {
            result[groupKey] = draggedSlotOffset
        }
        return result
    }
}

/// What sibling groups read during a drag: changes only when slots cross or the drag begins/ends,
/// not on every pointer move.
struct DeckSessionDragLayout: Equatable {
    var liftedKey: String?
    /// While `settlingLifted` is false, holds sibling offsets (the lifted group follows
    /// `controller.liftedOffset`); once settling, holds all groups' settled offsets.
    var offsets: [String: CGFloat]
    var settlingLifted = false
}

/// View-local controller for dragging session groups in `DeckSidebarView`.
@MainActor @Observable
final class DeckSessionDragController {
    private(set) var layout: DeckSessionDragLayout?
    /// Read only by the currently lifted group while the mouse is down.
    private(set) var liftedOffset: CGFloat = 0

    /// Layout frames reported by each session group (un-offset), in `DeckTabDragController.space`.
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored private(set) var state: DeckSessionDragState?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var ignoringGesture = false
    @ObservationIgnored private var token = UUID()

    /// Snapshot of currently visible session groups, top to bottom per host.
    @ObservationIgnored var snapshot: () -> [DeckSessionDragGroup] = { [] }
    /// Commits a reordered host session list once on release.
    @ObservationIgnored var perform: (DeckSessionDragOutcome) async -> Void = { _ in }

    var isDragging: Bool { state?.dragging == true }

    // MARK: Gesture

    func gestureChanged(groupKey: String, start: CGPoint, location: CGPoint) {
        guard !ignoringGesture else { return }
        if state == nil {
            guard begin(groupKey: groupKey, at: start) else { return }
        }
        update(to: location)
    }

    func gestureEnded(location: CGPoint) {
        if ignoringGesture {
            ignoringGesture = false
            return
        }
        guard state != nil else { return }
        let outcome = end(at: location)
        guard outcome != .cancel else { return }
        let mine = token
        Task { @MainActor in
            await perform(outcome)
            if token == mine {
                liftedOffset = 0
                layout = nil
            }
        }
    }

    func gestureReset() {
        ignoringGesture = false
        if state != nil { cancel() }
    }

    // MARK: Drag lifecycle

    @discardableResult
    func begin(groupKey: String, at point: CGPoint) -> Bool {
        let groups = snapshot()
        guard let state = DeckSessionDragState(groupKey: groupKey, groups: groups, frames: frames, at: point) else {
            return false
        }
        self.state = state
        token = UUID()
        liftedOffset = 0
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let code = event.keyCode
                return MainActor.assumeIsolated { self.takesKey(code) } ? nil : event
            }
        }
        return true
    }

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
        state.move(to: point)
        self.state = state
        guard state.dragging else { return }
        let nextOffset = state.liftedOffset
        if liftedOffset != nextOffset { liftedOffset = nextOffset }
        let nextLayout = DeckSessionDragLayout(
            liftedKey: state.groupKey,
            offsets: state.siblingOffsets,
            settlingLifted: false
        )
        if layout != nextLayout { layout = nextLayout }
    }

    func end(at point: CGPoint) -> DeckSessionDragOutcome {
        update(to: point)
        guard let state else { return .cancel }
        let outcome = state.outcome
        stopTracking()
        self.state = nil
        let motion = DeckSidebarGeometry.motion
        switch outcome {
        case .cancel:
            settle(offsets: [:], dropWhenDone: true, motion: motion)
        case .reorder:
            settle(offsets: state.settledOffsets, dropWhenDone: false, motion: motion)
        }
        return outcome
    }

    func cancel() { cancel(fromKey: false) }

    private func cancel(fromKey: Bool) {
        guard state != nil else { return }
        stopTracking()
        state = nil
        if fromKey { ignoringGesture = true }
        settle(offsets: [:], dropWhenDone: true, motion: DeckSidebarGeometry.motion)
    }

    private func settle(offsets: [String: CGFloat], dropWhenDone: Bool, motion: Animation?) {
        let mine = UUID()
        token = mine
        guard let current = layout else {
            liftedOffset = 0
            return
        }
        let settled = DeckSessionDragLayout(
            liftedKey: current.liftedKey,
            offsets: offsets,
            settlingLifted: true
        )
        if let motion {
            withAnimation(motion) {
                layout = settled
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, self.token == mine else { return }
                self.liftedOffset = 0
                if dropWhenDone {
                    self.layout = nil
                } else if var held = self.layout {
                    held.liftedKey = nil
                    self.layout = held
                }
            }
        } else {
            liftedOffset = 0
            layout = dropWhenDone ? nil : DeckSessionDragLayout(liftedKey: nil, offsets: offsets, settlingLifted: true)
        }
    }

    private func stopTracking() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

/// The rounded plate under a lifted session group, matching Fugue Terminal's `SessionDragCard`.
struct DeckSessionDragCard: View {
    let palette: DeckPalette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DeckSessionDragGeometry.cardCornerRadius, style: .continuous)
        shape
            .fill(palette.raisedBg)
            .overlay(shape.fill(Color(white: 0.5).opacity(0.05)))
            .overlay(shape.strokeBorder(Color.white.opacity(palette.isDark ? 0.12 : 0.7), lineWidth: 0.5))
            .shadow(color: .black.opacity(palette.isDark ? 0.4 : 0.16), radius: 8, y: 2)
            .padding(.horizontal, DeckSidebarGeometry.rowInset - DeckSessionDragGeometry.cardOutset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Applies session-drag frame reporting, lifted card, and smooth sibling offsets to a `sessionGroup`.
struct DeckSessionDragGroupModifier: ViewModifier {
    let controller: DeckSessionDragController
    let groupKey: String
    let palette: DeckPalette

    func body(content: Content) -> some View {
        let layout = controller.layout
        let isLifted = layout?.liftedKey == groupKey
        let isFollowingPointer = isLifted && layout?.settlingLifted != true
        let offset = isFollowingPointer
            ? controller.liftedOffset
            : (layout?.offsets[groupKey] ?? 0)
        content
            // Measure before `.offset(y:)` so `frames` always holds the un-offset layout geometry.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DeckTabDragController.space)) } action: { frame in
                controller.frames[groupKey] = frame
            }
            .onDisappear { controller.frames[groupKey] = nil }
            .background {
                if isLifted {
                    DeckSessionDragCard(palette: palette)
                }
            }
            .offset(y: offset)
            .transaction { transaction in
                // Suppress spring animation while actively tracking the pointer and on the handover
                // frame when `layout` clears to `nil` as `ForEach` switches to the new store order
                // (otherwise `offset` returning to 0 would double-shift the reordered groups).
                if layout == nil || isFollowingPointer {
                    transaction.animation = nil
                }
            }
            .animation((layout == nil || isFollowingPointer) ? nil : DeckSidebarGeometry.motion, value: offset)
            .zIndex(isLifted ? 1 : 0)
    }
}

/// Attaches the live drag gesture to a session header's title area (not its trailing buttons).
struct DeckSessionDragHandleModifier: ViewModifier {
    let drag: (controller: DeckSessionDragController, groupKey: String)?

    @GestureState private var pressed = false

    func body(content: Content) -> some View {
        if let drag {
            content
                // Ahead of the header's collapse `Button` so dragging runs live while mouse is down;
                // a click without a 5 pt pull fails the drag and passes through to the button.
                .highPriorityGesture(
                    DragGesture(minimumDistance: DeckSessionDragGeometry.threshold, coordinateSpace: .named(DeckTabDragController.space))
                        .updating($pressed) { _, pressed, _ in pressed = true }
                        .onChanged { value in
                            drag.controller.gestureChanged(
                                groupKey: drag.groupKey,
                                start: value.startLocation,
                                location: value.location
                            )
                        }
                        .onEnded { value in
                            drag.controller.gestureEnded(location: value.location)
                        }
                )
                .onChange(of: pressed) { _, isPressed in
                    if !isPressed {
                        DispatchQueue.main.async { drag.controller.gestureReset() }
                    }
                }
        } else {
            content
        }
    }
}
