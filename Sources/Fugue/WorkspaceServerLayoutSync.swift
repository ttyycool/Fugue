import Foundation

/// What a server-hosted session's tabs share with fugue-server besides their panes: which pane is
/// zoomed and where the dividers are. The server keeps both for every client (the Web Shell
/// shows and changes them too), so a change made here is sent, and one made elsewhere arrives
/// with the session's next snapshot (`reconcileServerSession`).
struct ServerLayoutSyncState {
    /// Two mirrors of the same session may select different tabs on one connection.
    let viewID = UUID()
    /// Divider ratios as the server has them, by split id: from its snapshots and from what this
    /// app sent.
    var serverRatios: [UUID: Double] = [:]
    /// Ratios sent and not yet seen in a snapshot fetched after the send: a snapshot taken before
    /// would put the divider back for a moment.
    var sentRatios: [UUID: (ratio: Double, at: Date)] = [:]
    var ratioPushScheduled = false
    /// Each tab's focused pane as this app last told the server (`window.note_focus`).
    var notedFocus: [UUID: UUID] = [:]
    /// The zoomed pane of each tab as the server has it.
    var serverZoom: [UUID: UUID] = [:]
    /// Zoom changes sent and not answered: a snapshot meanwhile does not undo them.
    var zoomSendsInFlight = 0
    var lastZoomSend = Date.distantPast
    /// Set while a snapshot is applied: what it changes came from the server.
    var applyingServer = false
    /// Each tab's floating layers as the server has them (`floatingSignature`): a float, dock,
    /// move, resize or minimize here differs and is sent (`window.set_floating`), so the Web Shell
    /// shows it; one made there arrives with a snapshot.
    var serverFloating: [UUID: String] = [:]
    var floatingPushScheduled = false
    /// Floating sends not answered yet: a snapshot meanwhile keeps this app's layers.
    var floatingSendsInFlight = 0
    var lastFloatingSend = Date.distantPast
    /// The session's revision after the last pane move sent from here, and when
    /// (`WorkspaceServerPaneMoves`): an older snapshot arriving just after is not applied.
    var paneMoveRevision: (revision: UInt64, at: Date)?

    static let echoWindow: TimeInterval = 1.0

    /// The divider ratios of a layout, by split id.
    static func ratios(of layout: PaneLayout, into out: inout [UUID: Double]) {
        guard case .split(let id, _, let ratio, let first, let second) = layout else { return }
        out[id] = ratio
        ratios(of: first, into: &out)
        ratios(of: second, into: &out)
    }

    /// The ratios that differ from what the server has.
    func changedRatios(in tabs: [WorkspaceTab]) -> [UUID: Double] {
        var local: [UUID: Double] = [:]
        for tab in tabs {
            Self.ratios(of: tab.layout, into: &local)
            for group in tab.floating { Self.ratios(of: group.layout, into: &local) }
        }
        // A split the server has not reported yet (one this app just made, under its own id) is
        // sent too; ids the server does not have are skipped there.
        return local.filter { id, ratio in
            guard let known = serverRatios[id] else { return true }
            return abs(known - ratio) > 1e-6
        }
    }

    /// What the server needs to know of a tab's floating layers: each layer's id, panes, frame
    /// (to 1/10000 of the canvas) and minimized state. Divider ratios go with `window.set_ratios`.
    static func floatingSignature(_ groups: [FloatingPaneGroup]) -> String {
        groups.map { group in
            let f = group.unitFrame
            let frame = [f.minX, f.minY, f.width, f.height].map { String(format: "%.4f", $0) }.joined(separator: ",")
            return "\(group.id.uuidString):\(structure(of: group.layout)):\(frame):\(group.minimized ? 1 : 0)"
        }.joined(separator: "|")
    }

    static func structure(of layout: PaneLayout) -> String {
        switch layout {
        case .terminal(let id): return id.uuidString
        case .split(_, let axis, _, let first, let second):
            return "(\(axis == .rows ? "r" : "c") \(structure(of: first)) \(structure(of: second)))"
        }
    }

    /// `layout` with the ratios this app sent lately in place of a snapshot's.
    func keepingSentRatios(_ layout: PaneLayout, now: Date = Date()) -> PaneLayout {
        guard !sentRatios.isEmpty else { return layout }
        var result = layout
        for (id, sent) in sentRatios where now.timeIntervalSince(sent.at) < Self.echoWindow {
            result = result.resizing(id, ratio: sent.ratio, limits: 0...1)
        }
        return result
    }
}

