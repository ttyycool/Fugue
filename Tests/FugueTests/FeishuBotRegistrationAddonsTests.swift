import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

private final class FeishuRegistrationAPIStubProtocol: URLProtocol {
    struct StubResponse {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest, Data?) -> StubResponse)?

    static func install(_ handler: @escaping (URLRequest, Data?) -> StubResponse) -> URLSession {
        lock.lock()
        self.handler = handler
        lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeishuRegistrationAPIStubProtocol.self]
        return URLSession(configuration: config)
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                collected.append(buffer, count: count)
            }
            if !collected.isEmpty {
                bodyData = collected
            }
        }
        let stub = currentHandler(request, bodyData)
        let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class FeishuBotRegistrationAddonsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("FeishuBotRegistrationAddonsTests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)
        defaults.removeTestSuite(named: suiteName)
    }

    override func tearDown() {
        FeishuRegistrationAPIStubProtocol.reset()
        defaults.removeTestSuite(named: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func decodeAddonsQueryValue(_ encoded: String) throws -> [String: Any] {
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        let gzipped = try XCTUnwrap(Data(base64Encoded: base64))
        let plain = try XCTUnwrap(FeishuWebTerminalAssets.gunzip(gzipped))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
    }

    // MARK: - Addons Encoding & URL Decoration

    func testRegistrationAddonsGzipBase64URLRoundTripAndWireFormat() throws {
        let addons = FeishuSetupPlan.defaultRegistrationAddons()
        let encoded = try XCTUnwrap(addons.encodedQueryValue())

        XCTAssertFalse(encoded.isEmpty)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains("/"))
        XCTAssertFalse(encoded.contains("="))

        let decoded = try decodeAddonsQueryValue(encoded)
        let scopes = try XCTUnwrap(decoded["scopes"] as? [String: Any])
        let tenantScopes = try XCTUnwrap(scopes["tenant"] as? [String])
        XCTAssertTrue(tenantScopes.contains(FeishuSetupPlan.selfManageScope))
        XCTAssertTrue(tenantScopes.contains(FeishuSetupPlan.groupAllMessageScope))
        XCTAssertTrue(tenantScopes.contains(FeishuSetupPlan.messageResourceScope))
        XCTAssertTrue(tenantScopes.contains("im:message"))

        let events = try XCTUnwrap(decoded["events"] as? [String: Any])
        let eventItems = try XCTUnwrap(events["items"] as? [String: Any])
        XCTAssertEqual(eventItems["tenant"] as? [String], ["im.message.receive_v1"])

        let callbacks = try XCTUnwrap(decoded["callbacks"] as? [String: Any])
        XCTAssertEqual(callbacks["items"] as? [String], ["card.action.trigger"])

        // Empty addons without preset=false returns nil
        XCTAssertNil(FeishuRegistrationAddons().encodedQueryValue())
    }

    func testDecorateVerificationURIForNewBotAndExistingAppTopUp() throws {
        let raw = "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=ABCD"

        // 1. New bot creation: createOnly=true + appPreset + addons + no clientID
        let createOptions = FeishuRegistrationRequestOptions(
            sourceTag: "fugue",
            appPreset: FeishuRegistrationAppPreset(name: "{user} 的 Fugue", desc: "Fugue bot"),
            addons: FeishuSetupPlan.defaultRegistrationAddons(),
            createOnly: true,
            existingAppID: "cli_should_be_ignored_when_create_only"
        )
        let createURLString = FeishuBotRegistrationFlow.decorateVerificationURI(raw, options: createOptions)
        let createComps = try XCTUnwrap(URLComponents(string: createURLString))
        let createQuery = Dictionary(uniqueKeysWithValues: (createComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(createQuery["from"], "sdk")
        XCTAssertEqual(createQuery["tp"], "sdk")
        XCTAssertEqual(createQuery["source"], "node-sdk/fugue")
        XCTAssertEqual(createQuery["createOnly"], "true")
        XCTAssertNil(createQuery["clientID"])
        XCTAssertEqual(createQuery["name"], "{user} 的 Fugue")
        XCTAssertEqual(createQuery["desc"], "Fugue bot")
        let decodedCreateAddons = try decodeAddonsQueryValue(try XCTUnwrap(createQuery["addons"]))
        let createTenant = try XCTUnwrap((decodedCreateAddons["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertTrue(createTenant.contains("im:message.group_msg"))

        // 2. Existing bot incremental permission top-up: clientID + minimal missing scopes + no createOnly
        let topUpOptions = FeishuRegistrationRequestOptions(
            sourceTag: "fugue",
            appPreset: nil,
            addons: FeishuSetupPlan.defaultRegistrationAddons(
                tenantScopes: ["im:message.group_msg", "im:resource"],
                includeEventsAndCallbacks: false
            ),
            createOnly: false,
            existingAppID: "cli_existing_bot_42"
        )
        let topUpURLString = FeishuBotRegistrationFlow.decorateVerificationURI(raw, options: topUpOptions)
        let topUpComps = try XCTUnwrap(URLComponents(string: topUpURLString))
        let topUpQuery = Dictionary(uniqueKeysWithValues: (topUpComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(topUpQuery["clientID"], "cli_existing_bot_42")
        XCTAssertNil(topUpQuery["createOnly"])
        let decodedTopUpAddons = try decodeAddonsQueryValue(try XCTUnwrap(topUpQuery["addons"]))
        let topUpTenant = try XCTUnwrap((decodedTopUpAddons["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertEqual(topUpTenant, ["im:message.group_msg", "im:resource"])
        XCTAssertNil(decodedTopUpAddons["events"])
        XCTAssertNil(decodedTopUpAddons["callbacks"])
    }

    func testScopeDeepLinkURLAndQRCodeGenerationForLongAddonsURL() throws {
        let feishuLink = FeishuSetupPlan.scopeDeepLinkURL(
            domain: .feishu,
            appID: "cli_123",
            scope: "im:message.group_msg"
        )
        XCTAssertEqual(
            feishuLink.absoluteString,
            "https://open.feishu.cn/app/cli_123/auth?q=im:message.group_msg&op_from=openapi&token_type=tenant"
        )

        let larkLink = FeishuSetupPlan.scopeDeepLinkURL(
            domain: .lark,
            appID: "cli_456",
            scope: "im:resource"
        )
        XCTAssertEqual(
            larkLink.absoluteString,
            "https://open.larksuite.com/app/cli_456/auth?q=im:resource&op_from=openapi&token_type=tenant"
        )

        let fullURL = FeishuBotRegistrationFlow.decorateVerificationURI(
            "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=ABCDEF1234",
            options: FeishuRegistrationRequestOptions(
                sourceTag: "fugue",
                appPreset: FeishuSetupPlan.defaultRegistrationAppPreset,
                addons: FeishuSetupPlan.defaultRegistrationAddons(),
                createOnly: true
            )
        )
        let qrImage = FeishuQRCodeGenerator.generateImage(from: fullURL, dimension: 136)
        XCTAssertNotNil(qrImage)
    }

    // MARK: - OpenAPI Scope Audit & WebSocket Config

    func testIMClientFetchAppScopesAndEnsureWebSocketAppConfig() async throws {
        var patchPayload: [String: Any]?
        var scopesCallCount = 0

        let session = FeishuRegistrationAPIStubProtocol.install { req, bodyData in
            let path = req.url?.path ?? ""
            if path.contains("/tenant_access_token/") {
                let data = try! JSONSerialization.data(withJSONObject: [
                    "code": 0,
                    "tenant_access_token": "tok_scopes_test",
                    "expire": 7200
                ])
                return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: data)
            }
            if path == "/open-apis/application/v6/scopes" {
                scopesCallCount += 1
                if scopesCallCount == 1 {
                    let data = try! JSONSerialization.data(withJSONObject: [
                        "code": 0,
                        "data": [
                            "scopes": [
                                ["scope_name": "im:message", "scope_type": "tenant", "grant_status": 1],
                                ["scope_name": "im:message.group_msg", "scope_type": "tenant", "grant_status": 1],
                                ["scope_name": "im:resource", "scope_type": "tenant", "grant_status": 2],
                                ["scope_name": "contact:user.id:readonly", "scope_type": "user", "grant_status": 1]
                            ]
                        ]
                    ])
                    return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: data)
                }
                let denied = try! JSONSerialization.data(withJSONObject: [
                    "code": 99991672,
                    "msg": "Access denied. One of the following scopes is required: [application:application:self_manage]."
                ])
                return .init(statusCode: 403, headers: ["Content-Type": "application/json"], body: denied)
            }
            if path == "/open-apis/application/v7/applications/cli_ws_1/config", req.httpMethod == "PATCH" {
                if let bodyData {
                    patchPayload = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
                }
                let ok = try! JSONSerialization.data(withJSONObject: ["code": 0, "data": [:]])
                return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: ok)
            }
            return .init(statusCode: 404, headers: [:], body: Data())
        }

        let auth = FeishuAuthClient(session: session)
        let client = FeishuIMClient(auth: auth, session: session)
        let prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_ws_1",
            appSecret: "sec_ws_1",
            targetID: "ou_owner_1",
            receiveIDType: .openID,
            domain: .feishu
        )

        let first = await client.fetchAppScopes(preferences: prefs)
        XCTAssertEqual(
            first,
            .granted(
                tenant: ["im:message", "im:message.group_msg"],
                user: ["contact:user.id:readonly"]
            )
        )

        let second = await client.fetchAppScopes(preferences: prefs)
        XCTAssertEqual(second, .missingSelfManageScope)

        let patched = await client.ensureWebSocketAppConfig(preferences: prefs)
        XCTAssertTrue(patched)
        XCTAssertEqual((patchPayload?["event"] as? [String: Any])?["subscription_type"] as? String, "websocket")
        XCTAssertEqual((patchPayload?["callback"] as? [String: Any])?["callback_type"] as? String, "websocket")
    }

    // MARK: - Coordinator End-to-End Flows

    @MainActor
    func testOneClickBotRegistrationSendsAddonsCreateOnlyAndVerifiesPermissions() async throws {
        let mockMessaging = MockFeishuMessaging()
        // First scope read simulates propagation delay (missing group_msg), second read succeeds with all scopes
        let partialTenant = Set(FeishuSetupPlan.requiredScopes.filter { $0 != FeishuSetupPlan.groupAllMessageScope })
        mockMessaging.appScopesFetchResults = [
            .granted(tenant: partialTenant, user: []),
            .granted(tenant: Set(FeishuSetupPlan.requiredScopes), user: [])
        ]
        mockMessaging.defaultAppScopesFetchResult = .granted(tenant: Set(FeishuSetupPlan.requiredScopes), user: [])

        let mockRegHTTP = MockRegistrationHTTPClient()
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            registrationHTTPClient: mockRegHTTP,
            modelsProvider: { [] }
        )
        coordinator.accountService.permissionPropagationDelayNs = 0

        var capturedVerificationURL: String?
        coordinator.startOneClickBotRegistration(preferredDomain: .feishu)

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if case .waitingForScan(let url, _, _) = coordinator.registrationState, capturedVerificationURL == nil {
                capturedVerificationURL = url
            }
            if case .complete = coordinator.permissionAudit.status,
               mockMessaging.ensureWebSocketConfigCallCount >= 1 {
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        let qrURL = try XCTUnwrap(capturedVerificationURL)
        let comps = try XCTUnwrap(URLComponents(string: qrURL))
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["createOnly"], "true")
        XCTAssertNil(query["clientID"])
        let decodedAddons = try decodeAddonsQueryValue(try XCTUnwrap(query["addons"]))
        let requestedTenant = try XCTUnwrap((decodedAddons["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertTrue(requestedTenant.contains(FeishuSetupPlan.groupAllMessageScope))
        XCTAssertTrue(requestedTenant.contains(FeishuSetupPlan.messageResourceScope))
        XCTAssertTrue(requestedTenant.contains(FeishuSetupPlan.selfManageScope))

        XCTAssertGreaterThanOrEqual(mockMessaging.ensureWebSocketConfigCallCount, 1)
        XCTAssertEqual(coordinator.permissionAudit.status, .complete(grantedCount: FeishuSetupPlan.requiredScopes.count))
        XCTAssertEqual(coordinator.hasGroupAllMessageScope, true)
    }

    @MainActor
    func testExistingBotPermissionAuditAndOneClickIncrementalTopUp() async throws {
        let mockMessaging = MockFeishuMessaging()
        let missing = [FeishuSetupPlan.groupAllMessageScope, FeishuSetupPlan.messageResourceScope]
        let initialGranted = Set(FeishuSetupPlan.requiredScopes.filter { !missing.contains($0) })
        mockMessaging.defaultAppScopesFetchResult = .granted(tenant: initialGranted, user: [])

        let mockRegHTTP = MockRegistrationHTTPClient()
        mockRegHTTP.pollResponses = [
            [
                "client_id": "cli_existing_1",
                "client_secret": "sec_existing_1",
                "user_info": [
                    "open_id": "ou_owner_1",
                    "tenant_brand": "feishu"
                ]
            ]
        ]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            registrationHTTPClient: mockRegHTTP,
            modelsProvider: { [] }
        )
        coordinator.accountService.permissionPropagationDelayNs = 0
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_existing_1",
            appSecret: "sec_existing_1",
            targetID: "ou_owner_1",
            receiveIDType: .openID,
            domain: .feishu,
            ownerOpenID: "ou_owner_1"
        ))

        let auditDeadline = Date().addingTimeInterval(2.0)
        while Date() < auditDeadline {
            if case .missingScopes = coordinator.permissionAudit.status { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(coordinator.permissionAudit.missingScopes, missing)
        XCTAssertEqual(coordinator.hasGroupAllMessageScope, false)

        // Simulate user approving the missing scopes via one-click top-up QR
        mockMessaging.defaultAppScopesFetchResult = .granted(tenant: Set(FeishuSetupPlan.requiredScopes), user: [])
        var topUpURL: String?
        coordinator.startPermissionTopUp()

        let topUpDeadline = Date().addingTimeInterval(4.0)
        while Date() < topUpDeadline {
            if case .waitingForScan(let url, _, _) = coordinator.permissionTopUpState, topUpURL == nil {
                topUpURL = url
            }
            if case .succeeded = coordinator.permissionTopUpState { break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        let capturedURL = try XCTUnwrap(topUpURL)
        let comps = try XCTUnwrap(URLComponents(string: capturedURL))
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["clientID"], "cli_existing_1")
        XCTAssertNil(query["createOnly"])

        let decodedAddons = try decodeAddonsQueryValue(try XCTUnwrap(query["addons"]))
        let requestedTenant = try XCTUnwrap((decodedAddons["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertEqual(requestedTenant, missing, "Incremental top-up should request only missing scopes")

        XCTAssertEqual(coordinator.permissionAudit.status, .complete(grantedCount: FeishuSetupPlan.requiredScopes.count))
        XCTAssertEqual(coordinator.hasGroupAllMessageScope, true)
    }

    @MainActor
    func testPermissionTopUpRejectsMismatchedAppIDWithoutOverwritingBot() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.defaultAppScopesFetchResult = .missingSelfManageScope

        let mockRegHTTP = MockRegistrationHTTPClient()
        mockRegHTTP.pollResponses = [
            [
                "client_id": "cli_wrong_other_app",
                "client_secret": "sec_wrong_secret",
                "user_info": [
                    "open_id": "ou_owner_1",
                    "tenant_brand": "feishu"
                ]
            ]
        ]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            registrationHTTPClient: mockRegHTTP,
            modelsProvider: { [] }
        )
        coordinator.accountService.permissionPropagationDelayNs = 0
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_original_app",
            appSecret: "sec_original_secret",
            targetID: "ou_owner_1",
            receiveIDType: .openID,
            domain: .feishu,
            ownerOpenID: "ou_owner_1"
        ))

        coordinator.startPermissionTopUp()

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if case .failed = coordinator.permissionTopUpState { break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        guard case .failed(let message) = coordinator.permissionTopUpState else {
            return XCTFail("Expected mismatched appID top-up to fail, got \(coordinator.permissionTopUpState)")
        }
        XCTAssertEqual(message, L("Confirmed a different Feishu app. Keeping your current bot unchanged."))
        XCTAssertEqual(coordinator.preferences.trimmedAppID, "cli_original_app")
        XCTAssertEqual(coordinator.preferences.trimmedAppSecret, "sec_original_secret")
    }

    @MainActor
    func testLegacyBotMissingSelfManageScopeInfersMissingAndTopsUpFullScopeSet() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.defaultAppScopesFetchResult = .missingSelfManageScope
        mockMessaging.groupAllMessageScopeToReturn = false

        let mockRegHTTP = MockRegistrationHTTPClient()
        mockRegHTTP.pollResponses = [
            [
                "client_id": "cli_legacy_bot",
                "client_secret": "sec_legacy_bot",
                "user_info": ["open_id": "ou_owner_1", "tenant_brand": "feishu"]
            ]
        ]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            registrationHTTPClient: mockRegHTTP,
            modelsProvider: { [] }
        )
        coordinator.accountService.permissionPropagationDelayNs = 0
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_legacy_bot",
            appSecret: "sec_legacy_bot",
            targetID: "oc_group_legacy",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_owner_1"
        ))

        let auditDeadline = Date().addingTimeInterval(2.0)
        while Date() < auditDeadline {
            if case .needsSelfManageScope = coordinator.permissionAudit.status { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(
            coordinator.permissionAudit.missingScopes,
            [FeishuSetupPlan.selfManageScope, FeishuSetupPlan.groupAllMessageScope]
        )

        var topUpURL: String?
        coordinator.startPermissionTopUp()

        let topUpDeadline = Date().addingTimeInterval(4.0)
        while Date() < topUpDeadline {
            if case .waitingForScan(let url, _, _) = coordinator.permissionTopUpState, topUpURL == nil {
                topUpURL = url
            }
            if case .succeeded = coordinator.permissionTopUpState { break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        let comps = try XCTUnwrap(URLComponents(string: try XCTUnwrap(topUpURL)))
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["clientID"], "cli_legacy_bot")
        let decodedAddons = try decodeAddonsQueryValue(try XCTUnwrap(query["addons"]))
        let requestedTenant = try XCTUnwrap((decodedAddons["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertEqual(requestedTenant, FeishuSetupPlan.requiredScopes)
    }
}
