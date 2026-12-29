import CryptoKit
import CTerminal
import Darwin
import Foundation
import Security

extension FeishuWebTerminalServer {
    // MARK: - Non-Blocking HTTP & WebSocket Session Driver (runs on `ioQueue`)

    /// Per-connection incremental parser & phase state owned exclusively by `ioQueue`.
    final class SessionState: @unchecked Sendable {
        enum Phase {
            case readingHeaders
            case readingNavBody(
                paneID: UUID,
                token: String,
                navigator: FeishuWebTerminalNavigator,
                expectedLength: Int
            )
            case awaitingAsyncResponse
            case webSocket(
                paneID: UUID,
                token: String,
                writable: Bool
            )
            case closed
        }

        var phase: Phase = .readingHeaders
        var rxBuffer = Data()
        var rxOffset = 0
        var fragmentedOpcode: UInt8?
        var fragmentedPayload = Data()
        var scrollWindowStart = Date()
        var scrollCountInWindow = 0
        var activeRelay: LiveStreamRelay?
        var weakSentinel: WeakSentinelBox?

        var availableBytes: Int { rxBuffer.count - rxOffset }

        func append(_ chunk: Data) {
            if rxOffset > 0 && rxOffset == rxBuffer.count {
                rxBuffer.removeAll(keepingCapacity: true)
                rxOffset = 0
            }
            rxBuffer.append(chunk)
        }

        func consume(_ count: Int) {
            rxOffset += count
            if rxOffset >= rxBuffer.count {
                rxBuffer.removeAll(keepingCapacity: true)
                rxOffset = 0
            } else if rxOffset >= 16_384 {
                rxBuffer = Data(rxBuffer[rxOffset...])
                rxOffset = 0
            }
        }
    }

    func serveNonBlockingOnIOQueue(_ connection: Connection) {
        let state = SessionState()
        let connectionID = connection.id

        connection.setHeaderTimeout(seconds: httpHeaderReadTimeout) { [weak connection] in
            connection?.closeNowOnIOQueue()
        }

        connection.startIO(
            onReadable: { [weak self, weak connection] chunk in
                guard let self, let connection else { return }
                self.handleIncomingBytesOnIOQueue(chunk, connection: connection, state: state)
            },
            onEOFOrError: { [weak connection] in
                guard let connection else { return }
                switch state.phase {
                case .awaitingAsyncResponse:
                    // HTTP client may half-close write side (`SHUT_WR`) right after sending GET/POST
                    // while waiting for the response; keep socket open until response drains!
                    return
                default:
                    connection.closeNowOnIOQueue()
                }
            },
            onClose: { [weak self] in
                state.phase = .closed
                state.activeRelay?.stop()
                state.activeRelay = nil
                state.weakSentinel?.disarm()
                state.weakSentinel = nil
                self?.releaseClientSlot(for: connectionID)
            }
        )
    }

    private func handleIncomingBytesOnIOQueue(
        _ chunk: Data,
        connection: Connection,
        state: SessionState
    ) {
        state.append(chunk)

        switch state.phase {
        case .readingHeaders:
            let separator = Data("\r\n\r\n".utf8)
            if let range = state.rxBuffer.range(of: separator) {
                connection.cancelHeaderTimeoutOnIOQueue()
                guard range.upperBound <= Self.maxHTTPHeaderBytes,
                      let rawHeaderText = String(data: state.rxBuffer[..<range.upperBound], encoding: .utf8) else {
                    connection.closeNowOnIOQueue()
                    return
                }
                let trailingBytes = Data(state.rxBuffer[range.upperBound...])
                state.rxBuffer.removeAll(keepingCapacity: true)
                state.rxOffset = 0
                handleHTTPRequestOnIOQueue(
                    rawHeaderText: rawHeaderText,
                    trailingBytes: trailingBytes,
                    connection: connection,
                    state: state
                )
                return
            }
            if state.rxBuffer.count >= Self.maxHTTPHeaderBytes {
                connection.closeNowOnIOQueue()
            }

        case .readingNavBody(let paneID, let token, let navigator, let expectedLength):
            guard state.availableBytes >= expectedLength else { return }
            connection.cancelHeaderTimeoutOnIOQueue()
            let requestData = Data(state.rxBuffer[state.rxOffset..<(state.rxOffset + expectedLength)])
            state.consume(expectedLength)
            state.phase = .awaitingAsyncResponse
            dispatchNavigationPerformOnIOQueue(
                connection: connection,
                paneID: paneID,
                token: token,
                navigator: navigator,
                requestData: requestData
            )

        case .awaitingAsyncResponse:
            // Buffer any early client WS frames that arrive while MainActor bootstrap is in flight.
            if state.availableBytes > Self.maxWebSocketPayloadBytes + 1024 {
                connection.closeNowOnIOQueue()
            }

        case .webSocket(let paneID, let token, let writable):
            processWebSocketBufferOnIOQueue(
                connection: connection,
                state: state,
                paneID: paneID,
                token: token,
                writable: writable
            )

        case .closed:
            break
        }
    }

    private func handleHTTPRequestOnIOQueue(
        rawHeaderText: String,
        trailingBytes: Data,
        connection: Connection,
        state: SessionState
    ) {
        let headerLines = rawHeaderText.components(separatedBy: "\r\n")
        guard let requestLine = headerLines.first else {
            sendErrorPage(to: connection, status: 400, title: L("Invalid Request"), detail: L("Malformed HTTP request."))
            return
        }
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count == 3 else {
            sendErrorPage(to: connection, status: 400, title: L("Invalid Request"), detail: L("Incomplete HTTP request line."))
            return
        }
        let method = String(requestParts[0]).uppercased()
        guard method == "GET" || method == "HEAD" || method == "POST" else {
            sendErrorPage(to: connection, status: 405, title: L("Method Not Allowed"), detail: L("Web Terminal only supports GET and WebSocket connections."))
            return
        }

        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "cookie", let existing = headers[key], !existing.isEmpty {
                headers[key] = existing + "; " + value
            } else {
                headers[key] = value
            }
        }

