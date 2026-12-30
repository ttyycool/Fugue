import CryptoKit
import Darwin
import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import os

// MARK: - Feishu User OAuth Transport Protocol & HTTP Implementation

struct FeishuOAuthTokenResponse: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var tokenType: String
    var expiresIn: TimeInterval
    var refreshExpiresIn: TimeInterval?
    var scope: String
}

struct FeishuOAuthUserInfo: Equatable, Sendable {
    var openID: String
    var name: String?
}

enum FeishuUserOAuthError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case missingOwnerOpenID
    case notAuthorized
    case missingScopes([String])
    case invalidState
    case stateExpired
    case tokenExchangeFailed(String)
    case userInfoFailed(String)
    case revokedDuringFlow
    case scopeDowngrade([String])

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return L("Feishu App ID and App Secret are required.")
        case .missingOwnerOpenID:
            return L("No paired Feishu owner Open ID is known yet. Send a DM to the bot or pass --open-id.")
        case .notAuthorized:
            return L("No valid Feishu user OAuth token is available. Authorize via /auth login or fugue feishu auth login.")
        case .missingScopes(let scopes):
            return L(format: "Stored Feishu user OAuth token is missing required scope(s): %@", scopes.joined(separator: " "))
        case .invalidState:
            return L("OAuth callback state does not match any pending authorization.")
        case .stateExpired:
            return L("OAuth authorization link has expired. Please start a new authorization.")
        case .tokenExchangeFailed(let detail):
            return L(format: "Feishu OAuth token request failed: %@", detail)
        case .userInfoFailed(let detail):
            return L(format: "Could not verify the authorizing Feishu user: %@", detail)
        case .revokedDuringFlow:
            return L("Authorization was revoked while in progress; token was not saved.")
        case .scopeDowngrade(let dropped):
            return L(format: "Refused to save new token because it would drop existing scope(s): %@", dropped.joined(separator: " "))
        }
    }
}

protocol FeishuUserOAuthTransport: Sendable {
    func exchangeAuthorizationCode(
        code: String,
        redirectURI: String,
        codeVerifier: String?,
        appID: String,
        appSecret: String,
        domain: FeishuBridgeDomain
    ) async throws -> FeishuOAuthTokenResponse

    func refreshAccessToken(
        refreshToken: String,
        appID: String,
        appSecret: String,
        domain: FeishuBridgeDomain
    ) async throws -> FeishuOAuthTokenResponse

    func fetchUserInfo(
        accessToken: String,
        domain: FeishuBridgeDomain
    ) async throws -> FeishuOAuthUserInfo
}

