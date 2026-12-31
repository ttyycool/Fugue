import Foundation

/// Collaborator grants kept by fugue-server (`feishu_grants.v1`).
///
/// The server answers replies in its topics with them (owner, collaborators, read-only guests)
/// and keeps them in its persistent directory. This app's `collaboratorGrants` preference is a
/// mirror of the server's list, refreshed when `feishu.status`'s `grants_revision` moves. The
/// first time, the app hands over the grants an earlier version kept (`feishu.grants.import`);
/// the server takes them only while it has none.
extension FeishuBridgeCoordinator {
    nonisolated static let serverGrantsFeature = "feishu_grants.v1"
    static let grantsHandedToServerDefaultsKey = "feishuBridgeGrantsHandedToServer"

    var serverGrantsClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuGrants else {
            return nil
        }
        return client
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
        updatePreferences { $0.collaboratorGrants = grants }
    }
}
