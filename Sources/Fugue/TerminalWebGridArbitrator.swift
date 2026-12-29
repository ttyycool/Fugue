import Foundation

/// Narrow host interface implemented by `TerminalPane` for `TerminalWebGridArbitrator`.
protocol TerminalWebGridHost: AnyObject {
    var isClosed: Bool { get }
    var currentGridSize: (columns: UInt16, rows: UInt16) { get }
    var isActivelyDisplayedOnDesktop: Bool { get }
    /// True when the pane is visibly displayed in an unminimized, unoccluded desktop window
    /// (even if another app such as a browser currently has macOS app focus).
    var isVisiblyDisplayedOnDesktop: Bool { get }
    func reclaimDesktopGridSizeFromView() -> Bool
    func applySavedDesktopGridSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)
}

extension TerminalWebGridHost {
    var isVisiblyDisplayedOnDesktop: Bool { isActivelyDisplayedOnDesktop }
}

/// Arbitrates PTY grid dimension ownership (`cols x rows`) between the local desktop
/// `TerminalView` and connected writable Web Terminal clients under Last-Active-Writer Wins.
final class TerminalWebGridArbitrator {
    /// Tracks who currently drives PTY grid dimensions (`cols x rows`) for a pane.
    enum GridOwner: Equatable {
        case desktop
        case web(String)
        /// Another client of `fugue-server` (Fugue Mobile, the Feishu web terminal) last resized
        /// the PTY. The pane draws at that size until the desktop user comes back to it.
        case server
    }

    /// Global client preference sent on WebSocket connect so Auto-fit / Follow Desktop
    /// persists cleanly across tab switches, reloads, and split panes.
    enum PreferredWebGridMode: Sendable {
        case auto
        case owner
        case follow
    }

    weak var host: TerminalWebGridHost?

    private var gridOwnershipObservers: [String: (GridOwner, UInt16, UInt16) -> Void] = [:]
    /// Writable web clients ordered by recency (most recently connected/interacted last).
    private var writableWebClients: [String] = []
    /// Writable web clients whose user explicitly selected "Follow Desktop" mode.
    private var manualFollowWebClients: Set<String> = []
    private(set) var gridOwner: GridOwner = .desktop
    private var lastDesktopInteractionUptime: TimeInterval = -.infinity
    private var lastDesktopSize: (columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)?

    private let clock: () -> TimeInterval
    private let idleGrace: () -> TimeInterval

    init(
        clock: @escaping () -> TimeInterval = { TerminalPane.desktopOwnershipClock() },
        idleGrace: @escaping () -> TimeInterval = { TerminalPane.desktopActiveIdleGrace }
    ) {
        self.clock = clock
        self.idleGrace = idleGrace
    }

    /// True when the pane is visibly displayed on desktop AND the user interacted with it
    /// recently (within `desktopActiveIdleGrace`), so a passive web viewer — including one
    /// opened side-by-side in a browser on the same Mac — does not yank grid ownership.
    var isDesktopRecentlyActive: Bool {
        guard host?.isVisiblyDisplayedOnDesktop == true else { return false }
        return (clock() - lastDesktopInteractionUptime) < idleGrace()
    }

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

    func addObserver(
        for connectionID: String,
        handler: @escaping (GridOwner, UInt16, UInt16) -> Void
    ) {
        guard host?.isClosed == false else { return }
        gridOwnershipObservers[connectionID] = handler
    }

    /// Registers a writable web client on WebSocket connect and returns the effective grid owner.
    /// Under Last-Active-Writer Wins (`.auto`), if desktop is NOT recently active (backgrounded,
    /// hidden, minimized, occluded, or idle >= 30s), the connecting writable web client claims
    /// ownership. Explicit global browser modes (`.owner` / `.follow`) apply immediately on connect
    /// so switching tabs or opening split panes never resets the user's chosen grid mode.
    @discardableResult
    func registerWritableWebClientOnConnect(
        connectionID: String,
        preferredMode: PreferredWebGridMode = .auto
    ) -> GridOwner {
        guard host?.isClosed == false else { return gridOwner }
        writableWebClients.removeAll { $0 == connectionID }
        writableWebClients.append(connectionID)
        switch preferredMode {
        case .follow:
            manualFollowWebClients.insert(connectionID)
            if gridOwner == .web(connectionID) {
                setGridOwner(.desktop, restoreDesktopSize: true)
            }
        case .owner:
            manualFollowWebClients.remove(connectionID)
            setGridOwner(.web(connectionID))
        case .auto:
            manualFollowWebClients.remove(connectionID)
            if !isDesktopRecentlyActive {
                setGridOwner(.web(connectionID))
            }
        }
        return gridOwner
    }

