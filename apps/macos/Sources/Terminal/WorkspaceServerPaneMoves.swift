import Foundation

/// Panes moved in this app, in a session whose terminals run in `fugue-server`: the pane drag
/// (onto a pane, a tab or the tab strip), Move Pane to Tab, Move Pane to New Tab, Move Pane
/// (⌥⌘ arrows) and the control API's swap and move (between tabs too). The app draws the move itself; the server
/// then takes the same layouts, so the Web Shell (and any client) shows what the app shows, and a
/// snapshot does not put the pane back. A move inside one tab goes as `window.set_floating` (the
/// tab's tiled layout and layers); a move to another tab as `block.move_to_window` with the new
/// tab's id and the layouts this app drew for both tabs, in one change on the server.
///
/// Sent at once, on the main thread, as splits and new tabs are: a snapshot the move's events
/// fetch afterwards already has it, and one fetched before it (`revision` lower than the move's)
/// is not applied for a moment (`isStaleServerSnapshot`).
extension FugueServerClient {
    /// `block.move_to_window`: to the window `windowID`, or to a new window named `newWindowID`
    /// (this app's tab id); then each of `layouts` (`window_id`, `layout`, `floating`,
    /// `focused_block_id`) is put in place when it holds exactly that window's blocks. Returns the
    /// destination window and the session's revision after the move.
    func moveBlockToWindow(blockID: String, windowID: String?, newWindowID: String?,
                           layouts: [[String: Any]]) throws -> (windowID: String, revision: UInt64) {
        var params: [String: Any] = ["block_id": blockID, "layouts": layouts]
        if let windowID { params["window_id"] = windowID }
        if let newWindowID { params["new_window_id"] = newWindowID }
        let raw = try callRaw(method: "block.move_to_window", params: params)
        let reply = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        return (reply["window_id"] as? String ?? "", (reply["revision"] as? NSNumber)?.uint64Value ?? 0)
    }

    /// `block.swap`: two panes trade places, in one window or (newer servers) across windows of a
    /// session. Returns the session's revision after it (0 from servers that do not report it).
    func swapBlocks(_ first: String, _ second: String) throws -> UInt64 {
        let raw = try callRaw(method: "block.swap", params: ["block_id": first, "other_block_id": second])
        let reply = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        return (reply["revision"] as? NSNumber)?.uint64Value ?? 0
    }

    /// `window.set_floating` for a pane moved inside its tab; returns the session's revision after
    /// it (0 from servers that do not report it).
    func setWindowLayout(_ spec: [String: Any]) throws -> UInt64 {
        let raw = try callRaw(method: "window.set_floating", params: spec)
        let reply = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        return (reply["revision"] as? NSNumber)?.uint64Value ?? 0
    }
}

extension WorkspaceModel {
    /// How long a snapshot older than a move sent from here is not applied.
    static let paneMoveStaleWindow: TimeInterval = 2.0

    /// Sends the server what moved between `before` (the tabs before a pane move here) and the
    /// tabs now. Nothing for local sessions, snapshots being applied, or tabs whose panes are not
    /// all the server's.
    func syncPaneMovesToServer(from before: [WorkspaceTab]) {
        guard !isClosed, !serverLayoutSync.applyingServer, let client = serverClient, client.isConnected else { return }
        let after = tabs
        var oldTab: [UUID: UUID] = [:]
        for tab in before { for pane in tab.paneIDs where oldTab[pane] == nil { oldTab[pane] = tab.id } }
        let oldTabIDs = Set(before.map(\.id))
        var moved: [(pane: UUID, from: UUID, to: WorkspaceTab)] = []
        for tab in after {
            for pane in tab.paneIDs {
                if let from = oldTab[pane], from != tab.id { moved.append((pane, from, tab)) }
            }
        }
        if moved.isEmpty {
            // Inside a tab: its panes stayed, its layout (or layers) changed.
            for tab in after {
                guard let old = before.first(where: { $0.id == tab.id }), Set(old.paneIDs) == Set(tab.paneIDs),
                      Self.paneArrangement(of: old) != Self.paneArrangement(of: tab),
                      let spec = serverLayoutSpec(for: tab) else { continue }
                do {
                    let revision = try client.setWindowLayout(spec)
                    noteServerLayoutSent(for: [tab], revision: revision)
                } catch {
                    NSLog("[Fugue] the server did not take the pane move in tab %@: %@", tab.id.uuidString, error.localizedDescription)
                }
            }
            return
        }
        // Two panes trading tabs: the control API's swap (`swapPanes`). The server swaps them the
        // same way (`block.swap` across windows: each takes the other's place and focus, a zoom
        // ends). A server that only swaps inside a window refuses; it keeps its layout until the
        // next change here.
        if moved.count == 2, moved[0].from == moved[1].to.id, moved[1].from == moved[0].to.id,
           let first = panes[moved[0].pane]?.serverBlockID, let second = panes[moved[1].pane]?.serverBlockID {
            do {
                let revision = try client.swapBlocks(first, second)
                noteServerLayoutSent(for: [moved[0].to, moved[1].to], revision: revision)
            } catch {
                NSLog("[Fugue] the server did not take the panes swapped between tabs: %@", error.localizedDescription)
            }
            return
        }
        // One pane to another tab.
        guard moved.count == 1, let move = moved.first, let block = panes[move.pane]?.serverBlockID else { return }
        let source = after.first(where: { $0.id == move.from })
        let changed = [move.to] + (source.map { [$0] } ?? [])
        let specs = changed.compactMap { serverLayoutSpec(for: $0) }
        let windowID = "window:" + move.to.id.uuidString
        let isNew = !oldTabIDs.contains(move.to.id)
        do {
            let reply = try client.moveBlockToWindow(blockID: block, windowID: isNew ? nil : windowID,
                                                     newWindowID: isNew ? windowID : nil, layouts: specs)
            noteServerLayoutSent(for: changed, revision: reply.revision)
        } catch {
            NSLog("[Fugue] the server did not take the pane moved to tab %@: %@", move.to.id.uuidString, error.localizedDescription)
        }
    }

