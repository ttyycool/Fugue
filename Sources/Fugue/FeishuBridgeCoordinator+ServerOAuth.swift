import AppKit
import Foundation
import FugueConfigurationValue
import FugueControlProtocol

/// The Feishu user OAuth hosted by fugue-server (`feishu_oauth.v1`).
///
/// The server keeps the tokens in its persistent directory, refreshes them every 6 hours, runs
/// the authorization (its own `127.0.0.1` callback listener) and answers `/auth` and
/// `fugue feishu auth`. This app then runs no keepalive and no listener of its own: it hands its
/// vault over once and Settings reads the server's tokens (never the tokens themselves, only
/// their redacted summary) and authorizes, refreshes and revokes through `feishu.cli`.
extension FeishuBridgeCoordinator {
    /// Set once this app's token vault went to a server (`feishu.oauth.import`).
    static let userOAuthHandedToServerDefaultsKey = "feishuBridgeUserOAuthHandedToServer"

    /// The connection to a server that hosts the user OAuth; nil without one.
    var serverOAuthClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuOAuth else {
            return nil
        }
        return client
    }

    /// On each `feishu.status`: stop the app's own OAuth, hand the vault over once, and re-read
    /// the server's tokens when their revision moved.
    func attachServerOAuthIfNeeded(revision: UInt64?) {
        guard let client = serverOAuthClient else { return }
        userOAuthService.stopAll()
        if !defaults.bool(forKey: Self.userOAuthHandedToServerDefaultsKey) {
            let vault = Self.userOAuthVaultJSON(url: userOAuthService.store.vaultURL)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                do {
                    let reply = try client.feishuOAuthImport(vault: vault)
                    FeishuBridgeLogger.lifecycle.notice("User OAuth handed to fugue-server: \((reply["imported"] as? Bool) == true ? "imported" : "the server keeps its own", privacy: .public)")
                    DispatchQueue.main.async {
                        self?.defaults.set(true, forKey: Self.userOAuthHandedToServerDefaultsKey)
                        self?.refreshServerUserOAuth(client: client)
                    }
                } catch {
                    FeishuBridgeLogger.lifecycle.error("Could not hand the user OAuth to fugue-server: \(error.localizedDescription, privacy: .public)")
                }
            }
            return
        }
        if lastServerUserOAuthRevision != revision || serverUserOAuthStatus == nil {
            lastServerUserOAuthRevision = revision
            refreshServerUserOAuth(client: client)
        }
    }

    /// The vault file's JSON, or nil without one.
    nonisolated static func userOAuthVaultJSON(url: URL?) -> Any? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Reads `fugue feishu auth status` from the server (off the main thread).
    func refreshServerUserOAuth(client: FugueServerClient) {
        Task { @MainActor [weak self] in
            guard let status = try? await Self.forwardFeishuCLI(
                subcommand: "auth", args: ["auth_action": .string("status")], blockID: nil, client: client
            ) else { return }
            self?.serverUserOAuthStatus = status
        }
    }

    /// The server's account as Settings shows it: the redacted summary, with placeholder tokens
    /// so `isAccessTokenValid`/`isRefreshable` answer as the server did.
    nonisolated static func serverUserOAuthRecord(fromStatus status: [String: Any]?) -> FeishuUserOAuthRecord? {
        guard let account = status?["account"] as? [String: Any],
              let appID = account["app_id"] as? String,
              let openID = account["open_id"] as? String else { return nil }
        let iso = ISO8601DateFormatter()
        let date = { (key: String) -> Date? in (account[key] as? String).flatMap(iso.date(from:)) }
        let held = "(held by fugue-server)"
        let domainRaw = account["domain"] as? String ?? ""
        return FeishuUserOAuthRecord(
            appID: appID,
            domain: FeishuBridgeDomain(rawValue: domainRaw) ?? .feishu,
            openID: openID,
            userName: account["user_name"] as? String,
            accessToken: (account["access_valid"] as? Bool) == true ? held : "",
            refreshToken: (account["refreshable"] as? Bool) == true ? held : "",
            tokenType: "Bearer",
            expiresAt: date("expires_at") ?? .distantPast,
            refreshExpiresAt: date("refresh_expires_at"),
            grantedScopes: account["granted_scopes"] as? [String] ?? [],
            updatedAt: date("updated_at") ?? .distantPast
        )
    }

    /// Settings' Authorize / Re-authorize against the server: opens the authorization link.
    func startServerUserOAuth(client: FugueServerClient, forceReauth: Bool) {
        userOAuthFeedback = nil
        Task { @MainActor in
            do {
                var args: [String: ConfigurationValue] = ["auth_action": .string("login")]
                if forceReauth { args["force"] = .bool(true) }
                let reply = try await Self.forwardFeishuCLI(subcommand: "auth", args: args, blockID: nil, client: client)
                let record = Self.serverUserOAuthRecord(fromStatus: reply)
                switch reply["status"] as? String {
                case "authorization_required":
                    if let raw = reply["auth_url"] as? String, let url = URL(string: raw) {
                        NSWorkspace.shared.open(url)
                        userOAuthFeedback = (L("Opened Feishu authorization in your browser. Complete consent to finish."), false)
                    }
                case "refreshed":
                    userOAuthFeedback = (L(format: "Refreshed user OAuth for %@ (%d scopes).", record?.userName ?? record?.openID ?? "", record?.grantedScopes.count ?? 0), false)
                default:
                    userOAuthFeedback = (L(format: "Reusing valid user OAuth for %@ (%d scopes).", record?.userName ?? record?.openID ?? "", record?.grantedScopes.count ?? 0), false)
                }
            } catch {
                userOAuthFeedback = (error.localizedDescription, true)
            }
            refreshServerUserOAuth(client: client)
        }
    }

    func refreshServerUserOAuthToken(client: FugueServerClient) {
        isRefreshingUserOAuth = true
        userOAuthFeedback = nil
        Task { @MainActor in
            defer { isRefreshingUserOAuth = false }
            do {
                let reply = try await Self.forwardFeishuCLI(subcommand: "auth", args: ["auth_action": .string("refresh")], blockID: nil, client: client)
                let record = Self.serverUserOAuthRecord(fromStatus: reply)
                userOAuthFeedback = (L(format: "Refreshed user OAuth for %@ (%d scopes).", record?.userName ?? record?.openID ?? "", record?.grantedScopes.count ?? 0), false)
            } catch {
                userOAuthFeedback = (error.localizedDescription, true)
            }
            refreshServerUserOAuth(client: client)
        }
    }

    func revokeServerUserOAuth(client: FugueServerClient) {
        Task { @MainActor in
            do {
                let reply = try await Self.forwardFeishuCLI(subcommand: "auth", args: ["auth_action": .string("revoke")], blockID: nil, client: client)
                let removed = (reply["revoked"] as? Bool) == true
                userOAuthFeedback = (removed ? L("Revoked your stored Feishu user OAuth token.") : L("No stored Feishu user OAuth token was found."), false)
            } catch {
                userOAuthFeedback = (error.localizedDescription, true)
            }
            refreshServerUserOAuth(client: client)
        }
    }
}
