import Foundation

/// Narrow host interface implemented by `TerminalPane` for `TerminalWebGridArbitrator`.
protocol TerminalWebGridHost: AnyObject {
    var isClosed: Bool { get }
    var currentGridSize: (columns: UInt16, rows: UInt16) { get }
    var isActivelyDisplayedOnDesktop: Bool { get }
    func reclaimDesktopGridSizeFromView() -> Bool
    func applySavedDesktopGridSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)
}

/// Arbitrates PTY grid dimension ownership (`cols x rows`) between the local desktop
/// `TerminalView` and the other clients of `fugue-server` under Last-Active-Writer Wins.
final class TerminalWebGridArbitrator {
    /// Tracks who currently drives PTY grid dimensions (`cols x rows`) for a pane.
    enum GridOwner: Equatable {
        case desktop
        /// Another client of `fugue-server` (Fugue Mobile, the Web Shell, a mirror window) last resized
        /// the PTY. The pane draws at that size until the desktop user comes back to it.
        case server
    }

    weak var host: TerminalWebGridHost?

    private(set) var gridOwner: GridOwner = .desktop
    private var lastDesktopSize: (columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)?

    func recordDesktopSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        lastDesktopSize = (columns, rows, cellWidth, cellHeight)
    }

    /// The grid the desktop view last asked for, if it has been laid out.
    var desktopGridSize: (columns: UInt16, rows: UInt16)? {
        lastDesktopSize.map { ($0.columns, $0.rows) }
    }

    /// `fugue-server` reported the PTY at a size another client asked for. When that is not
    /// the desktop view's grid, the desktop stops pushing its size (two clients answering each
    /// other's resizes would never settle) until the user interacts with the pane again, which
    /// takes the size back. A report of the desktop's own grid gives ownership back silently.
    func noteServerClientResize(columns: UInt16, rows: UInt16) {
        guard host?.isClosed == false, let desktop = desktopGridSize else { return }
        let matchesDesktop = desktop.columns == columns && desktop.rows == rows
        if !matchesDesktop, gridOwner == .desktop {
            setGridOwner(.server)
        } else if matchesDesktop, gridOwner == .server {
            setGridOwner(.desktop)
        }
    }

    /// The desktop view's own grid changed (the user resized the window or a split): the desktop
    /// takes the size back from another `fugue-server` client.
    func desktopGridChanged(columns: UInt16, rows: UInt16) {
        guard host?.isClosed == false, gridOwner == .server,
              let previous = desktopGridSize, previous.columns != columns || previous.rows != rows else { return }
        setGridOwner(.desktop)
    }

    /// Records desktop user interaction (typing, clicking, scrolling, activating Fugue, switching tab)
    /// and immediately reclaims desktop grid ownership under Last-Active-Writer Wins.
    func markDesktopInteraction(reclaimSize: Bool = true) {
        guard host?.isClosed == false else { return }
        if gridOwner != .desktop {
            setGridOwner(.desktop, restoreDesktopSize: reclaimSize)
        }
    }

    /// Handles desktop window activity, occlusion, miniaturization, or tab visibility transitions.
    /// Returns `true` when the pane is actively displayed on desktop, `false` otherwise.
    @discardableResult
    func handleDesktopVisibilityOrActivityChanged() -> Bool {
        guard let host, !host.isClosed else { return false }
        if host.isActivelyDisplayedOnDesktop {
            markDesktopInteraction(reclaimSize: true)
            return true
        }
        return false
    }

    private func setGridOwner(_ newOwner: GridOwner, restoreDesktopSize: Bool = false) {
        gridOwner = newOwner
        if newOwner == .desktop && restoreDesktopSize {
            restoreDesktopGeometry()
        }
    }

    private func restoreDesktopGeometry() {
        guard let host else { return }
        if host.reclaimDesktopGridSizeFromView() {
            return
        }
        if let saved = lastDesktopSize {
            host.applySavedDesktopGridSize(
                columns: saved.columns,
                rows: saved.rows,
                cellWidth: saved.cellWidth,
                cellHeight: saved.cellHeight
            )
        }
    }
}