    /// What a pane move changes in a tab: which panes sit where, in which layer, under which
    /// splits (not the divider ratios, which `window.set_ratios` keeps).
    static func paneArrangement(of tab: WorkspaceTab) -> String {
        ServerLayoutSyncState.structure(of: tab.layout) + "|" + ServerLayoutSyncState.floatingSignature(tab.floating)
    }

    /// A tab's layout as `window.set_floating` and `block.move_to_window` take it; nil when one of
    /// its panes is not the server's.
    func serverLayoutSpec(for tab: WorkspaceTab) -> [String: Any]? {
        guard let layout = serverLayoutDTO(tab.layout) else { return nil }
        var layers: [ServerFloatingLayerDTO] = []
        for group in tab.floating {
            guard let groupLayout = serverLayoutDTO(group.layout) else { return nil }
            let anchors: [ServerDockAnchorDTO] = group.layout.panes.compactMap { pane in
                guard let anchor = tab.dockAnchors[pane], let block = panes[pane]?.serverBlockID else { return nil }
                return ServerDockAnchorDTO(block_id: block, split_id: anchor.divider.uuidString,
                                           axis: anchor.axis == .rows ? "rows" : "columns", ratio: anchor.ratio,
                                           before: anchor.before, siblings: anchor.siblings.compactMap { panes[$0]?.serverBlockID })
            }
            let f = group.unitFrame
            layers.append(ServerFloatingLayerDTO(layer_id: group.id.uuidString, layout: groupLayout, x: f.minX, y: f.minY,
                                                 width: f.width, height: f.height, minimized: group.minimized,
                                                 anchors: anchors.isEmpty ? nil : anchors))
        }
        let encoder = JSONEncoder()
        guard let layoutObject = try? JSONSerialization.jsonObject(with: encoder.encode(layout)),
              let floatingObject = try? JSONSerialization.jsonObject(with: encoder.encode(layers)) else { return nil }
        var spec: [String: Any] = ["window_id": "window:" + tab.id.uuidString, "layout": layoutObject, "floating": floatingObject]
        if let focused = panes[tab.focused]?.serverBlockID { spec["focused_block_id"] = focused }
        return spec
    }

    /// The server has these tabs' layouts now: their ratios and layers are not sent again, and
    /// snapshots older than `revision` wait.
    private func noteServerLayoutSent(for tabs: [WorkspaceTab], revision: UInt64) {
        for tab in tabs {
            ServerLayoutSyncState.ratios(of: tab.layout, into: &serverLayoutSync.serverRatios)
            for group in tab.floating { ServerLayoutSyncState.ratios(of: group.layout, into: &serverLayoutSync.serverRatios) }
            serverLayoutSync.serverFloating[tab.id] = ServerLayoutSyncState.floatingSignature(tab.floating)
        }
        if revision > 0 {
            serverLayoutSync.paneMoveRevision = (revision, Date())
        }
    }

    /// A snapshot fetched before a pane move sent from here (its revision is lower), arriving
    /// after it: applying it would put the pane back until the next snapshot.
    func isStaleServerSnapshot(_ snapshot: ServerSessionSnapshotDTO) -> Bool {
        guard let sent = serverLayoutSync.paneMoveRevision,
              Date().timeIntervalSince(sent.at) < Self.paneMoveStaleWindow else { return false }
        return snapshot.revision < sent.revision
    }
}