        let rawTarget = String(requestParts[1])
        guard let urlComponents = URLComponents(string: "http://localhost" + (rawTarget.hasPrefix("/") ? rawTarget : "/" + rawTarget)) else {
            sendErrorPage(to: connection, status: 400, title: L("Invalid URL"), detail: L("Unable to parse the terminal URL."))
            return
        }

        let pathParts = urlComponents.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map(String.init)

        // Bundled offline static assets (`/_assets/<filename>` or `<proxyPrefix>/_assets/<filename>`).
        if (method == "GET" || method == "HEAD"),
           pathParts.count >= 2,
           pathParts[pathParts.count - 2] == "_assets" {
            serveStaticAssetOnIOQueue(
                assetName: pathParts[pathParts.count - 1],
                method: method,
                headers: headers,
                connection: connection
            )
            return
        }

        // `.../s/<paneUUID>/nav`: the owner's workspace navigation (JSON).
        if pathParts.count >= 3,
           pathParts[pathParts.count - 1] == "nav",
           pathParts[pathParts.count - 3] == "s",
           let paneID = UUID(uuidString: pathParts[pathParts.count - 2]) {
            serveNavigationOnIOQueue(
                connection: connection,
                state: state,
                method: method,
                paneID: paneID,
                headers: headers,
                isLoopbackPeer: connection.isLoopbackPeer,
                initialBody: trailingBytes
            )
            return
        }

        guard method != "POST" else {
            sendErrorPage(to: connection, status: 405, title: L("Method Not Allowed"), detail: L("Web Terminal only supports GET and WebSocket connections."))
            return
        }

        let isWebSocketUpgrade = (headers["upgrade"]?.lowercased() == "websocket")
            && !(headers["sec-websocket-key"] ?? "").isEmpty

