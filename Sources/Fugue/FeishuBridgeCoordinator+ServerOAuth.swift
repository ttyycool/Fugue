import Foundation
import FugueControlProtocol

/// The Feishu user OAuth hosted by fugue-server (`feishu_oauth.v1`).
///
/// The server keeps the tokens in its persistent directory, refreshes them every 6 hours, runs
/// the authorization (its own `127.0.0.1` callback listener) and answers `/auth`,
/// `fugue feishu auth` and Settings. This app only hands over, once, the token vault an earlier
/// version of it kept.
extension FeishuBridgeCoordinator {
    /// Set once this app's token vault went to a server (`feishu.oauth.import`).
    static let userOAuthHandedToServerDefaultsKey = "feishuBridgeUserOAuthHandedToServer"

    /// Where an earlier version of this app kept the tokens.
    nonisolated static var defaultUserOAuthVaultURL: URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/secrets/feishu-user-oauth.json")
    }

    /// The connection to a server that hosts the user OAuth; nil without one.
    var serverOAuthClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuOAuth else {
            return nil
        }
        return client
    }

    /// On each `feishu.status`: hands the vault over once.
    func attachServerOAuthIfNeeded() {
        guard let client = serverOAuthClient,
              !defaults.bool(forKey: Self.userOAuthHandedToServerDefaultsKey) else { return }
        let vault = Self.userOAuthVaultJSON(url: userOAuthVaultURL)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let reply = try client.feishuOAuthImport(vault: vault)
                FeishuBridgeLogger.lifecycle.notice("User OAuth handed to fugue-server: \((reply["imported"] as? Bool) == true ? "imported" : "the server keeps its own", privacy: .public)")
                DispatchQueue.main.async {
                    self?.defaults.set(true, forKey: Self.userOAuthHandedToServerDefaultsKey)
                }
            } catch {
                FeishuBridgeLogger.lifecycle.error("Could not hand the user OAuth to fugue-server: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The vault file's JSON, or nil without one.
    nonisolated static func userOAuthVaultJSON(url: URL?) -> Any? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}
