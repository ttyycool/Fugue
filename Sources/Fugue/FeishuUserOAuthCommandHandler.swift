import Foundation

/// Owner-only `/auth` Feishu slash command handler and OAuth callback paste-back handler.
/// In group chats, sends authorization links privately to the owner via DM instead of leaking them into the group.
@MainActor
final class FeishuUserOAuthCommandHandler {
    private let oauthService: FeishuUserOAuthService
    private let messaging: FeishuBridgeMessaging
    private let syncEngine: FeishuBridgeSyncEngine
    private let slashHandlers: FeishuBridgeSlashHandlers
    private let preferences: () -> FeishuBridgePreferences

    init(
        oauthService: FeishuUserOAuthService,
        messaging: FeishuBridgeMessaging,
        syncEngine: FeishuBridgeSyncEngine,
        slashHandlers: FeishuBridgeSlashHandlers,
        preferences: @escaping () -> FeishuBridgePreferences
    ) {
        self.oauthService = oauthService
        self.messaging = messaging
        self.syncEngine = syncEngine
        self.slashHandlers = slashHandlers
        self.preferences = preferences
    }

    func handleAuthCommand(args: [String], msg: FeishuInboundMessage, binding: FeishuTopicBinding?) async {
        let prefs = preferences()
        let sub = (args.first ?? "status").lowercased()
        let rest = Array(args.dropFirst())
        let ownerOpenID = !msg.senderOpenID.isEmpty ? msg.senderOpenID : prefs.trimmedOwnerOpenID

        switch sub {
        case "status":
            let record = oauthService.store.record(appID: prefs.trimmedAppID, domain: prefs.domain, openID: ownerOpenID)
            let body: String
            let tag: String
            let color: String
            if let record, record.isAccessTokenValid() || record.isRefreshable() {
                let iso = ISO8601DateFormatter()
                let who = record.userName ?? record.openID
                let validStr = record.isAccessTokenValid() ? L("Active") : L("Will auto-refresh on next use")
                let refreshStr = record.refreshExpiresAt.map { iso.string(from: $0) } ?? L("Unknown")
                body = """
                **\(L("Account"))**: \(who)
                **\(L("Status"))**: \(validStr)
                **\(L("Granted Scopes"))**: \(record.grantedScopes.count) (`\(record.grantedScopes.sorted().joined(separator: " "))`)
                **\(L("Access Expires"))**: `\(iso.string(from: record.expiresAt))`
                **\(L("Refresh Expires"))**: `\(refreshStr)`
                """
                tag = L("Authorized")
                color = "green"
            } else {
                body = L("No active Feishu user OAuth token. Reply `/auth login` or `/auth request <scope1> <scope2>` to authorize.")
                tag = L("Not Authorized")
                color = "neutral"
            }
            await replyStatus(title: "🔐 \(L("User OAuth"))", tag: tag, color: color, body: body, msg: msg, binding: binding)

        case "login", "request":
            let forceReauth = rest.contains("--force")
            let scopes = rest.filter { $0 != "--force" && $0 != "--scope" }
            do {
                let outcome = try await oauthService.ensureAuthorized(
                    requestedScopes: scopes,
                    openID: ownerOpenID,
                    preferences: prefs,
                    forceReauth: forceReauth
                )
                switch outcome {
                case .reused(let rec):
                    let body = L(format: "Existing user OAuth for %@ already covers the requested scopes (%d scopes) and is still valid — no re-authorization needed.", rec.userName ?? rec.openID, rec.grantedScopes.count)
                    await replyStatus(title: "🔐 \(L("User OAuth"))", tag: L("Reused"), color: "green", body: body, msg: msg, binding: binding)
                case .refreshed(let rec):
                    let body = L(format: "Silently refreshed existing user OAuth for %@ (%d scopes) — no re-authorization needed.", rec.userName ?? rec.openID, rec.grantedScopes.count)
                    await replyStatus(title: "🔐 \(L("User OAuth"))", tag: L("Refreshed"), color: "green", body: body, msg: msg, binding: binding)
                case .authorizationRequired(let authURL, _, let redirectURI, let reqScopes, _, _):
                    let linkBody = """
                    \(L("Open this link to authorize Fugue agents to act on your behalf in Feishu:"))

                    [\(L("Authorize in Feishu"))](\(authURL))

                    **\(L("Requested Scopes"))**: `\(reqScopes.joined(separator: " "))`
                    **\(L("Redirect URI"))**: `\(redirectURI)`

                    \(L("Make sure the Redirect URI above is added in your Feishu app's Security Settings. If the browser cannot reach localhost, paste the final callback URL back here."))
                    """
                    if msg.chatType == "p2p" || ownerOpenID.isEmpty {
                        await replyStatus(title: "🔐 \(L("Authorize User OAuth"))", tag: L("Action Needed"), color: "blue", body: linkBody, msg: msg, binding: binding)
                    } else {
                        // Never leak OAuth authorization URLs into a shared group chat: DM the owner privately.
                        if let dmCard = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                            title: "🔐 \(L("Authorize User OAuth"))",
                            tagText: L("Action Needed"),
                            tagColor: "blue",
                            bodyMarkdown: linkBody
                        ) {
                            _ = try? await messaging.postCard(
                                cardData: dmCard,
                                preferences: prefs,
                                receiveIDOverride: ownerOpenID,
                                receiveIDTypeOverride: FeishuReceiveIDType.openID.rawValue
                            )
                        }
                        await replyStatus(
                            title: "🔐 \(L("User OAuth"))",
                            tag: L("Sent via DM"),
                            color: "blue",
                            body: L("Sent your private Feishu OAuth authorization link in a Direct Message to keep this group chat safe."),
                            msg: msg,
                            binding: binding
                        )
                    }
                }
            } catch {
                await replyStatus(title: "⚠️ \(L("User OAuth"))", tag: L("Error"), color: "red", body: error.localizedDescription, msg: msg, binding: binding)
            }

        case "revoke", "logout":
            let removed = oauthService.revoke(openID: ownerOpenID, preferences: prefs)
            let body = removed
                ? L("Revoked your stored Feishu user OAuth token.")
                : L("No stored Feishu user OAuth token was found.")
            await replyStatus(title: "🔐 \(L("User OAuth"))", tag: L("Revoked"), color: "neutral", body: body, msg: msg, binding: binding)

        default:
            let usage = L("Usage: `/auth status`, `/auth login [--force]`, `/auth request <scope1> <scope2>`, or `/auth revoke`.")
            await replyStatus(title: "🔐 \(L("User OAuth"))", tag: L("Usage"), color: "neutral", body: usage, msg: msg, binding: binding)
        }
    }

    func handleCallbackURLPaste(_ rawURL: String, msg: FeishuInboundMessage, binding: FeishuTopicBinding?) async {
        let outcome = await oauthService.handleCallbackURL(rawURL)
        let body = outcome.warning.map { "\(outcome.message)\n\n⚠️ \($0)" } ?? outcome.message
        await replyStatus(
            title: outcome.ok ? "✅ \(L("User OAuth"))" : "⚠️ \(L("User OAuth"))",
            tag: outcome.ok ? L("Authorized") : L("Failed"),
            color: outcome.ok ? "green" : "red",
            body: body,
            msg: msg,
            binding: binding
        )
    }

    private func replyStatus(
        title: String,
        tag: String,
        color: String,
        body: String,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        await slashHandlers.postStatusReply(
            title: title,
            tagText: tag,
            tagColor: color,
            bodyMarkdown: body,
            msg: msg,
            binding: binding
        )
    }
}
