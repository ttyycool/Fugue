import Foundation
import FugueControlProtocol

/// Topic routes kept by fugue-server (`feishu_routes.v1`).
///
/// A server that streams the topics opens them, so the routes are its own: it keeps each
/// terminal's route and each session's default group, gives a new tab its session's default, and
/// moves a live topic when a route changes. This app then shows the server's routes
/// (`feishu.routes.get`, read again on `settings.changed` of `feishu_routes`) and changes them
/// through `feishu.route.*` and `feishu.session_route.*`; its own topic store's routes are not
/// used. A server that streams the topics but keeps no routes (an older one) has no topic
/// routing: the routes of this app's store would change nothing there.
extension FeishuBridgeCoordinator {
    /// Who keeps the topic routes.
    enum TopicRoutesOwner {
        /// This app's own bridge opens the topics and reads the routes of its topic store.
        case app
        /// fugue-server opens the topics and keeps the routes.
        case server(FugueServerClient)
        /// fugue-server opens the topics and has no routes.
        case unavailable
    }

    var serverRoutesClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuRoutes else { return nil }
        return client
    }

    var topicRoutesOwner: TopicRoutesOwner {
        #if DEBUG
        // The debug harness's preview fills this app's own store, whatever streams the topics.
        if debugTopicRoutingPreviewActive { return .app }
        #endif
        if let client = serverRoutesClient { return .server(client) }
        return serverRunsSync ? .unavailable : .app
    }

    /// Whether topic routing can be shown and used: not with a server that streams the topics
    /// and keeps no routes.
    var topicRoutingAvailable: Bool {
        if case .unavailable = topicRoutesOwner { return false }
        return true
    }

    // MARK: - The server's routes, as this app shows them

    /// The server block of `paneID`; nil for a pane that `client` does not host (another host's
    /// terminal has no route here).
    func serverRouteBlockID(forPane paneID: UUID, client: FugueServerClient) -> String? {
        guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client else { return nil }
        return pane.serverBlockID
    }

    private static func sameBlock(_ a: String, _ b: String) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// The server's route of `paneID` and whether its live topic is in the route's group yet.
    func serverPaneRoute(forPane paneID: UUID, client: FugueServerClient) -> (route: FeishuPaneRoute, bound: Bool)? {
        guard let routes = serverTopicRoutes, let blockID = serverRouteBlockID(forPane: paneID, client: client),
              let found = routes.routes.first(where: { Self.sameBlock($0.block_id, blockID) }) else { return nil }
        let name = found.chat_name.flatMap { $0.isEmpty ? nil : $0 } ?? found.chat_id
        let routedAt = found.routed_at.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0)
        let route = FeishuPaneRoute(
            chatID: found.chat_id,
            chatName: name,
            chatMode: found.chat_mode.flatMap { $0.isEmpty ? nil : $0 },
            paneID: paneID,
            routedAt: routedAt
        )
        return (route, found.state == "bound")
    }

    /// The flat group the server bound `paneID` to, which wins over any route.
    func serverFlatBinding(forPane paneID: UUID, client: FugueServerClient) -> FeishuGroupBinding? {
        guard let routes = serverTopicRoutes, let blockID = serverRouteBlockID(forPane: paneID, client: client),
              let found = routes.flat.first(where: { Self.sameBlock($0.block_id, blockID) }) else { return nil }
        let name = found.chat_name.flatMap { $0.isEmpty ? nil : $0 } ?? found.chat_id
        return FeishuGroupBinding(chatID: found.chat_id, chatName: name, paneID: paneID, boundAt: Date(timeIntervalSince1970: 0))
    }

    /// The group `paneID`'s topics open in, whoever keeps the routes; nil without a route.
    func routedChatID(forPane paneID: UUID) -> String? {
        switch topicRoutesOwner {
        case .server(let client): return serverPaneRoute(forPane: paneID, client: client)?.route.chatID
        case .app: return topicStore.paneRoute(forPane: paneID)?.chatID
        case .unavailable: return nil
        }
    }

    /// The groups the server offers for routing, in its order (topic groups, then recently used).
    var serverRoutableChats: [FeishuDiscoveredChat] {
        (serverTopicRoutes?.chats ?? []).map {
            FeishuDiscoveredChat(id: $0.id, name: $0.name ?? "", chatMode: $0.chat_mode.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    // MARK: - Reading the server

    /// Reads the server's routes again and shows them.
    func refreshServerRoutes(client: FugueServerClient) {
        Self.serverSettingsQueue.async { [weak self] in
            guard let routes = try? client.feishuRoutesGet() else { return }
            DispatchQueue.main.async { self?.adoptServerRoutes(routes, client: client) }
        }
    }

    /// Reads the server's routes when this app has not yet (its features arrive shortly after it
    /// connects). Called on each `feishu.status` poll.
    func attachServerRoutesIfNeeded() {
        guard let client = serverRoutesClient else {
            if serverTopicRoutes != nil { serverTopicRoutes = nil; serverRoutesReadClient = nil; bumpTopicRoutingRevision() }
            return
        }
        guard serverRoutesReadClient !== client else { return }
        serverRoutesReadClient = client
        refreshServerRoutes(client: client)
    }

    /// Shows `routes`, and gives each of the server's sessions open here the default group the
    /// server holds for it, so the session's saved record carries it across a server restart.
    func adoptServerRoutes(_ routes: ServerFeishuRoutesDTO, client: FugueServerClient) {
        guard serverRoutesClient === client else { return }
        if serverTopicRoutes != routes {
            serverTopicRoutes = routes
            bumpTopicRoutingRevision()
        }
        if serverGroupsClient === client, preferences.isGroupFlatChatEnabled {
            let flatGroups = routes.flat.map { flat -> ServerFeishuGroupBindingDTO in
                let existingBoundAt = serverGroupBindings.first(where: {
                    $0.chat_id == flat.chat_id && $0.block_id.caseInsensitiveCompare(flat.block_id) == .orderedSame
                })?.bound_at_ms
                return ServerFeishuGroupBindingDTO(
                    chat_id: flat.chat_id,
                    chat_name: flat.chat_name,
                    block_id: flat.block_id,
                    bound_at_ms: existingBoundAt
                )
            }
            if serverGroupBindings != flatGroups {
                serverGroupBindings = flatGroups
            }
        }
        // A default set here is on its way: the server's copy is not adopted meanwhile.
        guard pendingServerSessionRoutePushes == 0 else { return }
        for model in allWorkspaceModels where model.serverClient === client {
            let sessionID = model.serverSessionID
            let held = routes.session_defaults.first { $0.session_id.caseInsensitiveCompare(sessionID) == .orderedSame }
            let next = held.map {
                FeishuGroupDefaultRoute(
                    chatID: $0.chat_id,
                    chatName: $0.chat_name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.chat_id,
                    chatMode: $0.chat_mode.flatMap { $0.isEmpty ? nil : $0 }
                )
            }
            if model.feishuDefaultRoute != next { model.setFeishuDefaultRoute(next) }
        }
    }

    // MARK: - Changing the server's routes

    /// Runs one routes call off the main thread and reads the routes again whatever it answers.
    func runServerRoutesCall<T>(_ client: FugueServerClient, _ call: @escaping (FugueServerClient) throws -> T) async throws -> T {
        let result: Result<T, Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try call(client) })
            }
        }
        if let routes = await Self.readServerRoutes(client) {
            adoptServerRoutes(routes, client: client)
        }
        switch result {
        case .success(let value):
            return value
        case .failure(let error as LocalControlFailure):
            throw error
        case .failure(let error):
            throw LocalControlFailure(error.localizedDescription, code: .internalError)
        }
    }

    private nonisolated static func readServerRoutes(_ client: FugueServerClient) async -> ServerFeishuRoutesDTO? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: try? client.feishuRoutesGet())
            }
        }
    }

    /// `routePane` on the server: its reply with this app's `pane_id`.
    func routePaneOnServer(_ paneID: UUID, chatID: String, client: FugueServerClient) async throws -> [String: Any] {
        guard let blockID = serverRouteBlockID(forPane: paneID, client: client) else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        var reply = try await runServerRoutesCall(client) { try $0.feishuRouteSet(blockID: blockID, chatID: chatID) }
        reply["pane_id"] = paneID.uuidString
        return reply
    }

    func clearPaneRouteOnServer(_ paneID: UUID, client: FugueServerClient) async throws -> [String: Any] {
        guard let blockID = serverRouteBlockID(forPane: paneID, client: client) else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        var reply = try await runServerRoutesCall(client) { try $0.feishuRouteClear(blockID: blockID) }
        reply["pane_id"] = paneID.uuidString
        return reply
    }

    /// Sends a session's default group (nil clears it) to the server. The session already shows
    /// it; a refusal is shown in the settings banner and the server's copy comes back.
    func pushSessionDefaultRoute(_ route: FeishuGroupDefaultRoute?, sessionID: String, client: FugueServerClient) {
        pendingServerSessionRoutePushes += 1
        Task { @MainActor [weak self] in
            do {
                _ = try await self?.runServerRoutesCallKeepingPending(client) {
                    try $0.feishuSessionRouteSet(sessionID: sessionID, route: route)
                }
            } catch {
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self?.statusBanner = (detail, true)
            }
            guard let self else { return }
            self.pendingServerSessionRoutePushes -= 1
            self.refreshServerRoutes(client: client)
        }
    }

    /// `runServerRoutesCall` without the read after it: the caller reads once its pending count
    /// is back, so the server's copy is adopted then.
    private func runServerRoutesCallKeepingPending<T>(_ client: FugueServerClient, _ call: @escaping (FugueServerClient) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try call(client) })
            }
        }
    }

    /// The route a tab just opened in `model` inherited from its session, for the `new` reply;
    /// nil when it has none. A server that keeps the routes gave the tab its route as it made
    /// it, so it is asked, and only for a session that has a default to give.
    func inheritedRouteStatus(ofNewPane paneID: UUID, in model: WorkspaceModel) -> [String: Any]? {
        switch topicRoutesOwner {
        case .app:
            return topicStore.paneRoute(forPane: paneID) != nil ? paneRouteStatus(paneID) : nil
        case .server(let client):
            guard model.feishuDefaultRoute != nil, let blockID = serverRouteBlockID(forPane: paneID, client: client),
                  var status = try? client.feishuRouteStatus(blockID: blockID, timeout: 3),
                  status["state"] as? String != "unrouted" else { return nil }
            status["pane_id"] = paneID.uuidString
            refreshServerRoutes(client: client)
            return status
        case .unavailable:
            return nil
        }
    }
}