extension WorkspaceModel {
    /// One queue for zoom and ratio sends, so they reach the server in the order they were made.
    static let serverLayoutQueue = DispatchQueue(label: "fugue.server-layout-sync", qos: .userInitiated)

    /// A selected tab belongs to this desktop view. Do not change the server's
    /// selection for other clients, or report hidden sessions as visible.
    func reportServerView(_ tab: UUID?) {
        guard let client = serverClient, client.isConnected else { return }
        let viewID = serverLayoutSync.viewID.uuidString
        Self.serverLayoutQueue.async {
            // Initial selection can precede the asynchronous capability handshake.
            guard (client.features ?? client.refreshFeatures())?.contains("window_view.v1") == true else { return }
            var params = ["view_id": viewID]
            if let tab { params["window_id"] = "window:" + tab.uuidString }
            _ = try? client.callRaw(method: "window.note_view", params: params)
        }
    }

    /// A local zoom change (Zoom Pane, a tab switch, a focus elsewhere) for the server, so the
    /// Web Shell shows it. Changes that came from the server are not sent back.
    func pushZoomToServer(from oldValue: UUID?, to newValue: UUID?) {
        guard !serverLayoutSync.applyingServer, let client = serverClient, client.isConnected else { return }
        let target = newValue ?? oldValue
        guard let target, let blockID = panes[target]?.serverBlockID else { return }
        let enabled = newValue != nil
        if let tab = tabs.first(where: { $0.paneIDs.contains(target) }) {
            if enabled { serverLayoutSync.serverZoom[tab.id] = target } else { serverLayoutSync.serverZoom[tab.id] = nil }
        }
        serverLayoutSync.zoomSendsInFlight += 1
        serverLayoutSync.lastZoomSend = Date()
        Self.serverLayoutQueue.async { [weak self] in
            try? client.zoomBlock(blockID: blockID, enabled: enabled)
            DispatchQueue.main.async {
                guard let self else { return }
                self.serverLayoutSync.zoomSendsInFlight = max(0, self.serverLayoutSync.zoomSendsInFlight - 1)
            }
        }
    }

    /// The app shows a tab it selects unzoomed: a zoom the server keeps for it (made in the Web
    /// Shell) ends too, so both show the same.
    func unzoomOnServerWhenSelected(_ tabID: UUID?) {
        guard let tabID, let zoomedPane = serverLayoutSync.serverZoom[tabID] else { return }
        pushZoomToServer(from: zoomedPane, to: nil)
    }

    /// Divider ratios changed here (a drag, Balance Splits, a resize shortcut, an autobalanced
    /// split): sent once they settle.
    /// Tells the server each pane focused here (`window.note_focus`, `focus_order.v1`): it keeps a
    /// tab's panes in the order they were last focused, as `WorkspaceTab.recentPaneFocus` does, so
    /// the Web Shell stacks a tab's icons as this app does. Focus the server gave (a snapshot) is
    /// not sent back; a server without the feature is sent nothing.
    func noteServerPaneFocus() {
        guard !isClosed, let client = serverClient, client.isConnected else { return }
        for tab in tabs where serverLayoutSync.notedFocus[tab.id] != tab.focused {
            serverLayoutSync.notedFocus[tab.id] = tab.focused
            guard !serverLayoutSync.applyingServer, client.features?.contains("focus_order.v1") == true,
                  let block = panes[tab.focused]?.serverBlockID else { continue }
            DispatchQueue.global(qos: .utility).async {
                _ = try? client.callRaw(method: "window.note_focus", params: ["block_id": block])
            }
        }
    }

