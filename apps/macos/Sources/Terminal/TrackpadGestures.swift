import AppKit

/// Native deltas are accumulated within one gesture, never across focus/owners.
/// These local noise thresholds are candidates; the exact thresholds remain
/// an independent motion measurement, rather than inferred from its footer.
struct TerminalPinchGesture {
    private var total: CGFloat = 0
    private var committed = false
    mutating func reset() { total = 0; committed = false }
    mutating func update(delta: CGFloat, phase: NSEvent.Phase) -> Bool? {
        guard delta.isFinite else { reset(); return nil }
        if phase.contains(.began) { reset() }
        if phase.contains(.cancelled) { reset(); return nil }
        defer { if phase.contains(.ended) { reset() } }
        guard !committed else { return nil }
        total += delta
        guard abs(total) >= 0.15 else { return nil }
        committed = true
        return total > 0
    }
}

struct TerminalSidebarGesture {
    private enum Axis { case undecided, horizontal, vertical }
    private var axis = Axis.undecided
    private var x: CGFloat = 0, y: CGFloat = 0
    private var committed = false
    mutating func reset() { axis = .undecided; x = 0; y = 0; committed = false }
    mutating func update(x deltaX: CGFloat, y deltaY: CGFloat, phase: NSEvent.Phase) -> (consumed: Bool, direction: Int?) {
        guard deltaX.isFinite, deltaY.isFinite else { reset(); return (false, nil) }
        if phase.contains(.began) || phase.contains(.mayBegin) { reset() }
        if phase.contains(.cancelled) { let consumed = axis == .horizontal; reset(); return (consumed, nil) }
        defer { if phase.contains(.ended) { reset() } }
        x += deltaX; y += deltaY
        if axis == .undecided, max(abs(x), abs(y)) >= 4 { axis = abs(x) > abs(y) ? .horizontal : .vertical }
        guard axis == .horizontal else { return (false, nil) }
        guard !committed, abs(x) >= 48 else { return (true, nil) }
        committed = true
        return (true, x > 0 ? 1 : -1)
    }
}

enum SidebarSwipeMode: String, Codable, CaseIterable, Hashable {
    case swipe
    case optionSwipe
    case off

    var label: String {
        switch self {
        case .swipe: return "Swipe"
        case .optionSwipe: return "Option-swipe"
        case .off: return "Off"
        }
    }

    func admits(modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.command, .option, .control, .shift])
        switch self {
        case .swipe: return relevant.isEmpty
        case .optionSwipe: return relevant == .option
        case .off: return false
        }
    }
}

extension WorkspaceModel {
    func acceptsTrackpadGesture(from pane: TerminalPane) -> Bool {
        localPreferences.usesTrackpadGestures && presentsPane(pane) &&
        chromeControlsAdmitted(style: tabStyle, revision: paneGeometryRevision)
    }
    func pinchPane(_ pane: TerminalPane, expand: Bool) {
        guard acceptsTrackpadGesture(from: pane), canZoom(pane.id) else { return }
        if expand ? zoomed != pane.id : zoomed == pane.id { zoom(pane.id) }
    }
    func swipeSidebar(from pane: TerminalPane, direction: Int) {
        guard acceptsTrackpadGesture(from: pane), sidebarSwipeMode != .off, tabStyle.isSidebar, direction != 0 else { return }
        let reveal = tabStyle == .left ? direction > 0 : direction < 0
        if sidebarVisible != reveal { setSidebarVisible(reveal) }
    }
}
