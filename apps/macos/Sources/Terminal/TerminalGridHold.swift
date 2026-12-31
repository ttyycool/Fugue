import AppKit

/// Build 1853 holds each terminal's grid while the window animates pane frames — zoom and
/// restore, float and dock, split and close, showing or hiding the sidebar
/// (`isHoldingGridForHostAnimation`) — and resizes the terminal once when the motion ends.
/// Resizing on every animation frame sent the shell one SIGWINCH per frame (13–25 for a
/// single zoom, restore, float or dock), and each made the shell or a full-screen program
/// redraw in the middle of the motion.
///
/// The canvas begins a hold in the transaction that animates a layout change and ends it from
/// that transaction's completion; held views keep their columns and rows, then resize together.
final class TerminalGridHold {
    private var animationActive = false
    private var generation = 0
    private var liveResizeTokens: Set<UUID> = []
    private let held = NSHashTable<TerminalView>.weakObjects()
    /// The longest an animation hold lasts if an animation's completion never arrives.
    static let timeout: TimeInterval = 1.5

    var active: Bool { animationActive || !liveResizeTokens.isEmpty }
    var isLiveResizeActive: Bool { !liveResizeTokens.isEmpty }

    /// Starts (or extends) an animation hold; a later change supersedes an earlier one, so only
    /// the newest animation's completion ends it.
    func begin() -> Int {
        generation &+= 1
        animationActive = true
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in self?.end(current) }
        return current
    }

    func end(_ generation: Int) {
        guard animationActive, generation == self.generation else { return }
        animationActive = false
        flushIfInactive()
    }

    /// Holds grid resizes for the full duration of a manual drag (split divider, sidebar, floating
    /// edge) when "Smooth terminal resizing" is turned off. Does not expire on a timer because a
    /// user drag may last arbitrarily long; callers must balance with `endLiveResize(_:)`.
    func beginLiveResize() -> UUID {
        let token = UUID()
        liveResizeTokens.insert(token)
        return token
    }

    func endLiveResize(_ token: UUID) {
        guard liveResizeTokens.remove(token) != nil else { return }
        flushIfInactive()
    }

    /// A view whose size changed during the hold resizes when it ends.
    func deferResize(of view: TerminalView) { held.add(view) }

    private func flushIfInactive() {
        guard !active else { return }
        let views = held.allObjects
        held.removeAllObjects()
        for view in views { view.gridHoldDidEnd() }
    }
}
