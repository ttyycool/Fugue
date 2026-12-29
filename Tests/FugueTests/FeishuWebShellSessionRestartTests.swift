import AppKit
import Darwin
import XCTest
@testable import Fugue
import FugueTestDefaults

/// A permanent Web Shell session (the `fugue_wt_ws` cookie and the token the page carries) must
/// outlive an app restart, which starts a fresh `FeishuWebTerminalServer` with an empty grant
/// table, and must still end when the permanent link is reset or Web Shell is turned off.
final class FeishuWebShellSessionRestartTests: XCTestCase {
    private let permanentToken = "permanent_secret_token_0123456789abcdef"

    // MARK: - Token format

    func testSessionTokenVerifiesOnlyAgainstItsPermanentTokenAndWithinItsLifetime() {
        let now = Date()
        let token = FeishuWebTerminalServer.makePermanentSessionToken(permanentToken: permanentToken, issuedAt: now)
        let issued = FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(token, permanentToken: permanentToken, now: now)
        XCTAssertEqual(issued.map { Int($0.timeIntervalSince1970) }, Int(now.timeIntervalSince1970))

        // Another permanent token (a reset link) is another MAC key.
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(token, permanentToken: "rotated_secret_token_fedcba9876543210", now: now))

        // Any change to the nonce, the issue time or the MAC is rejected.
        var parts = token.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        let flip: (String) -> String = { s in
            let last = s.last!
            return String(s.dropLast()) + (last == "0" ? "1" : "0")
        }
        for index in 0..<3 {
            var tampered = parts
            tampered[index] = flip(tampered[index])
            XCTAssertNil(
                FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(tampered.joined(separator: "."), permanentToken: permanentToken, now: now),
                "tampered part \(index)"
            )
        }
        parts[1] = String(Int(now.timeIntervalSince1970) + 3600)
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(parts.joined(separator: "."), permanentToken: permanentToken, now: now))

        // Expiry: 30 days after issue.
        let old = now.addingTimeInterval(-FeishuWebTerminalServer.permanentGrantLifetime + 60)
        let oldToken = FeishuWebTerminalServer.makePermanentSessionToken(permanentToken: permanentToken, issuedAt: old)
        XCTAssertNotNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(oldToken, permanentToken: permanentToken, now: now))
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(oldToken, permanentToken: permanentToken, now: now.addingTimeInterval(120)))

        // Random (pre-change) session tokens and junk never verify.
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(FeishuWebTerminalServer.generateSecureToken(), permanentToken: permanentToken, now: now))
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate("..", permanentToken: permanentToken, now: now))
        XCTAssertNil(FeishuWebTerminalServer.verifiedPermanentSessionIssueDate(token, permanentToken: "", now: now))
    }

    func testRestoredSessionIsAPermanentWorkspaceSessionOnlyWhileWebShellIsOn() {
        let token = FeishuWebTerminalServer.makePermanentSessionToken(permanentToken: permanentToken, issuedAt: Date())
        let anyPane = UUID()

        let disabled = FeishuWebTerminalServer { _ in nil }
        XCTAssertFalse(disabled.validateToken(token, paneID: anyPane, requireWritable: true))
        XCTAssertFalse(disabled.isPermanentWorkspaceToken(token))

        let restarted = FeishuWebTerminalServer { _ in nil }
        restarted.setPermanentAccessToken(permanentToken)
        XCTAssertTrue(restarted.validateToken(token, paneID: anyPane, requireWritable: true))
        XCTAssertTrue(restarted.isWorkspaceToken(token))
        XCTAssertTrue(restarted.isPermanentWorkspaceToken(token))
        XCTAssertEqual(restarted.validatePermanentSessionCookie("a=b; \(FeishuWebTerminalServer.permanentCookieName)=\(token)"), token)
        XCTAssertNotNil(restarted.issueNavigationTicket(paneID: anyPane, sessionToken: token))
        XCTAssertNil(restarted.workspaceOrigin(of: token), "A permanent session has no origin pane")

        restarted.setPermanentAccessToken(nil)
        XCTAssertFalse(restarted.validateToken(token, paneID: anyPane, requireWritable: true))
        XCTAssertNil(restarted.validatePermanentSessionCookie("\(FeishuWebTerminalServer.permanentCookieName)=\(token)"))

        restarted.setPermanentAccessToken("rotated_secret_token_fedcba9876543210")
        XCTAssertFalse(restarted.validateToken(token, paneID: anyPane, requireWritable: true))
        XCTAssertFalse(restarted.isWorkspaceToken(token))
    }

    func testPortalVisitRefreshesASessionOlderThanADay() {
        let server = FeishuWebTerminalServer { _ in nil }
        server.setPermanentAccessToken(permanentToken)

        let fresh = FeishuWebTerminalServer.makePermanentSessionToken(permanentToken: permanentToken, issuedAt: Date().addingTimeInterval(-3600))
        XCTAssertEqual(server.issueOrReusePermanentSessionToken(existingSessionToken: fresh), fresh)

        let dayOld = FeishuWebTerminalServer.makePermanentSessionToken(permanentToken: permanentToken, issuedAt: Date().addingTimeInterval(-2 * 24 * 3600))
        let replaced = server.issueOrReusePermanentSessionToken(existingSessionToken: dayOld)
        XCTAssertNotNil(replaced)
        XCTAssertNotEqual(replaced, dayOld)
        XCTAssertTrue(server.isPermanentWorkspaceToken(dayOld), "The older token stays valid for pages still using it")
        XCTAssertTrue(server.isPermanentWorkspaceToken(replaced ?? ""))
    }

    func testPermanentPagesPointAtThePermanentLinkWhenTheirSessionEnds() {
        for usesChinese in [true, false] {
            let feishu = FeishuWebTerminalHTMLTemplate.render(title: "T", hasToken: true, usesChinese: usesChinese)
            let permanent = FeishuWebTerminalHTMLTemplate.render(title: "T", hasToken: true, permanentWebShell: true, usesChinese: usesChinese)
            let needle = usesChinese ? "请重新打开最新的永久链接" : "open the latest permanent link"
            XCTAssertFalse(feishu.contains(needle))
            XCTAssertTrue(permanent.contains(needle))
        }
    }

    // MARK: - Over HTTP, across a restart

    private struct HTTPReply {
        var raw: String
        var status: String { raw.components(separatedBy: "\r\n").first ?? "" }
        func header(_ name: String) -> String? {
            raw.components(separatedBy: "\r\n\r\n").first?
                .components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix(name.lowercased() + ":") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Sends one request on a fresh connection and reads until the server closes it, or, for a
    /// WebSocket upgrade, until the response head arrives.
    /// `keepOpen` leaves an upgraded WebSocket connected and hands back its descriptor.
    private static func send(_ port: UInt16, _ lines: [String], keepOpen: Bool = false) async throws -> (reply: HTTPReply, fd: Int32?) {
        try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "TestHTTP", code: 1) }
            var handedOff = false
            defer { if !handedOff { Darwin.close(fd) } }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr)
            let connected = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw NSError(domain: "TestHTTP", code: 2) }
            let request = (lines + ["", ""]).joined(separator: "\r\n")
            let isUpgrade = lines.contains { $0.lowercased() == "upgrade: websocket" }
            _ = Array(request.utf8).withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            var received = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                guard n > 0 else { break }
                received.append(contentsOf: buf.prefix(n))
                if isUpgrade, received.range(of: Data("\r\n\r\n".utf8)) != nil { break }
            }
            let reply = HTTPReply(raw: String(decoding: received, as: UTF8.self))
            handedOff = keepOpen && reply.status.hasPrefix("HTTP/1.1 101")
            return (reply, handedOff ? fd : nil)
        }.value
    }

    private func get(_ port: UInt16, _ path: String, cookie: String? = nil, extra: [String] = []) async throws -> HTTPReply {
        var lines = ["GET \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)", "Connection: close"]
        if let cookie { lines.append("Cookie: \(cookie)") }
        return try await Self.send(port, lines + extra).reply
    }

    private func upgrade(_ port: UInt16, _ path: String, cookie: String? = nil) async throws -> HTTPReply {
        try await openSocket(port, path, cookie: cookie, keepOpen: false).reply
    }

    private func openSocket(_ port: UInt16, _ path: String, cookie: String? = nil, keepOpen: Bool) async throws -> (reply: HTTPReply, fd: Int32?) {
        var lines = [
            "GET \(path) HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Origin: http://127.0.0.1:\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString())",
            "Sec-WebSocket-Version: 13",
        ]
        if let cookie { lines.append("Cookie: \(cookie)") }
        return try await Self.send(port, lines, keepOpen: keepOpen)
    }

    func testSessionFromBeforeARestartOpensThePortalPagesWebSocketAndPickerUntilTheLinkIsReset() async throws {
        let suite = TestDefaults.name("fugue-webshell-restart-" + UUID().uuidString)
        defer { TestDefaults.suite(suite)?.removeTestSuite(named: suite) }
        let (model, pane, paneID): (WorkspaceModel, TerminalPane, UUID) = await MainActor.run {
            _ = NSApplication.shared
            let model = WorkspaceModel(cwd: "/tmp", defaults: TestDefaults.suite(suite)!, startShell: false)
            model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
            let pane = model.focusedPane!
            return (model, pane, pane.id)
        }
        defer { Task { @MainActor in model.closeAll() } }

        func makeServer() throws -> FeishuWebTerminalServer {
            let server = FeishuWebTerminalServer { id in
                id == paneID && !pane.isClosed ? (pane: pane, title: "Pane") : nil
            }
            server.navigator = FeishuWebTerminalNavigator(
                tree: { current in WebTerminalWorkspace(models: [model]).tree(current: current) },
                perform: { current, origin, req in WebTerminalWorkspace(models: [model]).perform(current: current, origin: origin, request: req) },
                defaultPane: { paneID }
            )
            try server.start(bindAddress: "127.0.0.1", preferredPort: 0)
            server.setPermanentAccessToken(permanentToken)
            return server
        }
        let cookieName = FeishuWebTerminalServer.permanentCookieName
        let panePath = "/s/\(paneID.uuidString.lowercased())"

        // Before the restart: the permanent link sets the session cookie.
        let before = try makeServer()
        let entry = try await get(before.port, "/w?token=\(permanentToken)")
        XCTAssertTrue(entry.status.hasPrefix("HTTP/1.1 302"), entry.raw)
        let setCookie = try XCTUnwrap(entry.header("Set-Cookie"), entry.raw)
        XCTAssertTrue(setCookie.hasPrefix("\(cookieName)="), setCookie)
        let session = String(setCookie.dropFirst(cookieName.count + 1).prefix { $0 != ";" })
        let cookie = "\(cookieName)=\(session)"
        before.stop()

        // The restarted app: a new server with an empty grant table and the same permanent token.
        let after = try makeServer()
        defer { after.stop() }
        let port = after.port

        // `/w` without the token (a bookmark or the home-screen app) still gets in, and keeps the session.
        let portal = try await get(port, "/w", cookie: cookie)
        XCTAssertTrue(portal.status.hasPrefix("HTTP/1.1 302"), portal.raw)
        XCTAssertEqual(portal.header("Location"), panePath)
        XCTAssertEqual(portal.header("Set-Cookie").map { String($0.prefix { $0 != ";" }) }, cookie)

        // A reloaded pane page renders with the session for its WebSocket and its pane picker.
        let page = try await get(port, panePath, cookie: cookie)
        XCTAssertTrue(page.status.hasPrefix("HTTP/1.1 200"), page.status)
        XCTAssertTrue(page.raw.contains("?token=\(session)"), "The page's WebSocket query carries the session")
        XCTAssertTrue(page.raw.contains("open the latest permanent link") || page.raw.contains("请重新打开最新的永久链接"))

        // The page's WebSocket (token in the query, as the page sends it) and a cookie-only upgrade.
        let socket = try await openSocket(port, "\(panePath)/?token=\(session)", keepOpen: true)
        XCTAssertTrue(socket.reply.status.hasPrefix("HTTP/1.1 101"), socket.reply.raw)
        defer { socket.fd.map { _ = Darwin.close($0) } }
        let cookieSocket = try await upgrade(port, "\(panePath)/", cookie: cookie)
        XCTAssertTrue(cookieSocket.status.hasPrefix("HTTP/1.1 101"), cookieSocket.raw)

        // The pane picker.
        let nav = try await get(port, "\(panePath)/nav", extra: ["X-Fugue-Token: \(session)"])
        XCTAssertTrue(nav.status.hasPrefix("HTTP/1.1 200"), nav.raw)
        var counted = false
        for _ in 0..<200 where !counted {
            counted = after.activePermanentSessionCount == 1
            if !counted { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(counted, "Settings count the restored session")

        // Resetting the link ends it everywhere, and the page says so in Web Shell's words.
        after.setPermanentAccessToken("rotated_secret_token_fedcba9876543210")
        let rejectedPortal = try await get(port, "/w", cookie: cookie)
        XCTAssertTrue(rejectedPortal.status.hasPrefix("HTTP/1.1 403"), rejectedPortal.status)
        let rejectedPage = try await get(port, panePath, cookie: cookie)
        XCTAssertTrue(rejectedPage.status.hasPrefix("HTTP/1.1 403"), rejectedPage.status)
        XCTAssertTrue(rejectedPage.raw.contains(L("Web Shell Link Invalid or Disabled")), rejectedPage.raw)
        let rejectedSocket = try await upgrade(port, "\(panePath)/?token=\(session)")
        XCTAssertTrue(rejectedSocket.status.hasPrefix("HTTP/1.1 403"), rejectedSocket.raw)
        let rejectedNav = try await get(port, "\(panePath)/nav", extra: ["X-Fugue-Token: \(session)"])
        XCTAssertTrue(rejectedNav.status.hasPrefix("HTTP/1.1 403"), rejectedNav.raw)

        // A server where Web Shell is off rejects it too.
        let off = try makeServer()
        defer { off.stop() }
        off.setPermanentAccessToken(nil)
        let offPage = try await get(off.port, panePath, cookie: cookie)
        XCTAssertTrue(offPage.status.hasPrefix("HTTP/1.1 403"), offPage.status)
        let offSocket = try await upgrade(off.port, "\(panePath)/?token=\(session)")
        XCTAssertTrue(offSocket.status.hasPrefix("HTTP/1.1 403"), offSocket.raw)

        await MainActor.run { model.closeAll() }
    }
}
