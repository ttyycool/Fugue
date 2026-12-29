import Foundation

/// fugue-server hosts the Feishu user OAuth (`feishu_oauth.v1`): it keeps the tokens, refreshes
/// them, answers `/auth` in Feishu and `fugue feishu auth`, and takes the browser's callback on its
/// loopback listener. With such a server this app hands over its token vault once
/// (`feishu.oauth.import`) and Settings shows and acts on the server's tokens through
/// `feishu.cli`'s `auth`; with an older server (or none) `FeishuUserOAuthService` runs as before.
let serverFeishuOAuthFeature = "feishu_oauth.v1"

extension FugueServerClient {
    /// Whether this server hosts the Feishu user OAuth (`feishu_oauth.v1`).
    var supportsFeishuOAuth: Bool { features?.contains(serverFeishuOAuthFeature) == true }

    /// `feishu.oauth.import {vault}`: the app's vault (its file's JSON), taken once while the
    /// server has none; `imported` says whether it was.
    func feishuOAuthImport(vault: Any?) throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.oauth.import", params: ["vault": vault ?? NSNull()], timeout: 15)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }
}
