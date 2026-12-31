import AppKit
import SwiftUI

/// Reorder sessions by dragging their sidebar header: past a few points the
/// whole session (header and tabs) lifts onto a card that follows the pointer,
/// the other sessions make room as its edge passes their middle, and the order is
/// kept on release (Escape does not cancel). A press that never moves is a click,
/// which collapses or expands the session.
struct SessionDragState: Equatable {
    let session: UUID
    let originalOrder: [UUID]
    /// Group frames in the sidebar document (flipped) at the press.
    let frames: [UUID: CGRect]
    let origin: CGPoint
    var dragging = false
    var order: [UUID]
    /// The lifted session's offset from its slot in `order`.
    var offset: CGFloat = 0
    /// Degrees clockwise; the card leans with sideways pointer speed and settles level.
    var tilt: Double = 0
}

enum SessionDragGeometry {
    /// Start the lift after the pointer leaves a 4 pt neighbourhood.
    static let threshold: CGFloat = 5
    /// Space between session groups: Build 1853 puts one-tab sessions 64 pt apart
    /// (26 pt header, 32 pt row, 6 pt gap).
    static let gap: CGFloat = 6
    /// The lifted card reaches 3 pt past the rows on each side.
    static let cardOutset: CGFloat = 3
    static let cardCornerRadius: CGFloat = 16
    /// The card does not follow the pointer sideways; it leans with its speed instead.
    /// Calibrated on one gesture (90 pt left in four steps): the header leaned about 0.6°, and
    /// Fugue's monitor measures that swing at roughly 600 pt/s once events coalesce.
    static let tiltPerSpeed: Double = 0.6 / 600
    static let maximumTilt: Double = 3
    /// The header still leaned in a capture taken right after a swing, and was level 0.6 s later.
    static let tiltSettleDelay: TimeInterval = 0.3
    /// Build 1853 scrolls the sidebar under a lifted session only once the pointer is well
    /// past the list: 151 / 377 / 590 pt/s with the pointer 30 / 18 / 7 pt below the
    /// window's top, zero from 38 pt down. Against Fugue's list, which starts 48 pt down,
    /// that is 19 pt/s per point beyond a 10 pt margin. `overshoot` is how far past the
    /// list's edge the pointer is (negative inside).
    static func autoscrollSpeed(overshoot: CGFloat) -> CGFloat {
        min(1500, max(0, overshoot - 10) * 19)
    }
    static func tilt(horizontalSpeed: CGFloat) -> Double {
        min(maximumTilt, max(-maximumTilt, Double(horizontalSpeed) * tiltPerSpeed))
    }

    /// Order and offset for the dragged session's top at `top`. It passes a
    /// neighbour once its leading edge crosses that neighbour's middle.
    static func layout(session: UUID, order: [UUID], frames: [UUID: CGRect], top: CGFloat) -> (order: [UUID], offset: CGFloat) {
        guard let dragged = frames[session], let start = order.firstIndex(of: session) else { return (order, 0) }
        let others = order.filter { $0 != session }
        var index = 0
        for (position, id) in others.enumerated() {
            guard let frame = frames[id] else { continue }
            let above = position < start
            if above ? top > frame.midY : top + dragged.height > frame.midY { index = position + 1 }
        }
        var next = others; next.insert(session, at: index)
        let first = order.compactMap { frames[$0]?.minY }.min() ?? dragged.minY
        var slot = first
        for id in next.prefix(index) { slot += (frames[id]?.height ?? 0) + gap }
        return (next, top - slot)
    }
}

final class SessionDragController: ObservableObject {
    @Published private(set) var state: SessionDragState?
    var lifted: UUID? { state?.dragging == true ? state?.session : nil }
    private var lastSample: (x: CGFloat, time: TimeInterval)?
    private var settle: DispatchWorkItem?

    func press(session: UUID, order: [UUID], frames: [UUID: CGRect], at point: CGPoint) {
        settle?.cancel(); lastSample = nil
        guard order.contains(session), frames[session] != nil else { state = nil; return }
        state = SessionDragState(session: session, originalOrder: order, frames: frames, origin: point, order: order)
    }
    /// Returns true once the press has become a drag.
    @discardableResult
    func move(to point: CGPoint, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard var value = state, let frame = value.frames[value.session] else { return false }
        defer { lastSample = (point.x, time) }
        let translation = point.y - value.origin.y
        if !value.dragging {
            guard hypot(point.x - value.origin.x, translation) >= SessionDragGeometry.threshold, value.originalOrder.count > 1 else { return false }
            value.dragging = true
        }
        let next = SessionDragGeometry.layout(session: value.session, order: value.originalOrder, frames: value.frames, top: frame.minY + translation)
        value.order = next.order; value.offset = next.offset
        if let last = lastSample, time > last.time, point.x != last.x {
            // Smoothed so one bunched event does not jolt the card.
            let target = SessionDragGeometry.tilt(horizontalSpeed: (point.x - last.x) / CGFloat(max(time - last.time, 1.0 / 120)))
            value.tilt = value.tilt == 0 ? target : (value.tilt + target) / 2
            scheduleSettle()
        }
        if value != state { state = value }
        return true
    }
    private func scheduleSettle() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, var value = self.state, value.tilt != 0 else { return }
            value.tilt = 0; self.state = value
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionDragGeometry.tiltSettleDelay, execute: work)
    }
    func end() { settle?.cancel(); lastSample = nil; state = nil }
}

/// The plate under a lifted session: a rounded card a little wider than the rows,
/// with a light rim and a soft shadow (measured on Build 1853).
struct SessionDragCard: View {
    let surface: Color
    let dark: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: SessionDragGeometry.cardCornerRadius, style: .continuous)
            .fill(surface)
            .overlay(RoundedRectangle(cornerRadius: SessionDragGeometry.cardCornerRadius, style: .continuous)
                .fill(Color(white: 0.5).opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: SessionDragGeometry.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(dark ? 0.12 : 0.7), lineWidth: 0.5))
            .shadow(color: .black.opacity(dark ? 0.4 : 0.16), radius: 8, y: 2)
            .padding(.horizontal, TabSidebarGeometry.rowInset - SessionDragGeometry.cardOutset)
    }
}
