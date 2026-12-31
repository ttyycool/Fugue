import Foundation

/// Feishu topics streamed by fugue-server (`feishu_sync.v1`).
///
/// With such a server the streaming is the server's: it binds agent tabs, posts their segment
/// cards and turn notices, finalizes a topic when its agent exits, and owns the topics' routes.
/// This app then runs no `FeishuBridgeSyncEngine` streaming at all (no tick, no auto-binding, no
/// output- or hook-triggered syncs, no route pushes: `Environment.serverStreamsTopics`). The first
/// time the app meets such a server it hands over its topic store (`feishu.topics.import`), so
/// the topics it was streaming continue from their last card; the server takes it only once.
/// The app keeps its own copy of the store (it streams again with an older server or none).
extension FeishuBridgeCoordinator {
    /// Set once this app's topic store went to a server (`feishu.topics.import`).
    static let topicsHandedToServerDefaultsKey = "feishuBridgeTopicsHandedToServer"

    /// The connection to the server that streams the topics; nil without one (no server, an older
    /// server, or one that has not said what it supports yet).
    var serverSyncClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuSync else {
            return nil
        }
        return client
    }

    var serverRunsSync: Bool { serverSyncClient != nil }

    /// Stops this app's streaming and hands the server the topic store once.
    func attachServerSync(client: FugueServerClient) {
        serverSyncAttachedClient = client
        syncEngine.stop()
        guard !defaults.bool(forKey: Self.topicsHandedToServerDefaultsKey) else { return }
        let payload = makeTopicImportPayload(client: client)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let reply = try client.feishuTopicsImport(payload)
                let imported = (reply["imported"] as? Bool) == true
                let topics = (reply["topics"] as? Int) ?? 0
                let dropped = (reply["topics_dropped_unmapped"] as? Int) ?? 0
                let reason = (reply["reason"] as? String) ?? ""
                FeishuBridgeLogger.lifecycle.notice("Feishu topics handed to fugue-server: imported=\(imported, privacy: .public) topics=\(topics, privacy: .public) dropped_unmapped=\(dropped, privacy: .public) \(reason, privacy: .public)")
                DispatchQueue.main.async {
                    self?.defaults.set(true, forKey: Self.topicsHandedToServerDefaultsKey)
                }
            } catch {
                FeishuBridgeLogger.lifecycle.error("Could not hand the Feishu topics to fugue-server: \(error.localizedDescription, privacy: .public)")
                // The next status poll tries again.
                DispatchQueue.main.async {
                    if self?.serverSyncAttachedClient === client { self?.serverSyncAttachedClient = nil }
                }
            }
        }
    }

    /// A server that learnt it streams the topics after the bridge started (its features arrive
    /// shortly after it connects), or a hand-over that failed: attach now. Called on each
    /// `feishu.status` poll.
    func attachServerSyncIfNeeded() {
        guard let client = serverSyncClient, serverSyncAttachedClient !== client,
              preferences.enabled, preferences.hasCredentials else { return }
        attachServerSync(client: client)
    }

    // MARK: - The pane menu's Feishu items

    /// The server that gives `pane`'s terminal a Feishu topic; nil for another host's terminal.
    private func paneTopicServer(for pane: TerminalPane) -> (client: FugueServerClient, blockID: String)? {
        guard preferences.enabled, preferences.isConfigured, !pane.isClosed,
              let client = serverSyncClient, client.features?.contains(serverFeishuPaneFeature) == true,
              pane.serverClient === client, let blockID = pane.serverBlockID else { return nil }
        return (client, blockID)
    }

    /// The Feishu items `pane`'s menu offers: a topic for a coding agent without one, else
    /// bringing it up to date and ending it.
    func paneTopicActions(for pane: TerminalPane) -> [ServerFeishuPaneAction] {
        guard paneTopicServer(for: pane) != nil else { return [] }
        let bound = isServerOwnedPane(pane.id)
        let agent: [ServerFeishuPaneAction] = Self.isAgentCandidatePane(pane) ? [bound ? .sync : .bind] : []
        return agent + (bound ? [.unbind] : [])
    }

    /// Runs one of `pane`'s Feishu items on the server; the outcome shows in the settings banner.
    func runPaneTopicAction(_ action: ServerFeishuPaneAction, for pane: TerminalPane) {
        guard let (client, blockID) = paneTopicServer(for: pane) else { return }
        statusBanner = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failure: String?
            do {
                try client.feishuPane(action, blockID: blockID)
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            let status = try? client.feishuStatus()
            DispatchQueue.main.async {
                guard let self else { return }
                if let status { self.applyServerFeishuStatus(status) }
                if let failure {
                    self.statusBanner = (failure, true)
                } else if action != .unbind {
                    self.statusBanner = (L("Synced active pane to Feishu streaming card."), false)
                }
            }
        }
    }

    // MARK: - Hand-over

    /// Where a pane named by this app's stored state lives on `client`: the pane itself, or the
    /// pane restored in its place. A session restore gives every terminal a new id and records
    /// the saved one (`restoredFromPaneID`), and what an earlier launch stored (group bindings,
    /// archived topics, grants, schedule runs, exit screens) names the saved ids. That is every
    /// pane after an update from a Fugue that had no server, so the one-time hand-overs resolve
    /// through both; nil for a pane this server does not host.
    func serverBlockID(forStoredPane paneID: UUID, client: FugueServerClient) -> String? {
        if let pane = syncEngine.locatePane(paneID)?.1 {
            return pane.serverClient === client ? pane.serverBlockID : nil
        }
        for model in allWorkspaceModels where !model.isClosed {
            for pane in model.panes.values
            where !pane.isClosed && pane.restoredFromPaneID == paneID && pane.serverClient === client {
                return pane.serverBlockID
            }
        }
        return nil
    }

    /// What `feishu.topics.import` takes: the topic store's UserDefaults values by key (each the
    /// JSON its `Data` holds, the exited roots as their string array, null when unset), and where
    /// the panes they name live on the server (`pane_blocks`: app pane UUID → server block id;
    /// panes not on this server are left out and their topics dropped by the server).
    func makeTopicImportPayload(client: FugueServerClient) -> [String: Any] {
        // Write out what the store still holds in memory, so the values read below are current.
        if topicStore.hasPendingBindingsPersist {
            topicStore.persistBindings(immediate: true)
        }
        FeishuTopicStore.waitForPendingAsyncPersistence()

        func jsonValue(_ key: String) -> Any {
            guard let data = defaults.data(forKey: key),
                  let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                return NSNull()
            }
            return object
        }
        var stored: [String: Any] = [:]
        stored[FeishuTopicStore.bindingsDefaultsKey] = jsonValue(FeishuTopicStore.bindingsDefaultsKey)
        stored[FeishuTopicStore.archivedBindingsBySessionDefaultsKey] = jsonValue(FeishuTopicStore.archivedBindingsBySessionDefaultsKey)
        stored[FeishuTopicStore.archivedBindingsByPaneDefaultsKey] = jsonValue(FeishuTopicStore.archivedBindingsByPaneDefaultsKey)
        stored[FeishuTopicStore.exitedRootsDefaultsKey] = defaults.stringArray(forKey: FeishuTopicStore.exitedRootsDefaultsKey) ?? NSNull()
        stored[FeishuTopicStore.groupBindingsDefaultsKey] = jsonValue(FeishuTopicStore.groupBindingsDefaultsKey)
        stored[FeishuTopicStore.groupPrimaryBotDefaultsKey] = jsonValue(FeishuTopicStore.groupPrimaryBotDefaultsKey)

        var paneIDs = Set(topicStore.boundTopics.keys)
        paneIDs.formUnion(topicStore.boundTopics.values.map(\.paneID))
        paneIDs.formUnion(topicStore.archivedBindingsByPaneID.keys)
        paneIDs.formUnion(topicStore.archivedBindingsByPaneID.values.map(\.paneID))
        paneIDs.formUnion(topicStore.archivedBindingsBySessionKey.values.map(\.paneID))
        paneIDs.formUnion(topicStore.groupBindings.values.map(\.paneID))
        var paneBlocks: [String: String] = [:]
        for paneID in paneIDs {
            guard let blockID = serverBlockID(forStoredPane: paneID, client: client) else { continue }
            paneBlocks[paneID.uuidString] = blockID
        }
        return ["defaults": stored, "pane_blocks": paneBlocks]
    }
}
