import Foundation

/// Collaborator grants kept by fugue-server (`feishu_grants.v1`).
///
/// With such a server the grants are the server's: it answers replies in its topics with them
/// (owner, collaborators, read-only guests) and keeps them in its persistent directory. This
/// app's `collaboratorGrants` preference becomes a mirror of the server's list, refreshed when
/// `feishu.status`'s `grants_revision` moves, so Settings and the app's own topics see the same
/// grants. A change the app makes itself (a `/grant` in one of its topics, Revoke in Settings)
/// goes to the server as a diff. The first time, the app hands its grants over
/// (`feishu.grants.import`); the server takes them only while it has none.
extension FeishuBridgeCoordinator {
    nonisolated static let serverGrantsFeature = "feishu_grants.v1"
    static let grantsHandedToServerDefaultsKey = "feishuBridgeGrantsHandedToServer"

    var serverGrantsClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuGrants else {
            return nil
        }
        return client
    }

    /// The JSON the server keeps for an app grant: `blockID` (the pane's server block) for `paneID`.
    nonisolated static func serverGrantJSON(_ grant: FeishuCollaboratorGrant, blockID: (UUID) -> String?) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(grant),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let pane = grant.paneID {
            object.removeValue(forKey: "paneID")
            if let block = blockID(pane) { object["blockID"] = block }
        }
        return object
    }

    /// An app grant for one the server keeps: its block id becomes the pane's UUID (the app's
    /// blocks are `block:<pane uuid>`).
    nonisolated static func appGrant(fromServer object: [String: Any]) -> FeishuCollaboratorGrant? {
        var object = object
        if let block = object.removeValue(forKey: "blockID") as? String,
           let uuid = UUID(uuidString: String(block.drop(while: { $0 != ":" }).dropFirst())) {
            object["paneID"] = uuid.uuidString
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(FeishuCollaboratorGrant.self, from: data)
    }

    private func serverBlockID(forPane paneID: UUID, client: FugueServerClient) -> String? {
        guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client else { return nil }
        return pane.serverBlockID
    }

    /// Hands the server this app's grants once, then mirrors the server's.
    func attachServerGrants(client: FugueServerClient) {
        guard !defaults.bool(forKey: Self.grantsHandedToServerDefaultsKey) else {
            refreshServerGrants(client: client)
            return
        }
        let grants = preferences.collaboratorGrants
        var paneBlocks: [String: String] = [:]
        for paneID in Set(grants.compactMap(\.paneID)) {
            if let block = serverBlockID(forStoredPane: paneID, client: client) {
                paneBlocks[paneID.uuidString] = block
            }
        }
        let payload = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(grants))) ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try client.feishuGrantsImport(grants: payload, paneBlocks: paneBlocks)
                DispatchQueue.main.async {
                    self?.defaults.set(true, forKey: Self.grantsHandedToServerDefaultsKey)
                    self?.refreshServerGrants(client: client)
                }
            } catch {
                FeishuBridgeLogger.lifecycle.error("Could not hand the collaborator grants to fugue-server: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func noteServerGrantsRevision(_ revision: UInt64?) {
        guard let revision, revision > 0, let client = serverGrantsClient,
              lastServerGrantsRevision != revision else { return }
        refreshServerGrants(client: client)
    }

    func refreshServerGrants(client: FugueServerClient) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let reply = try? client.feishuGrantsList() else { return }
            DispatchQueue.main.async { self?.applyServerGrants(reply) }
        }
    }

    func applyServerGrants(_ reply: [String: Any]) {
        let list = (reply["grants"] as? [[String: Any]]) ?? []
        lastServerGrantsRevision = (reply["revision"] as? NSNumber)?.uint64Value
        let grants = list.compactMap(Self.appGrant(fromServer:))
        guard grants != preferences.collaboratorGrants else { return }
        mirroringServerGrants = true
        updatePreferences { $0.collaboratorGrants = grants }
        mirroringServerGrants = false
    }

    /// A grant change this app made (not the mirror's): sent to the server as a diff.
    func sendGrantChangesToServer(old: [FeishuCollaboratorGrant], new: [FeishuCollaboratorGrant]) {
        guard !mirroringServerGrants, old != new, let client = serverGrantsClient else { return }
        let newIDs = Set(new.map(\.id))
        let removed = old.map(\.id).filter { !newIDs.contains($0) }
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let added = new
            .filter { oldByID[$0.id] != $0 }
            .compactMap { Self.serverGrantJSON($0) { self.serverBlockID(forPane: $0, client: client) } }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let reply = try client.feishuGrantsApply(removedIDs: removed, added: added)
                DispatchQueue.main.async { self?.applyServerGrants(reply) }
            } catch {
                FeishuBridgeLogger.lifecycle.error("Could not send a grant change to fugue-server: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
