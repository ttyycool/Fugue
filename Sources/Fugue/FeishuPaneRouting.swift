import Foundation
import FugueControlProtocol

/// CLI routes: where one tab's Feishu topics open (`fugue window new --feishu-chat`,
/// `fugue feishu route`). A routed tab opens each agent session as its own topic in the chosen
/// group instead of the default target, and replies in that topic reach the tab the same way
/// replies in a direct-message topic do. fugue-server opens the topics and keeps the routes
/// (`FeishuBridgeCoordinator+ServerRoutes`).
extension FeishuBridgeCoordinator {
    /// The server that keeps the topic routes, or why there is none.
    func requireTopicRouting() throws -> FugueServerClient {
        switch topicRoutesOwner {
        case .server(let client):
            return client
        case .notConnected:
            throw LocalControlFailure(
                "Not connected to fugue-server, which keeps the Feishu topic routes",
                code: .internalError
            )
        case .unavailable:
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
        let client = try requireTopicRouting()
        // The server asks Feishu with its own connection.
        let info = try await runServerRoutesCall(client) { try $0.feishuRouteCheck(chatID: rawChatID) }
        if let mode = info.chatMode, !mode.isEmpty { cachedChatModes[info.chatID] = mode }
        return info
    }

    /// Sends `paneID`'s topics to `chat` from now on. When an agent runs in the tab and streams
    /// somewhere else, its live topic moves there now; otherwise the tab's next topic opens in
    /// the group. A failed move keeps the previous route and throws.
    func routePane(_ paneID: UUID, to chat: FeishuChatInfo) async throws -> [String: Any] {
        try await routePaneOnServer(paneID, chatID: chat.chatID, client: requireTopicRouting())
    }

    /// Stops routing `paneID`. Its current topic stays where it is; the next one opens in the
    /// default target again.
    func clearRoute(ofPane paneID: UUID) async throws -> [String: Any] {
        #if DEBUG
        if debugTopicRoutingPreviewActive {
            debugPreviewRoutes[paneID] = nil
            return [:]
        }
        #endif
        return try await clearPaneRouteOnServer(paneID, client: requireTopicRouting())
    }

    /// The pane's route and the topic it streams into. `state` is `bound` once the live topic is
    /// in the route's group, `pending` while the route waits for the tab's next topic, and
    /// `unrouted` without a route.
    func routeStatus(ofPane paneID: UUID) async throws -> [String: Any] {
        let client = try requireTopicRouting()
        guard let blockID = serverRouteBlockID(forPane: paneID, client: client) else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        var reply = try await runServerRoutesCall(client) { try $0.feishuRouteStatus(blockID: blockID) }
        reply["pane_id"] = paneID.uuidString
        return reply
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

    #if DEBUG
    /// Gives a tab opened in the debug harness's preview its session's default group, as the server
    /// does for its own tabs.
    func previewInheritedGroupDefaultRoute(_ route: FeishuGroupDefaultRoute, toPane paneID: UUID) {
        guard debugTopicRoutingPreviewActive, debugPreviewFlatBindings[paneID] == nil,
              debugPreviewRoutes[paneID] == nil else { return }
        debugPreviewRoutes[paneID] = FeishuPaneRoute(
            chatID: route.chatID, chatName: route.displayName, chatMode: route.chatMode, paneID: paneID, routedAt: Date()
        )
    }
    #endif

    /// Bot group chats eligible for topic routing: excludes direct chats (`p2p`) and scheduled-task
    /// dedicated groups, sorted with topic groups and recently-used groups first.
    var routableTopicChats: [FeishuDiscoveredChat] {
        #if DEBUG
        if debugTopicRoutingPreviewActive { return discoveredChats }
        #endif
        return serverRoutableChats
    }

    func isRecentRouteChat(_ chatID: String) -> Bool {
        #if DEBUG
        if debugTopicRoutingPreviewActive { return debugPreviewRecentChatIDs.contains(chatID) }
        #endif
        return serverTopicRoutes?.chats.contains { $0.id == chatID && $0.recent == true } == true
    }

    /// Whether the groups a tab may be routed to have not been listed yet.
    var routableChatsNeverListed: Bool { routableTopicChats.isEmpty }

    /// Refreshes the bot's group list for Topic Routing. The server lists the groups with its own
    /// connection; the list comes back with its routes (`runServerRoutesCall` reads them again).
    @discardableResult
    func refreshRoutableChats() async -> (count: Int, errorMessage: String?) {
        #if DEBUG
        if debugTopicRoutingPreviewActive {
            return (routableTopicChats.count, nil)
        }
        #endif
        guard preferences.hasCredentials else {
            return (0, L("Connect a Feishu bot above to configure session default groups and tab topic routing."))
        }
        guard !isRefreshingRoutableChats else {
            return (routableTopicChats.count, nil)
        }
        isRefreshingRoutableChats = true
        defer { isRefreshingRoutableChats = false }
        do {
            let listed = try await runServerRoutesCall(requireTopicRouting()) { try $0.feishuRoutesRefreshChats() }
            return (routableTopicChats.count, listed.error)
        } catch {
            return (0, error.localizedDescription)
        }
    }

    private func activeFlatGroupBindingForRouting(forPane paneID: UUID) -> FeishuGroupBinding? {
        #if DEBUG
        if debugTopicRoutingPreviewActive { return debugPreviewFlatBindings[paneID] }
        #endif
        guard case .server(let client) = topicRoutesOwner else { return nil }
        return serverFlatBinding(forPane: paneID, client: client)
    }

    func paneRouteDisplayState(for paneID: UUID) -> PaneRouteDisplayState {
        // Touch the published snapshot so SwiftUI callers subscribe automatically.
        _ = serverTopicRoutes
        if let flat = activeFlatGroupBindingForRouting(forPane: paneID) {
            return .flatBound(chatID: flat.chatID, chatName: flat.chatName)
        }
        #if DEBUG
        if debugTopicRoutingPreviewActive {
            return debugPreviewRoutes[paneID].map(PaneRouteDisplayState.pending) ?? .directMessage
        }
        #endif
        guard case .server(let client) = topicRoutesOwner,
              let held = serverPaneRoute(forPane: paneID, client: client) else { return .directMessage }
        return held.bound ? .bound(route: held.route) : .pending(route: held.route)
    }

    /// Sets or clears a workspace session's default Feishu group for future new tabs.
    @discardableResult
    func setSessionDefaultRoute(_ chat: FeishuDiscoveredChat?, for model: WorkspaceModel) throws -> String {
        #if DEBUG
        let client = debugTopicRoutingPreviewActive ? nil : try requireTopicRouting()
        #else
        let client: FugueServerClient? = try requireTopicRouting()
        #endif
        if let chat {
            let cleanID = chat.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(cleanID) else {
                throw LocalControlFailure("A Feishu group chat ID starts with oc_: \(chat.id)", code: .badRequest)
            }
            if chat.chatMode == "p2p" {
                throw LocalControlFailure("\(cleanID) is a direct chat, not a group", code: .badRequest)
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
            if let client, model.serverClient === client {
                pushSessionDefaultRoute(model.feishuDefaultRoute, sessionID: model.serverSessionID, client: client)
            }
            bumpTopicRoutingRevision()
            return L(
                format: "Set default group for \"%@\" to \"%@\". Future tabs inherit it; click \"Apply to Existing\" to update open tabs.",
                model.workspaceName,
                displayName.isEmpty ? cleanID : displayName
            )
        } else {
            model.setFeishuDefaultRoute(nil)
            if let client, model.serverClient === client {
                pushSessionDefaultRoute(nil, sessionID: model.serverSessionID, client: client)
            }
            bumpTopicRoutingRevision()
            return L(format: "Cleared default group for \"%@\". Future tabs use Direct Message.", model.workspaceName)
        }
    }

    /// Routes or clears one open tab from the Settings sheet.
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
            debugPreviewRoutes[paneID] = FeishuPaneRoute(
                chatID: chat.id, chatName: cleanName.isEmpty ? chat.id : cleanName, chatMode: chat.chatMode,
                paneID: paneID, routedAt: Date()
            )
            return [:]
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
    /// `model` that is not bound to a flat group (`/bind`).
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
                        debugPreviewRoutes[paneID] = FeishuPaneRoute(
                            chatID: chat.chatID, chatName: chat.name, chatMode: chat.chatMode, paneID: paneID, routedAt: Date()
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
