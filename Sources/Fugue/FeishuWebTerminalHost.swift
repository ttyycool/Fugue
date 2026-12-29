import Foundation

/// Owns the local `FeishuWebTerminalServer`, outbound `FeishuWebTerminalRelayClient`, stable
/// persisted `(tunnelID, tunnelSecret)` + auth token wiring, relay state observation, and
/// Feishu card URL / one-time ticket generation.
@MainActor
final class FeishuWebTerminalHost {
    let server: FeishuWebTerminalServer
    private(set) var relayClient: FeishuWebTerminalRelayClient
    private(set) var relayState: FeishuWebTerminalRelayState = .disconnected {
        didSet {
            if relayState != oldValue {
                onRelayStateChange?(relayState)
            }
        }
    }
    private(set) var activeRelayEndpoint: FeishuWebTerminalRelayEndpoint?

    var onRelayStateChange: ((FeishuWebTerminalRelayState) -> Void)?
    var onServerEndpointChanged: (() -> Void)?

    /// fugue-server's web terminal, in server mode, for the panes it hosts: their links come from
    /// it (its web page, through its relay), never from this app's server and relay.
    struct ServerLinks {
        /// Whether the server hosts the pane's terminal.
        var hostsPane: (UUID) -> Bool
        /// A one-time link from the server, or nil when it cannot make one.
        var issue: (_ paneID: UUID, _ writable: Bool, _ workspace: Bool) -> FeishuWebTerminalLink?
    }
    var serverLinks: ServerLinks?

