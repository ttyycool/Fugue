import Foundation
import FugueControlProtocol

/// CLI routes: where one tab's Feishu topics open (`fugue window new --feishu-chat`,
/// `fugue feishu route`). A routed tab opens each agent session as its own topic in the chosen
/// group instead of the default target, and replies in that topic reach the tab the same way
/// replies in a direct-message topic do.
extension FeishuBridgeCoordinator {
    /// A route needs whoever opens the topics to read it: this app's own bridge, or a
    /// fugue-server that keeps the routes (`topicRoutesOwner`). A server that streams the topics
    /// and keeps none does not read them, so setting one there fails instead of reporting a
    /// route that changes nothing.
    func requireTopicRouting() throws {
        guard topicRoutingAvailable else {
            throw LocalControlFailure(
                "Feishu topic routing needs a newer fugue-server: this one streams the topics and keeps no routes",
                code: .conflict
            )
        }
    }

    /// Checks that Fugue can open topics in `rawChatID` and returns what Feishu reports about it.
    /// Throws rather than falling back to the default target: the group must exist, the bot must be
    /// in it, and it must not be reserved for scheduled tasks.
    func validatePaneRouteChat(_ rawChatID: String) async throws -> FeishuChatInfo {
        try requireTopicRouting()
        if case .server(let client) = topicRoutesOwner {
            // The server asks Feishu with its own connection and applies the same checks.
            let info = try await runServerRoutesCall(client) { try $0.feishuRouteCheck(chatID: rawChatID) }
            if let mode = info.chatMode, !mode.isEmpty { cachedChatModes[info.chatID] = mode }
            return info
        }
        let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeishuScheduleTarget.isValidGroupChatID(chatID) else {
            throw LocalControlFailure("A Feishu group chat ID starts with oc_: \(rawChatID)", code: .badRequest)
        }
        let prefs = preferences
        guard prefs.enabled, prefs.isConfigured, prefs.hasCredentials else {
            throw LocalControlFailure(
                "The Feishu bridge is off or not configured, so no topic can open in \(chatID)",
                code: .permissionDenied
            )
        }
        let info: FeishuChatInfo
        do {
            info = try await messaging.fetchChatInfo(chatID: chatID, preferences: prefs)
        } catch {
            throw LocalControlFailure(
                "Fugue cannot see Feishu group \(chatID): it does not exist or the bot is not in it (\(error.localizedDescription))",
                code: .notFound
            )
        }
        if info.chatMode == "p2p" {
            throw LocalControlFailure("\(chatID) is a direct chat, not a group", code: .badRequest)
        }
        if isScheduleDedicatedGroup(chatID) {
            throw LocalControlFailure(
                "Group \(chatID) is reserved for scheduled tasks; route the tab to another group",
                code: .conflict
            )
        }
        if let mode = info.chatMode, !mode.isEmpty {
            cachedChatModes[chatID] = mode
        }
        return FeishuChatInfo(chatID: chatID, name: info.name, chatMode: info.chatMode)
    }