        // PWA Web App Manifest (`.../manifest.json`) so Add-to-Home-Screen launches the permanent `/w` portal.
        if (method == "GET" || method == "HEAD"),
           let lastSegment = pathParts.last,
           lastSegment == "manifest.json" {
            let safePrefixParts = pathParts.dropLast(1).filter { segment in
                !segment.isEmpty && segment.allSatisfy { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".")
                }
            }
            let routePrefix = safePrefixParts.isEmpty ? "" : "/" + safePrefixParts.joined(separator: "/")
            let manifestObject: [String: Any] = [
                "name": "Fugue Web Shell",
                "short_name": "Fugue",
                "start_url": routePrefix + "/w",
                "scope": routePrefix.isEmpty ? "/" : routePrefix + "/",
                "display": "standalone",
                "background_color": "#14161a",
                "theme_color": "#14161a",
            ]
            let body = (try? JSONSerialization.data(withJSONObject: manifestObject, options: [.sortedKeys])) ?? Data("{}".utf8)
            sendHTTPResponse(
                to: connection,
                status: 200,
                reason: "OK",
                contentType: "application/manifest+json; charset=utf-8",
                body: method == "HEAD" ? Data() : body,
                contentLengthOverride: body.count,
                cacheControl: "no-cache"
            )
            return
        }

        // Permanent workspace portal (`.../w?token=<secret>[&pane=<uuid>]` or with `fugue_wt_ws` cookie).
        if (method == "GET" || method == "HEAD"),
           let lastSegment = pathParts.last,
           lastSegment == "w" {
            let safePrefixParts = pathParts.dropLast(1).filter { segment in
                !segment.isEmpty && segment.allSatisfy { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".")
                }
            }
            let routePrefix = safePrefixParts.isEmpty ? "" : "/" + safePrefixParts.joined(separator: "/")
            let queryItems = urlComponents.queryItems ?? []
            let suppliedToken = queryItems.first(where: { $0.name == "token" })?.value ?? ""
            let requestedPane = queryItems.first(where: { $0.name == "pane" })?.value.flatMap(UUID.init(uuidString:))

            let existingCookieSession = validatePermanentSessionCookie(headers["cookie"])
            let authorizedByToken = !suppliedToken.isEmpty && validatePermanentAccessToken(suppliedToken)
            guard authorizedByToken || existingCookieSession != nil else {
                sendErrorPage(
                    to: connection,
                    status: 403,
                    title: L("Web Shell Link Invalid or Disabled"),
                    detail: L("Enable Web Shell in Fugue Settings or copy the latest permanent URL."),
                    headOnly: method == "HEAD"
                )
                return
            }
            guard let sessionToken = issueOrReusePermanentSessionToken(existingSessionToken: existingCookieSession) else {
                sendErrorPage(
                    to: connection,
                    status: 403,
                    title: L("Web Shell Link Invalid or Disabled"),
                    detail: L("Enable Web Shell in Fugue Settings or copy the latest permanent URL."),
                    headOnly: method == "HEAD"
                )
                return
            }

            state.phase = .awaitingAsyncResponse
            let lookup = paneLookup
            let currentNavigator = navigator
            let secureAttribute = Self.isForwardedHTTPS(headers: headers, trustForwardedProto: connection.isLoopbackPeer) ? "; Secure" : ""
            let cookiePath = routePrefix.isEmpty ? "/" : routePrefix
            let cookieHeader = "Set-Cookie: \(Self.permanentCookieName)=\(sessionToken); HttpOnly; SameSite=Lax\(secureAttribute); Path=\(cookiePath); Max-Age=\(Int(Self.permanentGrantLifetime))"

            Task { @MainActor [weak self, weak connection] in
                let targetPaneID: UUID?
                if let requestedPane, let found = lookup(requestedPane), !found.pane.isClosed {
                    targetPaneID = requestedPane
                } else {
                    targetPaneID = currentNavigator?.defaultPane?()
                }
                guard let self, let connection else { return }
                self.ioQueue.async {
                    guard !connection.isClosed else { return }
                    guard let targetPaneID else {
                        self.sendErrorPage(
                            to: connection,
                            status: 503,
                            title: L("No Active Terminal Window"),
                            detail: L("Open a terminal window in Fugue and refresh this page."),
                            headOnly: method == "HEAD"
                        )
                        return
                    }
                    let location = routePrefix + "/s/" + targetPaneID.uuidString.lowercased()
                    self.sendHTTPResponse(
                        to: connection,
                        status: 302,
                        reason: "Found",
                        contentType: "text/plain; charset=utf-8",
                        body: Data(),
                        contentLengthOverride: 0,
                        extraHeaders: [
                            "Location: \(location)",
                            cookieHeader,
                        ]
                    )
                }
            }
            return
        }

        // Match `.../s/<paneUUID>`
        guard pathParts.count >= 2,
              pathParts[pathParts.count - 2] == "s",
              let paneID = UUID(uuidString: pathParts[pathParts.count - 1]) else {
            if isWebSocketUpgrade {
                sendPlainTextError(to: connection, status: 404, message: "Not Found")
            } else {
                sendErrorPage(
                    to: connection,
                    status: 404,
                    title: L("Terminal Session Not Found"),
                    detail: L("Please click \"Web Terminal\" again from the Feishu session card."),
                    headOnly: method == "HEAD"
                )
            }
            return
        }

        let safePrefixParts = pathParts.dropLast(2).filter { segment in
            !segment.isEmpty && segment.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".")
            }
        }
        let routePrefix = safePrefixParts.isEmpty ? "" : "/" + safePrefixParts.joined(separator: "/")

        let queryItems = urlComponents.queryItems ?? []
        let writeToken = queryItems.first(where: { $0.name == "token" })?.value ?? ""
        let viewToken = queryItems.first(where: { $0.name == "viewToken" })?.value ?? ""
        let oneTimeTicket = queryItems.first(where: { $0.name == "ticket" })?.value ?? ""

        let authorizedToken: String
        let isWritable: Bool
        var authenticatedViaCookie = false
        var wsQueryOverride: String?
        var extraResponseHeaders: [String] = []

        if !oneTimeTicket.isEmpty {
            guard !isWebSocketUpgrade else {
                sendPlainTextError(to: connection, status: 403, message: "Forbidden")
                return
            }
            if method == "HEAD" {
                guard let writable = peekOneTimeTicket(oneTimeTicket, paneID: paneID) else {
                    sendErrorPage(
                        to: connection,
                        status: 403,
                        title: L("Web Terminal Link Invalid or Expired"),
                        detail: L("One-time security tickets can only be redeemed once. Return to Feishu and click \"Web Terminal\" again."),
                        headOnly: true
                    )
                    return
                }
                authorizedToken = oneTimeTicket
                isWritable = writable
            } else if let redeemed = redeemOneTimeTicket(oneTimeTicket, paneID: paneID) {
                authorizedToken = redeemed.sessionToken
                isWritable = redeemed.writable
                let queryKey = redeemed.writable ? "token" : "viewToken"
                wsQueryOverride = "?\(queryKey)=\(redeemed.sessionToken)"
                let cookieName = Self.cookieName(for: paneID)
                let cookiePath = routePrefix + "/s/" + paneID.uuidString.lowercased()
                let secureAttribute = Self.isForwardedHTTPS(headers: headers, trustForwardedProto: connection.isLoopbackPeer) ? "; Secure" : ""
                extraResponseHeaders.append(
                    "Set-Cookie: \(cookieName)=\(redeemed.sessionToken); HttpOnly; SameSite=Lax\(secureAttribute); Path=\(cookiePath); Max-Age=86400"
                )
            } else {
                sendErrorPage(
                    to: connection,
                    status: 403,
                    title: L("Web Terminal Link Invalid or Already Used"),
                    detail: L("To prevent forwarded cards from leaking access, each ticket can only be opened once. Reopen \"Web Terminal\" from Feishu.")
                )
                return
            }
        } else if !writeToken.isEmpty, validateToken(writeToken, paneID: paneID, requireWritable: true) {
            authorizedToken = writeToken
            isWritable = true
        } else if !viewToken.isEmpty, validateToken(viewToken, paneID: paneID, requireWritable: false) {
            authorizedToken = viewToken
            isWritable = false
        } else if let cookieSession = validateSessionCookie(headers["cookie"], paneID: paneID) {
            authorizedToken = cookieSession.sessionToken
            isWritable = cookieSession.writable
            authenticatedViaCookie = true
            if !isWebSocketUpgrade {
                let queryKey = cookieSession.writable ? "token" : "viewToken"
                wsQueryOverride = "?\(queryKey)=\(cookieSession.sessionToken)"
            }
        } else {
            if isWebSocketUpgrade {
                sendPlainTextError(to: connection, status: 403, message: "Forbidden")
            } else if Self.hasPermanentSessionCookie(headers["cookie"]) {
                // A browser that came in through the permanent link, after the link was reset or
                // Web Shell was turned off: Feishu has nothing to do with it.
                sendErrorPage(
                    to: connection,
                    status: 403,
                    title: L("Web Shell Link Invalid or Disabled"),
                    detail: L("Enable Web Shell in Fugue Settings or copy the latest permanent URL."),
                    headOnly: method == "HEAD"
                )
            } else {
                sendErrorPage(
                    to: connection,
                    status: 403,
                    title: L("Web Terminal Link Invalid or Expired"),
                    detail: L("Please return to the Feishu session card and click \"Web Terminal\" to open a fresh link."),
                    headOnly: method == "HEAD"
                )
            }
            return
        }

        if isWebSocketUpgrade {
            // CSWSH defense: validate Origin whenever present, and require Origin on cookie-authenticated upgrades.
            if let origin = headers["origin"] {
                guard Self.isValidOrigin(origin, headers: headers, trustForwardedHost: connection.isLoopbackPeer) else {
                    sendPlainTextError(to: connection, status: 403, message: "Forbidden")
                    return
                }
            } else if authenticatedViaCookie {
                sendPlainTextError(to: connection, status: 403, message: "Forbidden")
                return
            }
        }

        connection.scope(paneID: paneID, writable: isWritable, token: authorizedToken)

        if !isWebSocketUpgrade {
            state.phase = .awaitingAsyncResponse
            let lookup = paneLookup
            let themeProvider = desktopThemeIDProvider
            let wsQuery = wsQueryOverride
            let extraHeaders = extraResponseHeaders
            Task { @MainActor [weak self, weak connection] in
                let meta: (title: String, desktopThemeID: String?)?
                if let found = lookup(paneID), !found.pane.isClosed {
                    meta = (found.title, themeProvider?(paneID))
                } else {
                    meta = nil
                }
                guard let self, let connection else { return }
                self.ioQueue.async {
                    guard !connection.isClosed else { return }
                    guard let pageMeta = meta else {
                        self.evictMobileInputMode(for: paneID)
                        if self.isPermanentWorkspaceToken(authorizedToken) {
                            self.sendHTTPResponse(
                                to: connection,
                                status: 302,
                                reason: "Found",
                                contentType: "text/plain; charset=utf-8",
                                body: Data(),
                                contentLengthOverride: 0,
                                extraHeaders: ["Location: \(routePrefix)/w"]
                            )
                            return
                        }
                        self.sendErrorPage(
                            to: connection,
                            status: 410,
                            title: L("Terminal Window Closed"),
                            detail: L("The corresponding Fugue terminal window has exited or closed."),
                            headOnly: method == "HEAD"
                        )
                        return
                    }
                    let mobileMode = self.currentMobileInputMode(for: paneID)
                    let navToken = isWritable && self.navigator != nil && self.isWorkspaceToken(authorizedToken) ? authorizedToken : nil
                    let html = FeishuWebTerminalHTMLTemplate.render(
                        title: pageMeta.title,
                        hasToken: isWritable,
                        mobileInputMode: mobileMode,
                        wsQueryOverride: wsQuery,
                        navToken: navToken,
                        permanentWebShell: self.isPermanentWorkspaceToken(authorizedToken),
                        assetBase: routePrefix + "/_assets",
                        desktopThemeID: pageMeta.desktopThemeID,
                        manifestURL: routePrefix + "/manifest.json"
                    )
                    let htmlData = Data(html.utf8)
                    self.sendHTTPResponse(
                        to: connection,
                        status: 200,
                        reason: "OK",
                        contentType: "text/html; charset=utf-8",
                        body: method == "HEAD" ? Data() : htmlData,
                        contentLengthOverride: htmlData.count,
                        extraHeaders: extraHeaders
                    )
                }
            }
            return
        }

        guard let wsKey = headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsKey.isEmpty else {
            sendPlainTextError(to: connection, status: 400, message: "Bad Request")
            return
        }

        let preferredGridMode: TerminalPane.PreferredWebGridMode = {
            switch queryItems.first(where: { $0.name == "gridMode" })?.value {
            case "owner": return .owner
            case "follow": return .follow
            default: return .auto
            }
        }()

        if !trailingBytes.isEmpty {
            state.append(trailingBytes)
        }
        state.phase = .awaitingAsyncResponse
        startWebSocketSessionOnIOQueue(
            connection: connection,
            state: state,
            paneID: paneID,
            token: authorizedToken,
            writable: isWritable,
            preferredGridMode: preferredGridMode,
            wsKey: wsKey
        )
    }

    private func serveStaticAssetOnIOQueue(
        assetName: String,
        method: String,
        headers: [String: String],
        connection: Connection
    ) {
        let acceptsGzip = (headers["accept-encoding"] ?? "")
            .lowercased()
            .contains("gzip")
        guard let resolved = FeishuWebTerminalAssets.asset(named: assetName, preferGzip: acceptsGzip) else {
            sendPlainTextError(to: connection, status: 404, message: "Not Found", headOnly: method == "HEAD")
            return
        }
        if let ifNoneMatch = headers["if-none-match"],
           ifNoneMatch.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains(resolved.descriptor.etag) {
            sendHTTPResponse(
                to: connection,
                status: 304,
                reason: "Not Modified",
                contentType: resolved.descriptor.contentType,
                body: Data(),
                contentLengthOverride: 0,
                cacheControl: resolved.descriptor.cacheControl,
                extraHeaders: [
                    "ETag: \(resolved.descriptor.etag)",
                    "Vary: Accept-Encoding",
                ]
            )
            return
        }
        var assetHeaders = [
            "ETag: \(resolved.descriptor.etag)",
            "Vary: Accept-Encoding",
        ]
        if resolved.isGzipped {
            assetHeaders.append("Content-Encoding: gzip")
        }
        sendHTTPResponse(
            to: connection,
            status: 200,
            reason: "OK",
            contentType: resolved.descriptor.contentType,
            body: method == "HEAD" ? Data() : resolved.body,
            contentLengthOverride: resolved.body.count,
            cacheControl: resolved.descriptor.cacheControl,
            extraHeaders: assetHeaders
        )
    }

    struct AttachedPaneBootstrap: Sendable {
        var cols: Int
        var rows: Int
        var pinFixedGrid: Bool
        var snapshot: String
        var outputObserverID: UUID
        var resizeObserverID: UUID
    }

    private func startWebSocketSessionOnIOQueue(
        connection: Connection,
        state: SessionState,
        paneID: UUID,
        token: String,
        writable: Bool,
        preferredGridMode: TerminalPane.PreferredWebGridMode,
        wsKey: String
    ) {
        let relay = LiveStreamRelay(connection: connection)
        let weakSentinel = WeakSentinelBox()
        state.activeRelay = relay
        state.weakSentinel = weakSentinel
        let connectionID = connection.id
        let lookup = paneLookup

        Task { @MainActor [weak self, weak connection] in
            let bootstrap: AttachedPaneBootstrap?
            if let found = lookup(paneID), !found.pane.isClosed {
                let pane = found.pane
                let owner: TerminalPane.GridOwner = writable
                    ? pane.registerWritableWebClientOnConnect(connectionID: connectionID, preferredMode: preferredGridMode)
                    : pane.gridOwner
                let pinFixedGrid = !writable || (owner != .web(connectionID))
                let cols = max(1, Int(pane.size.columns))
                let rows = max(1, Int(pane.size.rows))
                let snapshot = pane.exportWebTerminalInitialSnapshot()
                let closeSentinel = PaneCloseSentinel { [weak self, weak connection] in
                    self?.handlePaneClosed(paneID: paneID, connection: connection)
                }
                weakSentinel.set(closeSentinel)
                let outID = pane.addOutputObserver { chunk in
                    withExtendedLifetime(closeSentinel) {
                        relay.enqueueOutput(chunk)
                    }
                }
                let rszID = pane.addResizeObserver { newCols, newRows in
                    relay.enqueueResize(cols: Int(newCols), rows: Int(newRows))
                }
                pane.addGridOwnershipObserver(for: connectionID) { newOwner, currentCols, currentRows in
                    let shouldPin = !writable || (newOwner != .web(connectionID))
                    relay.enqueueOwnershipChange(
                        pinFixedGrid: shouldPin,
                        cols: Int(currentCols),
                        rows: Int(currentRows)
                    )
                }
                bootstrap = AttachedPaneBootstrap(
                    cols: cols,
                    rows: rows,
                    pinFixedGrid: pinFixedGrid,
                    snapshot: snapshot,
                    outputObserverID: outID,
                    resizeObserverID: rszID
                )
            } else {
                bootstrap = nil
            }

            guard let self, let connection else {
                relay.stop()
                weakSentinel.disarm()
                if let bootstrap {
                    if let found = lookup(paneID), !found.pane.isClosed {
                        found.pane.removeOutputObserver(bootstrap.outputObserverID)
                        found.pane.removeResizeObserver(bootstrap.resizeObserverID)
                        found.pane.removeGridOwnershipObserver(for: connectionID)
                    }
                }
                return
            }

            self.ioQueue.async {
                guard let bootstrap else {
                    relay.stop()
                    weakSentinel.disarm()
                    if !connection.isClosed {
                        self.evictMobileInputMode(for: paneID)
                        self.sendPlainTextError(to: connection, status: 410, message: "Gone")
                    }
                    return
                }

                let outputObserverID = bootstrap.outputObserverID
                let resizeObserverID = bootstrap.resizeObserverID
                let cleanupObservers: () -> Void = { [weak self] in
                    relay.stop()
                    weakSentinel.disarm()
                    Task { @MainActor [weak self] in
                        if let found = lookup(paneID), !found.pane.isClosed {
                            found.pane.removeOutputObserver(outputObserverID)
                            found.pane.removeResizeObserver(resizeObserverID)
                            found.pane.removeGridOwnershipObserver(for: connectionID)
                        } else {
                            self?.evictMobileInputMode(for: paneID)
                        }
                    }
                }

                guard !connection.isClosed else {
                    cleanupObservers()
                    return
                }

                connection.setOnClose(cleanupObservers)

                let acceptDigest = Insecure.SHA1.hash(data: Data((wsKey + Self.websocketGUID).utf8))
                let acceptValue = Data(acceptDigest).base64EncodedString()
                let handshake = [
                    "HTTP/1.1 101 Switching Protocols",
                    "Upgrade: websocket",
                    "Connection: Upgrade",
                    "Sec-WebSocket-Accept: \(acceptValue)",
                    "Cache-Control: no-store",
                    "Referrer-Policy: no-referrer",
                    "",
                    ""
                ].joined(separator: "\r\n")

                guard connection.enqueueWrite(Data(handshake.utf8)) else {
                    connection.closeNowOnIOQueue()
                    return
                }
                connection.markWebSocketUpgraded()
                connection.markActivity()

                // Frame 1: Out-of-band write permission JSON text frame.
                guard connection.sendWebSocketText(ControlMessage.writePermission(writable).jsonText) else {
                    connection.closeNowOnIOQueue()
                    return
                }

                // Frame 2: Out-of-band mobile input mode JSON text frame (`buffer` | `live`) for writable sessions.
                if writable {
                    let mode = self.currentMobileInputMode(for: paneID)
                    guard connection.sendWebSocketText(ControlMessage.mobileInputMode(mode).jsonText) else {
                        connection.closeNowOnIOQueue()
                        return
                    }
                }

                // Frame 3: Out-of-band grid geometry/ownership JSON text frame.
                let gridControl: ControlMessage = bootstrap.pinFixedGrid
                    ? .gridPin(cols: bootstrap.cols, rows: bootstrap.rows)
                    : .gridOwner
                guard connection.sendWebSocketText(gridControl.jsonText) else {
                    connection.closeNowOnIOQueue()
                    return
                }

                // Frame 4: Full-color SGR ANSI initial viewport + scrollback snapshot in a binary frame (`0x2`).
                if !bootstrap.snapshot.isEmpty {
                    guard connection.sendWebSocketBinary(Data(bootstrap.snapshot.utf8)) else {
                        connection.closeNowOnIOQueue()
                        return
                    }
                }

                // Atomically flush queued PTY output/resize events and transition to live streaming.
                guard relay.flushAndBeginLiveStreaming(pinFixedGrid: bootstrap.pinFixedGrid) else {
                    connection.closeNowOnIOQueue()
                    return
                }

                let pingInterval = max(0.05, self.webSocketPingInterval)
                let livenessTimeout = max(pingInterval, self.webSocketLivenessTimeout)
                connection.startPingTimerOnIOQueue(
                    interval: pingInterval,
                    livenessTimeout: livenessTimeout,
                    isStillAuthorized: { [weak self] in
                        self?.validateToken(token, paneID: paneID, requireWritable: writable) ?? false
                    }
                )

                state.phase = .webSocket(paneID: paneID, token: token, writable: writable)
                self.notifyConnectionsChanged()
                if state.availableBytes > 0 {
                    self.processWebSocketBufferOnIOQueue(
                        connection: connection,
                        state: state,
                        paneID: paneID,
                        token: token,
                        writable: writable
                    )
                }
            }
        }
    }

    // MARK: - Word-Wide RFC 6455 XOR Unmasking & Incremental Frame Parser

    /// Unmasks a client-to-server RFC 6455 WebSocket payload using word-wide 64-bit XOR operations.
    static func unmaskWebSocketPayload(
        _ source: UnsafeRawBufferPointer,
        maskKey: (UInt8, UInt8, UInt8, UInt8)
    ) -> Data {
        let count = source.count
        guard count > 0, let srcBase = source.baseAddress else { return Data() }

        var output = Data(count: count)
        output.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }

            #if _endian(little)
            let mask32 = UInt32(maskKey.0)
                | (UInt32(maskKey.1) << 8)
                | (UInt32(maskKey.2) << 16)
                | (UInt32(maskKey.3) << 24)
            #else
            let mask32 = (UInt32(maskKey.0) << 24)
                | (UInt32(maskKey.1) << 16)
                | (UInt32(maskKey.2) << 8)
                | UInt32(maskKey.3)
            #endif
            let mask64 = UInt64(mask32) | (UInt64(mask32) << 32)

            var offset = 0
            let alignedLimit = count & ~7
            while offset < alignedLimit {
                var word = srcBase.loadUnaligned(fromByteOffset: offset, as: UInt64.self) ^ mask64
                withUnsafeBytes(of: &word) { wordRaw in
                    if let wordBase = wordRaw.baseAddress {
                        dstBase.advanced(by: offset).copyMemory(from: wordBase, byteCount: 8)
                    }
                }
                offset += 8
            }

            let srcBytes = srcBase.assumingMemoryBound(to: UInt8.self)
            let dstBytes = dstBase.assumingMemoryBound(to: UInt8.self)
            while offset < count {
                let keyByte: UInt8
                switch offset & 3 {
                case 0: keyByte = maskKey.0
                case 1: keyByte = maskKey.1
                case 2: keyByte = maskKey.2
                default: keyByte = maskKey.3
                }
                dstBytes[offset] = srcBytes[offset] ^ keyByte
                offset += 1
            }
        }
        return output
    }

    private func closeWebSocketOnIOQueue(_ connection: Connection, state: SessionState, payload: Data) {
        state.phase = .closed
        state.rxBuffer.removeAll(keepingCapacity: false)
        state.rxOffset = 0
        _ = connection.sendWebSocketFrame(opcode: 0x8, payload: payload, closeAfterDrain: true)
    }

    private func processWebSocketBufferOnIOQueue(
        connection: Connection,
        state: SessionState,
        paneID: UUID,
        token: String,
        writable: Bool
    ) {
        while !connection.isClosed {
            guard state.availableBytes >= 2 else { return }
            let baseIdx = state.rxBuffer.startIndex + state.rxOffset
            let b0 = state.rxBuffer[baseIdx]
            let b1 = state.rxBuffer[baseIdx + 1]
            let fin = (b0 & 0x80) != 0
            let rsv = b0 & 0x70
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var headerLen = 2

            // RFC 6455 §5.1 / §5.2: Client frames MUST be masked and RSV bits MUST be 0.
            guard masked, rsv == 0 else {
                closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                return
            }

            // RFC 6455 §5.2 / §5.5: Control frames MUST NOT be fragmented and MUST have payload <= 125 bytes.
            let isControlFrame = (opcode & 0x08) != 0
            if isControlFrame {
                guard fin, payloadLen <= 125, (opcode == 0x8 || opcode == 0x9 || opcode == 0xA) else {
                    closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                    return
                }
            } else if opcode != 0x0 && opcode != 0x1 && opcode != 0x2 {
                closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                return
            }

            if payloadLen == 126 {
                headerLen += 2
                guard state.availableBytes >= headerLen else { return }
                let hi = Int(state.rxBuffer[baseIdx + 2])
                let lo = Int(state.rxBuffer[baseIdx + 3])
                payloadLen = (hi << 8) | lo
            } else if payloadLen == 127 {
                headerLen += 8
                guard state.availableBytes >= headerLen else { return }
                var len64: UInt64 = 0
                for i in 0..<8 {
                    len64 = (len64 << 8) | UInt64(state.rxBuffer[baseIdx + 2 + i])
                }
                guard len64 <= UInt64(Self.maxWebSocketPayloadBytes) else {
                    closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xF1]))
                    return
                }
                payloadLen = Int(len64)
            }

            guard payloadLen <= Self.maxWebSocketPayloadBytes else {
                closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xF1]))
                return
            }

            let maskOffset = headerLen
            headerLen += 4
            let totalFrameLen = headerLen + payloadLen
            guard state.availableBytes >= totalFrameLen else { return }

            let maskKey = (
                state.rxBuffer[baseIdx + maskOffset],
                state.rxBuffer[baseIdx + maskOffset + 1],
                state.rxBuffer[baseIdx + maskOffset + 2],
                state.rxBuffer[baseIdx + maskOffset + 3]
            )

            let payload: Data = state.rxBuffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, payloadLen > 0 else { return Data() }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: state.rxOffset + headerLen), count: payloadLen)
                return Self.unmaskWebSocketPayload(slice, maskKey: maskKey)
            }

            state.consume(totalFrameLen)
            connection.markActivity()

            switch opcode {
            case 0x8: // Close
                closeWebSocketOnIOQueue(connection, state: state, payload: Data(payload.prefix(2)))
                return
            case 0x9: // Ping
                guard connection.sendWebSocketFrame(opcode: 0xA, payload: Data(payload.prefix(125))) else {
                    connection.closeNowOnIOQueue()
                    return
                }
                continue
            case 0xA: // Pong
                continue
            case 0x0: // Continuation
                guard let activeOp = state.fragmentedOpcode else {
                    closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                    return
                }
                guard state.fragmentedPayload.count + payload.count <= Self.maxWebSocketPayloadBytes else {
                    closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xF1]))
                    return
                }
                state.fragmentedPayload.append(payload)
                if fin {
                    let complete = state.fragmentedPayload
                    state.fragmentedOpcode = nil
                    state.fragmentedPayload.removeAll(keepingCapacity: false)
                    if activeOp == 0x1 || activeOp == 0x2 {
                        guard handleClientMessageOnIOQueue(
                            complete,
                            from: connection,
                            state: state,
                            paneID: paneID,
                            token: token,
                            writable: writable
                        ) else { return }
                    }
                }
            case 0x1, 0x2: // Text / Binary
                // RFC 6455 §5.4: Data frames MUST NOT be interleaved inside an unfinished fragmented message.
                guard state.fragmentedOpcode == nil else {
                    closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                    return
                }
                if fin {
                    guard handleClientMessageOnIOQueue(
                        payload,
                        from: connection,
                        state: state,
                        paneID: paneID,
                        token: token,
                        writable: writable
                    ) else { return }
                } else {
                    state.fragmentedOpcode = opcode
                    state.fragmentedPayload = payload
                }
            default:
                closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xEA]))
                return
            }
        }
    }

    private func handleClientMessageOnIOQueue(
        _ payload: Data,
        from connection: Connection,
        state: SessionState,
        paneID: UUID,
        token: String,
        writable: Bool
    ) -> Bool {
        // Re-check grant validity on every client frame so revocation or expiry takes effect immediately.
        guard validateToken(token, paneID: paneID, requireWritable: writable) else {
            closeWebSocketOnIOQueue(connection, state: state, payload: Data([0x03, 0xF0]))
            return false
        }

        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = obj["type"] as? String else {
            return true
        }

        let lookup = paneLookup
        switch type {
        case "input":
            guard writable,
                  let text = obj["data"] as? String,
                  !text.isEmpty,
                  text.utf8.count <= 65_536 else {
                return true
            }
            // Automated xterm.js terminal-query responses (DA/DSR/CPR/DECRQM/OSC color/DCS/Kitty)
            // duplicate the local Ghostty VT engine's authoritative replies and must never be
            // echoed into the PTY or steal grid ownership.
            if Self.isAutomatedTerminalReport(text) {
                return true
            }
            let claimsOwnership = Self.shouldClaimWebGridOwnership(forInput: text)
            let isFocusReport = Self.isFocusReportOnly(text)
            let inputData = Data(text.utf8)
            let connID = connection.id
            connection.enqueueMainActorAction {
                guard let found = lookup(paneID), !found.pane.isClosed else { return }
                if claimsOwnership {
                    found.pane.claimWebGridOwnership(connectionID: connID, explicit: false)
                } else if isFocusReport && !found.pane.canWebClientResize(connID) {
                    // Do not let a background/follower browser's Focus-Out/In clobber desktop focus.
                    return
                }
                found.pane.send(inputData)
            }

        case "resize":
            guard writable else { return true }
            let rawCols = (obj["cols"] as? Int) ?? (obj["cols"] as? Double).map(Int.init)
            let rawRows = (obj["rows"] as? Int) ?? (obj["rows"] as? Double).map(Int.init)
            guard let cols = rawCols, let rows = rawRows else { return true }
            let clampedCols = UInt16(max(20, min(500, cols)))
            let clampedRows = UInt16(max(5, min(200, rows)))
            let connID = connection.id
            connection.enqueueMainActorAction {
                guard let found = lookup(paneID), !found.pane.isClosed else { return }
                if found.pane.canWebClientResize(connID) {
                    found.pane.resize(columns: clampedCols, rows: clampedRows)
                }
            }

        case "grid_mode":
            guard writable, let mode = obj["mode"] as? String else { return true }
            let connID = connection.id
            connection.enqueueMainActorAction {
                guard let found = lookup(paneID), !found.pane.isClosed else { return }
                if mode == "owner" {
                    found.pane.claimWebGridOwnership(connectionID: connID, explicit: true)
                } else if mode == "follow" {
                    found.pane.yieldWebGridOwnership(connectionID: connID, explicitFollow: true)
                }
            }

        case "scroll":
            // Wheel sequences are input to whatever runs on the alternate screen (vim, less),
            // so like every other write to the PTY they need a writable connection.
            guard writable,
                  let seq = obj["data"] as? String,
                  Self.isValidSGRWheelSequence(seq) else {
                return true
            }
            let now = Date()
            if now.timeIntervalSince(state.scrollWindowStart) >= 1.0 {
                state.scrollWindowStart = now
                state.scrollCountInWindow = 0
            }
            state.scrollCountInWindow += 1
            guard state.scrollCountInWindow <= 30 else { return true }

            let seqData = Data(seq.utf8)
            connection.enqueueMainActorAction {
                guard let found = lookup(paneID), !found.pane.isClosed else { return }
                if tc_terminal_alternate_screen(found.pane.engine) {
                    found.pane.send(seqData)
                }
            }

        case "ping":
            // The page's liveness check (sent while idle): a stalled link must stop saying "connected".
            connection.sendWebSocketText(ControlMessage.pong.jsonText)

        case "mobile_input_mode":
            guard writable,
                  let mode = obj["mode"] as? String,
                  (mode == "buffer" || mode == "live") else {
                return true
            }
            setMobileInputMode(mode, for: paneID, excludingConnectionID: connection.id)

        default:
            break
        }
        return true
    }

    /// Returns `true` when `text` consists solely of automated terminal-emulator responses
    /// (DA1/DA2/DA3, DSR/CPR, DECRQM, Kitty keyboard query, OSC color replies, or DCS replies)
    /// that xterm.js emits automatically in reaction to PTY output rather than user typing.
    static func isAutomatedTerminalReport(_ text: String) -> Bool {
        consumeTerminalTokens(text, allowFocus: false, allowPassiveMotion: false)
    }

    /// Returns `true` when `text` consists solely of DEC Mode 1004 Focus-In (`\e[I`) / Focus-Out (`\e[O`).
    static func isFocusReportOnly(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var idx = text.startIndex
        while idx < text.endIndex {
            guard text[idx...].hasPrefix("\u{1B}[I") || text[idx...].hasPrefix("\u{1B}[O") else {
                return false
            }
            idx = text.index(idx, offsetBy: 3)
        }
        return true
    }

    /// Returns `true` only for genuine user-initiated web input that should claim
    /// Last-Active-Writer Wins grid ownership (never automated query replies, focus changes,
    /// or passive mouse hover motion).
    static func shouldClaimWebGridOwnership(forInput text: String) -> Bool {
        !consumeTerminalTokens(text, allowFocus: true, allowPassiveMotion: true)
    }

    private static func consumeTerminalTokens(
        _ text: String,
        allowFocus: Bool,
        allowPassiveMotion: Bool
    ) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return false }
        var i = 0
        let n = bytes.count
        let passiveMotionButtons: Set<Int> = [35, 39, 43, 47, 51, 55, 59, 63]

        func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

        while i < n {
            guard bytes[i] == 0x1B, i + 1 < n else { return false }
            let next = bytes[i + 1]
            switch next {
            case 0x5B: // CSI `\e[`
                var j = i + 2
                guard j < n else { return false }
                // Focus-In `\e[I` / Focus-Out `\e[O`
                if allowFocus, (bytes[j] == 0x49 || bytes[j] == 0x4F) {
                    i = j + 1
                    continue
                }
                // Passive SGR mouse motion `\e[<btn;x;yM|m`
                if allowPassiveMotion, bytes[j] == 0x3C { // '<'
                    var k = j + 1
                    let btnStart = k
                    while k < n && isDigit(bytes[k]) { k += 1 }
                    guard k > btnStart, k < n, bytes[k] == 0x3B,
                          let btn = Int(String(decoding: bytes[btnStart..<k], as: UTF8.self)),
                          passiveMotionButtons.contains(btn) else { return false }
                    k += 1
                    let xStart = k
                    while k < n && isDigit(bytes[k]) { k += 1 }
                    guard k > xStart, k < n, bytes[k] == 0x3B else { return false }
                    k += 1
                    let yStart = k
                    while k < n && isDigit(bytes[k]) { k += 1 }
                    guard k > yStart, k < n, (bytes[k] == 0x4D || bytes[k] == 0x6D) else { return false }
                    i = k + 1
                    continue
                }
                // Optional private prefix (`?`, `>`, `=`)
                let prefix = bytes[j]
                let hasPrefix = (prefix == 0x3F || prefix == 0x3E || prefix == 0x3D)
                if hasPrefix { j += 1 }
                let paramStart = j
                while j < n && (isDigit(bytes[j]) || bytes[j] == 0x3B) { j += 1 }
                let hasParams = j > paramStart
                guard j < n else { return false }
                let final = bytes[j]
                // DA1/DA2/DA3: `\e[?...c`, `\e[>...c`, `\e[=...c`
                if hasPrefix && final == 0x63 { // 'c'
                    i = j + 1
                    continue
                }
                // DSR/CPR: `\e[row;colR`, `\e[?row;colR`, `\e[0n`, `\e[?0n`
                // Exclude `\e[1;<2..16>R` (Shift/Alt/Ctrl+F3) from dropped reports so function keys pass through.
                if (!hasPrefix || prefix == 0x3F), hasParams, (final == 0x52 || final == 0x6E) { // 'R' | 'n'
                    if !hasPrefix && final == 0x52 {
                        let params = String(decoding: bytes[paramStart..<j], as: UTF8.self)
                        let parts = params.split(separator: ";")
                        if parts.count == 2,
                           let row = Int(parts[0]), let col = Int(parts[1]),
                           row == 1 && (2...16).contains(col) {
                            return false
                        }
                    }
                    i = j + 1
                    continue
                }
                // Kitty keyboard flags reply: `\e[?flags u`
                if hasPrefix && prefix == 0x3F && final == 0x75 { // 'u'
                    i = j + 1
                    continue
                }
                // DECRQM reply: `\e[?...$y` or `\e[...$y`
                if (!hasPrefix || prefix == 0x3F), hasParams, final == 0x24, j + 1 < n, bytes[j + 1] == 0x79 { // '$y'
                    i = j + 2
                    continue
                }
                return false

            case 0x5D: // OSC `\e]`
                var j = i + 2
                let numStart = j
                while j < n && isDigit(bytes[j]) { j += 1 }
                guard j > numStart, j < n, bytes[j] == 0x3B,
                      let oscNum = Int(String(decoding: bytes[numStart..<j], as: UTF8.self)),
                      (oscNum == 4 || oscNum == 10 || oscNum == 11 || oscNum == 12 || oscNum == 17 || oscNum == 19) else {
                    return false
                }
                j += 1
                var terminated = false
                while j < n {
                    if bytes[j] == 0x07 { // BEL
                        i = j + 1
                        terminated = true
                        break
                    }
                    if bytes[j] == 0x1B && j + 1 < n && bytes[j + 1] == 0x5C { // ST `\e\\`
                        i = j + 2
                        terminated = true
                        break
                    }
                    j += 1
                }
                guard terminated else { return false }

            case 0x50: // DCS `\eP...\e\\`
                var j = i + 2
                var terminated = false
                while j + 1 < n {
                    if bytes[j] == 0x1B && bytes[j + 1] == 0x5C {
                        i = j + 2
                        terminated = true
                        break
                    }
                    j += 1
                }
                guard terminated else { return false }

            default:
                return false
            }
        }
        return true
    }
}