    func scheduleServerRatioPush() {
        guard !serverLayoutSync.applyingServer, !serverLayoutSync.ratioPushScheduled,
              let client = serverClient, client.isConnected else { return }
        serverLayoutSync.ratioPushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.serverLayoutSync.ratioPushScheduled = false
            self.pushChangedRatios()
        }
    }

    func pushChangedRatios() {
        guard !isClosed, let client = serverClient, client.isConnected else { return }
        let changed = serverLayoutSync.changedRatios(in: tabs)
        guard !changed.isEmpty else { return }
        let now = Date()
        for (id, ratio) in changed {
            serverLayoutSync.serverRatios[id] = ratio
            serverLayoutSync.sentRatios[id] = (ratio, now)
        }
        Self.serverLayoutQueue.async {
            try? client.setSplitRatios(changed)
        }
    }

    /// A snapshot's layouts and zoom, before they replace this session's: records what the server
    /// has, and keeps what this app sent and the server may not have applied yet.
    func serverLayoutForReconcile(_ layout: PaneLayout) -> PaneLayout {
        var ratios: [UUID: Double] = [:]
        ServerLayoutSyncState.ratios(of: layout, into: &ratios)
        let now = Date()
        serverLayoutSync.sentRatios = serverLayoutSync.sentRatios.filter { now.timeIntervalSince($0.value.at) < ServerLayoutSyncState.echoWindow }
        for (id, ratio) in ratios where serverLayoutSync.sentRatios[id] == nil {
            serverLayoutSync.serverRatios[id] = ratio
        }
        return serverLayoutSync.keepingSentRatios(layout, now: now)
    }

    /// A float, dock, minimize or floating move here (any change of a tab's layers): sent once it
    /// settles, with the tab's tiled layout, since floating moves panes between the two.
    func scheduleServerFloatingPush() {
        guard !serverLayoutSync.applyingServer, !serverLayoutSync.floatingPushScheduled,
              let client = serverClient, client.isConnected else { return }
        serverLayoutSync.floatingPushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.serverLayoutSync.floatingPushScheduled = false
            self.pushChangedFloating()
        }
    }

    func pushChangedFloating() {
        guard !isClosed, let client = serverClient, client.isConnected else { return }
        for tab in tabs {
            let signature = ServerLayoutSyncState.floatingSignature(tab.floating)
            guard (serverLayoutSync.serverFloating[tab.id] ?? "") != signature else { continue }
            // Every pane must be one the server runs: a pane made here and not on the server yet
            // waits for the next change.
            guard let layout = serverLayoutDTO(tab.layout) else { continue }
            var layers: [ServerFloatingLayerDTO] = []
            for group in tab.floating {
                guard let groupLayout = serverLayoutDTO(group.layout) else { return }
                let anchors: [ServerDockAnchorDTO] = group.layout.panes.compactMap { pane in
                    guard let anchor = tab.dockAnchors[pane], let block = panes[pane]?.serverBlockID else { return nil }
                    let siblings = anchor.siblings.compactMap { panes[$0]?.serverBlockID }
                    return ServerDockAnchorDTO(block_id: block, split_id: anchor.divider.uuidString,
                                               axis: anchor.axis == .rows ? "rows" : "columns", ratio: anchor.ratio,
                                               before: anchor.before, siblings: siblings)
                }
                let f = group.unitFrame
                layers.append(ServerFloatingLayerDTO(layer_id: group.id.uuidString, layout: groupLayout, x: f.minX, y: f.minY,
                                                     width: f.width, height: f.height, minimized: group.minimized,
                                                     anchors: anchors.isEmpty ? nil : anchors))
            }
            serverLayoutSync.serverFloating[tab.id] = signature
            serverLayoutSync.floatingSendsInFlight += 1
            serverLayoutSync.lastFloatingSend = Date()
            let windowID = "window:" + tab.id.uuidString
            let focused = panes[tab.focused]?.serverBlockID
            Self.serverLayoutQueue.async { [weak self] in
                try? client.setFloating(windowID: windowID, layout: layout, floating: layers, focusedBlockID: focused)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.serverLayoutSync.floatingSendsInFlight = max(0, self.serverLayoutSync.floatingSendsInFlight - 1)
                }
            }
        }
    }

    /// A layout with the server's block ids; nil when a pane has none (not on the server).
    func serverLayoutDTO(_ layout: PaneLayout) -> ServerLayoutNodeDTO? {
        switch layout {
        case .terminal(let id):
            guard let block = panes[id]?.serverBlockID else { return nil }
            return .terminal(blockID: block)
        case .split(let id, let axis, let ratio, let first, let second):
            guard let a = serverLayoutDTO(first), let b = serverLayoutDTO(second) else { return nil }
            return .split(splitID: id.uuidString, axis: axis == .rows ? "rows" : "columns", ratio: ratio, first: a, second: b)
        }
    }

    /// Whether a snapshot's floating layers may replace this app's now (not while a floating
    /// change sent from here is on its way).
    var acceptsServerFloating: Bool {
        serverLayoutSync.floatingSendsInFlight == 0 &&
            Date().timeIntervalSince(serverLayoutSync.lastFloatingSend) > ServerLayoutSyncState.echoWindow / 2
    }

    /// Whether a snapshot's zoom may replace this app's now (not while a zoom sent from here is on
    /// its way).
    var acceptsServerZoom: Bool {
        serverLayoutSync.zoomSendsInFlight == 0 &&
            Date().timeIntervalSince(serverLayoutSync.lastZoomSend) > ServerLayoutSyncState.echoWindow / 2
    }
}