    /// Sends `paneID`'s topics to `chat` from now on. When an agent runs in the tab and streams
    /// somewhere else, its live topic moves there now: a new root opens in the group and the old
    /// topic stays, with a note saying where the session went. Otherwise the tab's next topic opens
    /// in the group. A failed move restores the previous route and throws.
    func routePane(_ paneID: UUID, to chat: FeishuChatInfo) async throws -> [String: Any] {
        try requireTopicRouting()
        if case .server(let client) = topicRoutesOwner {
            return try await routePaneOnServer(paneID, chatID: chat.chatID, client: client)
        }
        guard let (model, pane) = syncEngine.locatePane(paneID), !pane.isClosed else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        if let group = syncEngine.activeGroupBinding(forPane: paneID) {
            throw LocalControlFailure(
                "This tab is bound to the flat group \(group.chatName) (\(group.chatID)); send /unbind there before routing it",
                code: .conflict
            )
        }
        let previousRoute = topicStore.paneRoute(forPane: paneID)
        let previousBinding = topicStore.binding(for: paneID)
        topicStore.setPaneRoute(chatID: chat.chatID, chatName: chat.name, chatMode: chat.chatMode, paneID: paneID)
        syncEngine.ensureTickTimer()

        let agentRunning = FeishuBridgeSyncEngine.isAgentRunningInForeground(pane)
        var moved: FeishuTopicBinding?
        var warning: String?
        if let previousBinding, agentRunning,
           !FeishuBridgeSyncEngine.binding(previousBinding, streamsInto: chat.chatID, layout: .topic) {
            let newRoot = await topicSharing.sharePaneTopicToGroup(
                pane: pane,
                in: model,
                targetChatID: chat.chatID,
                targetChatName: chat.name,
                grantGroupTalk: false,
                previousBinding: previousBinding,
                layoutOverride: .topic
            )
            guard newRoot != nil else {
                if let previousRoute {
                    topicStore.setPaneRoute(
                        chatID: previousRoute.chatID,
                        chatName: previousRoute.chatName,
                        chatMode: previousRoute.chatMode,
                        paneID: paneID,
                        now: previousRoute.routedAt
                    )
                } else {
                    topicStore.removePaneRoute(forPane: paneID)
                }
                throw LocalControlFailure(
                    "Could not move the tab's live topic into \(chat.chatID): the tab stayed busy or Feishu refused the card. Nothing changed; try again",
                    code: .internalError
                )
            }
            moved = previousBinding
        } else if previousBinding == nil, agentRunning {
            // The agent runs but no topic is open yet: open it in the group now rather than on the next tick.
            do {
                _ = try await syncEngine.syncPaneInternal(
                    pane: pane,
                    in: model,
                    force: true,
                    allowCreateTopic: syncEngine.mayCreateTopic(for: paneID)
                )
            } catch {
                warning = "The topic did not open yet (\(error.localizedDescription)); Fugue tries again on its next pass"
            }
        }

        var response = paneRouteStatus(paneID)
        if let moved {
            response["previous_root_message_id"] = moved.rootMessageID
            if let previousChat = moved.chatID(forRoot: moved.rootMessageID) {
                response["previous_chat_id"] = previousChat
            }
            if let previousType = moved.chatType(forRoot: moved.rootMessageID) {
                response["previous_chat_type"] = previousType
            }
        }
        if let warning {
            response["warning"] = warning
        }
        return response
    }

    /// `clearPaneRoute`, whoever keeps the routes.
    func clearRoute(ofPane paneID: UUID) async throws -> [String: Any] {
        try requireTopicRouting()
        if case .server(let client) = topicRoutesOwner {
            return try await clearPaneRouteOnServer(paneID, client: client)
        }
        return try clearPaneRoute(paneID)
    }

    /// `paneRouteStatus`, whoever keeps the routes.
    func routeStatus(ofPane paneID: UUID) async throws -> [String: Any] {
        guard case .server(let client) = topicRoutesOwner else { return paneRouteStatus(paneID) }
        guard let blockID = serverRouteBlockID(forPane: paneID, client: client) else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        var reply = try await runServerRoutesCall(client) { try $0.feishuRouteStatus(blockID: blockID) }
        reply["pane_id"] = paneID.uuidString
        return reply
    }

    /// Stops routing `paneID`. Its current topic stays where it is; the next one opens in the
    /// default target again.
    func clearPaneRoute(_ paneID: UUID) throws -> [String: Any] {
        guard syncEngine.locatePane(paneID) != nil else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        let removed = topicStore.removePaneRoute(forPane: paneID)
        var response = paneRouteStatus(paneID)
        response["cleared"] = removed != nil
        if let removed {
            response["previous_chat_id"] = removed.chatID
        }
        return response
    }

