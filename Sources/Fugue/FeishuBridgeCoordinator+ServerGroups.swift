import Foundation
import FugueControlProtocol

/// Flat groups and the owner kept by fugue-server (`feishu_groups.v1`).
///
/// With such a server the group bindings are the server's: it answers `/bind`, `/unbind`,
/// `/primary`, `/share`, flat groups' messages and quoted messages itself, and no longer offers
/// them to this app. The tab menu's "Bind to Feishu Group" items go to `feishu.groups.*`, and
/// the binding the menu shows comes from `feishu.status`'s `group_bindings`. The server records
/// the bot's owner itself (the first trusted person who acts); this app adopts the server's
/// owner and target when `pairing_revision` moves. Older servers and no server: unchanged.
extension FeishuBridgeCoordinator {
    var serverGroupsClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuGroups else { return nil }
        return client
    }

    /// Keeps `serverGroupBindingObservedAt` aligned with the server's live flat group bindings so
    /// `boundAt` stays stable across refreshes (including against older servers that omit
    /// `bound_at_ms`) while resetting whenever a chat is rebound to a different block or unbound
    /// and bound again.
    func syncServerGroupBindingObservedAt(with bindings: [ServerFeishuGroupBindingDTO]) {
        var next: [String: (blockID: String, observedAt: Date)] = [:]
        for group in bindings {
            if let ms = group.bound_at_ms {
                next[group.chat_id] = (group.block_id, Date(timeIntervalSince1970: Double(ms) / 1000.0))
            } else if let existing = serverGroupBindingObservedAt[group.chat_id],
                      existing.blockID.caseInsensitiveCompare(group.block_id) == .orderedSame {
                next[group.chat_id] = existing
            } else {
                let now = Date()
                let stamp = now > serverGroupBindingLastObservedAt
                    ? now
                    : serverGroupBindingLastObservedAt.addingTimeInterval(0.001)
                serverGroupBindingLastObservedAt = stamp
                next[group.chat_id] = (group.block_id, stamp)
            }
        }
        serverGroupBindingObservedAt = next
    }

    private func resolvedServerGroupBoundAt(for group: ServerFeishuGroupBindingDTO) -> Date {
        if let ms = group.bound_at_ms {
            return Date(timeIntervalSince1970: Double(ms) / 1000.0)
        }
        if let cached = serverGroupBindingObservedAt[group.chat_id],
           cached.blockID.caseInsensitiveCompare(group.block_id) == .orderedSame {
            return cached.observedAt
        }
        return Date(timeIntervalSince1970: 0)
    }

    /// The server's flat group binding of `paneID`, as the tab menu shows it.
    func serverGroupBinding(forPane paneID: UUID, client: FugueServerClient) -> FeishuGroupBinding? {
        guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client,
              let blockID = pane.serverBlockID,
              let group = serverGroupBindings.first(where: { $0.block_id.caseInsensitiveCompare(blockID) == .orderedSame }) else { return nil }
        let name = group.chat_name.flatMap { $0.isEmpty ? nil : $0 } ?? group.chat_id
        return FeishuGroupBinding(
            chatID: group.chat_id,
            chatName: name,
            paneID: paneID,
            boundAt: resolvedServerGroupBoundAt(for: group)
        )
    }

    /// The server's authoritative flat group binding for `chatID`, resolved to its live pane on
    /// `client`. Nil when `chatID` is not bound on the server or its pane is not open here.
    func serverGroupBinding(forChat chatID: String, client: FugueServerClient) -> FeishuGroupBinding? {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanChatID.isEmpty,
              let group = serverGroupBindings.first(where: { $0.chat_id == cleanChatID }) else { return nil }
        for model in allWorkspaceModels where !model.isClosed {
            for pane in model.panes.values where !pane.isClosed && pane.serverClient === client {
                if let blockID = pane.serverBlockID,
                   blockID.caseInsensitiveCompare(group.block_id) == .orderedSame {
                    let name = group.chat_name.flatMap { $0.isEmpty ? nil : $0 } ?? group.chat_id
                    return FeishuGroupBinding(
                        chatID: group.chat_id,
                        chatName: name,
                        paneID: pane.id,
                        boundAt: resolvedServerGroupBoundAt(for: group)
                    )
                }
            }
        }
        return nil
    }

    /// Reads the server's flat group bindings again (called when `settings.changed` announces a
    /// change made by any client or via `/bind` / `/unbind`).
    func refreshServerGroups(client: FugueServerClient) {
        Self.serverSettingsQueue.async { [weak self] in
            guard let status = try? client.feishuStatus() else { return }
            DispatchQueue.main.async { self?.noteServerGroups(status) }
        }
    }

    /// Runs a `feishu.groups.*` call off the main thread; a refusal shows in the settings banner.
    func runServerGroupsCall(_ client: FugueServerClient, failure: String, _ call: @escaping (FugueServerClient) throws -> Void) async {
        let error: Error? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try call(client)
                    continuation.resume(returning: nil)
                } catch {
                    continuation.resume(returning: error)
                }
            }
        }
        if let error {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusBanner = (detail.isEmpty ? failure : detail, true)
        }
        if let status = try? client.feishuStatus() {
            noteServerGroups(status)
        }
    }

    /// The tab menu's binding of `paneID` to a group, on the server.
    func bindGroupOnServer(chatID: String, chatName: String, paneID: UUID, client: FugueServerClient) async {
        guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client, let blockID = pane.serverBlockID else {
            statusBanner = (L("Could not bind this group to the terminal tab."), true)
            return
        }
        await runServerGroupsCall(client, failure: L("Could not bind this group to the terminal tab.")) {
            try $0.feishuGroupsBind(chatID: chatID, chatName: chatName, blockID: blockID)
        }
    }

    func createGroupAndBindOnServer(paneID: UUID, client: FugueServerClient) async {
        guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client, let blockID = pane.serverBlockID else {
            statusBanner = (L("Could not bind this group to the terminal tab."), true)
            return
        }
        await runServerGroupsCall(client, failure: L("Could not bind this group to the terminal tab.")) {
            try $0.feishuGroupsCreateAndBind(blockID: blockID)
        }
    }

    func unbindGroupOnServer(chatID: String, client: FugueServerClient) async {
        await runServerGroupsCall(client, failure: L("Could not bind this group to the terminal tab.")) {
            try $0.feishuGroupsUnbind(chatID: chatID)
        }
    }

    /// Takes the server's group bindings and, when its pairing moved, its owner and target.
    func noteServerGroups(_ status: ServerFeishuStatusDTO) {
        guard serverGroupsClient != nil else { return }
        serverGroupBindings = status.group_bindings ?? []
        guard let revision = status.pairing_revision, revision > 0, revision != lastServerPairingRevision else { return }
        let first = lastServerPairingRevision == nil
        lastServerPairingRevision = revision
        // The first status only tells where the server's count starts: this app sent it its
        // settings, so they agree unless the server paired or recorded an owner since.
        let owner = (status.owner_open_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (status.receive_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedOwner = preferences.ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
        let missing = (recordedOwner.isEmpty && !owner.isEmpty) || (preferences.trimmedTargetID.isEmpty && !target.isEmpty)
        guard !first || missing else { return }
        Self.adoptServerPairing(owner: owner, target: target, receiveIDType: status.receive_id_type, into: self)
    }

    /// The server's owner (and its target, when it paired the bot) into the preferences.
    static func adoptServerPairing(owner: String, target: String, receiveIDType: String?, into coordinator: FeishuBridgeCoordinator) {
        let prefs = coordinator.preferences
        let adoptsOwner = prefs.ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !owner.isEmpty
        let adoptsTarget = prefs.trimmedTargetID.isEmpty && !target.isEmpty
        guard adoptsOwner || adoptsTarget else { return }
        coordinator.updatePreferences { next in
            if adoptsOwner { next.ownerOpenID = owner }
            if adoptsTarget {
                next.targetID = target
                if let type = receiveIDType.flatMap(FeishuReceiveIDType.init(rawValue:)) {
                    next.receiveIDType = type
                }
            }
        }
    }

    // MARK: - `fugue feishu title`

    /// `fugue feishu title` on a pane the server hosts (`feishu_topic_title.v1`): the server
    /// patches its topic's root cards. Nil when the server does not handle it (older server,
    /// another host's pane, no server).
    func forwardTopicTitleToServer(paneID: UUID, title: String) async throws -> [String: Any]? {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              client.features?.contains(Self.serverTopicTitleFeature) == true,
              let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client,
              let blockID = pane.serverBlockID else { return nil }
        let raw: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try client.callRaw(method: "feishu.topic.title", params: ["block_id": blockID, "title": title], timeout: 20))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        var reply = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        if reply["ok"] as? Bool == false {
            let message = reply["message"] as? String ?? L("Topic title cannot be empty.")
            switch reply["code"] as? String {
            case "bad_request": throw LocalControlFailure(message, code: .badRequest)
            case "not_found": throw LocalControlFailure(message, code: .notFound)
            default: throw LocalControlFailure(message, code: .internalError)
            }
        }
        reply.removeValue(forKey: "ok")
        reply["pane_id"] = paneID.uuidString
        return reply
    }

    nonisolated static let serverTopicTitleFeature = "feishu_topic_title.v1"
}