final class FeishuUserOAuthHTTPTransport: FeishuUserOAuthTransport, Sendable {
    static let shared = FeishuUserOAuthHTTPTransport()
    private let session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? FeishuURLSessions.sharedHTTP
    }

    func exchangeAuthorizationCode(
        code: String,
        redirectURI: String,
        codeVerifier: String?,
        appID: String,
        appSecret: String,
        domain: FeishuBridgeDomain
    ) async throws -> FeishuOAuthTokenResponse {
        let url = try FeishuEndpoint.url(domain: domain, path: "/open-apis/authen/v2/oauth/token")
        var payload: [String: Any] = [
            "grant_type": "authorization_code",
            "code": code,
            "client_id": appID,
            "client_secret": appSecret,
            "redirect_uri": redirectURI,
        ]
        if let codeVerifier, !codeVerifier.isEmpty {
            payload["code_verifier"] = codeVerifier
        }
        return try await postTokenRequest(url: url, payload: payload)
    }

    func refreshAccessToken(
        refreshToken: String,
        appID: String,
        appSecret: String,
        domain: FeishuBridgeDomain
    ) async throws -> FeishuOAuthTokenResponse {
        let url = try FeishuEndpoint.url(domain: domain, path: "/open-apis/authen/v2/oauth/token")
        let payload: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": appID,
            "client_secret": appSecret,
        ]
        return try await postTokenRequest(url: url, payload: payload)
    }

    func fetchUserInfo(accessToken: String, domain: FeishuBridgeDomain) async throws -> FeishuOAuthUserInfo {
        let url = try FeishuEndpoint.url(domain: domain, path: "/open-apis/authen/v1/user_info")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw FeishuUserOAuthError.userInfoFailed("HTTP \(status)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FeishuUserOAuthError.userInfoFailed("Invalid JSON")
        }
        let code = (json["code"] as? Int) ?? -1
        guard code == 0,
              let dataObj = json["data"] as? [String: Any],
              let openID = (dataObj["open_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              openID.hasPrefix("ou_") else {
            let msg = (json["msg"] as? String) ?? "code \(code)"
            throw FeishuUserOAuthError.userInfoFailed(msg)
        }
        let name = (dataObj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return FeishuOAuthUserInfo(openID: openID, name: name?.isEmpty == false ? name : nil)
    }

    private func postTokenRequest(url: URL, payload: [String: Any]) async throws -> FeishuOAuthTokenResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let err = json["error"] as? String, !err.isEmpty {
            let desc = (json["error_description"] as? String) ?? err
            throw FeishuUserOAuthError.tokenExchangeFailed(desc)
        }
        guard (200..<300).contains(status) else {
            let msg = (json["msg"] as? String) ?? "HTTP \(status)"
            throw FeishuUserOAuthError.tokenExchangeFailed(msg)
        }
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            let msg = (json["msg"] as? String) ?? "Missing access_token"
            throw FeishuUserOAuthError.tokenExchangeFailed(msg)
        }
        let refreshToken = (json["refresh_token"] as? String) ?? ""
        let tokenType = (json["token_type"] as? String) ?? "Bearer"
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 7200
        let refreshExpiresRaw = (json["refresh_token_expires_in"] as? NSNumber)?.doubleValue
        let refreshExpiresIn = (refreshExpiresRaw ?? 0) > 0 ? refreshExpiresRaw : nil
        let scope = (json["scope"] as? String) ?? ""
        return FeishuOAuthTokenResponse(
            accessToken: accessToken,
            refreshToken: refreshToken,
            tokenType: tokenType,
            expiresIn: max(60, expiresIn),
            refreshExpiresIn: refreshExpiresIn,
            scope: scope
        )
    }
}

// MARK: - On-Demand Loopback OAuth Callback Listener (`127.0.0.1`)