    /// The pane's route and the topic it streams into. `state` is `bound` once the live topic is
    /// in the route's group, `pending` while the route waits for the tab's next topic, and
    /// `unrouted` without a route.
    func paneRouteStatus(_ paneID: UUID) -> [String: Any] {
        var out: [String: Any] = [
            "pane_id": paneID.uuidString,
            "block_id": "block:" + paneID.uuidString.lowercased(),
        ]
        let binding = topicStore.binding(for: paneID)
        if let binding {
            let root = binding.rootMessageID
            var topic: [String: Any] = [
                "root_message_id": root,
                "layout": binding.layout(forRoot: root).rawValue,
            ]
            if let chatID = binding.chatID(forRoot: root) { topic["chat_id"] = chatID }
            if let chatType = binding.chatType(forRoot: root) { topic["chat_type"] = chatType }
            out["topic"] = topic
        }
        guard let route = topicStore.paneRoute(forPane: paneID) else {
            out["state"] = "unrouted"
            return out
        }
        out["chat_id"] = route.chatID
        out["chat_name"] = route.chatName
        if let mode = route.chatMode { out["chat_mode"] = mode }
        out["layout"] = FeishuSessionLayout.topic.rawValue
        out["routed_at"] = ISO8601DateFormatter().string(from: route.routedAt)
        if let binding, FeishuBridgeSyncEngine.binding(binding, streamsInto: route.chatID, layout: .topic) {
            out["state"] = "bound"
            out["root_message_id"] = binding.rootMessageID
        } else {
            out["state"] = "pending"
        }
        return out
    }

    // MARK: - Settings UI & Session Default Inheritance

    /// Visual routing status for one terminal pane in Settings › Integrations › Feishu › Topic Routing.
    enum PaneRouteDisplayState: Equatable {
        case flatBound(chatID: String, chatName: String)
        case bound(route: FeishuPaneRoute)
        case pending(route: FeishuPaneRoute)
        case directMessage

        var isRoutedOrFlat: Bool {
            switch self {
            case .directMessage: return false
            case .flatBound, .bound, .pending: return true
            }
        }

        var isTopicRouted: Bool {
            switch self {
            case .bound, .pending: return true
            case .flatBound, .directMessage: return false
            }
        }
    }

    /// True when the Topic Routing UI may view/edit routes (either real configured Feishu or debug preview).
    var isTopicRoutingConfigured: Bool {
        #if DEBUG
        if debugTopicRoutingPreviewActive { return true }
        #endif
        // The server that keeps the routes says whether its own bot is set up.
        if case .server = topicRoutesOwner, let routes = serverTopicRoutes { return routes.configured }
        return preferences.hasCredentials
    }

    var isTopicRoutingEditable: Bool {
        #if DEBUG
        if debugTopicRoutingPreviewActive { return true }
        #endif
        if case .server = topicRoutesOwner, let routes = serverTopicRoutes { return routes.editable }
        return preferences.hasCredentials && preferences.enabled
    }

    /// Applies a session's default Feishu group to a newly opened tab without blocking `newTab` on
    /// network I/O. Skips quietly if Feishu is off/unconfigured, if the group is reserved for
    /// scheduled tasks, or if the pane already has a flat group binding or explicit route.
    func applyInheritedGroupDefaultRoute(_ route: FeishuGroupDefaultRoute, toPane paneID: UUID) {
        // A server that keeps the routes gives its new tabs their session's default itself.
        guard case .app = topicRoutesOwner else { return }
        let chatID = route.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeishuScheduleTarget.isValidGroupChatID(chatID) else { return }
        let allowActive: Bool = {
            #if DEBUG
            if debugTopicRoutingPreviewActive { return true }
            #endif
            return preferences.enabled && preferences.isConfigured && preferences.hasCredentials
        }()
        guard allowActive else { return }
        guard !isScheduleDedicatedGroup(chatID) else { return }
        guard syncEngine.activeGroupBinding(forPane: paneID) == nil else { return }
        guard topicStore.paneRoute(forPane: paneID) == nil else { return }
        let resolvedMode = route.chatMode ?? cachedChatModes[chatID]
        topicStore.setPaneRoute(
            chatID: chatID,
            chatName: route.displayName,
            chatMode: resolvedMode,
            paneID: paneID
        )
        syncEngine.ensureTickTimer()
    }

