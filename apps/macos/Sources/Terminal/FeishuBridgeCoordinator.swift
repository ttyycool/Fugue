import AppKit
import Combine
import Foundation
import FugueControlProtocol

/// The app's side of the Feishu integration, all of which fugue-server runs: the bot's connection,
/// the topics it streams, group bindings, scheduled tasks, the web terminal and the relay.
///
/// Kept here: the preferences Settings shows (a copy of the server's, sent to it when the user
/// changes them), what the server reports for the app's own menus and pages (topic routes, group
/// bindings, scheduled tasks, grants), the one-time hand-over of what an earlier version of this
/// app stored, and the question to the Mac's user before someone becomes the bot's owner.
@MainActor
final class FeishuBridgeCoordinator: ObservableObject {
    @Published var preferences: FeishuBridgePreferences
    /// The relay's registration token, from the server's configuration (server mode only).
    @Published private(set) var serverRelayAuthToken = ""
    /// fugue-server's permanent Web Shell (`webshell.status`), in server mode; nil before the
    /// first reply and outside server mode.
    @Published private(set) var serverWebShellStatus: ServerWebShellStatusDTO?
    /// A Web Shell on/off sent to the server and not answered yet.
    private var pendingWebShellEnabled: Bool?
    /// The desktop theme and settings last sent to the server's Web Shell page
    /// (`webShellAppearanceSignature`; nil: none this connection).
    private var lastSentWebShellAppearance: String?
    /// Polls `fugue-server`'s Feishu status while it owns the connection (server mode).
    private var serverStatusTimer: Timer?
    /// The fugue-server connection this app takes its inbound Feishu events from (server mode),
    /// and the task that claims and handles them in the order they arrive.
    private(set) var serverInboundClient: FugueServerClient?
    /// The schedule revision of the server's tasks this app last showed (server-run schedules).
    var lastServerScheduleRevision: UInt64?
    /// The server's grants revision last mirrored (`feishu_grants.v1`).
    var lastServerGrantsRevision: UInt64?
    /// True while the server's settings are written into the preferences (not sent back,
    /// `settings_events.v1`).
    var adoptingServerSettings = false
    /// Changes made here on their way to the server: the server's copy is not adopted meanwhile.
    var pendingServerFeishuPushes = 0
    /// Follows `settings.changed` (`FugueServerSettingsEvents`).
    var serverSettingsObservation: NSObjectProtocol?
    /// Terminals the server streams to Feishu itself (`feishu.status`'s `server_owned_blocks`).
    private(set) var serverOwnedBlockIDs: Set<String> = []
    /// The server's flat group bindings (`feishu_groups.v1`), for the tab menu.
    var serverGroupBindings: [ServerFeishuGroupBindingDTO] = []
    /// The server's pairing revision last seen (`feishu_groups.v1`).
    var lastServerPairingRevision: UInt64?
    /// The server's topic routes as last read (`feishu_routes.v1`); nil without such a server.
    @Published var serverTopicRoutes: ServerFeishuRoutesDTO?
    /// The server connection whose routes were read (`feishu.routes.get`).
    weak var serverRoutesReadClient: FugueServerClient?
    /// Session default groups set here on their way to the server: its copy is not adopted
    /// meanwhile.
    var pendingServerSessionRoutePushes = 0
    /// The server connection this app last handed its topic streaming to (`feishu_sync.v1`).
    weak var serverSyncAttachedClient: FugueServerClient?
    private var serverInboundTask: Task<Void, Never>?
    @Published var isRefreshingRoutableChats = false
    @Published private(set) var topicRoutingRevision: UInt64 = 0
    @Published var statusBanner: (message: String, isError: Bool)?
    /// The groups the bot is in, for the tab menu.
    @Published var discoveredChats: [FeishuDiscoveredChat] = []
    @Published var scheduledTasks: [FeishuScheduledTask] = []
    @Published private(set) var scheduleDedicatedWorkspaceID: UUID? = nil

    // MARK: - Collaborators

    let ownerPairing = FeishuOwnerPairing()
    /// fugue-server's scheduled tasks, shown, and the ones this app kept before the server did.
    let scheduleStore: FeishuScheduleStore
    /// The work calendars of the user's own, read for the title previews.
    var workCalendarFileURL: URL? = FeishuWorkCalendarRegistry.defaultLocalCalendarsURL
    /// The Feishu user tokens an earlier version of this app kept (`attachServerOAuthIfNeeded`).
    let userOAuthVaultURL: URL?
    /// Where an earlier version of this app kept its topics' last screens (`attachServerExitCacheIfNeeded`).
    let exitCacheDirectoryURL: URL

    let defaults: UserDefaults

    private var modelsProvider: () -> [WorkspaceModel]
    var cachedChatModes: [String: String] = [:]
    #if DEBUG
    /// In-memory preview toggle used only by debug/regression harnesses to inspect the populated
    /// Topic Routing Settings card & sheet without configuring real Feishu credentials or secrets.
    @Published var debugTopicRoutingPreviewActive = false
    @Published var debugPendingOpenTopicRoutingSheet = false
    var debugPreviewFlatBindings: [UUID: FeishuGroupBinding] = [:]
    @Published var debugPreviewRoutes: [UUID: FeishuPaneRoute] = [:]
    var debugPreviewRecentChatIDs: Set<String> = []
    #endif

    var allWorkspaceModels: [WorkspaceModel] {
        modelsProvider().filter { !$0.isClosed }
    }

