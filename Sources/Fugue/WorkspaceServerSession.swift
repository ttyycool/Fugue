import AppKit
import Foundation
import FugueControlProtocol

/// A session whose terminals run in `fugue-server` (this Mac's, or a remote host's) instead of
/// in this app: attaching to the server's session, following its structural events, and the
/// remote-host pages of the command palette and sidebar.
extension WorkspaceModel {
    // MARK: - Remote hosts in the palette

    /// `presentAddRemoteHost`: opens the Command Palette directly on the Add Remote Host page.
    func presentAddRemoteHost(query: String = "") {
        guard !isClosed, !settingsBlocksInput, error == nil,
              window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if showActivity { showActivity = false }
        if showSessionPopup { showSessionPopup = false }
        if showSidebarHostFilterPopover { showSidebarHostFilterPopover = false }
        if showSidebarNewSessionHostPopover { showSidebarNewSessionHostPopover = false }
        openPaletteSubpage(.addRemoteHost, query: query)
    }

    /// `presentNewSessionHostPage`: opens the Command Palette on the "Choose a host" page.
    func presentNewSessionHostPage(query: String = "") {
        guard !isClosed, !settingsBlocksInput, error == nil,
              window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if showActivity { showActivity = false }
        if showSessionPopup { showSessionPopup = false }
        if showSidebarHostFilterPopover { showSidebarHostFilterPopover = false }
        if showSidebarNewSessionHostPopover { showSidebarNewSessionHostPopover = false }
        openPaletteSubpage(.newSessionOnHost, query: query)
    }

    /// Creates a new session on the active session's host (remote if currently in a remote session,
    /// otherwise local on This Mac), matching the `New Session` behavior.
    @MainActor func createSessionOnCurrentHost() {
        if let hostID = remoteHostID {
            RemoteHostManager.shared.createSessionOrReconnect(on: hostID)
        } else {
            _ = createSession()
        }
    }

    @MainActor func submitAddRemoteHostFromPalette(_ rawAddress: String) {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !paletteAddHostConnecting else { return }
        paletteAddHostConnecting = true
        paletteAddHostError = nil
        RemoteHostManager.shared.addAndConnect(rawAddress: trimmed, token: "", label: "") { [weak self] result in
            guard let self else { return }
            self.paletteAddHostConnecting = false
            switch result {
            case .success:
                self.paletteAddHostError = nil
                if self.showPalette, self.paletteSubpage == .addRemoteHost {
                    self.showPalette = false
                }
            case .failure(let err):
                self.paletteAddHostError = err.localizedDescription
            }
        }
    }

    // MARK: - Sidebar host filter

    func isHostCollapsed(_ hostKey: String) -> Bool { collapsedHostKeys.contains(hostKey) }

    func toggleHostCollapsed(_ hostKey: String) {
        if collapsedHostKeys.contains(hostKey) {
            collapsedHostKeys.remove(hostKey)
        } else {
            collapsedHostKeys.insert(hostKey)
        }
    }

    var isHostFiltering: Bool { sidebarHostFilter != .all }

    func hostFilterIncludes(remoteHostID: UUID?, isOnline: Bool = true) -> Bool {
        let key = remoteHostID?.uuidString ?? SidebarHostFilter.localHostKey
        switch sidebarHostFilter {
        case .all: return true
        case .online: return isOnline
        case .selected(let keys): return keys.contains(key)
        }
    }

    @MainActor func isHostCheckedInFilter(_ hostKey: String) -> Bool {
        switch sidebarHostFilter {
        case .all: return true
        case .online:
            if hostKey == SidebarHostFilter.localHostKey { return true }
            if let uuid = UUID(uuidString: hostKey) {
                return RemoteHostManager.shared.state(for: uuid).isConnected
            }
            return false
        case .selected(let keys):
            return keys.contains(hostKey)
        }
    }

    func selectOnlyHostInFilter(_ hostKey: String) {
        sidebarHostFilter = .selected([hostKey])
    }

