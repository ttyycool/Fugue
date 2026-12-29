import CryptoKit
import CTerminal
import Darwin
import Foundation
import Security

extension FeishuWebTerminalServer {
    // MARK: - Helpers & Security Primitives

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let lhsUTF8 = lhs.utf8
        let rhsUTF8 = rhs.utf8
        guard lhsUTF8.count == rhsUTF8.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhsUTF8, rhsUTF8) {
            diff |= a ^ b
        }
        return diff == 0
    }

    static func isValidOrigin(_ origin: String, headers: [String: String], trustForwardedHost: Bool) -> Bool {
        guard let parsed = URLComponents(string: origin),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let rawOriginHost = parsed.host?.lowercased(),
              !rawOriginHost.isEmpty else {
            return false
        }
        var hosts: [String] = []
        if let host = headers["host"]?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty {
            hosts.append(host)
        }
        if trustForwardedHost,
           let forwarded = headers["x-forwarded-host"]?
               .split(separator: ",")
               .first?
               .trimmingCharacters(in: .whitespaces)
               .lowercased(),
           !forwarded.isEmpty {
            hosts.append(forwarded)
        }
        guard !hosts.isEmpty else { return false }

        let originHost = (rawOriginHost.contains(":") && !rawOriginHost.hasPrefix("["))
            ? "[\(rawOriginHost)]"
            : rawOriginHost
        let defaultPort = (scheme == "https") ? 443 : 80
        let effectivePort = parsed.port ?? defaultPort
        var accepted: Set<String> = ["\(originHost):\(effectivePort)"]
        if parsed.port == nil || parsed.port == defaultPort {
            accepted.insert(originHost)
        }
        return hosts.contains(where: { accepted.contains($0) })
    }

    static func isForwardedHTTPS(headers: [String: String], trustForwardedProto: Bool) -> Bool {
        guard trustForwardedProto,
              let proto = headers["x-forwarded-proto"]?
                  .split(separator: ",")
                  .first?
                  .trimmingCharacters(in: .whitespaces)
                  .lowercased() else {
            return false
        }
        return proto == "https"
    }

    static func isLoopbackPeer(_ fd: Int32) -> Bool {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getpeername(fd, $0, &length)
            }
        }
        guard rc == 0 else { return false }
        switch Int32(storage.ss_family) {
        case AF_INET:
            var sin = sockaddr_in()
            memcpy(&sin, &storage, MemoryLayout<sockaddr_in>.size)
            let addr = UInt32(bigEndian: sin.sin_addr.s_addr)
            return (addr & 0xFF00_0000) == 0x7F00_0000
        case AF_INET6:
            var sin6 = sockaddr_in6()
            memcpy(&sin6, &storage, MemoryLayout<sockaddr_in6>.size)
            let bytes: [UInt8] = withUnsafeBytes(of: &sin6.sin6_addr) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isV6Loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMappedV4Loopback = bytes.prefix(10).allSatisfy { $0 == 0 }
                && bytes[10] == 0xFF && bytes[11] == 0xFF && bytes[12] == 127
            return isV6Loopback || isMappedV4Loopback
        default:
            return false
        }
    }

    // MARK: - Permanent Web Shell session tokens

    /// A permanent Web Shell session token is `<nonce>.<issuedAt>.<mac>`, where `mac` is an
    /// HMAC-SHA256 keyed by the permanent access token. The token carries its own proof, so a
    /// browser's session outlives an app restart (which empties `grants`), while rotating the
    /// permanent token or turning Web Shell off changes or removes the key and rejects every one.
    static func makePermanentSessionToken(permanentToken: String, issuedAt: Date) -> String {
        let nonce = String(generateSecureToken().prefix(32))
        let seconds = String(Int64(issuedAt.timeIntervalSince1970.rounded(.down)))
        return "\(nonce).\(seconds).\(permanentSessionMAC(permanentToken: permanentToken, nonce: nonce, issuedAt: seconds))"
    }

    /// When `candidate` was issued, if the permanent token signed it and it has not expired.
    static func verifiedPermanentSessionIssueDate(_ candidate: String, permanentToken: String, now: Date) -> Date? {
        guard !permanentToken.isEmpty, candidate.utf8.count <= 128 else { return nil }
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let nonce = String(parts[0]), seconds = String(parts[1]), mac = String(parts[2])
        guard nonce.utf8.count == 32, nonce.utf8.allSatisfy(isLowercaseHexDigit),
              (1...12).contains(seconds.utf8.count), seconds.utf8.allSatisfy({ (48...57).contains($0) }),
              let issuedSeconds = Int64(seconds),
              mac.utf8.count == 64,
              constantTimeEqual(mac, permanentSessionMAC(permanentToken: permanentToken, nonce: nonce, issuedAt: seconds))
        else { return nil }
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(issuedSeconds))
        // A token from the future means the clock went back; allow a little skew only.
        guard issuedAt <= now.addingTimeInterval(300),
              issuedAt.addingTimeInterval(permanentGrantLifetime) > now else { return nil }
        return issuedAt
    }

    private static func permanentSessionMAC(permanentToken: String, nonce: String, issuedAt: String) -> String {
        let key = SymmetricKey(data: Data(permanentToken.utf8))
        let message = Data("fugue-webshell-session|\(nonce)|\(issuedAt)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte)
    }

    private static func permanentSessionGrant(token: String, issuedAt: Date) -> Grant {
        Grant(
            token: token,
            paneID: permanentSentinelPaneID,
            writable: true,
            expiresAt: issuedAt.addingTimeInterval(permanentGrantLifetime),
            oneTimeTicket: false,
            workspace: true,
            permanent: true
        )
    }

    /// The grant for a token a browser presented. A permanent Web Shell session that this app
    /// issued before it restarted is not in `grants`; when its MAC verifies against the current
    /// permanent token it is restored here, so every check (page, WebSocket, pane picker, ticket)
    /// sees it the same way. Caller holds `lock`.
    func presentedGrantLocked(_ candidate: String, now: Date = Date()) -> Grant? {
        guard !candidate.isEmpty else { return nil }
        if let grant = grants[candidate] { return grant }
        guard let key = permanentAccessTokenValue, !key.isEmpty,
              let issuedAt = Self.verifiedPermanentSessionIssueDate(candidate, permanentToken: key, now: now)
        else { return nil }
        if grants.count >= 4096 {
            grants = grants.filter { $0.value.expiresAt > now }
            guard grants.count < 4096 else { return nil }
        }
        let grant = Self.permanentSessionGrant(token: candidate, issuedAt: issuedAt)
        grants[candidate] = grant
        return grant
    }

    func validateToken(_ candidate: String, paneID: UUID, requireWritable: Bool) -> Bool {
        guard !candidate.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let grant = presentedGrantLocked(candidate),
              !grant.oneTimeTicket,
              grant.paneID == paneID || grant.workspace,
              grant.expiresAt > Date(),
              (!requireWritable || grant.writable) else {
            return false
        }
        return Self.constantTimeEqual(candidate, grant.token)
    }

    /// Whether `candidate` is a live workspace session token (never a ticket).
    func isWorkspaceToken(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let grant = presentedGrantLocked(candidate), grant.workspace, grant.writable, !grant.oneTimeTicket,
              grant.expiresAt > Date() else { return false }
        return Self.constantTimeEqual(candidate, grant.token)
    }

    func isPermanentWorkspaceToken(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return isLivePermanentSessionLocked(candidate)
    }

    /// Caller holds `lock`.
    private func isLivePermanentSessionLocked(_ candidate: String, now: Date = Date()) -> Bool {
        guard permanentAccessTokenValue != nil,
              let grant = presentedGrantLocked(candidate, now: now),
              grant.permanent, grant.workspace, grant.writable, !grant.oneTimeTicket,
              grant.expiresAt > now else { return false }
        return Self.constantTimeEqual(candidate, grant.token)
    }

    func validatePermanentAccessToken(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        lock.lock()
        let expected = permanentAccessTokenValue
        lock.unlock()
        guard let expected, !expected.isEmpty else { return false }
        return Self.constantTimeEqual(candidate, expected)
    }

    /// How old a permanent session token may be before a `/w` visit swaps it for a fresh one, so a
    /// browser that keeps coming back keeps a cookie with a sliding 30-day lifetime.
    static let permanentSessionRefreshAge: TimeInterval = 24 * 3600

    /// The session for a `/w` visit: the browser's current one while it is less than a day old,
    /// otherwise a newly issued one. `nil` when Web Shell is off.
    func issueOrReusePermanentSessionToken(existingSessionToken: String? = nil) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let expected = permanentAccessTokenValue, !expected.isEmpty else { return nil }
        let now = Date()
        grants = grants.filter { $0.value.expiresAt > now }
        if let existing = existingSessionToken,
           isLivePermanentSessionLocked(existing, now: now),
           let grant = grants[existing],
           grant.expiresAt.timeIntervalSince(now) > Self.permanentGrantLifetime - Self.permanentSessionRefreshAge {
            return existing
        }
        guard grants.count < 4096 else { return nil }
        let sessionToken = Self.makePermanentSessionToken(permanentToken: expected, issuedAt: now)
        guard let issuedAt = Self.verifiedPermanentSessionIssueDate(sessionToken, permanentToken: expected, now: now) else {
            return nil
        }
        grants[sessionToken] = Self.permanentSessionGrant(token: sessionToken, issuedAt: issuedAt)
        return sessionToken
    }

    func validatePermanentSessionCookie(_ cookieHeader: String?) -> String? {
        guard let cookieHeader, !cookieHeader.isEmpty else { return nil }
        for pair in cookieHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            guard name == Self.permanentCookieName else { continue }
            let tokenValue = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !tokenValue.isEmpty else { continue }
            lock.lock()
            let live = isLivePermanentSessionLocked(tokenValue)
            lock.unlock()
            if live { return tokenValue }
        }
        return nil
    }

    /// Whether the request carries a permanent Web Shell cookie at all, valid or not, so a
    /// rejected page can point at the permanent link rather than at Feishu.
    static func hasPermanentSessionCookie(_ cookieHeader: String?) -> Bool {
        guard let cookieHeader else { return false }
        return cookieHeader.split(separator: ";").contains { pair in
            pair.trimmingCharacters(in: .whitespaces).hasPrefix(permanentCookieName + "=")
        }
    }

    /// The pane a workspace session was opened from (revoking it ends the session).
    /// Permanent Web Shell sessions are workspace-wide and have no single origin pane.
    func workspaceOrigin(of token: String) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return grants[token].flatMap { ($0.workspace && !$0.permanent) ? $0.paneID : nil }
    }

    /// A single-use, one-minute ticket that opens `paneID` in the workspace session `sessionToken`.
    func issueNavigationTicket(paneID: UUID, sessionToken: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        grants = grants.filter { $0.value.expiresAt > now }
        guard grants.count < 4096, let session = presentedGrantLocked(sessionToken, now: now), session.workspace, session.writable,
              !session.oneTimeTicket, session.expiresAt > now else { return nil }
        let ticket = Self.generateSecureToken()
        grants[ticket] = Grant(token: ticket, paneID: paneID, writable: true, expiresAt: now.addingTimeInterval(60),
                               oneTimeTicket: true, workspace: true, permanent: session.permanent, sessionToken: sessionToken)
        return ticket
    }

    static func cookieName(for paneID: UUID) -> String {
        "fugue_wt_" + paneID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    func peekOneTimeTicket(_ candidate: String, paneID: UUID) -> Bool? {
        guard !candidate.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let grant = grants[candidate],
              grant.oneTimeTicket,
              grant.paneID == paneID,
              grant.expiresAt > Date(),
              Self.constantTimeEqual(candidate, grant.token) else {
            return nil
        }
        return grant.writable
    }

    func redeemOneTimeTicket(_ candidate: String, paneID: UUID) -> (sessionToken: String, writable: Bool)? {
        guard !candidate.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard let grant = grants[candidate],
              grant.oneTimeTicket,
              grant.paneID == paneID,
              grant.expiresAt > now,
              Self.constantTimeEqual(candidate, grant.token) else {
            return nil
        }

        // Atomically consume the one-time ticket and mint a session capability token.
        grants.removeValue(forKey: candidate)
        // A navigation ticket continues the workspace session it was issued from, while that lasts.
        if let existing = grant.sessionToken {
            guard let session = presentedGrantLocked(existing, now: now), session.workspace, session.writable, !session.oneTimeTicket,
                  session.expiresAt > now else { return nil }
            return (sessionToken: existing, writable: true)
        }
        let sessionToken = Self.generateSecureToken()
        grants[sessionToken] = Grant(
            token: sessionToken,
            paneID: paneID,
            writable: grant.writable,
            expiresAt: now.addingTimeInterval(Self.defaultGrantLifetime),
            oneTimeTicket: false,
            workspace: grant.workspace && grant.writable
        )
        return (sessionToken: sessionToken, writable: grant.writable)
    }

    func validateSessionCookie(_ cookieHeader: String?, paneID: UUID) -> (sessionToken: String, writable: Bool)? {
        guard let cookieHeader, !cookieHeader.isEmpty else { return nil }
        let expectedName = Self.cookieName(for: paneID)
        for pair in cookieHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            guard name == expectedName else { continue }
            let tokenValue = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !tokenValue.isEmpty else { continue }
            lock.lock()
            let matchedGrant = presentedGrantLocked(tokenValue)
            lock.unlock()
            if let matchedGrant,
               !matchedGrant.oneTimeTicket,
               matchedGrant.paneID == paneID || matchedGrant.workspace,
               matchedGrant.expiresAt > Date(),
               Self.constantTimeEqual(tokenValue, matchedGrant.token) {
                return (sessionToken: tokenValue, writable: matchedGrant.writable)
            }
        }
        if let permanentSession = validatePermanentSessionCookie(cookieHeader) {
            return (sessionToken: permanentSession, writable: true)
        }
        return nil
    }

    func currentMobileInputMode(for paneID: UUID) -> String {
        lock.lock()
        defer { lock.unlock() }
        return mobileInputModeByPane[paneID] ?? "buffer"
    }

    func setMobileInputMode(_ mode: String, for paneID: UUID, excludingConnectionID: String) {
        lock.lock()
        mobileInputModeByPane[paneID] = mode
        let peers = activeConnections.values.filter {
            $0.id != excludingConnectionID && $0.paneID == paneID && $0.isWritable
        }
        lock.unlock()

        for peer in peers {
            peer.enqueueMobileInputModeBroadcast(mode)
        }
    }

    /// Strict whitelist validator for the `scroll` message's alternate-screen SGR mouse wheel sequences (`\x1b[<64;X;YM` / `\x1b[<65;X;YM`, up to 6 ticks).
    static func isValidSGRWheelSequence(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 96 else { return false }
        var remaining = Substring(text)
        var tickCount = 0
        while !remaining.isEmpty {
            guard tickCount < 6 else { return false }
            if remaining.hasPrefix("\u{1B}[<64;") || remaining.hasPrefix("\u{1B}[<65;") {
                remaining.removeFirst(6)
            } else {
                return false
            }
            guard let semi = remaining.firstIndex(of: ";") else { return false }
            let xPart = remaining[..<semi]
            guard (1...4).contains(xPart.count),
                  xPart.first != "0",
                  xPart.allSatisfy(\.isASCIIWholeNumber) else { return false }
            remaining = remaining[remaining.index(after: semi)...]

            guard let endM = remaining.firstIndex(of: "M") else { return false }
            let yPart = remaining[..<endM]
            guard (1...4).contains(yPart.count),
                  yPart.first != "0",
                  yPart.allSatisfy(\.isASCIIWholeNumber) else { return false }
            remaining = remaining[remaining.index(after: endM)...]
            tickCount += 1
        }
        return tickCount >= 1
    }

    static let maxHTTPHeaderBytes = 32_768
    static let htmlContentSecurityPolicy =
        "default-src 'self'; " +
        "script-src 'self' 'unsafe-inline'; " +
        "style-src 'self' 'unsafe-inline'; " +
        "img-src 'self' data: blob:; " +
        "font-src 'self' data:; " +
        "connect-src 'self' ws: wss:; " +
        "object-src 'none'; " +
        "base-uri 'none'; " +
        "form-action 'self'; " +
        "frame-ancestors 'none'"

    static func httpReasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 413: return "Payload Too Large"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }

    func sendPlainTextError(to connection: Connection, status: Int, message: String, headOnly: Bool = false) {
        let body = Data(message.utf8)
        sendHTTPResponse(
            to: connection,
            status: status,
            reason: Self.httpReasonPhrase(for: status),
            contentType: "text/plain; charset=utf-8",
            body: headOnly ? Data() : body,
            contentLengthOverride: body.count
        )
    }

    func sendErrorPage(to connection: Connection, status: Int, title: String, detail: String, headOnly: Bool = false) {
        let html = FeishuWebTerminalHTMLTemplate.renderErrorPage(status: status, title: title, detail: detail)
        let body = Data(html.utf8)
        sendHTTPResponse(
            to: connection,
            status: status,
            reason: Self.httpReasonPhrase(for: status),
            contentType: "text/html; charset=utf-8",
            body: headOnly ? Data() : body,
            contentLengthOverride: body.count
        )
    }

    func sendHTTPResponse(
        to connection: Connection,
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        contentLengthOverride: Int? = nil,
        cacheControl: String = "no-store",
        extraHeaders: [String] = []
    ) {
        let len = contentLengthOverride ?? body.count
        let csp = contentType.hasPrefix("text/html")
            ? Self.htmlContentSecurityPolicy
            : "default-src 'none'; frame-ancestors 'none'"
        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(len)",
            "Cache-Control: \(cacheControl)",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY",
            "Content-Security-Policy: \(csp)"
        ]
        lines.append(contentsOf: extraHeaders)
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        let header = lines.joined(separator: "\r\n")
        var full = Data(capacity: header.utf8.count + body.count)
        full.append(contentsOf: header.utf8)
        full.append(body)
        _ = connection.enqueueWrite(full, closeAfterDrain: true)
    }

    // MARK: - Workspace navigation (owner only, non-blocking)

    func sendJSONReply(to connection: Connection, status: Int, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendHTTPResponse(
            to: connection,
            status: status,
            reason: Self.httpReasonPhrase(for: status),
            contentType: "application/json; charset=utf-8",
            body: body
        )
    }

    /// `GET .../s/<pane>/nav` returns the sessions, tabs and panes; `POST` with a JSON action
    /// (`open`, `newTab`, `newSession`, `splitPane`, etc.) performs the mutation on `@MainActor`
    /// asynchronously without blocking any GCD thread or semaphore.
    func serveNavigationOnIOQueue(
        connection: Connection,
        state: SessionState,
        method: String,
        paneID: UUID,
        headers: [String: String],
        isLoopbackPeer: Bool,
        initialBody: Data
    ) {
        guard method == "GET" || method == "POST" else {
            sendJSONReply(to: connection, status: 405, object: ["ok": false, "error": "method"])
            return
        }
        let token = headers["x-fugue-token"] ?? ""
        guard isWorkspaceToken(token), validateToken(token, paneID: paneID, requireWritable: true) else {
            sendJSONReply(to: connection, status: 403, object: ["ok": false, "error": "forbidden"])
            return
        }
        if let origin = headers["origin"] {
            guard Self.isValidOrigin(origin, headers: headers, trustForwardedHost: isLoopbackPeer) else {
                sendJSONReply(to: connection, status: 403, object: ["ok": false, "error": "origin"])
                return
            }
        }
        guard let navigator else {
            sendJSONReply(to: connection, status: 404, object: ["ok": false, "error": "unavailable"])
            return
        }

        if method == "GET" {
            state.phase = .awaitingAsyncResponse
            Task { @MainActor [weak self, weak connection] in
                let tree = navigator.tree(paneID)
                guard let self, let connection else { return }
                self.ioQueue.async {
                    guard !connection.isClosed else { return }
                    guard let tree,
                          tree.first == UInt8(ascii: "{"),
                          tree.last == UInt8(ascii: "}") else {
                        self.sendJSONReply(to: connection, status: 403, object: ["ok": false, "error": "forbidden"])
                        return
                    }
                    var body = Data(capacity: 19 + tree.count)
                    body.append(contentsOf: #"{"ok":true,"tree":"#.utf8)
                    body.append(tree)
                    body.append(UInt8(ascii: "}"))
                    self.sendHTTPResponse(
                        to: connection,
                        status: 200,
                        reason: "OK",
                        contentType: "application/json; charset=utf-8",
                        body: body
                    )
                }
            }
            return
        }

        let length = Int(headers["content-length"] ?? "") ?? -1
        guard length >= 0 else {
            sendJSONReply(to: connection, status: 400, object: ["ok": false, "error": "length"])
            return
        }
        guard length <= 4096 else {
            sendJSONReply(to: connection, status: 413, object: ["ok": false, "error": "size"])
            return
        }

        if initialBody.count >= length {
            state.phase = .awaitingAsyncResponse
            dispatchNavigationPerformOnIOQueue(
                connection: connection,
                paneID: paneID,
                token: token,
                navigator: navigator,
                requestData: Data(initialBody.prefix(length))
            )
            return
        }

        if !initialBody.isEmpty {
            state.append(initialBody)
        }
        state.phase = .readingNavBody(
            paneID: paneID,
            token: token,
            navigator: navigator,
            expectedLength: length
        )
        connection.setHeaderTimeout(seconds: httpHeaderReadTimeout) { [weak self, weak connection] in
            guard let self, let connection, !connection.isClosed else { return }
            self.sendJSONReply(to: connection, status: 400, object: ["ok": false, "error": "body"])
        }
    }

    func dispatchNavigationPerformOnIOQueue(
        connection: Connection,
        paneID: UUID,
        token: String,
        navigator: FeishuWebTerminalNavigator,
        requestData: Data
    ) {
        let origin = workspaceOrigin(of: token)
        Task { @MainActor [weak self, weak connection] in
            let outcome = navigator.perform(paneID, origin, requestData)
            guard let self, let connection else { return }
            self.ioQueue.async {
                guard !connection.isClosed else { return }
                if let error = outcome.error {
                    var body: [String: Any] = ["ok": false, "error": error]
                    if let confirmation = outcome.confirmation {
                        body["confirm"] = [
                            "programs": confirmation.programs.map { ["name": $0.name, "state": $0.state] },
                            "tabs": confirmation.tabCount,
                            "endsWebSession": confirmation.endsWebSession
                        ]
                    }
                    self.sendJSONReply(to: connection, status: outcome.status, object: body)
                    return
                }
                guard let target = outcome.openPane else {
                    if let focus = outcome.focusPane {
                        self.sendJSONReply(to: connection, status: 200, object: ["ok": true, "focusPane": focus.uuidString.lowercased()])
                        return
                    }
                    self.sendJSONReply(to: connection, status: 200, object: ["ok": true])
                    return
                }
                guard let ticket = self.issueNavigationTicket(paneID: target, sessionToken: token) else {
                    self.sendJSONReply(to: connection, status: 403, object: ["ok": false, "error": "forbidden"])
                    return
                }
                self.sendJSONReply(to: connection, status: 200, object: ["ok": true, "pane": target.uuidString.lowercased(), "ticket": ticket])
            }
        }
    }

    static func generateSecureToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    /// Detects the primary non-loopback IPv4 LAN address (preferring `en0`, then `en1` / `en*`, and skipping TUN Fake-IP ranges) when `0.0.0.0` LAN mode is enabled.
    static func primaryLANIPv4Address() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }

        var en0IP: String?
        var en1IP: String?
        var otherEnIP: String?
        var physicalFallbackIP: String?
        var tunnelFallbackIP: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let iface = current.pointee
            cursor = iface.ifa_next
            let flags = Int32(iface.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = iface.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: iface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else {
                continue
            }
            let ip = String(cString: hostname)
            guard !ip.isEmpty,
                  !ip.hasPrefix("127."),
                  !ip.hasPrefix("0."),
                  !ip.hasPrefix("169.254."),
                  !ip.hasPrefix("198.18."),
                  !ip.hasPrefix("198.19.") else {
                continue
            }
            if name == "en0" {
                en0IP = ip
                break
            } else if name == "en1" {
                if en1IP == nil { en1IP = ip }
            } else if name.hasPrefix("en") {
                if otherEnIP == nil { otherEnIP = ip }
            } else if name.hasPrefix("utun") || name.hasPrefix("ppp") || name.hasPrefix("ipsec") {
                if tunnelFallbackIP == nil { tunnelFallbackIP = ip }
            } else if !name.hasPrefix("awdl") && !name.hasPrefix("llw") {
                if physicalFallbackIP == nil { physicalFallbackIP = ip }
            }
        }
        return en0IP ?? en1IP ?? otherEnIP ?? physicalFallbackIP ?? tunnelFallbackIP
    }
}

private extension Character {
    var isASCIIWholeNumber: Bool {
        guard let ascii = asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
    }
}
