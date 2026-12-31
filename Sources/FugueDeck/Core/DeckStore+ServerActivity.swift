import Foundation

/// A terminal row whose fugue-server publishes activity: what Deck needs to show it and to tell
/// the server what only Deck knows.
struct DeckServerActivityRow: Equatable {
    var hostID: String
    /// The terminal whose activity the row shows (`DeckWindowSnapshot.activityBlock`).
    var blockID: String
    /// One agent pane of a split tab: its own state, not the tab's rollup.
    var splitPane: Bool
    var blockIDs: [String]
    /// The tab's rollup says every terminal of it was shown (nil: no rollup).
    var windowSeen: Bool?
    /// The attention (turn and phase) of each terminal of the tab no client has shown yet.
    var unreadBlocks: [String: String]

    /// The row's unseen dot: the tab's (some terminal of it unread), a split pane's own.
    func isUnread(_ activity: DeckServerActivity) -> Bool {
        if splitPane { return activity.isUnread }
        return windowSeen.map { !$0 } ?? activity.isUnread
    }
}

/// Rollout step 8 of the server-state design: Deck renders the activity fugue-server resolves
/// (`activity.v1`), and tells it what only Deck knows (a sent prompt, a reply shown, an
/// App-Server thread's turn). A server without it keeps Deck's own reading (the legacy path:
/// `DeckBlockSnapshot.statusActivity`, the selected tab's log and screen, the sent-prompt hold).
extension DeckStore {
    // MARK: Rows

    /// Notes which rows of `hostID` show server activity, and the features of every terminal's
    /// server (hidden linked tabs included).
    func indexServerActivityRows(hostID: String, sessions: [DeckSessionSnapshot]) {
        let direct = directServerFeatures[hostID]
        let all = hosts.first(where: { $0.id == hostID })?.allSessions ?? sessions
        // Written only where they change: a write of the same value to every terminal's entry,
        // every refresh, was most of what an unchanged listing cost.
        for sess in all {
            let features = sess.server_features ?? direct
            for win in sess.windows {
                for blk in win.blocks {
                    let blockFeatures: [String]? = blk.server_features ?? features
                    if serverFeaturesByBlockID[blk.block_id] != .some(blockFeatures) {
                        serverFeaturesByBlockID[blk.block_id] = .some(blockFeatures)
                    }
                    if blk.activity != nil {
                        if !activityBlockIDs.contains(blk.block_id) { activityBlockIDs.insert(blk.block_id) }
                    } else if activityBlockIDs.contains(blk.block_id) {
                        activityBlockIDs.remove(blk.block_id)
                    }
                }
            }
        }
        var hostRows: [String: DeckServerActivityRow] = [:]
        hostRows.reserveCapacity(serverActivityRows.count)
        let memo = rowMemo
        for sess in sessions {
            let features = sess.server_features ?? direct
            for win in sess.windows {
                // The tab's row (`DeckTabRow`) knows its activity terminal, and its activity row,
                // while the tab is unchanged.
                let (tab, key) = memo.keyed(win, host: hostID, sessionID: sess.session_id)
                let row = memo.activityRow(win, host: hostID, features: features) { () -> DeckServerActivityRow? in
                    guard let blockID = tab.activityBlockID, let blk = win.blocks.first(where: { $0.block_id == blockID }),
                          blk.activity != nil,
                          (blk.server_features ?? features).map({ $0.contains(DeckServerFeature.activity) }) ?? true else { return nil }
                    var unread: [String: String] = [:]
                    for other in win.blocks {
                        if let activity = other.activity, activity.isUnread, let attention = activity.attentionKey {
                            unread[other.block_id] = attention
                        }
                    }
                    return DeckServerActivityRow(
                        hostID: hostID, blockID: blk.block_id, splitPane: win.isSplitPane,
                        blockIDs: win.blocks.map(\.block_id), windowSeen: win.activity?.seen, unreadBlocks: unread
                    )
                }
                if let row { hostRows[key] = row }
            }
        }
        // The host's rows replaced, others kept: in place when the same rows come again.
        if !rowMemo.isOn || serverActivityRows.contains(where: { $0.value.hostID == hostID && hostRows[$0.key] == nil }) {
            serverActivityRows = serverActivityRows.filter { $0.value.hostID != hostID }
        }
        for (key, row) in hostRows where serverActivityRows[key] != row {
            serverActivityRows[key] = row
        }
        // Closed terminals leave nothing behind: what names a terminal no host lists goes.
        purgeUnlistedTerminals(alsoListed: all)
    }