final class FeishuOAuthLoopbackServer: @unchecked Sendable {
    static let callbackPath = "/oauth/feishu/callback"

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "fugue.feishu.oauth-loopback", qos: .utility)
    private(set) var boundPort: UInt16 = 0
    private var callbackHandler: (@Sendable (String) async -> (ok: Bool, message: String))?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listenFD >= 0
    }

    @discardableResult
    func start(
        port requestedPort: UInt16,
        onCallback: @escaping @Sendable (String) async -> (ok: Bool, message: String)
    ) -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        if listenFD >= 0, (requestedPort == 0 || boundPort == requestedPort) {
            callbackHandler = onCallback
            return boundPort
        }
        stopLocked()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return nil
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &actualLen)
            }
        }
        let actualPort = UInt16(bigEndian: actualAddr.sin_port)

        listenFD = fd
        boundPort = actualPort
        callbackHandler = onCallback

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptConnection()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = source
        source.resume()
        return actualPort
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        if let source = acceptSource {
            acceptSource = nil
            listenFD = -1
            boundPort = 0
            callbackHandler = nil
            source.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
            boundPort = 0
            callbackHandler = nil
        }
    }

    private func acceptConnection() {
        let fd: Int32
        let handler: (@Sendable (String) async -> (ok: Bool, message: String))?
        let port: UInt16
        lock.lock()
        fd = listenFD
        handler = callbackHandler
        port = boundPort
        lock.unlock()
        guard fd >= 0 else { return }

        var clientAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &len)
            }
        }
        guard clientFD >= 0 else { return }

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard count > 0 else {
            Darwin.close(clientFD)
            return
        }
        let rawRequest = String(decoding: buffer.prefix(count), as: UTF8.self)
        let firstLine = rawRequest.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let targetPath = parts.count >= 2 ? String(parts[1]) : "/"

        guard targetPath.hasPrefix(Self.callbackPath), let handler else {
            Self.writeHTMLResponse(clientFD, status: "404 Not Found", title: "Not Found", message: "Invalid Feishu OAuth callback path.")
            Darwin.close(clientFD)
            return
        }

        let fullURL = "http://127.0.0.1:\(port)\(targetPath)"
        Task {
            let outcome = await handler(fullURL)
            let status = outcome.ok ? "200 OK" : "400 Bad Request"
            let title = outcome.ok ? "Feishu Authorization Complete" : "Feishu Authorization Failed"
            Self.writeHTMLResponse(clientFD, status: status, title: title, message: outcome.message)
            Darwin.close(clientFD)
        }
    }

    private static func writeHTMLResponse(_ fd: Int32, status: String, title: String, message: String) {
        let escapedTitle = escapeHTML(title)
        let escapedMsg = escapeHTML(message)
        let html = """
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><title>\(escapedTitle)</title>
        <style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;max-width:520px;margin:64px auto;padding:0 20px;color:#1c1f24;}
        h2{font-size:20px;margin-bottom:12px;}p{line-height:1.6;color:#4b5563;white-space:pre-line;}</style></head>
        <body><h2>\(escapedTitle)</h2><p>\(escapedMsg)</p><p>You can close this tab and return to Fugue.</p></body>
        </html>
        """
        let bodyData = Data(html.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(bodyData)
        full.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    deinit {
        stop()
    }
}

// MARK: - Feishu User OAuth Service (Reuse-First, Scope Union, Keepalive)

@MainActor
final class FeishuUserOAuthService {
    static let defaultScopes: [String] = ["im:message:readonly", "offline_access"]
    static let pendingTTLSeconds: TimeInterval = 300
    static let keepaliveIntervalSeconds: TimeInterval = 6 * 3600

    struct PendingAuthorization: Equatable, Sendable {
        var state: String
        var codeVerifier: String
        var redirectURI: String
        var appID: String
        var appSecret: String
        var domain: FeishuBridgeDomain
        var requesterOpenID: String
        var authEpoch: UInt64
        var requestedScopes: [String]
        var createdAt: Date
        var expiresAt: Date
    }

    enum EnsureResult: Equatable, Sendable {
        case reused(FeishuUserOAuthRecord)
        case refreshed(FeishuUserOAuthRecord)
        case authorizationRequired(
            authURL: String,
            state: String,
            redirectURI: String,
            requestedScopes: [String],
            missingScopes: [String],
            expiresAt: Date
        )
    }

    struct CallbackOutcome: Equatable, Sendable {
        var ok: Bool
        var message: String
        var record: FeishuUserOAuthRecord?
        var warning: String?
    }

    let store: FeishuUserOAuthStore
    private let transport: FeishuUserOAuthTransport
    let loopbackServer: FeishuOAuthLoopbackServer
    private var pendingByState: [String: PendingAuthorization] = [:]
    private var keepaliveTimer: Timer?
    var enableLoopbackServer: Bool = true
    var now: () -> Date = Date.init
    var onRecordsChanged: (@MainActor () -> Void)?

    init(
        store: FeishuUserOAuthStore = FeishuUserOAuthStore(),
        transport: FeishuUserOAuthTransport = FeishuUserOAuthHTTPTransport.shared,
        loopbackServer: FeishuOAuthLoopbackServer = FeishuOAuthLoopbackServer()
    ) {
        self.store = store
        self.transport = transport
        self.loopbackServer = loopbackServer
    }

    nonisolated static func accountsBase(for domain: FeishuBridgeDomain) -> String {
        switch domain {
        case .feishu: return "https://accounts.feishu.cn"
        case .lark: return "https://accounts.larksuite.com"
        }
    }

    nonisolated static func redirectURI(port: Int) -> String {
        let effectivePort = clampedPort(port)
        return "http://127.0.0.1:\(effectivePort)\(FeishuOAuthLoopbackServer.callbackPath)"
    }

    nonisolated static func clampedPort(_ raw: Int) -> Int {
        if raw == 0 { return 14580 }
        return min(65535, max(1024, raw))
    }

    nonisolated static func parseScopeList(_ raw: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        for part in raw.components(separatedBy: separators) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    nonisolated static func isCallbackURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://127.0.0.1"),
              trimmed.contains("code="),
              trimmed.contains("state=") else {
            return false
        }
        return true
    }

    // MARK: - Reuse-First Authorization Check

    /// Checks whether an existing valid or refreshable token already covers `requestedScopes`.
    /// Only generates a new OAuth authorization URL when no valid token exists, scopes are missing,
    /// or `forceReauth` is explicitly requested.
    func ensureAuthorized(
        requestedScopes rawScopes: [String] = [],
        openID explicitOpenID: String? = nil,
        preferences: FeishuBridgePreferences,
        forceReauth: Bool = false
    ) async throws -> EnsureResult {
        guard preferences.hasCredentials else {
            throw FeishuUserOAuthError.notConfigured
        }
        let openID = resolvedOpenID(explicit: explicitOpenID, preferences: preferences)
        guard !openID.isEmpty else {
            throw FeishuUserOAuthError.missingOwnerOpenID
        }

        let appID = preferences.trimmedAppID
        let appSecret = preferences.trimmedAppSecret
        let domain = preferences.domain
        let normalizedRequested = normalizeScopes(rawScopes)
        let current = now()

        let existing = store.record(appID: appID, domain: domain, openID: openID)
        try checkOrdinaryScopes(normalizedRequested + (existing?.grantedScopes ?? []))
        let missingScopes: [String]
        if let existing {
            missingScopes = normalizedRequested.filter { !existing.grantedScopeSet.contains($0) }
        } else {
            missingScopes = normalizedRequested
        }

        if !forceReauth, let existing, missingScopes.isEmpty {
            if existing.isAccessTokenValid(at: current) {
                return .reused(existing)
            }
            if existing.isRefreshable(at: current) {
                if let refreshed = try? await refreshRecord(existing, appSecret: appSecret),
                   normalizedRequested.allSatisfy({ refreshed.grantedScopeSet.contains($0) }) {
                    return .refreshed(refreshed)
                }
            }
        }

        // Union existing granted scopes + default scopes + requested scopes + offline_access (monotonic, never downgrades).
        var unionSet = Set(Self.defaultScopes)
        if let existing {
            unionSet.formUnion(existing.grantedScopeSet)
        }
        unionSet.formUnion(normalizedRequested)
        unionSet.insert("offline_access")
        let scopeList = unionSet.sorted()

        let port = Self.clampedPort(preferences.userOAuthCallbackPort)
        let redirectURI = startLoopbackIfNeeded(port: port)

        let state = Self.randomHex(byteCount: 32)
        let codeVerifier = Self.randomBase64URL(byteCount: 32)
        let codeChallenge = Self.pkceChallengeS256(verifier: codeVerifier)
        let authEpoch = store.authEpoch(appID: appID, openID: openID)

        let createdAt = now()
        let expiresAt = createdAt.addingTimeInterval(Self.pendingTTLSeconds)
        let pending = PendingAuthorization(
            state: state,
            codeVerifier: codeVerifier,
            redirectURI: redirectURI,
            appID: appID,
            appSecret: appSecret,
            domain: domain,
            requesterOpenID: openID,
            authEpoch: authEpoch,
            requestedScopes: scopeList,
            createdAt: createdAt,
            expiresAt: expiresAt
        )
        pruneExpiredPending()
        pendingByState[state] = pending

        var components = URLComponents(string: "\(Self.accountsBase(for: domain))/open-apis/authen/v1/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: appID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopeList.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let authURL = components.url?.absoluteString else {
            throw FeishuUserOAuthError.tokenExchangeFailed("Failed to build authorize URL")
        }
        return .authorizationRequired(
            authURL: authURL,
            state: state,
            redirectURI: redirectURI,
            requestedScopes: scopeList,
            missingScopes: missingScopes,
            expiresAt: expiresAt
        )
    }

    // MARK: - Token Resolution & Refresh

    private func checkOrdinaryScopes(_ scopes: [String]) throws {
        if normalizeScopes(scopes).contains(where: { ["im:message.send_as_user", "im:message:send_as_user"].contains($0) }) {
            throw LocalControlFailure("Use fugue feishu user-send auth login for personal sending.", code: .permissionDenied)
        }
    }

    func resolveAccessToken(
        openID explicitOpenID: String? = nil,
        requiredScopes rawScopes: [String] = [],
        preferences: FeishuBridgePreferences
    ) async throws -> FeishuUserOAuthRecord {
        guard preferences.hasCredentials else {
            throw FeishuUserOAuthError.notConfigured
        }
        let openID = resolvedOpenID(explicit: explicitOpenID, preferences: preferences)
        guard !openID.isEmpty else {
            throw FeishuUserOAuthError.missingOwnerOpenID
        }
        guard let existing = store.record(appID: preferences.trimmedAppID, domain: preferences.domain, openID: openID) else {
            throw FeishuUserOAuthError.notAuthorized
        }
        let required = normalizeScopes(rawScopes)
        try checkOrdinaryScopes(required + existing.grantedScopes)
        let missing = required.filter { !existing.grantedScopeSet.contains($0) }
        if !missing.isEmpty {
            throw FeishuUserOAuthError.missingScopes(missing)
        }
        let current = now()
        if existing.isAccessTokenValid(at: current) {
            return existing
        }
        guard existing.isRefreshable(at: current) else {
            throw FeishuUserOAuthError.notAuthorized
        }
        let refreshed = try await refreshRecord(existing, appSecret: preferences.trimmedAppSecret)
        try checkOrdinaryScopes(refreshed.grantedScopes)
        let postMissing = required.filter { !refreshed.grantedScopeSet.contains($0) }
        if !postMissing.isEmpty {
            throw FeishuUserOAuthError.missingScopes(postMissing)
        }
        return refreshed
    }

    func refreshRecord(_ existing: FeishuUserOAuthRecord, appSecret: String) async throws -> FeishuUserOAuthRecord {
        guard !existing.refreshToken.isEmpty else {
            throw FeishuUserOAuthError.notAuthorized
        }
        let epoch = store.authEpoch(appID: existing.appID, openID: existing.openID)
        let resp = try await transport.refreshAccessToken(
            refreshToken: existing.refreshToken,
            appID: existing.appID,
            appSecret: appSecret,
            domain: existing.domain
        )
        let timestamp = now()
        let nextScopes = Self.parseScopeList(resp.scope)
        try checkOrdinaryScopes(existing.grantedScopes + nextScopes)
        let updated = FeishuUserOAuthRecord(
            appID: existing.appID,
            domain: existing.domain,
            openID: existing.openID,
            userName: existing.userName,
            accessToken: resp.accessToken,
            refreshToken: resp.refreshToken.isEmpty ? existing.refreshToken : resp.refreshToken,
            tokenType: resp.tokenType,
            expiresAt: timestamp.addingTimeInterval(resp.expiresIn),
            refreshExpiresAt: resp.refreshExpiresIn.map { timestamp.addingTimeInterval($0) } ?? existing.refreshExpiresAt,
            grantedScopes: nextScopes.isEmpty ? existing.grantedScopes : nextScopes,
            updatedAt: timestamp
        )
        switch store.saveRecord(updated, expectedEpoch: epoch, expectedPrevious: existing, allowScopeNarrowing: true) {
        case .saved(let saved):
            onRecordsChanged?()
            return saved
        case .superseded(let newer):
            return newer
        case .revoked:
            throw FeishuUserOAuthError.revokedDuringFlow
        case .scopeDowngrade(let dropped):
            throw FeishuUserOAuthError.scopeDowngrade(dropped)
        }
    }

    // MARK: - Callback Completion

    func handleCallbackURL(_ rawURL: String) async -> CallbackOutcome {
        guard let components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let items = components.queryItems else {
            return CallbackOutcome(ok: false, message: FeishuUserOAuthError.invalidState.localizedDescription)
        }
        let code = items.first(where: { $0.name == "code" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let state = items.first(where: { $0.name == "state" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !code.isEmpty, !state.isEmpty else {
            return CallbackOutcome(ok: false, message: FeishuUserOAuthError.invalidState.localizedDescription)
        }
        guard let pending = pendingByState.removeValue(forKey: state) else {
            return CallbackOutcome(ok: false, message: FeishuUserOAuthError.invalidState.localizedDescription)
        }
        if pendingByState.isEmpty {
            loopbackServer.stop()
        }
        guard now() <= pending.expiresAt else {
            return CallbackOutcome(ok: false, message: FeishuUserOAuthError.stateExpired.localizedDescription)
        }

        do {
            let tokenResp = try await transport.exchangeAuthorizationCode(
                code: code,
                redirectURI: pending.redirectURI,
                codeVerifier: pending.codeVerifier,
                appID: pending.appID,
                appSecret: pending.appSecret,
                domain: pending.domain
            )
            let userInfo = try await transport.fetchUserInfo(
                accessToken: tokenResp.accessToken,
                domain: pending.domain
            )
            let timestamp = now()
            let grantedScopes = Self.parseScopeList(tokenResp.scope)
            try checkOrdinaryScopes(grantedScopes)
            let record = FeishuUserOAuthRecord(
                appID: pending.appID,
                domain: pending.domain,
                openID: userInfo.openID,
                userName: userInfo.name,
                accessToken: tokenResp.accessToken,
                refreshToken: tokenResp.refreshToken,
                tokenType: tokenResp.tokenType,
                expiresAt: timestamp.addingTimeInterval(tokenResp.expiresIn),
                refreshExpiresAt: tokenResp.refreshExpiresIn.map { timestamp.addingTimeInterval($0) },
                grantedScopes: grantedScopes,
                updatedAt: timestamp
            )

            let sameUser = userInfo.openID == pending.requesterOpenID
            let effectiveEpoch = sameUser
                ? pending.authEpoch
                : store.authEpoch(appID: pending.appID, openID: userInfo.openID)

            switch store.saveRecord(record, expectedEpoch: effectiveEpoch, allowScopeNarrowing: false) {
            case .saved(let saved):
                onRecordsChanged?()
                let grantedSet = saved.grantedScopeSet
                let missing = pending.requestedScopes.filter { !grantedSet.contains($0) }
                var warnings: [String] = []
                if !sameUser {
                    warnings.append(L("Authorized account differs from the requesting user; saved under the actual authorizing account."))
                }
                if !missing.isEmpty {
                    warnings.append(L(format: "Feishu did not grant requested scope(s): %@", missing.joined(separator: " ")))
                }
                let displayName = saved.userName ?? saved.openID
                let msg = L(format: "Authorized Feishu user OAuth for %@ (%d scopes).", displayName, saved.grantedScopes.count)
                return CallbackOutcome(
                    ok: true,
                    message: msg,
                    record: saved,
                    warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n")
                )
            case .revoked:
                return CallbackOutcome(ok: false, message: FeishuUserOAuthError.revokedDuringFlow.localizedDescription)
            case .scopeDowngrade(let dropped):
                return CallbackOutcome(ok: false, message: FeishuUserOAuthError.scopeDowngrade(dropped).localizedDescription)
            case .superseded(let newer):
                return CallbackOutcome(ok: true, message: L("Authorization already updated."), record: newer)
            }
        } catch {
            return CallbackOutcome(ok: false, message: error.localizedDescription)
        }
    }

    @discardableResult
    func revoke(openID explicitOpenID: String? = nil, preferences: FeishuBridgePreferences) -> Bool {
        let openID = resolvedOpenID(explicit: explicitOpenID, preferences: preferences)
        guard !preferences.trimmedAppID.isEmpty, !openID.isEmpty else { return false }
        let removed = store.revoke(appID: preferences.trimmedAppID, domain: preferences.domain, openID: openID)
        pendingByState = pendingByState.filter { $0.value.requesterOpenID != openID || $0.value.appID != preferences.trimmedAppID }
        if pendingByState.isEmpty {
            loopbackServer.stop()
        }
        onRecordsChanged?()
        return removed
    }

    // MARK: - Proactive Keepalive

    func startKeepaliveTimer(preferencesProvider: @escaping @MainActor () -> FeishuBridgePreferences) {
        stopKeepaliveTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.keepaliveIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runKeepalivePass(preferences: preferencesProvider())
            }
        }
        timer.tolerance = 300
        keepaliveTimer = timer
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runKeepalivePass(preferences: preferencesProvider())
        }
    }

    func stopKeepaliveTimer() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
    }

    func stopAll() {
        stopKeepaliveTimer()
        loopbackServer.stop()
        pendingByState.removeAll()
    }

    @discardableResult
    func runKeepalivePass(preferences: FeishuBridgePreferences) async -> Int {
        // Always on while the bot is configured and enabled (it was a setting, now fixed).
        guard preferences.enabled, preferences.hasCredentials else {
            return 0
        }
        let current = now()
        let records = store.listRecords(appID: preferences.trimmedAppID, domain: preferences.domain)
        var refreshedCount = 0
        for rec in records where rec.needsKeepaliveRefresh(at: current) {
            if (try? await refreshRecord(rec, appSecret: preferences.trimmedAppSecret)) != nil {
                refreshedCount += 1
            }
        }
        return refreshedCount
    }

    // MARK: - Local Control CLI Dispatch (`fugue feishu auth ...`)

    func handleCLI(
        args: [String: ConfigurationValue],
        preferences: FeishuBridgePreferences
    ) async throws -> [String: Any] {
        let action: String
        if case .string(let s) = args["auth_action"] {
            action = s.lowercased()
        } else {
            action = "status"
        }
        let openIDArg: String? = {
            if case .string(let s) = args["open_id"], !s.isEmpty { return s }
            return nil
        }()
        let scopeRaw: String = {
            if case .string(let s) = args["scope"] { return s }
            return ""
        }()
        let forceReauth: Bool = {
            if case .bool(let b) = args["force"] { return b }
            return false
        }()
        let callbackURLArg: String? = {
            if case .string(let s) = args["callback_url"], !s.isEmpty { return s }
            return nil
        }()

        switch action {
        case "status":
            let appID = preferences.trimmedAppID
            let current = now()
            let resolved = resolvedOpenID(explicit: openIDArg, preferences: preferences)
            let records = store.listRecords(appID: appID, domain: preferences.domain)
            let targetRecord = resolved.isEmpty ? records.first : store.record(appID: appID, domain: preferences.domain, openID: resolved)
            var out: [String: Any] = [
                "authorized": targetRecord.map { $0.isAccessTokenValid(at: current) || $0.isRefreshable(at: current) } ?? false,
                // Always on; the field stays for the CLI, which prints it.
                "keepalive_enabled": true,
                "redirect_uri": Self.redirectURI(port: preferences.userOAuthCallbackPort),
                "authorized_users_count": records.count,
                "users": records.map { $0.redactedSummary(at: current) },
            ]
            if let targetRecord {
                out["account"] = targetRecord.redactedSummary(at: current)
            }
            return out

        case "login", "request":
            let requested = Self.parseScopeList(scopeRaw)
            let result = try await ensureAuthorized(
                requestedScopes: requested,
                openID: openIDArg,
                preferences: preferences,
                forceReauth: forceReauth
            )
            switch result {
            case .reused(let rec):
                return [
                    "status": "reused",
                    "authorized": true,
                    "account": rec.redactedSummary(at: now()),
                ]
            case .refreshed(let rec):
                return [
                    "status": "refreshed",
                    "authorized": true,
                    "account": rec.redactedSummary(at: now()),
                ]
            case .authorizationRequired(let authURL, _, let redirectURI, let reqScopes, let missingScopes, let expiresAt):
                let iso = ISO8601DateFormatter()
                return [
                    "status": "authorization_required",
                    "authorized": false,
                    "auth_url": authURL,
                    "redirect_uri": redirectURI,
                    "requested_scopes": reqScopes,
                    "missing_scopes": missingScopes,
                    "expires_at": iso.string(from: expiresAt),
                ]
            }

        case "callback":
            guard let callbackURLArg else {
                throw LocalControlFailure("Provide the OAuth callback URL", code: .badRequest)
            }
            let outcome = await handleCallbackURL(callbackURLArg)
            guard outcome.ok else {
                throw LocalControlFailure(outcome.message, code: .badRequest)
            }
            var out: [String: Any] = [
                "status": "authorized",
                "message": outcome.message,
            ]
            if let warning = outcome.warning { out["warning"] = warning }
            if let rec = outcome.record { out["account"] = rec.redactedSummary(at: now()) }
            return out

        case "refresh":
            guard preferences.hasCredentials else {
                throw LocalControlFailure(FeishuUserOAuthError.notConfigured.localizedDescription, code: .permissionDenied)
            }
            let openID = resolvedOpenID(explicit: openIDArg, preferences: preferences)
            guard let existing = store.record(appID: preferences.trimmedAppID, domain: preferences.domain, openID: openID) else {
                throw LocalControlFailure(FeishuUserOAuthError.notAuthorized.localizedDescription, code: .notFound)
            }
            let updated = try await refreshRecord(existing, appSecret: preferences.trimmedAppSecret)
            return [
                "status": "refreshed",
                "authorized": true,
                "account": updated.redactedSummary(at: now()),
            ]

        case "revoke":
            let removed = revoke(openID: openIDArg, preferences: preferences)
            return [
                "status": removed ? "revoked" : "not_found",
                "revoked": removed,
            ]

        case "token":
            let required = Self.parseScopeList(scopeRaw)
            let rec = try await resolveAccessToken(
                openID: openIDArg,
                requiredScopes: required,
                preferences: preferences
            )
            let iso = ISO8601DateFormatter()
            return [
                "access_token": rec.accessToken,
                "token_type": rec.tokenType,
                "open_id": rec.openID,
                "expires_at": iso.string(from: rec.expiresAt),
                "granted_scopes": rec.grantedScopes.sorted(),
            ]

        default:
            throw LocalControlFailure("Use fugue feishu auth status|login|request|refresh|revoke|token|callback", code: .badRequest)
        }
    }

    // MARK: - Helpers

    func resolvedOpenID(explicit: String?, preferences: FeishuBridgePreferences) -> String {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if !preferences.trimmedOwnerOpenID.isEmpty {
            return preferences.trimmedOwnerOpenID
        }
        if preferences.effectiveReceiveIDType == .openID && !preferences.trimmedTargetID.isEmpty {
            return preferences.trimmedTargetID
        }
        return ""
    }

    private func startLoopbackIfNeeded(port: Int) -> String {
        guard enableLoopbackServer else {
            return Self.redirectURI(port: port)
        }
        if let bound = loopbackServer.start(port: UInt16(port), onCallback: { [weak self] url in
            guard let self else { return (false, "Fugue is closing") }
            let outcome = await self.handleCallbackURL(url)
            let text = outcome.warning.map { "\(outcome.message)\n\($0)" } ?? outcome.message
            return (outcome.ok, text)
        }) {
            return "http://127.0.0.1:\(bound)\(FeishuOAuthLoopbackServer.callbackPath)"
        }
        return Self.redirectURI(port: port)
    }

    private func pruneExpiredPending() {
        let current = now()
        pendingByState = pendingByState.filter { $0.value.expiresAt > current }
    }

    private func normalizeScopes(_ scopes: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for s in scopes {
            for item in Self.parseScopeList(s) where seen.insert(item).inserted {
                out.append(item)
            }
        }
        return out
    }

    private static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    static func pkceChallengeS256(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
