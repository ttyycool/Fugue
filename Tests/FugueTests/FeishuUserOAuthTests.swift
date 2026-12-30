import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuUserOAuthTests: XCTestCase {

    // MARK: - Mock OAuth Transport

    final class MockOAuthTransport: FeishuUserOAuthTransport, @unchecked Sendable {
        var exchangeCount = 0
        var refreshCount = 0
        var userInfoCount = 0

        var nextTokenResponse = FeishuOAuthTokenResponse(
            accessToken: "u-access-token-initial",
            refreshToken: "ur-refresh-token-initial",
            tokenType: "Bearer",
            expiresIn: 7200,
            refreshExpiresIn: 7 * 86400,
            scope: "im:message:readonly offline_access docx:document"
        )
        var nextRefreshResponse = FeishuOAuthTokenResponse(
            accessToken: "u-access-token-refreshed",
            refreshToken: "ur-refresh-token-rotated",
            tokenType: "Bearer",
            expiresIn: 7200,
            refreshExpiresIn: 7 * 86400,
            scope: "im:message:readonly offline_access docx:document"
        )
        var nextUserInfo = FeishuOAuthUserInfo(openID: "ou_owner_oauth", name: "Dana")
        var lastExchangedCodeVerifier: String?
        var onBeforeExchange: (() -> Void)?

        func exchangeAuthorizationCode(
            code: String,
            redirectURI: String,
            codeVerifier: String?,
            appID: String,
            appSecret: String,
            domain: FeishuBridgeDomain
        ) async throws -> FeishuOAuthTokenResponse {
            exchangeCount += 1
            lastExchangedCodeVerifier = codeVerifier
            onBeforeExchange?()
            return nextTokenResponse
        }

        func refreshAccessToken(
            refreshToken: String,
            appID: String,
            appSecret: String,
            domain: FeishuBridgeDomain
        ) async throws -> FeishuOAuthTokenResponse {
            refreshCount += 1
            return nextRefreshResponse
        }

        func fetchUserInfo(accessToken: String, domain: FeishuBridgeDomain) async throws -> FeishuOAuthUserInfo {
            userInfoCount += 1
            return nextUserInfo
        }
    }

    private func makePreferences(port: Int = 14580) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_oauth_test"
        prefs.appSecret = "sec_oauth_test"
        prefs.ownerOpenID = "ou_owner_oauth"
        prefs.targetID = "ou_owner_oauth"
        prefs.receiveIDType = .openID
        prefs.userOAuthCallbackPort = port
        return prefs
    }

    @MainActor
    func testFallbackOAuthRejectsPersonalSending() async throws {
        let transport = MockOAuthTransport()
        let service = FeishuUserOAuthService(store: FeishuUserOAuthStore(vaultURL: nil), transport: transport)
        service.enableLoopbackServer = false
        let prefs = makePreferences()
        for scope in ["im:message.send_as_user", "im:message:send_as_user"] {
            do {
                _ = try await service.ensureAuthorized(requestedScopes: [scope], preferences: prefs)
                XCTFail("An ordinary login must never request personal sending")
            } catch let error as LocalControlFailure {
                XCTAssertEqual(error.code, .permissionDenied)
            }
            let flow = try await service.ensureAuthorized(preferences: prefs)
            guard case .authorizationRequired(_, let state, let redirect, _, _, _) = flow else { return XCTFail() }
            transport.nextTokenResponse.scope = scope
            let result = await service.handleCallbackURL("\(redirect)?code=sample&state=\(state)")
            XCTAssertFalse(result.ok)
            XCTAssertNil(result.record)
        }
    }

    // MARK: - Reuse-First, Scope Union & Refresh

    @MainActor
    func testReuseFirstReusesValidTokenRefreshesSilentlyAndUnionsNewScopes() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        var fakeNow = baseNow
        let transport = MockOAuthTransport()
        let store = FeishuUserOAuthStore(vaultURL: nil)
        let service = FeishuUserOAuthService(store: store, transport: transport)
        service.enableLoopbackServer = false
        service.now = { fakeNow }

        let prefs = makePreferences()

        // 1. Initial authorization required when no token stored.
        let initial = try await service.ensureAuthorized(
            requestedScopes: ["docx:document"],
            preferences: prefs
        )
        guard case .authorizationRequired(let authURL, let state, let redirectURI, let reqScopes, let missing, _) = initial else {
            return XCTFail("Expected authorizationRequired on cold start")
        }
        XCTAssertTrue(authURL.hasPrefix("https://accounts.feishu.cn/open-apis/authen/v1/authorize?"))
        XCTAssertTrue(authURL.contains("code_challenge_method=S256"))
        XCTAssertEqual(redirectURI, "http://127.0.0.1:14580/oauth/feishu/callback")
        XCTAssertTrue(reqScopes.contains("docx:document"))
        XCTAssertTrue(reqScopes.contains("offline_access"))
        XCTAssertEqual(missing, ["docx:document"])

        // Complete callback.
        let outcome = await service.handleCallbackURL("\(redirectURI)?code=auth_code_1&state=\(state)")
        XCTAssertTrue(outcome.ok, outcome.message)
        XCTAssertNotNil(transport.lastExchangedCodeVerifier)
        XCTAssertEqual(outcome.record?.accessToken, "u-access-token-initial")

        // 2. Reuse-first: asking for an already-granted scope reuses without re-auth or refresh!
        let reused = try await service.ensureAuthorized(
            requestedScopes: ["docx:document"],
            preferences: prefs
        )
        guard case .reused(let reusedRecord) = reused else {
            return XCTFail("Expected .reused when existing token is valid and covers requested scopes")
        }
        XCTAssertEqual(reusedRecord.accessToken, "u-access-token-initial")
        XCTAssertEqual(transport.exchangeCount, 1)
        XCTAssertEqual(transport.refreshCount, 0)

        // 3. Access token expired, refresh token still valid -> silently refreshes without re-auth!
        fakeNow = baseNow.addingTimeInterval(7100)
        let refreshed = try await service.ensureAuthorized(
            requestedScopes: ["docx:document"],
            preferences: prefs
        )
        guard case .refreshed(let refreshedRecord) = refreshed else {
            return XCTFail("Expected .refreshed when access token expired but refresh token is valid")
        }
        XCTAssertEqual(refreshedRecord.accessToken, "u-access-token-refreshed")
        XCTAssertEqual(refreshedRecord.refreshToken, "ur-refresh-token-rotated")
        XCTAssertEqual(transport.refreshCount, 1)

        // 4. Requesting a NEW missing scope triggers re-auth with monotonic UNION (preserving docx:document!).
        let delta = try await service.ensureAuthorized(
            requestedScopes: ["drive:drive"],
            preferences: prefs
        )
        guard case .authorizationRequired(_, _, _, let unionScopes, let deltaMissing, _) = delta else {
            return XCTFail("Expected authorizationRequired when requesting an ungranted scope")
        }
        XCTAssertEqual(deltaMissing, ["drive:drive"])
        XCTAssertTrue(unionScopes.contains("docx:document"), "Must preserve previously granted scopes to avoid downgrade")
        XCTAssertTrue(unionScopes.contains("drive:drive"))
        XCTAssertTrue(unionScopes.contains("offline_access"))
    }

    // MARK: - CSRF State, Expiry, Auth-Epoch Revoke Race & Scope-Downgrade Guard

    @MainActor
    func testCallbackRejectsInvalidStateExpiredStateRevokeRaceAndScopeDowngrade() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        var fakeNow = baseNow
        let transport = MockOAuthTransport()
        let store = FeishuUserOAuthStore(vaultURL: nil)
        let service = FeishuUserOAuthService(store: store, transport: transport)
        service.enableLoopbackServer = false
        service.now = { fakeNow }
        let prefs = makePreferences()

        // Invalid CSRF state rejected.
        let badState = await service.handleCallbackURL("http://127.0.0.1:14580/oauth/feishu/callback?code=abc&state=bogus")
        XCTAssertFalse(badState.ok)

        // Expired pending login rejected.
        let req1 = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs)
        guard case .authorizationRequired(_, let state1, let uri1, _, _, _) = req1 else { return XCTFail() }
        fakeNow = baseNow.addingTimeInterval(360)
        let expiredOutcome = await service.handleCallbackURL("\(uri1)?code=abc&state=\(state1)")
        XCTAssertFalse(expiredOutcome.ok)
        XCTAssertEqual(transport.exchangeCount, 0)

        // Revoke while callback exchange is in-flight -> authEpoch mismatch prevents writing stale token!
        let req2 = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs)
        guard case .authorizationRequired(_, let state2, let uri2, _, _, _) = req2 else { return XCTFail() }
        transport.onBeforeExchange = {
            _ = store.revoke(appID: prefs.trimmedAppID, domain: prefs.domain, openID: prefs.trimmedOwnerOpenID)
        }
        let revokedOutcome = await service.handleCallbackURL("\(uri2)?code=abc&state=\(state2)")
        XCTAssertFalse(revokedOutcome.ok)
        XCTAssertNil(store.record(appID: prefs.trimmedAppID, domain: prefs.domain, openID: prefs.trimmedOwnerOpenID))
        transport.onBeforeExchange = nil

        // Save broad token, then reject narrower replacement (scope downgrade protection).
        let req3 = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs)
        guard case .authorizationRequired(_, let state3, let uri3, _, _, _) = req3 else { return XCTFail() }
        let ok3 = await service.handleCallbackURL("\(uri3)?code=abc&state=\(state3)")
        XCTAssertTrue(ok3.ok)

        let req4 = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs, forceReauth: true)
        guard case .authorizationRequired(_, let state4, let uri4, _, _, _) = req4 else { return XCTFail() }
        transport.nextTokenResponse.scope = "im:message:readonly offline_access" // missing docx:document!
        let downgraded = await service.handleCallbackURL("\(uri4)?code=abc&state=\(state4)")
        XCTAssertFalse(downgraded.ok, "Replacement dropping previously granted scopes must be refused")
    }

    // MARK: - Proactive Keepalive & 0o600 Vault Redaction

    @MainActor
    func testProactiveKeepaliveRefreshesAfter48hAndVaultSets0600AndRedactsSecrets() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-oauth-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let vaultURL = tempDir.appendingPathComponent("feishu-user-oauth.json")

        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        var fakeNow = baseNow
        let transport = MockOAuthTransport()
        let store = FeishuUserOAuthStore(vaultURL: vaultURL)
        let service = FeishuUserOAuthService(store: store, transport: transport)
        service.enableLoopbackServer = false
        service.now = { fakeNow }
        // The token is always kept refreshed. It was a switch (`userOAuthKeepaliveEnabled`): these
        // are the preferences of a user who had turned it off, as their saved copy reads now.
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(makePreferences())) as? [String: Any])
        saved["userOAuthKeepaliveEnabled"] = false
        var prefs = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONSerialization.data(withJSONObject: saved))
        prefs.appSecret = makePreferences().appSecret
        XCTAssertEqual(prefs, makePreferences())

        let req = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs)
        guard case .authorizationRequired(_, let state, let uri, _, _, _) = req else { return XCTFail() }
        let cb = await service.handleCallbackURL("\(uri)?code=code_vault&state=\(state)")
        XCTAssertTrue(cb.ok)

        // Verify 0o600 permissions on disk.
        let attrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        // Verify redactedSummary and CLI status NEVER leak access_token or refresh_token!
        let statusJSON = try await service.handleCLI(args: ["auth_action": .string("status")], preferences: prefs)
        let statusData = try JSONSerialization.data(withJSONObject: statusJSON)
        let statusText = String(decoding: statusData, as: UTF8.self)
        XCTAssertEqual(statusJSON["keepalive_enabled"] as? Bool, true, "`fugue feishu auth status` reports the refresh as on")
        XCTAssertFalse(statusText.contains("u-access-token-initial"), "Status must never leak access token")
        XCTAssertFalse(statusText.contains("ur-refresh-token-initial"), "Status must never leak refresh token")

        // Immediately after auth -> keepalive does NOT refresh.
        let pass1 = await service.runKeepalivePass(preferences: prefs)
        XCTAssertEqual(pass1, 0)
        XCTAssertEqual(transport.refreshCount, 0)

        // 49 hours later -> keepalive refreshes proactively before 7d refresh expiry!
        fakeNow = baseNow.addingTimeInterval(49 * 3600)
        let pass2 = await service.runKeepalivePass(preferences: prefs)
        XCTAssertEqual(pass2, 1)
        XCTAssertEqual(transport.refreshCount, 1)
    }

    // MARK: - Loopback HTTP Callback Server

    @MainActor
    func testLoopbackServerHandlesRealLocalHTTPCallback() async throws {
        let transport = MockOAuthTransport()
        let store = FeishuUserOAuthStore(vaultURL: nil)
        let service = FeishuUserOAuthService(store: store, transport: transport)
        service.enableLoopbackServer = true

        // Use an ephemeral port by binding server directly first via start(port: 0).
        let boundPort = try XCTUnwrap(service.loopbackServer.start(port: 0) { url in
            let outcome = await service.handleCallbackURL(url)
            return (outcome.ok, outcome.message)
        })
        defer { service.loopbackServer.stop() }

        let prefs = makePreferences(port: Int(boundPort))
        let req = try await service.ensureAuthorized(requestedScopes: ["docx:document"], preferences: prefs)
        guard case .authorizationRequired(_, let state, let redirectURI, _, _, _) = req else {
            return XCTFail("Expected authorizationRequired")
        }
        let callbackURL = try XCTUnwrap(URL(string: "\(redirectURI)?code=http_code_1&state=\(state)"))
        let (data, response) = try await URLSession.shared.data(from: callbackURL)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let html = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(html.contains("Feishu Authorization Complete"), html)
        XCTAssertFalse(html.contains("u-access-token-initial"), "Callback HTML must never leak tokens")
        XCTAssertNotNil(store.record(appID: prefs.trimmedAppID, domain: prefs.domain, openID: "ou_owner_oauth"))
    }

    // MARK: - /auth Slash Command DM Privacy & CLI Parsing/Formatting

    @MainActor
    func testAuthSlashCommandDMsOwnerPrivatelyFromGroupChatAndSupportsCallbackPaste() async throws {
        let suite = TestDefaults.name("fugue.tests.oauth.slash.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let mockMessaging = MockFeishuMessaging()
        let transport = MockOAuthTransport()
        let store = FeishuUserOAuthStore(vaultURL: nil)
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            userOAuthTransport: transport,
            userOAuthStore: store,
            modelsProvider: { [] }
        )
        coordinator.userOAuthService.enableLoopbackServer = false

        var prefs = makePreferences()
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)
        coordinator.botOpenID = "ou_bot_1"
        coordinator.botDisplayName = "Bot"

        // Owner triggers `/auth login docx:document` inside a GROUP chat.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_auth_grp",
            messageID: "om_auth_grp",
            rootID: nil,
            parentID: nil,
            chatID: "oc_shared_group",
            chatType: "group",
            senderOpenID: "ou_owner_oauth",
            text: "@Bot /auth login docx:document",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_1", name: "Bot")]
        )))

        // Auth link must be sent privately via DM to owner, NOT leaked into the group!
        let dmPost = mockMessaging.postedCards.first { $0.receiveID == "ou_owner_oauth" && $0.receiveType == "open_id" }
        let dmText = try XCTUnwrap(dmPost.flatMap { String(data: $0.data, encoding: .utf8) })
        XCTAssertTrue(dmText.contains("accounts.feishu.cn/open-apis/authen/v1/authorize"), dmText)

        let groupReplies = mockMessaging.repliedCards.compactMap { String(data: $0.data, encoding: .utf8) }
        XCTAssertFalse(groupReplies.contains { $0.contains("accounts.feishu.cn") }, "Group reply must never leak OAuth URL")

        // Extract state from DM link and paste callback URL back in DM to complete authorization.
        let regex = try NSRegularExpression(pattern: #"state=([0-9a-f]+)"#)
        let ns = dmText as NSString
        let match = try XCTUnwrap(regex.firstMatch(in: dmText, range: NSRange(location: 0, length: ns.length)))
        let state = ns.substring(with: match.range(at: 1))

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_auth_cb",
            messageID: "om_auth_cb",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_owner",
            chatType: "p2p",
            senderOpenID: "ou_owner_oauth",
            text: "http://127.0.0.1:14580/oauth/feishu/callback?code=paste_code&state=\(state)"
        )))

        let saved = store.record(appID: prefs.trimmedAppID, domain: prefs.domain, openID: "ou_owner_oauth")
        XCTAssertEqual(saved?.accessToken, "u-access-token-initial")

        // CLI token retrieval returns the access token cleanly.
        let cliToken = try await coordinator.userOAuthService.handleCLI(
            args: ["auth_action": .string("token"), "scope": .string("docx:document")],
            preferences: prefs
        )
        XCTAssertEqual(cliToken["access_token"] as? String, "u-access-token-initial")
        XCTAssertEqual(ControlCLIFormatter.formatFeishuAuth(cliToken, authAction: "token"), "u-access-token-initial")
    }

    func testCLIFeishuAuthParserAndFormatter() throws {
        let login = try ControlCLIParser.parse(
            ["feishu", "auth", "login", "--scope", "docx:document drive:drive", "--force", "--json"],
            environment: [:]
        )
        XCTAssertEqual(login.request.op, "feishu")
        XCTAssertEqual(login.request.action, "auth")
        XCTAssertEqual(login.request.args?["auth_action"], .string("login"))
        XCTAssertEqual(login.request.args?["scope"], .string("docx:document drive:drive"))
        XCTAssertEqual(login.request.args?["force"], .bool(true))
        XCTAssertTrue(login.json)

        let token = try ControlCLIParser.parse(["feishu", "auth", "token", "--scope", "docx:document"], environment: [:])
        XCTAssertEqual(token.request.args?["auth_action"], .string("token"))
        XCTAssertEqual(token.request.args?["scope"], .string("docx:document"))

        let statusOut = ControlCLIFormatter.formatFeishuAuth(
            [
                "authorized": true,
                "keepalive_enabled": true,
                "redirect_uri": "http://127.0.0.1:14580/oauth/feishu/callback",
                "account": [
                    "user_name": "Dana",
                    "open_id": "ou_1",
                    "granted_scopes_count": 3,
                    "expires_at": "2026-11-27T16:00:00Z"
                ]
            ],
            authAction: "status"
        )
        XCTAssertTrue(statusOut.contains("authorized"), statusOut)
        XCTAssertTrue(statusOut.contains("Dana (ou_1)"), statusOut)
        XCTAssertTrue(statusOut.contains("Scopes: 3"), statusOut)
    }
}
