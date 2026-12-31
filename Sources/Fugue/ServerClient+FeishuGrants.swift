import Foundation

/// `feishu.grants.*`: the collaborator grants fugue-server keeps (`feishu_grants.v1`). A grant
/// is the app's `FeishuCollaboratorGrant` JSON with the session's server block id (`blockID`)
/// in place of the pane's UUID (`paneID`).
extension FugueServerClient {
    var supportsFeishuGrants: Bool {
        features?.contains(FeishuBridgeCoordinator.serverGrantsFeature) == true
    }

    private func grantsCall(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(method: method, params: params, timeout: 10)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// The server's grants and their revision.
    func feishuGrantsList() throws -> [String: Any] {
        try grantsCall("feishu.grants.list", [:])
    }

    /// The app's own grants, once: the server takes them only while it has none.
    func feishuGrantsImport(grants: Any, paneBlocks: [String: String]) throws -> [String: Any] {
        try grantsCall("feishu.grants.import", ["grants": grants, "pane_blocks": paneBlocks])
    }
}