    /// Drops what is kept for terminals no host lists (and `alsoListed` does not). The set of
    /// listed terminals is built again only when a listing's ids changed.
    private func purgeUnlistedTerminals(alsoListed extra: [DeckSessionSnapshot]) {
        let listings = hosts.map(\.allSessions) + [extra]
        if !rowMemo.isOn || listedTerminals.listings.count != listings.count
            || zip(listedTerminals.listings, listings).contains(where: { !Self.sameIDs($0, $1) }) {
            let ids = listings.flatMap { $0.flatMap(\.windows).flatMap(\.blocks).map(\.block_id) }
            listedTerminals = (listings, Set(ids))
        }
        let listed = listedTerminals.ids
        let stale = !rowMemo.isOn || heldServerActivity.keys.contains { !listed.contains($0) } || markedSeenAttention.keys.contains { !listed.contains($0) }
            || serverFeaturesByBlockID.keys.contains { !listed.contains($0) } || !activityBlockIDs.isSubset(of: listed)
        guard stale else { return }
        heldServerActivity = heldServerActivity.filter { listed.contains($0.key) }
        markedSeenAttention = markedSeenAttention.filter { listed.contains($0.key) }
        serverFeaturesByBlockID = serverFeaturesByBlockID.filter { listed.contains($0.key) }
        activityBlockIDs.formIntersection(listed)
    }

    /// The row's activity from a listing: the listed one, unless Deck holds a newer one (an
    /// event that came while the listing was on its way).
    func takeServerActivity(row: DeckServerActivityRow, listed window: DeckWindowSnapshot) -> DeckServerActivity? {
        guard let listed = window.blocks.first(where: { $0.block_id == row.blockID })?.activity else { return nil }
        if let held = heldServerActivity[row.blockID],
           !DeckServerActivity.newer(listed, than: held.activity, heldAt: held.at) {
            return held.activity
        }
        heldServerActivity[row.blockID] = (listed, Date())
        return listed
    }

    /// Whether the server running a terminal takes `feature`: as it lists it, else (a Fugue that
    /// does not pass `features` on) when it publishes the terminal's activity.
    func serverSupports(_ feature: String, blockID: String) -> Bool {
        if let features = serverFeaturesByBlockID[blockID] ?? nil { return features.contains(feature) }
        return activityBlockIDs.contains(blockID)
    }

    // MARK: Events

    /// `block.activity_changed`, relayed by Fugue or from a server Deck reaches itself: the row
    /// changes at once, without waiting for a listing. One older than what Deck holds is dropped.
    func applyActivityChanges(_ changes: [DeckActivityChange]) {
        for change in changes {
            let held = heldServerActivity[change.blockID]
            guard DeckServerActivity.newer(change.activity, than: held?.activity, heldAt: held?.at) else { continue }
            heldServerActivity[change.blockID] = (change.activity, Date())
            guard let (key, found) = serverActivityRows.first(where: { $0.value.blockIDs.contains(change.blockID) }) else { continue }
            var row = found
            if !row.splitPane, let rollup = change.windowActivity {
                row.windowSeen = rollup.seen
                if let best = rollup.block_id_of_best, row.blockIDs.contains(best) { row.blockID = best }
            }
            if change.activity.isUnread, let attention = change.activity.attentionKey {
                row.unreadBlocks[change.blockID] = attention
            } else {
                row.unreadBlocks.removeValue(forKey: change.blockID)
            }
            if change.windowActivity == nil, row.windowSeen != nil {
                let allSeen = row.unreadBlocks.isEmpty
                row.windowSeen = allSeen
            }
            serverActivityRows[key] = row
            // The agent's to-do list may ride on any terminal of the tab.
            noteServerTodosChange(key: key, row: row)
            // Another terminal of the tab: the rollup still takes its state from the row's.
            guard row.blockID == change.blockID else { continue }
            showServerActivity(change.activity, key: key, row: row)
        }
    }

    /// Where the clock beside "思考中" starts: when the answer the agent works on began. What it
    /// puts out on the way, a question or an approval does not start it again, only the end of
    /// the whole answer does. Without a server that says so: when the row went to work; but nil
    /// with nothing but background work left, which is long before a prompt just sent.
    func answeringSince(threadKey: String) -> Date? {
        let activity = serverActivityByKey[threadKey]
        if let since = activity?.answeringSince { return since }
        return activity?.working?.sub == .background_only ? nil : workingSinceByThread[threadKey]
    }