    private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .app,
        initialPreferences: FeishuBridgePreferences,
        paneLookup: @escaping FeishuWebTerminalServer.PaneLookup,
        desktopThemeIDProvider: (@MainActor @Sendable (UUID) -> String?)? = nil,
        navigator: FeishuWebTerminalNavigator? = nil
    ) {
        self.defaults = defaults
        let webServer = FeishuWebTerminalServer(paneLookup: paneLookup)
        webServer.desktopThemeIDProvider = desktopThemeIDProvider
        webServer.navigator = navigator
        self.server = webServer

        let relayIdentity = FeishuWebTerminalRelayClient.loadOrCreatePersistedIdentity(
            defaults: defaults,
            preferredTunnelID: initialPreferences.trimmedWebTerminalRelayTunnelID
        )
        let client = FeishuWebTerminalRelayClient(
            tunnelID: relayIdentity.tunnelID,
            tunnelSecret: relayIdentity.tunnelSecret,
            authToken: initialPreferences.trimmedWebTerminalRelayAuthToken,
            localPortProvider: { webServer.port }
        )
        self.relayClient = client
        attachRelayStateObserver(to: client)
    }

    deinit {
        relayClient.onStateChange = nil
        relayClient.stop()
        // Never block the deallocating thread (typically MainActor) waiting for socket teardown.
        let serverToStop = server
        DispatchQueue.global(qos: .utility).async {
            serverToStop.stop()
        }
    }

    private func attachRelayStateObserver(to client: FeishuWebTerminalRelayClient) {
        client.onStateChange = { [weak self, weak client] newState in
            Task { @MainActor [weak self, weak client] in
                guard let self, let client, self.relayClient === client else { return }
                self.relayState = newState
            }
        }
    }

    /// Synchronizes the relay client's persisted tunnel identity and bearer auth token with
    /// `preferences`. Returns `true` when relay configuration changed and requires restart.
    @discardableResult
    func syncRelayConfiguration(preferences: FeishuBridgePreferences) -> Bool {
        let preferredTunnelID = preferences.trimmedWebTerminalRelayTunnelID
        let desiredAuthToken = preferences.trimmedWebTerminalRelayAuthToken
        let needsNewClient =
            FeishuBridgePreferences.isValidRelayTunnelID(preferredTunnelID) &&
            preferredTunnelID != relayClient.tunnelID
        if needsNewClient {
            let identity = FeishuWebTerminalRelayClient.loadOrCreatePersistedIdentity(
                defaults: defaults,
                preferredTunnelID: preferredTunnelID
            )
            let oldClient = relayClient
            oldClient.onStateChange = nil
            oldClient.stop()
            let webServer = server
            let newClient = FeishuWebTerminalRelayClient(
                tunnelID: identity.tunnelID,
                tunnelSecret: identity.tunnelSecret,
                authToken: desiredAuthToken,
                localPortProvider: { webServer.port }
            )
            attachRelayStateObserver(to: newClient)
            relayClient = newClient
            activeRelayEndpoint = nil
            relayState = .disconnected
            return true
        }
        let normalizedAuth: String? = desiredAuthToken.isEmpty ? nil : desiredAuthToken
        if relayClient.authToken != normalizedAuth {
            relayClient.updateAuthToken(desiredAuthToken)
            return true
        }
        return false
    }

    func shouldRunWebTerminal(preferences: FeishuBridgePreferences) -> Bool {
        (preferences.enabled && preferences.hasCredentials) || preferences.webShellEnabled
    }

    func syncPermanentAccessToken(preferences: FeishuBridgePreferences) {
        if preferences.webShellEnabled {
            let token = FeishuCredentialStore.loadOrCreateWebShellToken(defaults: defaults)
            server.setPermanentAccessToken(token)
        } else {
            server.setPermanentAccessToken(nil)
        }
    }

    @discardableResult
    func rotatePermanentAccessToken(preferences: FeishuBridgePreferences) -> String? {
        let fresh = FeishuCredentialStore.rotateWebShellToken(defaults: defaults)
        if preferences.webShellEnabled {
            server.setPermanentAccessToken(fresh)
            return permanentPortalURL(preferences: preferences, includeToken: true)
        }
        return nil
    }

    func permanentPortalURL(
        preferences: FeishuBridgePreferences,
        paneID: UUID? = nil,
        includeToken: Bool = true
    ) -> String? {
        guard preferences.webShellEnabled else { return nil }
        if !server.isRunning {
            ensureServer(preferences: preferences)
        }
        if server.permanentAccessToken == nil {
            syncPermanentAccessToken(preferences: preferences)
        }
        return server.buildPermanentPortalURLString(
            externalBaseURL: effectiveExternalBaseURL(preferences: preferences),
            paneID: paneID,
            includeToken: includeToken
        )
    }

    func ensureServer(preferences: FeishuBridgePreferences, forceRestart: Bool = false) {
        let bindAddr = preferences.webTerminalBindAllInterfaces ? "0.0.0.0" : "127.0.0.1"
        let rawPort = preferences.webTerminalPort
        let preferredPort: UInt16
        if (1...65535).contains(rawPort) {
            preferredPort = UInt16(rawPort)
        } else if preferences.webShellEnabled {
            preferredPort = FeishuWebTerminalServer.defaultPermanentPort
        } else {
            preferredPort = 0
        }
        let previousPort = server.port
        let previousBind = server.bindAddress
        if forceRestart {
            server.stop()
        }
        do {
            try server.start(bindAddress: bindAddr, preferredPort: preferredPort)
        } catch {
            FeishuBridgeLogger.lifecycle.warning("Web terminal server start failed on \(bindAddr, privacy: .public): \(error.localizedDescription, privacy: .public)")
            if bindAddr != "127.0.0.1" {
                do {
                    try server.start(bindAddress: "127.0.0.1", preferredPort: preferredPort)
                } catch {
                    FeishuBridgeLogger.lifecycle.warning("Web terminal server loopback fallback failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        syncPermanentAccessToken(preferences: preferences)
        if server.port != 0 && (server.port != previousPort || server.bindAddress != previousBind) {
            onServerEndpointChanged?()
        }
    }

    func ensureRelay(preferences: FeishuBridgePreferences, forceRestart: Bool = false) {
        guard shouldRunWebTerminal(preferences: preferences) && preferences.webTerminalRelayEnabled,
              let endpoint = preferences.webTerminalRelayEndpoint else {
            activeRelayEndpoint = nil
            relayClient.stop()
            relayState = .disconnected
            return
        }
        if forceRestart || activeRelayEndpoint != endpoint || relayState == .disconnected {
            activeRelayEndpoint = endpoint
            relayClient.start(endpoint: endpoint)
        }
    }

    func reconnectRelay(preferences: FeishuBridgePreferences) {
        guard shouldRunWebTerminal(preferences: preferences) else { return }
        ensureServer(preferences: preferences)
        ensureRelay(preferences: preferences, forceRestart: true)
    }

    func stop() {
        activeRelayEndpoint = nil
        relayClient.stop()
        server.setPermanentAccessToken(nil)
        server.stop()
        relayState = .disconnected
    }

    func revoke(paneID: UUID) {
        server.revoke(paneID: paneID)
    }

    func revokeWorkspaceSessions() {
        server.revokeWorkspaceSessions()
    }

    func revokeViewAccess(_ audiences: Set<FeishuWebTerminalViewAudience>) {
        server.revokeViewAccess(audiences)
    }

    /// The audiences whose read-only access `new` takes away compared with `old`: collaborator
    /// grants that are gone (revoked, expired, used up, or their pane closed) and guests once
    /// guest viewing is turned off.
    static func viewAudiencesRevoked(
        from old: FeishuBridgePreferences,
        to new: FeishuBridgePreferences
    ) -> Set<FeishuWebTerminalViewAudience> {
        let remaining = Set(new.collaboratorGrants.map(\.id))
        var revoked = Set(
            old.collaboratorGrants
                .filter { !remaining.contains($0.id) }
                .map { FeishuWebTerminalViewAudience.collaborator(grantID: $0.id) }
        )
        if old.allowGuestReadOnlyWebTerminal && !new.allowGuestReadOnlyWebTerminal {
            revoked.insert(.guest)
        }
        return revoked
    }

    /// Who a read-only link is for when the caller is not the owner, and how long it may live:
    /// a collaborator's link never outlasts the grant that allowed it.
    static func viewAccess(
        forCollaboratorGrant grant: FeishuCollaboratorGrant?,
        now: Date = Date()
    ) -> (audience: FeishuWebTerminalViewAudience, lifetime: TimeInterval?) {
        guard let grant else { return (.guest, nil) }
        let lifetime = grant.expiresAt.map {
            min(FeishuWebTerminalServer.defaultGrantLifetime, $0.timeIntervalSince(now))
        }
        return (.collaborator(grantID: grant.id), lifetime)
    }

    func effectiveExternalBaseURL(preferences: FeishuBridgePreferences) -> String {
        if preferences.webTerminalRelayEnabled,
           let endpoint = preferences.webTerminalRelayEndpoint {
            return relayClient.publicBaseURL(for: endpoint)
        }
        return preferences.trimmedWebTerminalExternalBaseURL
    }

    /// Computes card button URL / callback behavior for a topic root card.
    /// Never embeds writable tokens inside any forwardable TopicRootCard (neither DM nor Group).
    func cardOptions(
        for paneID: UUID,
        isGroup: Bool,
        preferences: FeishuBridgePreferences
    ) -> (url: String?, enableCallback: Bool) {
        if serverLinks?.hostsPane(paneID) == true {
            // The button asks for a link when pressed (`open_web_terminal`), from the server.
            return (nil, true)
        }
        if preferences.enabled && preferences.hasCredentials && !server.isRunning {
            ensureServer(preferences: preferences)
        }
        guard server.isRunning else {
            return (nil, false)
        }
        if preferences.allowInboundControl {
            return (nil, true)
        }
        if isGroup {
            return (nil, true)
        }
        let link = server.issueLink(
            paneID: paneID,
            writable: false,
            externalBaseURL: effectiveExternalBaseURL(preferences: preferences)
        )
        return (link?.url, false)
    }

    /// `viewAccess` names the collaborator or guest a read-only link is for; `nil` means the owner.
    func issueAccessLink(
        for paneID: UUID,
        writable: Bool,
        workspace: Bool,
        preferences: FeishuBridgePreferences,
        viewAccess: (audience: FeishuWebTerminalViewAudience, lifetime: TimeInterval?)? = nil
    ) -> FeishuWebTerminalLink? {
        if let serverLinks, serverLinks.hostsPane(paneID) {
            // A read-only link is the owner's choice of audience: the server's are one-time links.
            if let lifetime = viewAccess?.lifetime, lifetime <= 0 { return nil }
            return serverLinks.issue(paneID, writable, writable && workspace)
        }
        if !server.isRunning {
            ensureServer(preferences: preferences)
        }
        if preferences.webTerminalRelayEnabled && !relayState.isConnected {
            ensureRelay(preferences: preferences)
        }
        let baseURL = effectiveExternalBaseURL(preferences: preferences)
        if writable {
            return server.issueOneTimeTicketLink(
                paneID: paneID,
                writable: true,
                externalBaseURL: baseURL,
                workspace: workspace
            )
        }
        return issueViewLink(for: paneID, externalBaseURL: baseURL, viewAccess: viewAccess)
    }

    func issueReadOnlyLink(
        for paneID: UUID,
        preferences: FeishuBridgePreferences,
        viewAccess: (audience: FeishuWebTerminalViewAudience, lifetime: TimeInterval?)? = nil
    ) -> FeishuWebTerminalLink? {
        if let serverLinks, serverLinks.hostsPane(paneID) {
            if let lifetime = viewAccess?.lifetime, lifetime <= 0 { return nil }
            return serverLinks.issue(paneID, false, false)
        }
        return issueViewLink(
            for: paneID,
            externalBaseURL: effectiveExternalBaseURL(preferences: preferences),
            viewAccess: viewAccess
        )
    }

    private func issueViewLink(
        for paneID: UUID,
        externalBaseURL: String,
        viewAccess: (audience: FeishuWebTerminalViewAudience, lifetime: TimeInterval?)?
    ) -> FeishuWebTerminalLink? {
        // A grant that has just run out must not yield a link.
        if let lifetime = viewAccess?.lifetime, lifetime <= 0 { return nil }
        return server.issueLink(
            paneID: paneID,
            writable: false,
            externalBaseURL: externalBaseURL,
            lifetime: viewAccess?.lifetime,
            audience: viewAccess?.audience
        )
    }
}