    /// The open pane `paneID` and its session.
    func locatePane(_ paneID: UUID) -> (WorkspaceModel, TerminalPane)? {
        for model in modelsProvider() where !model.isClosed {
            if let pane = model.panes[paneID], !pane.isClosed { return (model, pane) }
        }
        return nil
    }

    func bumpTopicRoutingRevision() {
        topicRoutingRevision &+= 1
    }

    /// Asked before the first person to message an ownerless bot becomes its owner. The app sets
    /// this to an alert (`FeishuOwnerPairingPrompt`); while it is `nil` such pairing is refused.
    var ownerPairingConfirmation: FeishuOwnerPairingConfirmation?
    private var preferencesObservation: AnyCancellable?
    /// Sends a desktop theme change to the Web Shell page at once (open pages switch with it).
    private var webShellThemeObservation: AnyCancellable?
    private var serverConnectObservation: AnyCancellable?
    /// `startIfEnabled` ran: a server that comes back (re)attaches the running bridge.
    private var lifecycleStarted = false
    private var isSavingPreferences = false

    static let scheduleDedicatedWorkspaceIDDefaultsKey = "feishuBridgeScheduleDedicatedWorkspaceID"

    // MARK: - Initialization

    init(
        defaults: UserDefaults = .app,
        userOAuthVaultURL: URL? = nil,
        exitCacheDirectory: URL? = nil,
        modelsProvider: @escaping () -> [WorkspaceModel] = { [] }
    ) {
        self.defaults = defaults
        self.userOAuthVaultURL = userOAuthVaultURL ?? (defaults === UserDefaults.standard ? Self.defaultUserOAuthVaultURL : nil)
        self.exitCacheDirectoryURL = exitCacheDirectory ?? FeishuTopicStore.exitCacheDirectory(defaults: defaults)
        self.modelsProvider = modelsProvider
        self.preferences = FeishuBridgePreferences.load(defaults)
        self.scheduleDedicatedWorkspaceID = defaults
            .string(forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
            .flatMap(UUID.init(uuidString:))
        self.scheduleStore = FeishuScheduleStore(defaults: defaults)
        self.scheduledTasks = scheduleStore.tasks

        preferencesObservation = NotificationCenter.default.publisher(for: FeishuBridgePreferences.didChange, object: defaults)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isSavingPreferences else { return }
                let loaded = FeishuBridgePreferences.load(self.defaults)
                if loaded != self.preferences {
                    let previousWorkspaceName = self.preferences.resolvedScheduleWorkspaceName
                    // Saved by another part of the app: a change of this app's, for the server too.
                    if let client = FugueServerRuntime.shared, client.isConnected {
                        self.pushFeishuPreferenceChange(from: self.preferences, to: loaded, client: client)
                    }
                    self.preferences = loaded
                    if loaded.resolvedScheduleWorkspaceName != previousWorkspaceName {
                        self.syncDedicatedScheduleWorkspaceName(to: loaded.resolvedScheduleWorkspaceName)
                    }
                    self.applyLifecycle()
                }
            }

        // The appearance (light / dark / auto), the theme pair, and the system's appearance under
        // Auto: what `currentDesktopModel`'s theme id reads; and the settings the page takes as its desktop
        // preferences (`webShellPreferenceDefaults`), gathered while a stepper or slider moves.
        // The status poll would send them within 3 s.
        let systemAppearance = NSApplication.shared.publisher(for: \.effectiveAppearance).map { _ in () }
            .delay(for: .milliseconds(150), scheduler: RunLoop.main)
        let pagePreferences = Publishers.MergeMany([
            TerminalTypography.didChange, TerminalBehaviorPreferences.didChange,
            TerminalPaddingPreferences.didChange, NotificationPreferences.didChange,
            TerminalSelectionPreferences.didChange, TerminalInputPreferences.didChange,
            PaneBehaviorPreferences.didChange, WorkspaceInterfaceAppearance.didChange,
            TabIconPreferences.didChange, ChromeButtonPreferences.didChange,
            TerminalSessionPreferences.didChange,
        ].map { NotificationCenter.default.publisher(for: $0) })
            .map { _ in () }
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
        webShellThemeObservation = NotificationCenter.default.publisher(for: WorkspaceModel.localInteractionPreferencesDidChange)
            .merge(with: NotificationCenter.default.publisher(for: WorkspaceThemeSelection.didChange))
            .map { _ in () }
            .merge(with: systemAppearance)
            .merge(with: pagePreferences)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isServerMode, let client = FugueServerRuntime.shared, client.isConnected else { return }
                self.sendWebShellAppearanceIfChanged(client: client)
            }

