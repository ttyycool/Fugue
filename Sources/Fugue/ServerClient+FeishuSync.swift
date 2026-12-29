import Foundation

/// fugue-server streams every Feishu topic itself (`feishu_sync.v1`): it binds agent tabs, posts
/// their segment cards and turn notices, and finalizes a topic when its agent exits. With such a
/// server this app runs no streaming of its own and hands the server its topic store once
/// (`feishu.topics.import`); with an older server (or none) the app's `FeishuBridgeSyncEngine`
/// streams as before.
let serverFeishuSyncFeature = "feishu_sync.v1"

extension FugueServerClient {
    /// Whether this server streams the Feishu topics itself (`feishu_sync.v1`).
    var supportsFeishuSync: Bool { features?.contains(serverFeishuSyncFeature) == true }

    /// `feishu.topics.import`: hands the server this app's topic store once. The server takes it
    /// only the first time; `imported` says whether it did (`reason` why not), and the counts say
    /// what it kept (`topics`, `topics_dropped_unmapped`, `archived_by_session_key`, …).
    func feishuTopicsImport(_ payload: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.topics.import", params: payload, timeout: 30)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }
}