    private func showServerActivity(_ activity: DeckServerActivity, key: String, row: DeckServerActivityRow) {
        if serverActivityByKey[key] != activity { serverActivityByKey[key] = activity }
        let shown = activityAfterSentPrompt(activity.deckState, threadKey: key,
                                            transcript: key == activeThreadKey ? activeTranscript : nil)
        if threadActivityByKey[key] != shown { threadActivityByKey[key] = shown }
        if shown == .working {
            let since = activity.phase == .working ? activity.since : (workingSinceByThread[key] ?? Date())
            if workingSinceByThread[key] != since { workingSinceByThread[key] = since }
        } else if workingSinceByThread[key] != nil {
            workingSinceByThread.removeValue(forKey: key)
        }
        if row.isUnread(activity) {
            if !unreadCompletedThreads.contains(key) { unreadCompletedThreads.insert(key) }
        } else if unreadCompletedThreads.contains(key) {
            unreadCompletedThreads.remove(key)
        }
        if key == activeThreadKey { markServerActivitySeenIfShown(key: key) }
    }

    // MARK: Seen

    /// The row is on screen while the user looks at Deck: each of its terminals' unseen reply is
    /// seen, for every client (`block.mark_seen`), once per turn and phase.
    func markServerActivitySeenIfShown(key: String) {
        guard key == activeThreadKey, let row = serverActivityRows[key], !row.unreadBlocks.isEmpty, deckIsInFront() else { return }
        for (blockID, attention) in row.unreadBlocks.sorted(by: { $0.key < $1.key }) where markedSeenAttention[blockID] != attention {
            markedSeenAttention[blockID] = attention
            Task { [weak self] in
                do {
                    _ = try await self?.serverActivityCall(blockID: blockID, method: "mark_seen")
                } catch {
                    self?.markedSeenAttention.removeValue(forKey: blockID)
                }
            }
        }
    }

    // MARK: Calls

    /// One of the server's activity methods for a terminal (`method` without `block.`), on the
    /// server running the terminal (this Mac's or a remote host's).
    func serverActivityCall(blockID: String, method: String, args: [String: Any] = [:]) async throws -> [String: Any] {
        switch blockTransportByID[blockID] {
        case .fugueServer(let hostID)?:
            guard let client = connectedClient(hostID: hostID) else { throw DeckTerminalError.invalidResponse("主机已断开") }
            var params = args
            params["block_id"] = blockID
            return try await client.activityCall("block." + method, params: params)
        case nil:
            throw DeckTerminalError.invalidResponse("找不到这个终端")
        }
    }

    // MARK: Sent prompts

    /// Whether the server running the thread's terminal holds it working for a prompt Deck sends
    /// (`block.prompt_sent`), in place of Deck's own hold.
    func serverHoldsSentPrompts(threadKey: String?, blockID: String?) -> Bool {
        guard let blockID, threadKey.map({ serverActivityByKey[$0] != nil }) == true || activityBlockIDs.contains(blockID) else { return false }
        return serverSupports(DeckServerFeature.promptSent, blockID: blockID)
    }

    /// Tells the terminal's server a prompt is on its way, before it is typed, so the tab shows
    /// working until the agent takes it (or 10 s pass) on every client. Then reads the activity
    /// back, newer than any listing already on its way. False when the server did not take it:
    /// Deck holds the tab working itself (`noteSentPromptAwaitingStart`).
    func notifyPromptSent(blockID: String, text: String) async -> Bool {
        let args: [String: Any] = ["prompt_id": UUID().uuidString.lowercased(), "text": text, "client": "deck"]
        guard let result = try? await serverActivityCall(blockID: blockID, method: "prompt_sent", args: args) else { return false }
        let accepted = (result["accepted"] as? Bool) ?? true
        if let read = try? await serverActivityCall(blockID: blockID, method: "activity"),
           let activity = DeckServerActivity.parse(read["activity"]) {
            applyActivityChanges([DeckActivityChange(blockID: blockID, activity: activity)])
        }
        return accepted
    }

    // MARK: App-Server threads linked to a terminal tab

    /// Deck's App-Server threads that run in a terminal tab (`--remote`) report their turns to
    /// that tab's server (`block.report_activity`), so Fugue and every other client show them;
    /// threads with no tab stay Deck's own (server-state design D8).
    func noteLinkedAppServerActivityChanges(from old: [String: DeckActivityState]) {
        guard !linkedTerminalByAppServerKey.isEmpty else { return }
        for key in linkedTerminalByAppServerKey.keys where old[key] != threadActivityByKey[key] {
            reportLinkedAppServerActivity(key: key)
        }
    }

