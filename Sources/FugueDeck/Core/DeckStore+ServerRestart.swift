import Foundation

// This Mac's server restarting while its terminals keep running (PTY holders: the helper's,
// the Terminal's or Fugue Agents' own restart or update, `fugue-server restart`). The next server
// runs the same tabs with the same session, window and block ids, so Fugue Agents keeps them
// listed while no server answers (instead of emptying the sidebar and losing the selection) and
// connects to the next server as soon as it answers. A real stop, or a server without holders,
// is handled as before: the tabs go with the server.

extension DeckStore {
    /// How long the tabs are kept after the server said it restarts keeping its terminals, while
    /// no server answers.
    static let localServerRestartGrace: TimeInterval = 30

    var localServerRestartKeepsTabs: Bool {
        guard let until = localServerRestartKeepsTabsUntil else { return false }
        return until > Date()
    }

    /// `server.stopping` with `keep_terminals` from this Mac's server, or Fugue Agents is about to
    /// restart a server whose terminals survive it.
    func localServerIsRestartingKeepingTerminals() {
        localServerRestartKeepsTabsUntil = Date().addingTimeInterval(Self.localServerRestartGrace)
    }

    /// Connects to this Mac's next server every half second while the restart lasts, instead of
    /// at the next refresh that finds the connection gone (at most every few seconds).
    func reconnectLocalServerAfterRestart() {
        let localID = DeckHostConfig.localMac.id
        guard !isDemoShowcase, localControlDirectory == nil, !localServerRestartReconnecting else { return }
        localServerRestartReconnecting = true
        Task { @MainActor [weak self] in
            defer { self?.localServerRestartReconnecting = false }
            while let self, self.localServerRestartKeepsTabs,
                  self.hosts.first(where: { $0.id == localID })?.isConnected != true {
                await self.connectHost(id: localID)
                if self.hosts.first(where: { $0.id == localID })?.isConnected == true { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // The restart outlasted the grace: what the server lists (nothing) is shown again.
            if let self, !self.localServerRestartKeepsTabs, self.hosts.first(where: { $0.id == localID })?.isConnected != true {
                self.localServerRestartKeepsTabsUntil = nil
                await self.refreshHostState(id: localID)
            }
        }
    }

    /// `block.holder_restarted`: the block's PTY holder was restarted. A handover changed nothing
    /// it shows; a respawn started its terminal again (a new shell, an agent conversation
    /// reopened with its resume command, the scrollback gone). Either way the tab's state is
    /// taken again, and when it is the tab on screen, its terminal and conversation too.
    func holderRestarted(hostID: String, blockID: String, respawned: Bool) async {
        await refreshHostState(id: hostID, wholeState: true)
        guard hostID == selectedHostID, selectedBlock?.block_id == blockID else { return }
        if respawned {
            activeRawTerminal = ""
            activeRawTerminalANSI = ""
        }
        await refreshActiveBlockDetails(silent: true)
    }
}