    @MainActor func toggleHostInFilter(_ hostKey: String, allHostKeys: [String]) {
        var current: Set<String>
        switch sidebarHostFilter {
        case .all:
            current = Set(allHostKeys)
        case .online:
            current = Set(allHostKeys.filter { isHostCheckedInFilter($0) })
        case .selected(let keys):
            current = keys
        }
        if current.contains(hostKey) {
            current.remove(hostKey)
        } else {
            current.insert(hostKey)
        }
        if current == Set(allHostKeys), !allHostKeys.isEmpty {
            sidebarHostFilter = .all
        } else {
            sidebarHostFilter = .selected(current)
        }
    }

    // MARK: - Attaching to a server session

    /// Reattaches this WorkspaceModel to an existing live session owned by `fugue-server`
    /// and subscribes to live structural events (e.g. tabs/splits created from Feishu, CLI, or Mobile).
    func attachToServerSession(_ session: ServerSessionSnapshotDTO, client: FugueServerClient) {
        if let oldToken = serverEventToken, let oldClient = serverClient {
            oldClient.removeEventHandler(oldToken)
            serverEventToken = nil
        }
        self.serverClient = client
        self.serverSessionIDOverride = session.session_id
        self.remoteHostID = client.remoteHostID
        self.remoteHostName = client.remoteHostName
        reconcileServerSession(session, client: client)
        if window != nil { reportServerView(selectedTab) }
        loadServerRelays(client: client)

        let expectedSessionID = serverSessionID
        serverEventToken = client.addEventHandler { [weak self, weak client] ev, _ in
            guard let self, let client, !self.isClosed, ev.session_id == expectedSessionID else { return }
            if ev.event == "block.activity_changed" {
                self.receiveServerActivityChanged(payload: ev.payload)
                return
            }
            if ev.event == "window.muted_changed" {
                self.receiveServerWindowMuted(payload: ev.payload)
                return
            }
            // A client (a Web Shell page, this app) focused a pane: first in its tab's focus order.
            if ev.event == "window.focus_noted" {
                self.receiveServerFocusNoted(window: ev.window_id, block: ev.block_id)
                return
            }
            // A relay a Web Shell page (or another client) started: Return Findings works here too.
            if ev.event == "relay.noted" {
                self.receiveServerRelayNoted(payload: ev.payload)
                return
            }
            // `window.reordered`: tabs moved in the Web Shell (or another client) take the order here.
            let structuralEvents: Set<String> = [
                "window.created", "window.closed", "window.label_changed", "window.layout_changed",
                "window.reordered", "block.created", "block.closed", "session.label_changed"
            ]
            guard structuralEvents.contains(ev.event) else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak client] in
                // The kept session when the events could keep it (a label), else `session.view`.
                guard let client, let updated = try? client.sessionSnapshot(expectedSessionID) else { return }
                DispatchQueue.main.async {
                    guard let self, !self.isClosed else { return }
                    self.reconcileServerSession(updated, client: client)
                }
            }
        }
    }

    /// This session's server was replaced by one that took its terminals over (PTY holders: a
    /// restart that kept them, or the holders a crash left): the session goes on with `client`,
    /// its panes subscribing to the same blocks there (`TerminalPane.rebindServer`). A pane move's
    /// revision counted on the old server means nothing to this one.
    func reattachToRestartedServer(_ session: ServerSessionSnapshotDTO, client: FugueServerClient) {
        serverLayoutSync.paneMoveRevision = nil
        attachToServerSession(session, client: client)
    }

    /// fugue-server's `block.activity_changed` (its `payload`): the block's pane takes the activity
    /// (newer `rev` only), the tab keeps the window's rollup, and the event goes on, verbatim, to
    /// Fugue's own control-socket streams (Fugue Agents).
    func receiveServerActivityChanged(payload: Data) {
        guard let change = try? ServerActivityChangedDTO.decodeServerDTO(payload),
              let blockID = Self.serverUUID(change.block_id, prefix: "block") else { return }
        if let tabID = Self.serverUUID(change.window_id, prefix: "window"), let window = change.window_activity {
            serverWindowActivity[tabID] = window
        }
        if let pane = panes[blockID], !pane.isClosed {
            pane.applyServerActivity(change.activity)
        }
        // Once for a session two mirror windows show.
        if FugueEventBus.shared.hasSubscribers, !isMirrorReplica,
           let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            FugueEventBus.shared.serverActivityChanged(session: controlID, block: blockID, payload: object)
        }
    }

    /// fugue-server's `window.focus_noted`: a client focused `block` in its own view, and the
    /// server put it first in its window's focus order; the tab's copy does the same, so its icons
    /// restack at once without a snapshot (which would also move this app's focus).
    func receiveServerFocusNoted(window: String?, block: String?) {
        guard let window, let block,
              let tabID = Self.serverUUID(window, prefix: "window"),
              let pane = Self.serverUUID(block, prefix: "block"),
              let index = tabs.firstIndex(where: { $0.id == tabID }),
              tabs[index].paneIDs.contains(pane), tabs[index].serverFocusOrder?.first != pane else { return }
        tabs[index].noteServerFocus(pane)
    }

    /// fugue-server's `window.muted_changed` (`agent_meta.v1`, its `payload`): another client
    /// (Deck, the CLI) or this app muted or unmuted a tab. Server events arrive on the main queue.
    func receiveServerWindowMuted(payload: Data) {
        guard let change = ServerWindowMutedDTO.read(payload),
              let tabID = Self.serverUUID(change.window_id, prefix: "window"),
              isTabMuted(tabID) != change.muted else { return }
        applyTabMuted(tabID, muted: change.muted)
    }

    /// The UUID of a server id (`block:…`, `window:…`).
    static func serverUUID(_ raw: String, prefix: String) -> UUID? {
        UUID(uuidString: raw.hasPrefix(prefix + ":") ? String(raw.dropFirst(prefix.count + 1)) : raw)
    }

    func reconcileServerSession(_ snapshot: ServerSessionSnapshotDTO, client: FugueServerClient) {
        // Fetched before a pane move sent from here: the move's own snapshot follows.
        if isStaleServerSnapshot(snapshot) { return }
        // Ratios changed here and not sent yet go first, so the snapshot does not undo them.
        if serverLayoutSync.ratioPushScheduled { pushChangedRatios() }
        serverLayoutSync.applyingServer = true
        defer { serverLayoutSync.applyingServer = false }
        if !snapshot.label.isEmpty && snapshot.label != workspaceName {
            _ = try? session.setWorkspaceName(snapshot.label)
        }
        var liveBlockUUIDs = Set<UUID>()
        var rebuiltTabs: [WorkspaceTab] = []
        var keptLocalFloating = false
        for win in snapshot.windows {
            for block in win.blocks {
                liveBlockUUIDs.insert(block.uuid)
                if let existing = panes[block.uuid] {
                    // A pane of a server that was replaced by one that took its terminals over
                    // (`attachToServerSession` with the new client) subscribes again there.
                    if existing.serverClient !== client {
                        existing.rebindServer(to: client, block: block)
                    } else {
                        existing.applyServerSnapshotMeta(block)
                    }
                } else if let pane = try? TerminalPane(
                    serverClient: client,
                    block: block,
                    preferGeneratedTitles: terminalSession.preferGeneratedTitles
                ) {
                    bindServerPane(pane)
                }
            }
            if let activity = win.activity { serverWindowActivity[win.uuid] = activity }
            let layout = serverLayoutForReconcile(Self.convertServerLayout(win.layout))
            let focusRaw = win.focused_block_id.hasPrefix("block:")
                ? String(win.focused_block_id.dropFirst("block:".count))
                : win.focused_block_id
            let focusedUUID = UUID(uuidString: focusRaw) ?? layout.panes.first ?? UUID()
            var tab = WorkspaceTab(id: win.uuid, layout: layout, focused: focusedUUID)
            if !win.label.isEmpty { tab.label = win.label }
            // The server's focus order (`focus_order.v1`), merged from every client's focus: the
            // tab's icons stack by it, as the Web Shell's do.
            if let order = win.recent_focus, !order.isEmpty {
                tab.serverFocusOrder = order.compactMap { Self.serverUUID($0, prefix: "block") }
            }
            let unit = NSRect(x: 0, y: 0, width: 1, height: 1)
            for layer in win.floating {
                let fl = serverLayoutForReconcile(Self.convertServerLayout(layer.layout))
                let frame = NSRect(x: layer.x, y: layer.y, width: layer.width, height: layer.height)
                var group = FloatingPaneGroup(layout: fl, frame: frame, bounds: unit)
                // The server's layer id (this app's group id when it floated the pane here).
                if let id = Self.serverUUID(layer.layer_id, prefix: "layer") { group.id = id }
                group.unitFrame = frame
                group.minimized = layer.minimized
                tab.floating.append(group)
                for anchor in layer.anchors ?? [] {
                    guard let pane = Self.serverUUID(anchor.block_id, prefix: "block"),
                          let divider = UUID(uuidString: anchor.split_id) else { continue }
                    tab.dockAnchors[pane] = PaneDockAnchor(
                        divider: divider, axis: anchor.axis == "rows" ? .rows : .columns, ratio: anchor.ratio,
                        before: anchor.before, siblings: anchor.siblings.compactMap { Self.serverUUID($0, prefix: "block") })
                }
            }
            let known = serverLayoutSync.serverFloating[tab.id] ?? ""
            let snapshotFloating = ServerLayoutSyncState.floatingSignature(tab.floating)
            serverLayoutSync.serverFloating[tab.id] = snapshotFloating
            if let old = tabs.first(where: { $0.id == tab.id }) {
                // A floating change made here and not in this snapshot yet (not sent, or on its
                // way): the tab keeps its layers, and the tiled layout they came out of, while the
                // server's are what they were before it; it goes to the server after.
                let local = ServerLayoutSyncState.floatingSignature(old.floating)
                let unsent = local != known && snapshotFloating == known
                if (unsent || !acceptsServerFloating), local != snapshotFloating, Set(old.paneIDs) == Set(tab.paneIDs) {
                    tab.layout = old.layout
                    tab.floating = old.floating
                    keptLocalFloating = true
                }
                let groups = Set(tab.floating.map(\.id))
                tab.lastMinimizedFloating = old.lastMinimizedFloating.filter { groups.contains($0) }
                for (pane, anchor) in old.dockAnchors where tab.dockAnchors[pane] == nil { tab.dockAnchors[pane] = anchor }
            }
            rebuiltTabs.append(tab)
        }
        // Detach any local pane handles whose server blocks were removed externally
        for existingID in Array(panes.keys) where !liveBlockUUIDs.contains(existingID) {
            session.panes.removeValue(forKey: existingID)?.detach()
        }
        tabs = rebuiltTabs
        // The server keeps each tab's mute (`agent_meta.v1`); an older server reports none.
        for win in snapshot.windows {
            if let muted = win.muted, isTabMuted(win.uuid) != muted { applyTabMuted(win.uuid, muted: muted) }
        }
        let liveTabIDs = Set(rebuiltTabs.map(\.id))
        serverWindowActivity = serverWindowActivity.filter { liveTabIDs.contains($0.key) }
        if let activeID = snapshot.active_window_id {
            let raw = activeID.hasPrefix("window:") ? String(activeID.dropFirst("window:".count)) : activeID
            if let uuid = UUID(uuidString: raw), rebuiltTabs.contains(where: { $0.id == uuid }) {
                if selectedTab == nil || !rebuiltTabs.contains(where: { $0.id == selectedTab }) {
                    selectedTab = uuid
                }
            } else if selectedTab == nil {
                selectedTab = rebuiltTabs.first?.id
            }
        } else if selectedTab == nil {
            selectedTab = rebuiltTabs.first?.id
        }
        // Zoom is the window's on the server: a zoom (or restore) made in the Web Shell shows here.
        for win in snapshot.windows {
            let pane = win.zoomed_block_id.flatMap { Self.serverUUID($0, prefix: "block") }
            serverLayoutSync.serverZoom[win.uuid] = pane.flatMap { id in win.blocks.contains { $0.uuid == id } ? id : nil }
        }
        serverLayoutSync.serverZoom = serverLayoutSync.serverZoom.filter { liveTabIDs.contains($0.key) }
        if let selected = currentTab, acceptsServerZoom,
           snapshot.windows.contains(where: { $0.uuid == selected.id }) {
            let next = serverLayoutSync.serverZoom[selected.id].flatMap { selected.paneIDs.contains($0) ? $0 : nil }
            if zoomed != next { zoomed = next }
        }
        if let pane = focusedPane, window != nil { requestFocus(pane) }
        if keptLocalFloating {
            DispatchQueue.main.async { [weak self] in self?.pushChangedFloating() }
        }
    }

    static func convertServerLayout(_ node: ServerLayoutNodeDTO) -> PaneLayout {
        switch node {
        case .terminal(let blockID):
            let raw = blockID.hasPrefix("block:") ? String(blockID.dropFirst("block:".count)) : blockID
            return .terminal(UUID(uuidString: raw) ?? UUID())
        case let .split(splitID, axis, ratio, first, second):
            let splitAxis: SplitAxis = axis == "rows" ? .rows : .columns
            return .split(
                UUID(uuidString: splitID) ?? UUID(),
                splitAxis,
                ratio,
                convertServerLayout(first),
                convertServerLayout(second)
            )
        }
    }

    /// A new tab whose terminal runs in `fugue-server`: the server makes the window and its block.
    /// `feishuRoute`: where the tab's Feishu topics open when it does not simply inherit the
    /// session's default group (the server gives it that itself).
    func newServerTab(client: FugueServerClient, cwd: String, command: TerminalLaunchCommand?, label: String?,
                      focus shouldFocus: Bool, feishuRoute: ServerNewTabFeishuRoute? = nil,
                      restoredFromBlockID: String? = nil) throws -> (pane: TerminalPane, tabID: UUID) {
        let resolved = try command ?? TerminalLaunchCommand.parse(terminalSession.startupCommand)
        let block = try client.newWindow(
            sessionID: serverSessionID,
            label: label,
            cwd: cwd,
            command: resolved?.arguments,
            focus: shouldFocus,
            restored: restoringOnServer,
            feishuRoute: feishuRoute,
            restoredFromBlockID: restoredFromBlockID
        )
        let created = try TerminalPane(
            serverClient: client,
            block: block,
            preferGeneratedTitles: terminalSession.preferGeneratedTitles
        )
        bindServerPane(created)
        let winRaw = block.window_id.hasPrefix("window:") ? String(block.window_id.dropFirst("window:".count)) : block.window_id
        return (created, UUID(uuidString: winRaw) ?? UUID())
    }

    /// A split whose new terminal runs in `fugue-server`, beside the block `anchorBlockID`.
    /// `splitID`: the divider the app will draw for it, named on the server too.
    func newServerSplitPane(client: FugueServerClient, anchorBlockID: String, direction: PaneDirection, ratio: Double,
                            cwd: String, command: TerminalLaunchCommand?, focus shouldFocus: Bool, splitID: UUID? = nil,
                            restoredFromBlockID: String? = nil) throws -> TerminalPane {
        let resolved = try command ?? TerminalLaunchCommand.parse(terminalSession.startupCommand)
        let block = try client.splitBlock(
            anchorBlockID: anchorBlockID,
            direction: direction.rawValue,
            ratio: ratio,
            cwd: cwd,
            command: resolved?.arguments,
            focus: shouldFocus,
            restored: restoringOnServer,
            splitID: splitID,
            restoredFromBlockID: restoredFromBlockID
        )
        let created = try TerminalPane(
            serverClient: client,
            block: block,
            preferGeneratedTitles: terminalSession.preferGeneratedTitles
        )
        bindServerPane(created)
        return created
    }

    /// A new session on the same server as this one (this Mac's `fugue-server` or the remote host),
    /// or nil when the server cannot make one.
    func createServerSession(client: FugueServerClient, name: String?, cwd: String?, resolvedCWD: String) -> WorkspaceModel? {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sameHostNames = Set(
            (sessionRegistry?.allLiveModels ?? sessionStore.sessions)
                .filter { !$0.isClosed && $0.remoteHostID == self.remoteHostID }
                .map(\.workspaceName)
        )
        let effectiveLabel = (trimmedName?.isEmpty == false)
            ? trimmedName!
            : WorkspaceSlug.nextDefault(avoiding: sameHostNames)
        guard let dto = try? client.createSession(label: effectiveLabel, cwd: isRemoteSession ? cwd : resolvedCWD) else { return nil }
        let next = WorkspaceModel(
            cwd: isRemoteSession ? dto.cwd : resolvedCWD,
            defaults: defaults,
            startShell: false,
            sessionStore: sessionStore,
            sessionRegistry: sessionRegistry,
            controlID: dto.uuid,
            serverClient: client
        )
        next.attachToServerSession(dto, client: client)
        return next
    }
}