    /// The report for a linked thread's current state: its phase, and what it waits on.
    func appServerReport(key: String) -> (signature: String, params: [String: Any])? {
        let parts = key.components(separatedBy: "::")
        guard parts.count >= 3, parts[0] == "appserver" else { return nil }
        let provider = parts[1]
        let threadID = parts[2...].joined(separator: "::")
        let phase: String
        var blockedKind: String?
        switch threadActivityByKey[key] ?? .idle {
        case .idle: phase = "idle"
        case .working: phase = "working"
        case .done: phase = "done"
        case .error: phase = "error"
        case .waiting_for_user:
            phase = "blocked"
            blockedKind = pendingUserInputByThread[key] != nil ? "question" : "approval"
        }
        var params: [String: Any] = [
            "source": "app_server", "provider": provider, "thread_id": threadID,
            "phase": phase, "lease_ms": Self.appServerReportLeaseMs,
        ]
        if let turnID = activeTurnIDByThread[key], !turnID.isEmpty { params["turn_id"] = turnID }
        if let blockedKind { params["blocked_kind"] = blockedKind }
        return ([phase, blockedKind ?? "", (params["turn_id"] as? String) ?? ""].joined(separator: "|"), params)
    }

    /// How long a report holds on the server; Deck renews it every `appServerReportRenewal`
    /// (10 s) while the thread's App-Server is connected.
    static let appServerReportLeaseMs = 30_000

    /// Whether the App-Server running a linked thread is connected (its report is renewed).
    func appServerThreadIsLive(key: String) -> Bool {
        if let live = appServerReportLiveOverride { return live(key) }
        return appServerRuntimes.flatMap(\.threads).first(where: { $0.id == key })
            .map { appServerClients[$0.provider]?.isRunning == true } ?? false
    }

    func reportLinkedAppServerActivity(key: String, renewing: Bool = false) {
        guard !isDemoShowcase, !appServerReportRefused.contains(key),
              let link = linkedTerminalByAppServerKey[key],
              serverSupports(DeckServerFeature.report, blockID: link.blockID),
              let report = appServerReport(key: key) else { return }
        if !renewing, reportedAppServerActivity[key]?.signature == report.signature { return }
        reportedAppServerActivity[key] = (report.signature, Date())
        nonisolated(unsafe) let params = report.params
        appServerReportTasks[key]?.cancel()
        appServerReportTasks[key] = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.serverActivityCall(blockID: link.blockID, method: "report_activity", args: params)
                self.startAppServerLeaseRenewal()
            } catch {
                if DeckTerminalError.isMethodNotFound(error) || "\(error)".contains("unknown method") {
                    // An older server or Fugue: the thread stays Deck's own.
                    self.appServerReportRefused.insert(key)
                }
                self.reportedAppServerActivity.removeValue(forKey: key)
            }
        }
    }

    /// Renews the linked threads' reports every 10 s while their App-Server is connected; when
    /// Deck quits, the lease lapses and the server drops them.
    private func startAppServerLeaseRenewal() {
        guard appServerLeaseTask == nil else { return }
        appServerLeaseTask = Task { [weak self] in
            while !Task.isCancelled {
                let renewal = self?.appServerReportRenewal ?? 10
                try? await Task.sleep(nanoseconds: UInt64(renewal * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let keys = self.linkedTerminalByAppServerKey.keys.filter { self.appServerThreadIsLive(key: $0) }
                if keys.isEmpty && self.linkedTerminalByAppServerKey.isEmpty {
                    self.appServerLeaseTask = nil
                    return
                }
                for key in keys.sorted() { self.reportLinkedAppServerActivity(key: key, renewing: true) }
            }
        }
    }

    /// An App-Server turn Deck interrupted: its linked tab's server ends a held prompt.
    func notifyLinkedThreadInterrupted(key: String) {
        guard let link = linkedTerminalByAppServerKey[key],
              serverSupports(DeckServerFeature.interrupt, blockID: link.blockID) else { return }
        Task { [weak self] in _ = try? await self?.serverActivityCall(blockID: link.blockID, method: "interrupted") }
    }

    // MARK: Direct servers

    /// The features of a server Deck reaches itself, asked once it is connected.
    func noteDirectServerFeatures(hostID: String, client: DeckServerClient) async {
        guard let features = await client.fetchFeatures() else { return }
        directServerFeatures[hostID] = features
        reportSelectedWindow(reconnected: client)
        // A remote host's home (for `~`) and recent folders, for the folders a new session offers.
        refreshHostFoldersSoon(hostID: hostID)
    }
}