    /// Bot group chats eligible for topic routing: excludes direct chats (`p2p`) and scheduled-task
    /// dedicated groups, sorted with topic groups and recently-used groups first.
    var routableTopicChats: [FeishuDiscoveredChat] {
        if case .server = topicRoutesOwner { return serverRoutableChats }
        var seen = Set<String>()
        let filtered: [FeishuDiscoveredChat] = discoveredChats.compactMap { raw in
            let id = raw.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(id), seen.insert(id).inserted else { return nil }
            let resolvedMode = raw.chatMode ?? cachedChatModes[id]
            if resolvedMode == "p2p" { return nil }
            if isScheduleDedicatedGroup(id) { return nil }
            return FeishuDiscoveredChat(id: id, name: raw.name, chatMode: resolvedMode)
        }
        return filtered.sorted { lhs, rhs in
            let lhsTopic = lhs.chatMode == "topic"
            let rhsTopic = rhs.chatMode == "topic"
            if lhsTopic != rhsTopic { return lhsTopic }
            let lhsRecent = topicStore.recentRouteDate(forChatID: lhs.id)
            let rhsRecent = topicStore.recentRouteDate(forChatID: rhs.id)
            switch (lhsRecent, rhsRecent) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
            let lhsLabel = lhs.name.isEmpty ? lhs.id : lhs.name
            let rhsLabel = rhs.name.isEmpty ? rhs.id : rhs.name
            let cmp = lhsLabel.localizedStandardCompare(rhsLabel)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    func isRecentRouteChat(_ chatID: String) -> Bool {
        if case .server = topicRoutesOwner {
            return serverTopicRoutes?.chats.contains { $0.id == chatID && $0.recent == true } == true
        }
        return topicStore.recentRouteDate(forChatID: chatID) != nil
    }

    /// Whether the groups a tab may be routed to have not been listed yet.
    var routableChatsNeverListed: Bool {
        if case .server = topicRoutesOwner { return serverTopicRoutes?.chats.isEmpty != false }
        return discoveredChats.isEmpty
    }

    /// Refreshes the bot's group list for Topic Routing and enriches missing `chat_mode` metadata
    /// so topic groups sort ahead of regular groups and direct chats are excluded.
    @discardableResult
    func refreshRoutableChats() async -> (count: Int, errorMessage: String?) {
        #if DEBUG
        if debugTopicRoutingPreviewActive {
            return (routableTopicChats.count, nil)
        }
        #endif
        let snapshot = preferences
        guard snapshot.hasCredentials else {
            return (0, L("Connect a Feishu bot above to configure session default groups and tab topic routing."))
        }
        guard !isRefreshingRoutableChats else {
            return (routableTopicChats.count, nil)
        }
        isRefreshingRoutableChats = true
        defer { isRefreshingRoutableChats = false }

        if case .server(let client) = topicRoutesOwner {
            // The server lists the bot's groups with its own connection; the list comes back
            // with its routes (`runServerRoutesCall` reads them again).
            do {
                let listed = try await runServerRoutesCall(client) { try $0.feishuRoutesRefreshChats() }
                return (routableTopicChats.count, listed.error)
            } catch {
                return (0, error.localizedDescription)
            }
        }

        do {
            let fetched = try await messaging.listChats(preferences: snapshot, limit: 50)
            guard preferences.trimmedAppID == snapshot.trimmedAppID else {
                return (routableTopicChats.count, nil)
            }
            var enriched = fetched
            var needModeIndices: [Int] = []
            for idx in enriched.indices {
                let id = enriched[idx].id
                if let mode = enriched[idx].chatMode, !mode.isEmpty {
                    cachedChatModes[id] = mode
                } else if let cached = cachedChatModes[id] {
                    enriched[idx].chatMode = cached
                } else if FeishuScheduleTarget.isValidGroupChatID(id), !isScheduleDedicatedGroup(id), needModeIndices.count < 20 {
                    needModeIndices.append(idx)
                }
            }
            if !needModeIndices.isEmpty {
                let messagingClient = messaging
                let lookupIDs = needModeIndices.map { ($0, enriched[$0].id) }
                let resolvedModes = await withTaskGroup(of: (Int, String, String?).self) { group in
                    for (idx, chatID) in lookupIDs {
                        group.addTask {
                            let info = try? await messagingClient.fetchChatInfo(chatID: chatID, preferences: snapshot)
                            return (idx, chatID, info?.chatMode)
                        }
                    }
                    var results: [(Int, String, String?)] = []
                    for await item in group { results.append(item) }
                    return results
                }
                for (idx, chatID, mode) in resolvedModes {
                    if let mode, !mode.isEmpty {
                        cachedChatModes[chatID] = mode
                        if enriched.indices.contains(idx), enriched[idx].id == chatID {
                            enriched[idx].chatMode = mode
                        }
                    }
                }
            }
            guard preferences.trimmedAppID == snapshot.trimmedAppID else {
                return (routableTopicChats.count, nil)
            }
            discoveredChats = enriched
            return (routableTopicChats.count, nil)
        } catch {
            return (0, error.localizedDescription)
        }
    }

    private func activeFlatGroupBindingForRouting(forPane paneID: UUID) -> FeishuGroupBinding? {
        #if DEBUG
        if debugTopicRoutingPreviewActive, let preview = debugPreviewFlatBindings[paneID] {
            return preview
        }
        #endif
        if case .server(let client) = topicRoutesOwner {
            return serverFlatBinding(forPane: paneID, client: client)
        }
        return syncEngine.activeGroupBinding(forPane: paneID)
    }

    func paneRouteDisplayState(for paneID: UUID) -> PaneRouteDisplayState {
        // Touch published snapshots so SwiftUI callers subscribe automatically.
        _ = groupBindings
        _ = paneRoutes
        _ = boundTopics
        _ = serverTopicRoutes
        if let flat = activeFlatGroupBindingForRouting(forPane: paneID) {
            return .flatBound(chatID: flat.chatID, chatName: flat.chatName)
        }
        if case .server(let client) = topicRoutesOwner {
            guard let held = serverPaneRoute(forPane: paneID, client: client) else { return .directMessage }
            return held.bound ? .bound(route: held.route) : .pending(route: held.route)
        }
        guard let route = topicStore.paneRoute(forPane: paneID) else {
            return .directMessage
        }
        if let binding = topicStore.binding(for: paneID),
           FeishuBridgeSyncEngine.binding(binding, streamsInto: route.chatID, layout: .topic) {
            return .bound(route: route)
        }
        return .pending(route: route)
    }

    /// Sets or clears a workspace session's default Feishu group for future new tabs.
    @discardableResult
    func setSessionDefaultRoute(_ chat: FeishuDiscoveredChat?, for model: WorkspaceModel) throws -> String {
        try requireTopicRouting()
        if let chat {
            let cleanID = chat.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(cleanID) else {
                throw LocalControlFailure("A Feishu group chat ID starts with oc_: \(chat.id)", code: .badRequest)
            }
            if chat.chatMode == "p2p" {
                throw LocalControlFailure("\(cleanID) is a direct chat, not a group", code: .badRequest)
            }
            if isScheduleDedicatedGroup(cleanID) {
                throw LocalControlFailure(
                    "Group \(cleanID) is reserved for scheduled tasks; route the tab to another group",
                    code: .conflict
                )
            }
            let displayName = chat.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedMode = chat.chatMode ?? cachedChatModes[cleanID]
            model.setFeishuDefaultRoute(
                FeishuGroupDefaultRoute(
                    chatID: cleanID,
                    chatName: displayName.isEmpty ? cleanID : displayName,
                    chatMode: resolvedMode
                )
            )
            if case .server(let client) = topicRoutesOwner, model.serverClient === client {
                pushSessionDefaultRoute(model.feishuDefaultRoute, sessionID: model.serverSessionID, client: client)
            } else {
                topicStore.recordRecentRouteChat(cleanID)
            }
            bumpTopicRoutingRevision()
            return L(
                format: "Set default group for \"%@\" to \"%@\". Future tabs inherit it; click \"Apply to Existing\" to update open tabs.",
                model.workspaceName,
                displayName.isEmpty ? cleanID : displayName
            )
        } else {
            model.setFeishuDefaultRoute(nil)
            if case .server(let client) = topicRoutesOwner, model.serverClient === client {
                pushSessionDefaultRoute(nil, sessionID: model.serverSessionID, client: client)
            }
            bumpTopicRoutingRevision()
            return L(format: "Cleared default group for \"%@\". Future tabs use Direct Message.", model.workspaceName)
        }
    }

    /// Routes or clears one open tab from the Settings sheet, reusing `validatePaneRouteChat`,
    /// `routePane`, and `clearPaneRoute` (never duplicating binding logic).
    @discardableResult
    func routeTabFromSettings(paneID: UUID, to chat: FeishuDiscoveredChat?) async throws -> [String: Any] {
        guard let chat else {
            return try await clearRoute(ofPane: paneID)
        }
        #if DEBUG
        if debugTopicRoutingPreviewActive {
            if let flat = activeFlatGroupBindingForRouting(forPane: paneID) {
                throw LocalControlFailure(
                    "This tab is bound to the flat group \(flat.chatName) (\(flat.chatID)); send /unbind there before routing it",
                    code: .conflict
                )
            }
            let cleanName = chat.name.trimmingCharacters(in: .whitespacesAndNewlines)
            topicStore.setPaneRoute(
                chatID: chat.id,
                chatName: cleanName.isEmpty ? chat.id : cleanName,
                chatMode: chat.chatMode ?? cachedChatModes[chat.id],
                paneID: paneID
            )
            return paneRouteStatus(paneID)
        }
        #endif
        let validated = try await validatePaneRouteChat(chat.id)
        return try await routePane(paneID, to: validated)
    }

    /// Result summary from applying a session's default Feishu group to its existing open tabs.
    struct BatchApplyResult: Equatable {
        var updated: Int
        var skippedFlat: Int
        var failed: [(tabTitle: String, reason: String)]

        static func == (lhs: BatchApplyResult, rhs: BatchApplyResult) -> Bool {
            lhs.updated == rhs.updated
                && lhs.skippedFlat == rhs.skippedFlat
                && lhs.failed.count == rhs.failed.count
                && zip(lhs.failed, rhs.failed).allSatisfy { $0.tabTitle == $1.tabTitle && $0.reason == $1.reason }
        }
    }

    /// Counts how many existing non-flat-bound tabs in `model` differ from `model.feishuDefaultRoute`.
    func existingTabsDifferingFromDefaultCount(in model: WorkspaceModel) -> Int {
        _ = paneRoutes
        _ = groupBindings
        _ = serverTopicRoutes
        let targetID = model.feishuDefaultRoute?.chatID
        var count = 0
        for tab in model.tabs {
            let paneID = tab.focused
            if activeFlatGroupBindingForRouting(forPane: paneID) != nil { continue }
            let currentID = routedChatID(forPane: paneID)
            if currentID != targetID { count += 1 }
        }
        return count
    }

    /// Applies `model.feishuDefaultRoute` (or resets to Direct Message when nil) to every open tab in
    /// `model` that is not bound to a flat group (`/bind`). Reuses `validatePaneRouteChat`, `routePane`,
    /// and `clearPaneRoute`.
    func applySessionDefaultRouteToExistingTabs(in model: WorkspaceModel) async -> BatchApplyResult {
        var updated = 0
        var skippedFlat = 0
        var failed: [(tabTitle: String, reason: String)] = []

        let targetRoute = model.feishuDefaultRoute
        let validatedTarget: FeishuChatInfo?
        if let targetRoute {
            #if DEBUG
            if debugTopicRoutingPreviewActive {
                validatedTarget = FeishuChatInfo(
                    chatID: targetRoute.chatID,
                    name: targetRoute.displayName,
                    chatMode: targetRoute.chatMode
                )
            } else {
                do {
                    validatedTarget = try await validatePaneRouteChat(targetRoute.chatID)
                } catch {
                    return BatchApplyResult(
                        updated: 0,
                        skippedFlat: 0,
                        failed: [(model.workspaceName, error.localizedDescription)]
                    )
                }
            }
            #else
            do {
                validatedTarget = try await validatePaneRouteChat(targetRoute.chatID)
            } catch {
                return BatchApplyResult(
                    updated: 0,
                    skippedFlat: 0,
                    failed: [(model.workspaceName, error.localizedDescription)]
                )
            }
            #endif
        } else {
            validatedTarget = nil
        }

        let tabsSnapshot = model.tabs
        for tab in tabsSnapshot {
            let paneID = tab.focused
            guard let pane = model.panes[paneID], !pane.isClosed else { continue }
            let tabTitle = tab.label?.isEmpty == false ? tab.label! : (pane.title.isEmpty ? model.workspaceName : pane.title)

            if activeFlatGroupBindingForRouting(forPane: paneID) != nil {
                skippedFlat += 1
                continue
            }

            let currentChatID = routedChatID(forPane: paneID)
            if currentChatID == validatedTarget?.chatID {
                continue
            }

            do {
                if let chat = validatedTarget {
                    #if DEBUG
                    if debugTopicRoutingPreviewActive {
                        topicStore.setPaneRoute(
                            chatID: chat.chatID,
                            chatName: chat.name,
                            chatMode: chat.chatMode,
                            paneID: paneID
                        )
                    } else {
                        _ = try await routePane(paneID, to: chat)
                    }
                    #else
                    _ = try await routePane(paneID, to: chat)
                    #endif
                } else {
                    _ = try await clearRoute(ofPane: paneID)
                }
                updated += 1
            } catch {
                failed.append((tabTitle: tabTitle, reason: error.localizedDescription))
            }
        }
        return BatchApplyResult(updated: updated, skippedFlat: skippedFlat, failed: failed)
    }

    /// Summary counts for the Settings › Feishu › Topic Routing card header and button badge.
    func topicRoutingSummary() -> (defaultGroups: Int, routedTabs: Int, flatTabs: Int, totalTabs: Int) {
        _ = paneRoutes
        _ = groupBindings
        _ = serverTopicRoutes
        _ = topicRoutingRevision
        let sessions = allWorkspaceModels
        var defaultGroups = 0
        var routedTabs = 0
        var flatTabs = 0
        var totalTabs = 0
        for model in sessions {
            if model.feishuDefaultRoute != nil { defaultGroups += 1 }
            for tab in model.tabs {
                let paneID = tab.focused
                guard let pane = model.panes[paneID], !pane.isClosed else { continue }
                totalTabs += 1
                if activeFlatGroupBindingForRouting(forPane: paneID) != nil {
                    flatTabs += 1
                } else if routedChatID(forPane: paneID) != nil {
                    routedTabs += 1
                }
            }
        }
        return (defaultGroups, routedTabs, flatTabs, totalTabs)
    }
}