        serverConnectObservation = NotificationCenter.default.publisher(for: FugueServerRuntime.didConnectNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.lifecycleStarted else { return }
                self.applyLifecycle()
            }
    }

    func makeServerFeishuConfig(_ prefs: FeishuBridgePreferences) -> ServerFeishuConfigDTO {
        ServerFeishuConfigDTO(
            enabled: prefs.enabled,
            domain: prefs.domain == .lark ? "lark" : "feishu",
            app_id: prefs.trimmedAppID,
            app_secret: prefs.trimmedAppSecret,
            receive_id: prefs.trimmedTargetID,
            receive_id_type: prefs.effectiveReceiveIDType.rawValue,
            owner_open_id: prefs.trimmedOwnerOpenID,
            web_terminal_enabled: true,
            web_terminal_port: UInt16(max(0, min(65535, prefs.webTerminalPort))),
            // The relay is the server's own setting (`server.set_config`); an empty host here
            // leaves it alone.
            web_terminal_relay_enabled: false,
            web_terminal_relay_host: "",
            web_terminal_relay_port: UInt16(FeishuWebTerminalRelayEndpoint.defaultRelayPort),
            show_thinking: prefs.showThinkingProcess,
            show_tools: prefs.showToolCalls,
            notify_on_turn_complete: true,
            collaborators: prefs.collaboratorGrants.map { g in
                ServerFeishuCollaboratorDTO(
                    id: g.id,
                    open_id: g.granteeOpenID,
                    display_name: g.granteeName,
                    scope: g.scope.rawValue,
                    enabled: true
                )
            },
            language: Localization.shared.language.resolved == .simplifiedChinese ? "zh-Hans" : "en",
            schedule: Self.serverScheduleSettings(prefs),
            bridge: Self.serverBridgeSettings(prefs)
        )
    }

    // MARK: - Relay in the server's configuration

    /// The relay address as `server-config.json` holds it (`http(s)://host:port[/prefix]`).
    static func serverRelayURL(for prefs: FeishuBridgePreferences) -> String {
        prefs.webTerminalRelayEndpoint?.displayAddress ?? ""
    }

    private func pushRelayToServerConfig(_ prefs: FeishuBridgePreferences, client: FugueServerClient) {
        var patch: [String: Any] = [
            "relay_enabled": prefs.webTerminalRelayEnabled,
            "relay_url": Self.serverRelayURL(for: prefs)
        ]
        // The app's copy of the token is often empty in server mode (the server keeps it): sending
        // that would take the server's tunnel off the relay.
        let token = prefs.trimmedWebTerminalRelayAuthToken
        if !token.isEmpty {
            patch["relay_auth_token"] = token
            serverRelayAuthToken = token
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.serverSetConfig(patch)
            } catch {
                FeishuBridgeLogger.lifecycle.error("fugue-server did not take the relay: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Once per connection: the server's relay is shown here. A server with no relay yet takes
    /// the one these settings had (set before the server owned it).
    private func reconcileRelayWithServerConfig(client: FugueServerClient) {
        let prefs = preferences
        // A server that keeps the one copy (`settings_events.v1`) is given this app's relay once:
        // a relay another client removed later stays removed.
        let followsServer = client.supportsSettingsEvents
        let handOver = !followsServer || !defaults.bool(forKey: Self.relayHandedToServerDefaultsKey)
        // The tunnel this app ran itself had an ID and secret of its own; the relay keeps the ID
        // for that secret, so the public address survives only if the server gets both.
        // A server from before `relay.tunnel_identity` would take the ID without the secret and
        // be refused by the relay, so it gets neither and asks the relay for a new address.
        let ownTunnel = handOver && client.features?.contains("relay.tunnel_identity") == true
            ? FeishuWebTerminalRelayIdentity.persistedIdentityIfAny(
                defaults: defaults, preferredTunnelID: prefs.trimmedWebTerminalRelayTunnelID)
            : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let reply = try? client.serverGetConfig() else { return }
            let server = reply.config
            if handOver, server.relay_url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // The relay goes with the token it asks for: without it a relay that requires
                // one refuses the server's tunnel until the user types the token in again.
                let token = prefs.trimmedWebTerminalRelayAuthToken
                var handedToken = false
                if !Self.serverRelayURL(for: prefs).isEmpty {
                    var patch: [String: Any] = [
                        "relay_enabled": prefs.webTerminalRelayEnabled,
                        "relay_url": Self.serverRelayURL(for: prefs)
                    ]
                    if !token.isEmpty, (server.relay_auth_token ?? "").isEmpty {
                        patch["relay_auth_token"] = token
                        handedToken = true
                    }
                    if let ownTunnel, server.tunnel_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        patch["tunnel_id"] = ownTunnel.tunnelID
                        patch["tunnel_secret"] = ownTunnel.tunnelSecret
                    }
                    do {
                        try client.serverSetConfig(patch)
                    } catch where patch["tunnel_secret"] != nil {
                        // A server that refuses the identity still gets the relay; it then
                        // asks the relay for a new address.
                        patch["tunnel_id"] = nil
                        patch["tunnel_secret"] = nil
                        try? client.serverSetConfig(patch)
                    } catch {}
                }
                DispatchQueue.main.async {
                    self?.serverRelayAuthToken = handedToken ? token : (server.relay_auth_token ?? "")
                    if followsServer { self?.defaults.set(true, forKey: Self.relayHandedToServerDefaultsKey) }
                }
                return
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if followsServer { self.defaults.set(true, forKey: Self.relayHandedToServerDefaultsKey) }
                self.adoptServerRelay(server)
            }
        }
    }

    /// Set once this app's relay was offered to a server that keeps the one copy of it.
    nonisolated static let relayHandedToServerDefaultsKey = "feishuBridgeRelayHandedToServer"

    /// The server's relay, kept in these preferences as legacy storage; never sent back.
    func adoptServerRelay(_ server: ServerConfigDTO) {
        let tokenChanged = serverRelayAuthToken != (server.relay_auth_token ?? "")
        serverRelayAuthToken = server.relay_auth_token ?? ""
        var next = preferences
        next.webTerminalRelayEnabled = server.relay_enabled
        next.webTerminalRelayHost = server.relay_url
        // Port 0: the port in the URL, not the default, which would win over it.
        next.webTerminalRelayPort = FeishuWebTerminalRelayEndpoint
            .parse(host: server.relay_url, port: 0)?
            .port ?? FeishuWebTerminalRelayEndpoint.defaultRelayPort
        guard tokenChanged
            || next.webTerminalRelayEnabled != preferences.webTerminalRelayEnabled
            || Self.serverRelayURL(for: next) != Self.serverRelayURL(for: preferences) else { return }
        // Shown, not sent back: the server already has it.
        preferences = next
        isSavingPreferences = true
        next.save(defaults)
        isSavingPreferences = false
    }

    var isServerMode: Bool {
        FugueServerRuntime.shared?.isConnected ?? false
    }

    // MARK: - Permanent Web Shell in fugue-server

    /// What to do on connecting to a server about the Web Shell token: a server without one takes
    /// the app's (so links saved before keep their token), otherwise the server's state wins.
    enum WebShellMigration: Equatable {
        /// `webshell.adopt_token` with the app's token and on/off.
        case adopt(token: String, enabled: Bool)
        /// The app has Web Shell on but no token to hand over: `webshell.set_enabled` (the server
        /// makes a token).
        case enable
        /// Nothing to hand over; the server's state wins.
        case keepServerState
    }

    nonisolated static func webShellMigration(
        serverHasToken: Bool,
        appToken: String?,
        appEnabled: Bool
    ) -> WebShellMigration {
        guard !serverHasToken else { return .keepServerState }
        let token = (appToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-")
        guard token.count >= 24, token.unicodeScalars.allSatisfy(allowed.contains) else {
            return appEnabled ? .enable : .keepServerState
        }
        return .adopt(token: token, enabled: appEnabled)
    }

    /// `url` with `pane=<lowercase uuid>`, the block the link opens (nil `pane`: `url` as is).
    nonisolated static func webShellURL(_ url: String?, pane: String?) -> String? {
        guard let url, !url.isEmpty else { return nil }
        guard let pane, !pane.isEmpty, var components = URLComponents(string: url) else { return url }
        var items = (components.queryItems ?? []).filter { $0.name != "pane" }
        items.append(URLQueryItem(name: "pane", value: pane.lowercased()))
        components.queryItems = items
        return components.string ?? url
    }

    /// The `pane=` value fugue-server knows `paneID` by: its block's uuid (`block:<UUID>`).
    func permanentWebShellPaneParameter(for paneID: UUID) -> String {
        if let (_, blockID) = serverHostedBlock(for: paneID) {
            let bare = blockID.hasPrefix("block:") ? String(blockID.dropFirst("block:".count)) : blockID
            return bare.lowercased()
        }
        return paneID.uuidString.lowercased()
    }

    /// Once per server connection: hands over the app's token when the server has none, mirrors
    /// the server's on/off into the settings, and sends the page's themes.
    private func reconcileWebShellWithServer(client: FugueServerClient) {
        let appToken = FeishuCredentialStore.loadWebShellToken(defaults: defaults)
        let appEnabled = preferences.webShellEnabled
        lastSentWebShellAppearance = nil
        sendWebShellAppearanceIfChanged(client: client)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard var status = try? client.webShellStatus() else { return }
            switch Self.webShellMigration(serverHasToken: status.has_token, appToken: appToken, appEnabled: appEnabled) {
            case .adopt(let token, let enabled):
                if let adopted = try? client.webShellAdoptToken(token, enabled: enabled) { status = adopted }
            case .enable:
                if let enabled = try? client.webShellSetEnabled(true) { status = enabled }
            case .keepServerState:
                break
            }
            DispatchQueue.main.async { self?.applyServerWebShellStatus(status) }
        }
    }

    func refreshServerWebShellStatus(client: FugueServerClient) {
        sendWebShellAppearanceIfChanged(client: client)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let status = try? client.webShellStatus() else { return }
            DispatchQueue.main.async { self?.applyServerWebShellStatus(status) }
        }
    }

    private func applyServerWebShellStatus(_ status: ServerWebShellStatusDTO) {
        guard isServerMode else { return }
        if serverWebShellStatus != status {
            serverWebShellStatus = status
        }
        // The server's on/off is the setting: shown, not sent back. Not while a change made here
        // is on its way to the server (an older status would undo it).
        if pendingWebShellEnabled == nil, preferences.webShellEnabled != status.enabled {
            var next = preferences
            next.webShellEnabled = status.enabled
            preferences = next
            isSavingPreferences = true
            next.save(defaults)
            isSavingPreferences = false
        }
    }

    /// The page's theme catalog, the desktop's theme and (`defaults`) the app's settings as the
    /// page's desktop preferences, for `webshell.set_appearance`.
    /// Without defaults (no window open) the server keeps the ones it has.
    nonisolated static func webShellAppearanceParams(themeID: String?, defaults: [String: Any] = [:]) -> [String: Any] {
        var params: [String: Any] = [
            "themes": WebShellThemeCatalog.themesPayload(),
            "desktop_theme_id": themeID.flatMap { WorkspaceThemes.theme($0)?.id } ?? "merino-dark",
        ]
        if !defaults.isEmpty {
            params["defaults"] = defaults
        }
        return params
    }

    /// The app's settings as the Web Shell page's desktop preferences (dotted keys; fugue-server's
    /// `web_shell::PREF_SCHEMA`). Only values that schema takes: numbers are clamped into its
    /// ranges and a theme id or font name it would refuse is left out. Read-only: the app's own
    /// settings never change here.
    nonisolated static func webShellPreferenceDefaults(
        colorScheme: WorkspaceColorScheme,
        themeSelection: WorkspaceThemeSelection,
        tabStyle: WorkspaceTabStyle,
        paneStyle: WorkspacePaneStyle,
        showsPaneHeaders: Bool,
        fontFamily: String?,
        fontSize: Double,
        typography: TerminalTypography,
        padding: TerminalPaddingPreferences,
        cursor: TerminalCursorPreferences,
        animationStyle: WorkspaceAnimationStyle,
        language: AppLanguage,
        notifications: NotificationPreferences,
        relay: AgentRelayPreferences = .standard
    ) -> [String: Any] {
        func clamped(_ value: Double, _ range: ClosedRange<Double>) -> Double? {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : nil
        }
        func themeID(_ id: String) -> String? {
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
            return (1...64).contains(id.count) && id.allSatisfy(allowed.contains) ? id : nil
        }
        var out: [String: Any] = [
            "colorScheme": colorScheme.rawValue,
            "tabStyle": tabStyle.rawValue,
            "paneStyle": paneStyle.rawValue,
            "paneHeaders": showsPaneHeaders,
            "charSpacingUnit": typography.characterSpacingUnit == .percent ? "%" : "px",
            "cursorStyle": cursor.style.rawValue,
            "cursorBlink": cursor.blinkSpeed.rawValue,
            "animation": animationStyle.rawValue,
            "language": language.rawValue,
            "activityInTabs": notifications.showActivityInTabs,
        ]
        out["lightTheme"] = themeID(themeSelection.light)
        out["darkTheme"] = themeID(themeSelection.dark)
        if let family = fontFamily, (1...64).contains(family.count),
           !family.trimmingCharacters(in: .whitespaces).isEmpty,
           !family.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "\"'`;{}<>\\".unicodeScalars.contains($0) }) {
            out["fontFamily"] = family
        }
        out["fontSize"] = clamped(fontSize, 8...64)
        out["lineHeight"] = clamped(typography.lineHeightAdjustment, -50...200)
        out["charSpacing"] = clamped(typography.characterSpacing, -50...100)
        out["paddingX"] = clamped(padding.horizontal, TerminalPaddingPreferences.range)
        out["paddingY"] = clamped(padding.vertical, TerminalPaddingPreferences.range)
        if let blink = clamped(cursor.normalized().blinkIntervalMilliseconds.rounded(), 1...2000) {
            out["blinkMs"] = Int(blink)
        }
        for state in ProgramActivityState.allCases {
            let policy = notifications[state]
            out["status.\(state.rawValue).enabled"] = policy.enabled
            out["status.\(state.rawValue).tabs"] = policy.tabs
            out["status.\(state.rawValue).notifications"] = policy.notifications
            out["status.\(state.rawValue).badge"] = policy.dockBadge
            out["status.\(state.rawValue).sound"] = policy.sound
            out["status.\(state.rawValue).soundChoice"] = notifications.selectedSound(state).rawValue
        }
        out["playSounds"] = notifications.playSounds
        // Relay to Agent's default target and role (the page's relay page reads them).
        out["relayTarget"] = relay.defaultTarget.rawValue
        out["relayRole"] = relay.defaultRole.rawValue
        return out
    }

    /// The settings behind the palette's look and behaviour rows (Interface Style, Tint, selection
    /// colours, copy on selection, ligatures, bold and italic, Force Cursor Style, Option key,
    /// Autobalance, Focus Follows Mouse, the active pane's border, text contrast, tab icons,
    /// sidebar text size, pane fades, smooth scrolling, Customize View's buttons) as page
    /// preferences. fugue-server's `PREF_SCHEMA` names each key; `look_pref_default` its default.
    nonisolated static func webShellLookPreferences(
        interface: WorkspaceInterfaceAppearance,
        selection: TerminalSelectionPreferences,
        typography: TerminalTypography,
        cursor: TerminalCursorPreferences,
        input: TerminalInputPreferences,
        paneBehavior: PaneBehaviorPreferences,
        accentHex: String,
        autobalanceSplits: Bool,
        textContrast: Bool,
        tabIcons: TabIconPreferences,
        sidebarTextPointSize: Double?,
        inactivePaneFade: InactivePaneFade,
        fadeInactiveWindows: Bool,
        hiddenTabButtons: Set<WorkspaceTabBarButton>,
        hiddenPaneButtons: Set<WorkspacePaneHeaderButton>,
        preferGeneratedTitles: Bool = true,
        notifications: NotificationPreferences = NotificationPreferences()
    ) -> [String: Any] {
        var out: [String: Any] = [
            "interfaceStyle": interface.style.rawValue,
            "tint": interface.tintWithTheme,
            "selectionFg": selection.foreground.rawValue,
            "selectionBg": selection.background.rawValue,
            "copyOnSelect": selection.copyOnSelection,
            "ligatures": typography.ligatures,
            "boldItalic": typography.boldItalic.rawValue,
            "forceCursor": cursor.forceStyle,
            "optionKey": input.optionKey.rawValue,
            "smoothScrolling": input.smoothScrolling,
            "autobalance": autobalanceSplits,
            "focusFollowsMouse": paneBehavior.focusFollowsMouse,
            "activeBorder": paneBehavior.highlightActivePane,
            "activeBorderColor": paneBehavior.highlightColor.rawValue,
            "activeBorderOpacity": min(1, max(0.15, paneBehavior.highlightOpacity)),
            "activeBorderAnimation": paneBehavior.highlightAnimation.rawValue,
            "textContrast": textContrast,
            "tabIconCount": min(5, max(0, tabIcons.maximumIcons)),
            "tabIconColor": tabIcons.colorMode.rawValue,
            "sidebarTextSize": sidebarTextPointSize.map { Int(SidebarTextSize.clamped($0)) } ?? 0,
            "inactiveFade": inactivePaneFade.rawValue,
            "fadeInactiveWindows": fadeInactiveWindows,
            // The server names the panes the page shows (block_title) with this setting.
            "preferGeneratedTitles": preferGeneratedTitles,
            // Activity's idle filter and per-process rows; programs' own notifications.
            "includeIdleProcesses": notifications.includeIdleProcesses,
            "showProcessesInActivity": notifications.showProcessesInActivity,
            "terminalNotifications": notifications.terminalNotifications,
        ]
        // The page cannot read the Mac's accent colour: for `accent` the app sends it.
        let hex = paneBehavior.highlightColor == .accent ? accentHex : paneBehavior.customHighlightHex
        if hex.count == 7, hex.hasPrefix("#"), hex.dropFirst().allSatisfy(\.isHexDigit) { out["activeBorderHex"] = hex }
        for button in WorkspaceTabBarButton.allCases { out["tabButton.\(button.rawValue)"] = !hiddenTabButtons.contains(button) }
        for button in WorkspacePaneHeaderButton.allCases { out["paneButton.\(button.rawValue)"] = !hiddenPaneButtons.contains(button) }
        return out
    }

    /// The Mac's accent colour as `#RRGGBB` (sRGB), for the active pane's border.
    static func accentColorHex() -> String {
        guard let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return PaneBehaviorPreferences.defaultCustomHex }
        func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(color.redComponent), byte(color.greenComponent), byte(color.blueComponent))
    }

    /// `webShellPreferenceDefaults` with `model`'s settings.
    static func webShellPreferenceDefaults(model: WorkspaceModel) -> [String: Any] {
        var out = webShellCorePreferenceDefaults(model: model)
        let hiddenTabs = Set(WorkspaceTabBarButton.allCases.filter { !model.isTabButtonVisible($0) })
        let hiddenPanes = Set(WorkspacePaneHeaderButton.allCases.filter { !model.isPaneButtonVisible($0) })
        let look = webShellLookPreferences(
            interface: model.interfaceAppearance, selection: model.selectionPreferences, typography: model.typography,
            cursor: model.terminalBehavior.cursor, input: model.terminalInput, paneBehavior: model.paneBehavior,
            accentHex: accentColorHex(), autobalanceSplits: model.autobalanceSplits, textContrast: model.effectiveTextContrast,
            tabIcons: model.tabIcons, sidebarTextPointSize: model.sidebarTextPointSize, inactivePaneFade: model.inactivePaneFade,
            fadeInactiveWindows: model.fadeInactiveWindows, hiddenTabButtons: hiddenTabs, hiddenPaneButtons: hiddenPanes,
            preferGeneratedTitles: model.terminalSession.preferGeneratedTitles, notifications: model.notifications)
        out.merge(look) { current, _ in current }
        return out
    }

    private static func webShellCorePreferenceDefaults(model: WorkspaceModel) -> [String: Any] {
        webShellPreferenceDefaults(
            colorScheme: model.colorScheme,
            themeSelection: model.themeSelection,
            tabStyle: model.tabStyle,
            paneStyle: model.paneStyle,
            showsPaneHeaders: model.showsPaneHeaders,
            fontFamily: model.typography.font(size: 12).familyName,
            fontSize: Double(model.fontSize),
            typography: model.typography,
            padding: model.terminalPadding,
            cursor: model.terminalBehavior.cursor,
            animationStyle: model.animationStyle,
            language: model.language,
            notifications: model.notifications,
            relay: model.agentRelayPreferences
        )
    }

    /// What `webshell.set_appearance` would send, as one comparable string: the theme id and the
    /// defaults as sorted JSON.
    nonisolated static func webShellAppearanceSignature(themeID: String, defaults: [String: Any]) -> String {
        let json = (try? JSONSerialization.data(withJSONObject: defaults, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return themeID + "\n" + json
    }

    private func currentDesktopModel() -> WorkspaceModel? {
        let models = modelsProvider().filter { !$0.isClosed }
        return models.first(where: { $0.windowActive }) ?? models.first
    }

    /// The server's Web Shell page draws with the desktop's theme and settings: sent on connecting
    /// and when either changes (checked with every status poll and on a change). Best effort.
    private func sendWebShellAppearanceIfChanged(client: FugueServerClient) {
        let model = currentDesktopModel()
        let themeID = model?.themeID ?? ""
        let defaults = model.map { Self.webShellPreferenceDefaults(model: $0) } ?? [:]
        let signature = Self.webShellAppearanceSignature(themeID: themeID, defaults: defaults)
        guard signature != lastSentWebShellAppearance else { return }
        lastSentWebShellAppearance = signature
        let params = Self.webShellAppearanceParams(themeID: themeID.isEmpty ? nil : themeID, defaults: defaults)
        DispatchQueue.global(qos: .utility).async {
            _ = try? client.callRaw(method: "webshell.set_appearance", params: params)
        }
    }

    /// Mirrors a Web Shell on/off made in the app to fugue-server.
    private func pushWebShellEnabledToServer(_ enabled: Bool, client: FugueServerClient) {
        pendingWebShellEnabled = enabled
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status: ServerWebShellStatusDTO?
            do {
                status = try client.webShellSetEnabled(enabled)
            } catch {
                status = nil
                FeishuBridgeLogger.lifecycle.warning("fugue-server did not take the Web Shell setting: \(error.localizedDescription, privacy: .public)")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.pendingWebShellEnabled == enabled { self.pendingWebShellEnabled = nil }
                if let status { self.applyServerWebShellStatus(status) }
            }
        }
    }

    private func startServerFeishuStatusPolling(client: FugueServerClient) {
        serverStatusTimer?.invalidate()
        serverStatusTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self, weak client] _ in
            guard let self, let client, client.isConnected else { return }
            MainActor.assumeIsolated { self.refreshServerWebShellStatus(client: client) }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let status = try? client.feishuStatus() else { return }
                DispatchQueue.main.async {
                    self?.applyServerFeishuStatus(status)
                }
            }
        }
    }

    /// The local fugue-server's connection and block for a pane it hosts (server mode); nil for a
    /// pane of a remote host or of this app's own PTYs.
    func serverHostedBlock(for paneID: UUID) -> (FugueServerClient, String)? {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              let pane = locatePane(paneID)?.1, pane.serverClient === client,
              let blockID = pane.serverBlockID else { return nil }
        return (client, blockID)
    }

    func applyServerFeishuStatus(_ status: ServerFeishuStatusDTO) {
        serverOwnedBlockIDs = Set(status.server_owned_blocks ?? [])
        noteServerScheduleRevision(status.schedule_revision)
        noteServerGrantsRevision(status.grants_revision)
        noteServerGroups(status)
        attachServerSyncIfNeeded()
        attachServerRoutesIfNeeded()
        attachServerOAuthIfNeeded()
        attachServerExitCacheIfNeeded()
        // A restarted server (or a new connection) has no app taking its events: take them again.
        if status.app_inbound_connected == false, let client = serverInboundClient, client.isConnected {
            requestServerInboundSubscription(client)
        }
    }

    // MARK: - Lifecycle & Configuration

    func startIfEnabled() {
        lifecycleStarted = true
        applyLifecycle()
    }

    /// Follows the connected server, or waits for one: `FugueServerRuntime.didConnectNotification`
    /// runs this again. Nothing here takes Feishu or the web terminal over from a missing server.
    func applyLifecycle() {
        guard let serverClient = FugueServerRuntime.shared, serverClient.isConnected else {
            stop()
            return
        }
        followServerSettings()
        reconcileFeishuConfigWithServer(client: serverClient)
        reconcileWebShellWithServer(client: serverClient)
        reconcileRelayWithServerConfig(client: serverClient)
        startServerFeishuStatusPolling(client: serverClient)
        attachServerInbound(client: serverClient)
        if let grantsClient = serverGrantsClient {
            attachServerGrants(client: grantsClient)
        }
        guard preferences.enabled && preferences.hasCredentials else { return }
        if let client = serverSyncClient {
            attachServerSync(client: client)
        }
        if let client = serverScheduleClient {
            attachServerSchedules(client: client)
        }
    }

    func stop() {
        detachServerInbound()
        serverStatusTimer?.invalidate()
        serverStatusTimer = nil
    }

    // MARK: - Inbound events from fugue-server

    /// Takes the inbound Feishu events `client`'s server offers. The server answers all of them
    /// itself but one kind: an event that would make its sender the owner of a bot without one,
    /// which only this Mac's user may allow (`takeServerForwardedInbound`).
    func attachServerInbound(client: FugueServerClient) {
        if serverInboundClient !== client {
            serverInboundClient?.setFeishuInboundHandler(nil)
            serverInboundTask?.cancel()
            serverInboundClient = client
            let (events, continuation) = AsyncStream.makeStream(of: ServerFeishuInboundEvent.self)
            client.setFeishuInboundHandler { event in
                continuation.yield(event)
            }
            serverInboundTask = Task { @MainActor [weak self, weak client] in
                for await event in events {
                    guard let self, let client else { return }
                    await self.takeServerForwardedInbound(event, channel: client)
                }
            }
        }
        requestServerInboundSubscription(client)
    }

    func detachServerInbound() {
        serverInboundClient?.setFeishuInboundHandler(nil)
        serverInboundClient = nil
        serverInboundTask?.cancel()
        serverInboundTask = nil
    }

    private func requestServerInboundSubscription(_ client: FugueServerClient) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.feishuSubscribeInbound()
            } catch {
                FeishuBridgeLogger.transport.error("Could not take fugue-server's Feishu events: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Claims an event fugue-server offers and pairs an unpaired bot with its sender when the
    /// Mac's user allows it. A claimed event is this app's alone, so anything else it is offered
    /// ends here; a card action gets an empty answer. Returns the handling task, or nil when the
    /// server kept the event (it handled it itself).
    @discardableResult
    func takeServerForwardedInbound(
        _ inbound: ServerFeishuInboundEvent,
        channel: FeishuServerInboundChannel
    ) async -> Task<Void, Never>? {
        guard await channel.claimInbound(id: inbound.id) else {
            FeishuBridgeLogger.transport.notice("fugue-server kept Feishu event \(inbound.id, privacy: .public)")
            return nil
        }
        let event = FeishuInboundParser.parse(payload: inbound.payload)
        return Task { @MainActor [weak self] in
            if let event { await self?.pairOwnerIfNeeded(event) }
            if inbound.isCardAction {
                await channel.answerInbound(id: inbound.id, responseJSON: nil)
            }
        }
    }

    /// Asks the Mac's user whether the sender of `event` may become the owner of a bot that has
    /// none, and pairs them. The server posts the welcome card once it gets the new owner.
    func pairOwnerIfNeeded(_ event: FeishuInboundEvent) async {
        guard preferences.enabled, preferences.hasCredentials, preferences.allowInboundControl,
              let message = await ownerPairing.pairIfNeeded(
                  event,
                  preferences: preferences,
                  updatePreferences: updatePreferences,
                  confirmOwner: ownerPairingConfirmation
              ) else { return }
        statusBanner = (message, false)
    }

    // MARK: - Web Shell

    var permanentWebShellURL: String? {
        permanentWebShellURL(for: nil)
    }

    /// The link fugue-server serves (from its last `webshell.status`); nil without a server.
    func permanentWebShellURL(for paneID: UUID? = nil) -> String? {
        guard isServerMode, let status = serverWebShellStatus, status.enabled else { return nil }
        return Self.webShellURL(status.url, pane: paneID.map(permanentWebShellPaneParameter(for:)))
    }

    func setWebShellEnabled(_ enabled: Bool) {
        updatePreferences { $0.webShellEnabled = enabled }
    }

    /// A new permanent link: the old one and every browser session it opened stop working.
    /// fugue-server makes it (a blocking call, made for a user's action); nil without one.
    @discardableResult
    func rotatePermanentWebShellURL() -> String? {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              let status = try? client.webShellRotate() else { return nil }
        applyServerWebShellStatus(status)
        return status.enabled ? status.url : nil
    }

    /// fugue-server's Web Shell status, asked now (blocking; for `fugue web`). nil outside server
    /// mode or when the server does not answer.
    func fetchServerWebShellStatus(for paneID: UUID? = nil) -> ServerWebShellStatusDTO? {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              let status = try? client.webShellStatus() else { return nil }
        applyServerWebShellStatus(status)
        return status
    }

    /// Turns Web Shell on or off in fugue-server now (blocking; for `fugue web on|off`).
    func setServerWebShellEnabledNow(_ enabled: Bool) -> ServerWebShellStatusDTO? {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              let status = try? client.webShellSetEnabled(enabled) else { return nil }
        applyServerWebShellStatus(status)
        return status
    }

    func updatePreferences(_ transform: (inout FeishuBridgePreferences) -> Void) {
        var next = preferences
        transform(&next)
        setPreferences(next)
    }

    func setPreferences(_ rawNewValue: FeishuBridgePreferences) {
        guard rawNewValue.format == FeishuBridgePreferences.standard.format else { return }
        let previous = preferences
        var newValue = rawNewValue
        newValue.scheduleWorkspaceName = rawNewValue.resolvedScheduleWorkspaceName
        let scheduleWorkspaceNameChanged =
            newValue.scheduleWorkspaceName != previous.resolvedScheduleWorkspaceName
        let credentialsChanged =
            newValue.trimmedAppID != previous.trimmedAppID ||
            newValue.trimmedAppSecret != previous.trimmedAppSecret ||
            newValue.domain != previous.domain ||
            newValue.enabled != previous.enabled
        let webShellChanged = newValue.webShellEnabled != previous.webShellEnabled
        let webTerminalRelayChanged =
            newValue.webTerminalRelayEnabled != previous.webTerminalRelayEnabled ||
            newValue.trimmedWebTerminalRelayHost != previous.trimmedWebTerminalRelayHost ||
            newValue.webTerminalRelayPort != previous.webTerminalRelayPort ||
            newValue.trimmedWebTerminalRelayAuthToken != previous.trimmedWebTerminalRelayAuthToken ||
            newValue.trimmedWebTerminalRelayTunnelID != previous.trimmedWebTerminalRelayTunnelID

        preferences = newValue
        isSavingPreferences = true
        newValue.save(defaults)
        isSavingPreferences = false
        if scheduleWorkspaceNameChanged {
            syncDedicatedScheduleWorkspaceName(to: newValue.scheduleWorkspaceName)
        }

        // The server's own values adopted here are not sent back (`settings_events.v1`).
        if let serverClient = FugueServerRuntime.shared, serverClient.isConnected, !adoptingServerSettings {
            pushFeishuPreferenceChange(from: previous, to: newValue, client: serverClient)
            if webTerminalRelayChanged {
                pushRelayToServerConfig(newValue, client: serverClient)
            }
            if webShellChanged {
                pushWebShellEnabledToServer(newValue.webShellEnabled, client: serverClient)
            }
        }
        if credentialsChanged || webShellChanged {
            applyLifecycle()
        }
    }

    // MARK: - Scheduled Tasks

    func rememberDedicatedScheduleWorkspaceID(_ id: UUID?) {
        scheduleDedicatedWorkspaceID = id
        if let id {
            defaults.set(id.uuidString, forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
        }
    }

    private func syncDedicatedScheduleWorkspaceName(to name: String) {
        guard let id = scheduleDedicatedWorkspaceID,
              let session = allWorkspaceModels.first(where: { $0.controlID == id }) else {
            return
        }
        if session.workspaceName != name {
            _ = try? session.setWorkspaceName(name)
        }
    }
}