    /// Removes a disconnecting web client and restores desktop ownership (or promotes the next
    /// eligible web client when desktop is inactive) if it was the current grid owner.
    func removeObserver(for connectionID: String) {
        gridOwnershipObservers.removeValue(forKey: connectionID)
        writableWebClients.removeAll { $0 == connectionID }
        manualFollowWebClients.remove(connectionID)
        guard host?.isClosed == false, gridOwner == .web(connectionID) else { return }
        if host?.isActivelyDisplayedOnDesktop == true {
            setGridOwner(.desktop, restoreDesktopSize: true)
        } else if let nextWeb = writableWebClients.last(where: { !manualFollowWebClients.contains($0) }) {
            setGridOwner(.web(nextWeb))
        } else {
            setGridOwner(.desktop, restoreDesktopSize: true)
        }
    }

    /// Claims grid ownership for a writable web client — either automatically on web input
    /// ("Last-Active-Writer Wins") or explicitly via the web toolbar toggle button.
    func claimWebOwnership(connectionID: String, explicit: Bool) {
        guard host?.isClosed == false else { return }
        if !explicit && manualFollowWebClients.contains(connectionID) {
            return
        }
        if explicit {
            manualFollowWebClients.remove(connectionID)
        }
        writableWebClients.removeAll { $0 == connectionID }
        writableWebClients.append(connectionID)
        setGridOwner(.web(connectionID))
    }

    /// Yields grid ownership back to desktop (explicit "Follow Desktop" toggle).
    func yieldWebOwnership(connectionID: String, explicitFollow: Bool) {
        guard host?.isClosed == false else { return }
        if explicitFollow {
            manualFollowWebClients.insert(connectionID)
        }
        if gridOwner == .web(connectionID) {
            setGridOwner(.desktop, restoreDesktopSize: true)
        } else if explicitFollow, let observer = gridOwnershipObservers[connectionID] {
            let size = host?.currentGridSize ?? (columns: 80, rows: 24)
            observer(gridOwner, size.columns, size.rows)
        }
    }

    func canWebClientResize(_ connectionID: String) -> Bool {
        gridOwner == .web(connectionID)
    }

    /// Records desktop user interaction (typing, clicking, scrolling, activating Fugue, switching tab)
    /// and immediately reclaims desktop grid ownership under Last-Active-Writer Wins.
    func markDesktopInteraction(reclaimSize: Bool = true) {
        guard host?.isClosed == false else { return }
        lastDesktopInteractionUptime = clock()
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
        } else {
            // Keep desktop ownership while the desktop window remains visible side-by-side
            // and was interacted with recently; auto-yield once hidden/occluded/minimized
            // or after the unattended-desktop idle grace has elapsed.
            if gridOwner == .desktop,
               !isDesktopRecentlyActive,
               let nextWeb = writableWebClients.last(where: { !manualFollowWebClients.contains($0) }) {
                setGridOwner(.web(nextWeb))
            }
            return false
        }
    }

    func clearAll() {
        gridOwnershipObservers.removeAll()
        writableWebClients.removeAll()
        manualFollowWebClients.removeAll()
    }

    private func setGridOwner(_ newOwner: GridOwner, restoreDesktopSize: Bool = false) {
        let changed = (gridOwner != newOwner)
        gridOwner = newOwner
        if newOwner == .desktop && restoreDesktopSize {
            restoreDesktopGeometry()
        }
        guard changed, !gridOwnershipObservers.isEmpty else { return }
        let size = host?.currentGridSize ?? (columns: 80, rows: 24)
        for observer in gridOwnershipObservers.values {
            observer(newOwner, size.columns, size.rows)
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
