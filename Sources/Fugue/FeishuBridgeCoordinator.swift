import Foundation
import Combine
import AppKit
import FugueCodingAgents
import FugueControlProtocol

/// Top-level `@MainActor` orchestrator for the Feishu bridge, coordinating specialized collaborators:
/// `FeishuTopicStore`, `FeishuBridgeAuthPolicy`, `FeishuBotAccountService`, `FeishuWebTerminalHost`,
/// `FeishuBridgeSyncEngine`, `FeishuBridgeSlashHandlers`, `FeishuBridgeTopicSharing`, and
/// `FeishuBridgeInboundRouter`.
@MainActor
final class FeishuBridgeCoordinator: ObservableObject {
    typealias CachedModelCatalog = FeishuBridgeSlashHandlers.CachedModelCatalog

    @Published var preferences: FeishuBridgePreferences
    @Published var connectionState: FeishuConnectionState = .disconnected
    /// The relay tunnel the web terminal links go through: this app's own, or in server mode
    /// fugue-server's. In server mode it is also the tunnel of the permanent Web Shell link, which
    /// fugue-server serves: each Mac has one tunnel.
    @Published var webTerminalRelayState: FeishuWebTerminalRelayState = .disconnected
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
    /// The topic routes last sent to fugue-server (nil: none yet, or the last send failed).
    private var lastSentTopicRoutes: [ServerFeishuTopicRouteDTO]?
    private var lastSentFlatGroups: [String]?
    /// The fugue-server connection this app takes its inbound Feishu events from (server mode),
    /// and the task that claims and handles them in the order they arrive.
    private(set) var serverInboundClient: FugueServerClient?
    /// The schedule revision of the server's tasks this app last showed (server-run schedules).
    var lastServerScheduleRevision: UInt64?
    /// The server's grants revision last mirrored (`feishu_grants.v1`).
    var lastServerGrantsRevision: UInt64?
    /// True while the server's grants are written into the preferences (not sent back).
    var mirroringServerGrants = false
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
    var serverGroupBindings: [ServerFeishuGroupBindingDTO] = [] {
        didSet {
            syncServerGroupBindingObservedAt(with: serverGroupBindings)
        }
    }
    /// Stable per-binding timestamp cache for server-mode flat groups (used when an older server
    /// omits `bound_at_ms`, so one-time mention-required dedupe keys stay stable per binding).
    var serverGroupBindingObservedAt: [String: (blockID: String, observedAt: Date)] = [:]
    var serverGroupBindingLastObservedAt: Date = .distantPast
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
    @Published var boundTopics: [UUID: FeishuTopicBinding] = [:]
    @Published var paneRoutes: [UUID: FeishuPaneRoute] = [:]
    @Published var groupBindings: [String: FeishuGroupBinding] = [:]
    @Published var isRefreshingRoutableChats = false
    @Published private(set) var topicRoutingRevision: UInt64 = 0
    @Published var statusBanner: (message: String, isError: Bool)?
    @Published var isTestingConnection = false
    @Published var isConnectingManualBot = false
    @Published var isSyncingPane = false
    @Published var registrationState: FeishuBotRegistrationState = .idle
    @Published var discoveredChats: [FeishuDiscoveredChat] = []
    @Published private(set) var webShellActiveSessionCount: Int = 0
    @Published private(set) var webShellURLRevision: UInt64 = 0
    @Published var botDisplayName: String?
    @Published var botOpenID: String?
    @Published var botAvatarImage: NSImage?
    @Published var boundChatName: String?
    @Published var boundChatMode: String?
    @Published var hasGroupAllMessageScope: Bool? = nil
    @Published var permissionAudit = FeishuBotPermissionAudit()
    @Published var permissionTopUpState: FeishuBotRegistrationState = .idle
    @Published var scheduledTasks: [FeishuScheduledTask] = []
    @Published var scheduleRuns: [FeishuScheduleRunRecord] = []
    @Published private(set) var scheduleDedicatedWorkspaceID: UUID? = nil
    @Published private(set) var userOAuthRevision: UInt64 = 0
    @Published var userOAuthFeedback: (message: String, isError: Bool)? = nil
    @Published var isRefreshingUserOAuth = false
    /// The server's `fugue feishu auth status` while it hosts the user OAuth (`feishu_oauth.v1`).
    @Published var serverUserOAuthStatus: [String: Any]?
    var lastServerUserOAuthRevision: UInt64?

    // MARK: - Collaborators

    let topicStore: FeishuTopicStore
    let authPolicy: FeishuBridgeAuthPolicy
    let accountService: FeishuBotAccountService
    let webTerminalHost: FeishuWebTerminalHost
    let syncEngine: FeishuBridgeSyncEngine
    let slashHandlers: FeishuBridgeSlashHandlers
    let topicSharing: FeishuBridgeTopicSharing
    let inboundRouter: FeishuBridgeInboundRouter
    let scheduleEngine: FeishuScheduleEngine
    var scheduleKeepAlive = ScheduleKeepAlive()
    let userOAuthService: FeishuUserOAuthService
    let userOAuthCommandHandler: FeishuUserOAuthCommandHandler
    let askCoordinator: FeishuBridgeAskCoordinator

    let defaults: UserDefaults
    let messaging: FeishuBridgeMessaging
    let registrationHTTPClient: FeishuRegistrationHTTPClient
    let wsClient: FeishuLongConnectionTransport

    struct SilentScheduledPaneContext {
        let taskID: String
        let taskName: String
        let agent: FeishuLauncherAgent
        let destination: FeishuResolvedScheduleDestination
        let renderedTitle: String
        let desiredTabLabel: String
        let requesterOpenID: String
        let workspaceName: String
        let displayPath: String
        let launchedCmd: String
        let launchedAt: Date
        var hasObservedForegroundAgent: Bool
        var statusSubscription: AnyCancellable?
    }

    private var modelsProvider: () -> [WorkspaceModel]
    var cachedChatModes: [String: String] = [:]
    #if DEBUG
    /// In-memory preview toggle used only by debug/regression harnesses to inspect the populated
    /// Topic Routing Settings card & sheet without configuring real Feishu credentials or secrets.
    @Published var debugTopicRoutingPreviewActive = false
    @Published var debugPendingOpenTopicRoutingSheet = false
    var debugPreviewFlatBindings: [UUID: FeishuGroupBinding] = [:]
    #endif

    var allWorkspaceModels: [WorkspaceModel] {
        modelsProvider().filter { !$0.isClosed }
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
    /// Pending silent scheduled-task panes that have not yet materialized a Feishu topic via `fugue feishu send`.
    private(set) var silentScheduledPanes: [UUID: SilentScheduledPaneContext] = [:]

    private final class WeakCoordinatorBox: @unchecked Sendable {
        weak var coordinator: FeishuBridgeCoordinator?
    }

    static let turnInProgressReaction = FeishuBridgeSyncEngine.turnInProgressReaction
    nonisolated static let maxExitCacheBytes = FeishuTopicStore.maxExitCacheBytes
    static let botNameDefaultsKey = FeishuBotAccountService.botNameDefaultsKey
    static let botOpenIDDefaultsKey = FeishuBotAccountService.botOpenIDDefaultsKey
    static let chatNameDefaultsKey = FeishuBotAccountService.chatNameDefaultsKey
    static let chatModeDefaultsKey = FeishuBotAccountService.chatModeDefaultsKey
    static let scheduleDedicatedWorkspaceIDDefaultsKey = "feishuBridgeScheduleDedicatedWorkspaceID"

    // MARK: - Compatibility Forwarding Properties & Test Hooks

    var webTerminalServer: FeishuWebTerminalServer { webTerminalHost.server }
    var webTerminalRelayClient: FeishuWebTerminalRelayClient { webTerminalHost.relayClient }
    var effectiveWebTerminalExternalBaseURL: String { webTerminalHost.effectiveExternalBaseURL(preferences: preferences) }

    var tickTimer: Timer? { syncEngine.tickTimer }
    var currentTickInterval: TimeInterval { syncEngine.currentTickInterval }
    var idleCompletionSettleInterval: TimeInterval {
        get { syncEngine.idleCompletionSettleInterval }
        set { syncEngine.idleCompletionSettleInterval = newValue }
    }
    var pendingTurnBridgeWindow: TimeInterval {
        get { syncEngine.pendingTurnBridgeWindow }
        set { syncEngine.pendingTurnBridgeWindow = newValue }
    }

    var terminalCaptureProvider: ((TerminalPane) -> String)? {
        get { syncEngine.terminalCaptureProvider }
        set { syncEngine.terminalCaptureProvider = newValue }
    }
    var viewportSnapshotProvider: ((TerminalPane) -> TerminalViewportCursorSnapshot?)? {
        get { syncEngine.viewportSnapshotProvider }
        set { syncEngine.viewportSnapshotProvider = newValue }
    }
    var localClearConfirmationDelay: TimeInterval {
        get { topicSharing.localClearConfirmationDelay }
        set { topicSharing.localClearConfirmationDelay = newValue }
    }
    var localClearConfirmationRetryDelay: TimeInterval {
        get { topicSharing.localClearConfirmationRetryDelay }
        set { topicSharing.localClearConfirmationRetryDelay = newValue }
    }
    var localClearDedupWindow: TimeInterval {
        get { topicSharing.localClearDedupWindow }
        set { topicSharing.localClearDedupWindow = newValue }
    }
    var transcriptExtractorProvider: ((TerminalPane) -> (transcript: FeishuTrackATranscript, modifiedAt: Date)?)? {
        get { syncEngine.transcriptExtractorProvider }
        set { syncEngine.transcriptExtractorProvider = newValue }
    }
    var sessionIdentityProvider: ((TerminalPane) -> String?)? {
        get { syncEngine.sessionIdentityProvider }
        set { syncEngine.sessionIdentityProvider = newValue }
    }
    var trackAStreamLinesProvider: ((TerminalPane) -> [String]?)? {
        get { syncEngine.trackAStreamLinesProvider }
        set { syncEngine.trackAStreamLinesProvider = newValue }
    }
    var statuslineSnapshotProvider: ((TerminalPane) -> AgentStatuslineSnapshot?)? {
        get { syncEngine.statuslineSnapshotProvider }
        set { syncEngine.statuslineSnapshotProvider = newValue }
    }
    var statuslineDirectoryOverride: URL? {
        get { syncEngine.statuslineDirectoryOverride }
        set { syncEngine.statuslineDirectoryOverride = newValue }
    }

    var textDeliveryObserver: ((UUID, String, Bool) -> Void)? {
        get { topicSharing.textDeliveryObserver }
        set { topicSharing.textDeliveryObserver = newValue }
    }
    var keyDeliveryObserver: ((UUID, String) -> Void)? {
        get { topicSharing.keyDeliveryObserver }
        set { topicSharing.keyDeliveryObserver = newValue }
    }
    var interruptFollowUpMinDelay: TimeInterval {
        get { topicSharing.interruptFollowUpMinDelay }
        set { topicSharing.interruptFollowUpMinDelay = newValue }
    }
    var interruptFollowUpSettleTimeout: TimeInterval {
        get { topicSharing.interruptFollowUpSettleTimeout }
        set { topicSharing.interruptFollowUpSettleTimeout = newValue }
    }
    var interruptFollowUpPollInterval: TimeInterval {
        get { topicSharing.interruptFollowUpPollInterval }
        set { topicSharing.interruptFollowUpPollInterval = newValue }
    }
    var launchPromptStore: FeishuLaunchPromptStore {
        get { topicSharing.launchPromptStore }
        set { topicSharing.launchPromptStore = newValue }
    }
    var shellReadinessTimeout: TimeInterval {
        get { topicSharing.shellReadinessTimeout }
        set { topicSharing.shellReadinessTimeout = newValue }
    }
    var shellReadinessPollInterval: TimeInterval {
        get { topicSharing.shellReadinessPollInterval }
        set { topicSharing.shellReadinessPollInterval = newValue }
    }
    var shellReadinessSettleDelay: TimeInterval {
        get { topicSharing.shellReadinessSettleDelay }
        set { topicSharing.shellReadinessSettleDelay = newValue }
    }
    var shellNoIntegrationQuietInterval: TimeInterval {
        get { topicSharing.shellNoIntegrationQuietInterval }
        set { topicSharing.shellNoIntegrationQuietInterval = newValue }
    }
    var shellReadinessProbe: ((TerminalPane) -> Bool)? {
        get { topicSharing.shellReadinessProbe }
        set { topicSharing.shellReadinessProbe = newValue }
    }
    var agentLaunchConfirmTimeout: TimeInterval {
        get { topicSharing.agentLaunchConfirmTimeout }
        set { topicSharing.agentLaunchConfirmTimeout = newValue }
    }
    var agentLaunchConfirmPollInterval: TimeInterval {
        get { topicSharing.agentLaunchConfirmPollInterval }
        set { topicSharing.agentLaunchConfirmPollInterval = newValue }
    }
    var agentStartupCheckProvider: ((TerminalPane) -> Bool)? {
        get { topicSharing.agentStartupCheckProvider }
        set { topicSharing.agentStartupCheckProvider = newValue }
    }
    var launchClock: () -> Date {
        get { topicSharing.launchClock }
        set { topicSharing.launchClock = newValue }
    }
    var launchSleep: ((TimeInterval) async -> Void)? {
        get { topicSharing.launchSleep }
        set { topicSharing.launchSleep = newValue }
    }
    func waitForLaunchConfirmation(for paneID: UUID) async {
        await topicSharing.waitForLaunchConfirmation(for: paneID)
    }
    var sessionCreator: ((String, String?) -> WorkspaceModel?)? {
        get { topicSharing.sessionCreator }
        set { topicSharing.sessionCreator = newValue }
    }
    var scopedSessionCreator: ((WorkspaceModel?, String, String?) -> WorkspaceModel?)? {
        get { topicSharing.scopedSessionCreator }
        set { topicSharing.scopedSessionCreator = newValue }
    }
    var backgroundSessionCreator: ((String, String?) -> WorkspaceModel?)? {
        get { topicSharing.backgroundSessionCreator }
        set { topicSharing.backgroundSessionCreator = newValue }
    }
    var windowCreator: ((String, String?) -> WorkspaceModel?)? {
        get { topicSharing.windowCreator }
        set { topicSharing.windowCreator = newValue }
    }
    var paneSpawner: ((WorkspaceModel, String, String?) -> TerminalPane?)? {
        get { topicSharing.paneSpawner }
        set { topicSharing.paneSpawner = newValue }
    }
    var paneSpawnerWithFocus: ((WorkspaceModel, String, String?, Bool) -> TerminalPane?)? {
        get { topicSharing.paneSpawnerWithFocus }
        set { topicSharing.paneSpawnerWithFocus = newValue }
    }

    var activeLaunchers: [String: FeishuSessionLauncherDraft] { slashHandlers.activeLaunchers }
    var modelCatalogDiscoverer: (@Sendable (FeishuLauncherAgent) -> [FeishuAgentModelOption])? {
        get { slashHandlers.modelCatalogDiscoverer }
        set { slashHandlers.modelCatalogDiscoverer = newValue }
    }
    var asyncModelCatalogDiscoverer: (@Sendable (FeishuLauncherAgent) async -> FeishuAgentModelDiscoveryResult)? {
        get { slashHandlers.asyncModelCatalogDiscoverer }
        set { slashHandlers.asyncModelCatalogDiscoverer = newValue }
    }
    var executableFingerprintProvider: ((FeishuLauncherAgent) -> String?)? {
        get { slashHandlers.executableFingerprintProvider }
        set { slashHandlers.executableFingerprintProvider = newValue }
    }
    var modelCatalogCacheTTL: TimeInterval {
        get { slashHandlers.modelCatalogCacheTTL }
        set { slashHandlers.modelCatalogCacheTTL = newValue }
    }
    var launcherCatalogInlineTimeoutNs: UInt64 {
        get { slashHandlers.launcherCatalogInlineTimeoutNs }
        set { slashHandlers.launcherCatalogInlineTimeoutNs = newValue }
    }
    var launcherDeferredPatchSettleDelayNs: UInt64 {
        get { slashHandlers.launcherDeferredPatchSettleDelayNs }
        set { slashHandlers.launcherDeferredPatchSettleDelayNs = newValue }
    }
    var startupPrewarmDelayNs: UInt64 {
        get { slashHandlers.startupPrewarmDelayNs }
        set { slashHandlers.startupPrewarmDelayNs = newValue }
    }

    var exitCacheFlushInterval: TimeInterval {
        get { topicStore.exitCacheFlushInterval }
        set { topicStore.exitCacheFlushInterval = newValue }
    }
    var exitCacheDirectoryURL: URL { topicStore.exitCacheDirectoryURL }
    var exitedRootMessageIDs: [String] { topicStore.exitedRootMessageIDs }
    var archivedBindingsBySessionKey: [String: FeishuTopicBinding] { topicStore.archivedBindingsBySessionKey }
    var archivedBindingsByPaneID: [UUID: FeishuTopicBinding] { topicStore.archivedBindingsByPaneID }
    var trackedTrackAStreamPaneCount: Int { topicStore.trackedTrackAStreamPaneCount }
    var trackedTurnAcknowledgementCount: Int { topicStore.trackedTurnAcknowledgementCount }
    var trackedTurnAcknowledgementGenerationCount: Int { topicStore.trackedTurnAcknowledgementGenerationCount }
    var trackedHookTurnEndedPaneCount: Int { topicStore.trackedHookTurnEndedPaneCount }

    var hasActiveBoundTopics: Bool {
        preferences.enabled && preferences.isConfigured && !boundTopics.isEmpty
    }

    var humanTargetDescription: String {
        if !preferences.enabled { return L("Sync paused") }
        if preferences.trimmedTargetID.isEmpty {
            return L("Send any message to the bot in Feishu to pair automatically")
        }
        if preferences.effectiveReceiveIDType == .openID || boundChatMode == "p2p" {
            return L("Direct Message")
        }
        if let name = boundChatName, !name.isEmpty {
            return L(format: "Group · %@", name)
        }
        if let matched = discoveredChats.first(where: { $0.id == preferences.trimmedTargetID }), !matched.name.isEmpty {
            return L(format: "Group · %@", matched.name)
        }
        return L("Paired conversation")
    }

    // MARK: - Initialization & Teardown

    init(
        defaults: UserDefaults = .app,
        messaging: FeishuBridgeMessaging = FeishuIMClient.shared,
        registrationHTTPClient: FeishuRegistrationHTTPClient = ServerAwareRegistrationHTTPClient(),
        transport: FeishuLongConnectionTransport = FeishuLongConnectionClient(),
        userOAuthTransport: FeishuUserOAuthTransport = FeishuUserOAuthHTTPTransport.shared,
        userOAuthStore: FeishuUserOAuthStore? = nil,
        exitCacheDirectory: URL? = nil,
        modelsProvider: @escaping () -> [WorkspaceModel] = { [] }
    ) {
        let weakBox = WeakCoordinatorBox()
        let loadedPreferences = FeishuBridgePreferences.load(defaults)

        self.defaults = defaults
        self.messaging = messaging
        self.registrationHTTPClient = registrationHTTPClient
        self.wsClient = transport
        self.modelsProvider = modelsProvider
        self.preferences = loadedPreferences
        self.botDisplayName = defaults.string(forKey: Self.botNameDefaultsKey)
        self.botOpenID = defaults.string(forKey: Self.botOpenIDDefaultsKey)
        self.boundChatName = defaults.string(forKey: Self.chatNameDefaultsKey)
        self.boundChatMode = defaults.string(forKey: Self.chatModeDefaultsKey)
        self.scheduleDedicatedWorkspaceID = defaults
            .string(forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
            .flatMap(UUID.init(uuidString:))

        let topicStore = FeishuTopicStore(defaults: defaults, exitCacheDirectory: exitCacheDirectory)
        let authPolicy = FeishuBridgeAuthPolicy()
        let webTerminalHost = FeishuWebTerminalHost(
            defaults: defaults,
            initialPreferences: loadedPreferences,
            paneLookup: { paneID in
                guard let coord = weakBox.coordinator,
                      let (model, pane) = coord.syncEngine.locatePane(paneID),
                      !pane.isClosed else { return nil }
                let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
                let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
                let context = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
                let title = (context.isEmpty || context.lowercased() == agentName.lowercased())
                    ? "Fugue · \(agentName)"
                    : "Fugue · \(agentName) · \(context)"
                return (pane: pane, title: title)
            },
            desktopThemeIDProvider: { paneID in
                guard let coord = weakBox.coordinator,
                      let (model, pane) = coord.syncEngine.locatePane(paneID),
                      !pane.isClosed else { return nil }
                return model.themeID
            },
            navigator: FeishuWebTerminalNavigator(
                tree: { current in
                    guard let coord = weakBox.coordinator,
                          coord.preferences.allowInboundControl || coord.preferences.webShellEnabled else { return nil }
                    return WebTerminalWorkspace(models: coord.modelsProvider()).tree(current: current)
                },
                perform: { current, origin, request in
                    guard let coord = weakBox.coordinator,
                          coord.preferences.allowInboundControl || coord.preferences.webShellEnabled else {
                        return .failure("forbidden", status: 403)
                    }
                    return WebTerminalWorkspace(models: coord.modelsProvider())
                        .perform(current: current, origin: origin, request: request)
                },
                defaultPane: {
                    guard let coord = weakBox.coordinator else { return nil }
                    return WebTerminalWorkspace(models: coord.modelsProvider()).defaultPaneID()
                }
            )
        )
        webTerminalHost.serverLinks = FeishuWebTerminalHost.ServerLinks(
            hostsPane: { paneID in weakBox.coordinator?.serverHostedBlock(for: paneID) != nil },
            issue: { paneID, writable, workspace in
                guard let (client, blockID) = weakBox.coordinator?.serverHostedBlock(for: paneID) else { return nil }
                do {
                    let link = try client.feishuCreateWebLink(blockID: blockID, writable: writable, workspace: workspace)
                    return FeishuWebTerminalLink(
                        url: link.url,
                        paneID: paneID,
                        writable: link.writable,
                        expiresAt: Date(timeIntervalSince1970: TimeInterval(link.expires_at_unix))
                    )
                } catch {
                    FeishuBridgeLogger.sync.warning("fugue-server made no web terminal link: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
        )
        webTerminalHost.server.onConnectionsChanged = { [weak webTerminalHost] in
            Task { @MainActor [weak webTerminalHost] in
                // In server mode the count is fugue-server's (`webshell.status`).
                guard let coord = weakBox.coordinator, let host = webTerminalHost, !coord.isServerMode else { return }
                let count = host.server.activePermanentSessionCount
                if coord.webShellActiveSessionCount != count {
                    coord.webShellActiveSessionCount = count
                }
            }
        }

        let syncEngine = FeishuBridgeSyncEngine(
            topicStore: topicStore,
            authPolicy: authPolicy,
            webTerminalHost: webTerminalHost,
            messaging: messaging,
            environment: FeishuBridgeSyncEngine.Environment(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                updatePreferences: { transform in weakBox.coordinator?.updatePreferences(transform) },
                models: { weakBox.coordinator?.modelsProvider() ?? [] },
                botDisplayName: { weakBox.coordinator?.botDisplayName },
                botOpenID: { weakBox.coordinator?.botOpenID },
                boundChatMode: { weakBox.coordinator?.boundChatMode },
                hasGroupAllMessageScope: { weakBox.coordinator?.hasGroupAllMessageScope },
                discoveredChats: { weakBox.coordinator?.discoveredChats ?? [] },
                isSilentScheduledPane: { weakBox.coordinator?.hasPendingSilentScheduledTopic(for: $0) ?? false },
                isServerOwnedPane: { weakBox.coordinator?.isServerOwnedPane($0) ?? false },
                isAwaitingLaunchConfirmation: { weakBox.coordinator?.topicSharing.isAwaitingLaunchConfirmation(for: $0) ?? false },
                serverStreamsTopics: { weakBox.coordinator?.serverRunsSync ?? false },
                onLocalPaneInput: { pane, data, origin in
                    // A server that streams the topics posts their cards; this app posts none.
                    guard let coordinator = weakBox.coordinator, !coordinator.serverRunsSync else { return }
                    coordinator.topicSharing.handleLocalPaneInput(pane: pane, data: data, origin: origin)
                },
                onAgentSessionStartHook: { paneID, agent, source, sessionID in
                    weakBox.coordinator?.topicSharing.handleAgentSessionStartHook(
                        paneID: paneID,
                        agent: agent,
                        source: source,
                        sessionID: sessionID
                    )
                },
                onCodexPendingUserInput: { pane, binding, pending, workspaceName, tabTitle in
                    weakBox.coordinator?.askCoordinator.reconcileCodexPendingUserInput(
                        pane: pane,
                        binding: binding,
                        pending: pending,
                        workspaceName: workspaceName,
                        tabTitle: tabTitle
                    )
                },
                hasActiveAsk: { paneID in
                    weakBox.coordinator?.askCoordinator.hasActiveAsk(for: paneID) == true
                },
                onPaneStateCleared: { paneID in
                    weakBox.coordinator?.askCoordinator.handlePaneClearedOrClosed(paneID)
                }
            )
        )

        let slashHandlers = FeishuBridgeSlashHandlers(
            defaults: defaults,
            topicStore: topicStore,
            authPolicy: authPolicy,
            webTerminalHost: webTerminalHost,
            syncEngine: syncEngine,
            messaging: messaging,
            environment: FeishuBridgeSlashHandlers.Environment(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                updatePreferences: { transform in weakBox.coordinator?.updatePreferences(transform) },
                models: { weakBox.coordinator?.modelsProvider() ?? [] },
                botDisplayName: { weakBox.coordinator?.botDisplayName },
                botOpenID: { weakBox.coordinator?.botOpenID },
                discoveredChats: { weakBox.coordinator?.discoveredChats ?? [] }
            )
        )

        let initialLaunchPromptStore = defaults === UserDefaults.standard
            ? FeishuLaunchPromptStore()
            : FeishuLaunchPromptStore(directoryURL: FeishuLaunchPromptStore.isolatedTemporaryDirectoryURL())

        let topicSharing = FeishuBridgeTopicSharing(
            topicStore: topicStore,
            authPolicy: authPolicy,
            syncEngine: syncEngine,
            slashHandlers: slashHandlers,
            messaging: messaging,
            environment: FeishuBridgeTopicSharing.Environment(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                updatePreferences: { transform in weakBox.coordinator?.updatePreferences(transform) },
                botDisplayName: { weakBox.coordinator?.botDisplayName },
                botOpenID: { weakBox.coordinator?.botOpenID },
                discoveredChats: { weakBox.coordinator?.discoveredChats ?? [] },
                setDiscoveredChats: { weakBox.coordinator?.discoveredChats = $0 },
                hasGroupAllMessageScope: { weakBox.coordinator?.hasGroupAllMessageScope },
                setHasGroupAllMessageScope: { weakBox.coordinator?.hasGroupAllMessageScope = $0 },
                isScheduleDedicatedGroup: { weakBox.coordinator?.isScheduleDedicatedGroup($0) ?? false },
                onScheduledAgentObservedRunning: { paneID in
                    weakBox.coordinator?.handleScheduledAgentObservedRunning(paneID: paneID)
                },
                onScheduledAgentDidNotStart: { paneID in
                    await weakBox.coordinator?.handleScheduledAgentDidNotStart(paneID: paneID)
                }
            ),
            launchPromptStore: initialLaunchPromptStore
        )

        let scheduleStore = FeishuScheduleStore(defaults: defaults)
        let scheduleEngine = FeishuScheduleEngine(
            store: scheduleStore,
            scheduledDispatcher: { task, triggerKind, calCheck, scheduledAt in
                guard let coord = weakBox.coordinator else {
                    return FeishuScheduleEngine.DispatchResult(outcome: .failed, detail: "Feishu bridge unavailable")
                }
                return await coord.dispatchScheduledTask(
                    task,
                    triggerKind: triggerKind,
                    calendarCheck: calCheck,
                    scheduledAt: scheduledAt
                )
            }
        )

        let inboundRouter = FeishuBridgeInboundRouter(
            topicStore: topicStore,
            authPolicy: authPolicy,
            syncEngine: syncEngine,
            slashHandlers: slashHandlers,
            topicSharing: topicSharing,
            messaging: messaging,
            environment: FeishuBridgeInboundRouter.Environment(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                updatePreferences: { transform in weakBox.coordinator?.updatePreferences(transform) },
                botDisplayName: { weakBox.coordinator?.botDisplayName },
                botOpenID: { weakBox.coordinator?.botOpenID },
                setStatusBanner: { weakBox.coordinator?.statusBanner = $0 },
                sendWelcomeCard: { weakBox.coordinator?.sendWelcomeCard() },
                scheduleEngine: { weakBox.coordinator?.scheduleEngine },
                confirmOwnerPairing: { weakBox.coordinator?.ownerPairingConfirmation },
                isScheduleDedicatedGroup: { weakBox.coordinator?.isScheduleDedicatedGroup($0) ?? false },
                serverManagesGroups: { weakBox.coordinator?.serverGroupsClient != nil },
                groupBindingForChat: { chatID in
                    guard let coordinator = weakBox.coordinator else { return nil }
                    if let client = coordinator.serverGroupsClient {
                        return coordinator.serverGroupBinding(forChat: chatID, client: client)
                    }
                    return coordinator.topicStore.groupBinding(forChat: chatID)
                }
            )
        )

        let accountService = FeishuBotAccountService(
            defaults: defaults,
            messaging: messaging,
            registrationHTTPClient: registrationHTTPClient,
            callbacks: FeishuBotAccountService.Callbacks(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                setPreferences: { weakBox.coordinator?.setPreferences($0) },
                updatePreferences: { weakBox.coordinator?.updatePreferences($0) },
                setStatusBanner: { weakBox.coordinator?.statusBanner = $0 },
                setIsTestingConnection: { weakBox.coordinator?.isTestingConnection = $0 },
                isTestingConnection: { weakBox.coordinator?.isTestingConnection ?? false },
                setIsConnectingManualBot: { weakBox.coordinator?.isConnectingManualBot = $0 },
                isConnectingManualBot: { weakBox.coordinator?.isConnectingManualBot ?? false },
                setRegistrationState: { weakBox.coordinator?.registrationState = $0 },
                registrationState: { weakBox.coordinator?.registrationState ?? .idle },
                setDiscoveredChats: { weakBox.coordinator?.discoveredChats = $0 },
                discoveredChats: { weakBox.coordinator?.discoveredChats ?? [] },
                setBotDisplayName: { weakBox.coordinator?.botDisplayName = $0 },
                setBotOpenID: { weakBox.coordinator?.botOpenID = $0 },
                setBotAvatarImage: { weakBox.coordinator?.botAvatarImage = $0 },
                setBoundChatName: { weakBox.coordinator?.boundChatName = $0 },
                setBoundChatMode: { weakBox.coordinator?.boundChatMode = $0 },
                hasGroupAllMessageScope: { weakBox.coordinator?.hasGroupAllMessageScope },
                setHasGroupAllMessageScope: { weakBox.coordinator?.hasGroupAllMessageScope = $0 },
                permissionAudit: { weakBox.coordinator?.permissionAudit ?? FeishuBotPermissionAudit() },
                setPermissionAudit: { weakBox.coordinator?.permissionAudit = $0 },
                permissionTopUpState: { weakBox.coordinator?.permissionTopUpState ?? .idle },
                setPermissionTopUpState: { weakBox.coordinator?.permissionTopUpState = $0 },
                invalidateAuthCache: { await FeishuAuthClient.shared.invalidate() },
                startTransport: { weakBox.coordinator?.wsClient.start(preferences: $0) },
                sendWelcomeCard: { weakBox.coordinator?.sendWelcomeCard() },
                refreshBoundCards: { await weakBox.coordinator?.syncEngine.refreshBoundTopicCardsForControlToggle() }
            )
        )

        let resolvedOAuthStore = userOAuthStore ?? FeishuUserOAuthStore(
            vaultURL: defaults === UserDefaults.standard ? FeishuUserOAuthStore.defaultVaultURL : nil
        )
        let oauthService = FeishuUserOAuthService(
            store: resolvedOAuthStore,
            transport: userOAuthTransport
        )
        let oauthCommandHandler = FeishuUserOAuthCommandHandler(
            oauthService: oauthService,
            messaging: messaging,
            syncEngine: syncEngine,
            slashHandlers: slashHandlers,
            preferences: { weakBox.coordinator?.preferences ?? .standard }
        )
        let askCoordinator = FeishuBridgeAskCoordinator(
            topicStore: topicStore,
            syncEngine: syncEngine,
            messaging: messaging,
            environment: FeishuBridgeAskCoordinator.Environment(
                preferences: { weakBox.coordinator?.preferences ?? .standard },
                deliverKey: { pane, keySpec in
                    _ = weakBox.coordinator?.topicSharing.deliverKey(to: pane, keySpec: keySpec)
                },
                deliverText: { pane, text, submit in
                    weakBox.coordinator?.topicSharing.deliverText(to: pane, text: text, submit: submit)
                },
                viewportText: { pane in
                    pane.viewportText()
                },
                scheduleDelayedSync: { paneID in
                    weakBox.coordinator?.topicSharing.scheduleDelayedSync(for: paneID)
                }
            )
        )
        inboundRouter.userOAuthHandler = oauthCommandHandler
        inboundRouter.askCoordinator = askCoordinator

        self.topicStore = topicStore
        self.authPolicy = authPolicy
        self.accountService = accountService
        self.webTerminalHost = webTerminalHost
        self.syncEngine = syncEngine
        self.slashHandlers = slashHandlers
        self.topicSharing = topicSharing
        self.inboundRouter = inboundRouter
        self.scheduleEngine = scheduleEngine
        self.userOAuthService = oauthService
        self.userOAuthCommandHandler = oauthCommandHandler
        self.askCoordinator = askCoordinator
        self.boundTopics = topicStore.boundTopics
        self.paneRoutes = topicStore.paneRoutes
        self.groupBindings = topicStore.groupBindings
        for route in topicStore.paneRoutes.values {
            if let mode = route.chatMode, !mode.isEmpty {
                self.cachedChatModes[route.chatID] = mode
            }
        }
        self.scheduledTasks = scheduleEngine.tasks
        self.scheduleRuns = scheduleEngine.runs

        weakBox.coordinator = self

        scheduleEngine.onTasksChanged = { [weak self] updated in
            self?.scheduledTasks = updated
            self?.syncScheduleKeepAlive()
        }
        scheduleEngine.onRunsChanged = { [weak self] updated in
            self?.scheduleRuns = updated
        }
        scheduleEngine.groupTargetValidator = { [weak self] chatID in
            self?.validateScheduleGroupTarget(chatID)
        }
        scheduleEngine.paneActivityProbe = { [weak self] paneID in
            guard let self else {
                return .unavailable(reason: L("Scheduled agent pane no longer exists."))
            }
            return self.probeScheduledRunPane(paneID)
        }
        scheduleEngine.maxRunHoursProvider = { [weak self] in
            self?.preferences.scheduleMaxRunHours ?? FeishuBridgePreferences.defaultScheduleMaxRunHours
        }
        scheduleEngine.failureAlertThresholdProvider = { [weak self] in
            self?.preferences.scheduleFailureAlertThreshold ?? FeishuBridgePreferences.defaultScheduleFailureAlertThreshold
        }
        scheduleEngine.failureAlertSender = { [weak self] context in
            guard let self else { return false }
            return await self.sendScheduledFailureAlertCard(context)
        }
        scheduleEngine.blockedReminderSender = { [weak self] context in
            guard let self else { return false }
            return await self.sendScheduledBlockedReminderCard(context)
        }
        scheduleEngine.calendarAutoUpdateEnabledProvider = { [weak self] in
            self?.preferences.scheduleCalendarAutoUpdate ?? FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate
        }
        scheduleEngine.calendarAlertSender = { [weak self] context in
            guard let self else { return false }
            return await self.sendScheduledCalendarAlertCard(context)
        }
        scheduleEngine.defaultTargetProvider = { [weak self] in
            self?.preferences.scheduleDefaultTarget ?? .direct
        }
        scheduleEngine.defaultTimeZoneProvider = { [weak self] in
            self?.preferences.scheduleDefaultTimeZone
        }
        scheduleEngine.missedAlertDestinationKeyProvider = { [weak self] task in
            guard let self else { return task.target.jsonValue }
            return self.missedAlertDestinationKey(for: task)
        }
        scheduleEngine.missedAlertSender = { [weak self] context in
            guard let self else { return false }
            return await self.sendScheduledMissedAlertCard(context)
        }
        scheduleEngine.tabIdleCloseHoursProvider = { [weak self] in
            self?.preferences.scheduleTabIdleCloseHours ?? FeishuBridgePreferences.defaultScheduleTabIdleCloseHours
        }
        scheduleEngine.tabCleanupInspector = { [weak self] paneID in
            self?.inspectScheduledTabForCleanup(paneID)
        }
        scheduleEngine.tabCloser = { [weak self] paneID in
            guard let self else { return false }
            return await self.closeScheduledIdleTab(paneID)
        }
        scheduleEngine.liveScheduledPaneProvider = { [weak self] in
            self?.liveScheduledPanesForCleanupReclaim() ?? []
        }
        oauthService.onRecordsChanged = { [weak self] in
            self?.userOAuthRevision &+= 1
        }

        topicStore.onBoundTopicsChanged = { [weak self] updated in
            guard let self else { return }
            self.boundTopics = updated
            self.syncTopicRoutesToServer()
            for (paneID, binding) in updated {
                if let (_, pane) = self.syncEngine.locatePane(paneID) {
                    self.syncEngine.registerOutputObserverIfNeeded(for: pane)
                }
                guard binding.activityState == .working else { continue }
                let livePane = self.syncEngine.locatePane(paneID)?.1
                if self.hasObservedScheduledAgent(pane: livePane, binding: binding, silentContext: nil) {
                    self.scheduleEngine.markActiveRunObservedWorking(paneID: paneID)
                }
            }
        }
        topicStore.onPaneRoutesChanged = { [weak self] updated in
            guard let self else { return }
            self.paneRoutes = updated
            for route in updated.values {
                if let mode = route.chatMode, !mode.isEmpty {
                    self.cachedChatModes[route.chatID] = mode
                }
            }
        }
        topicStore.onGroupBindingsChanged = { [weak self] updated in
            self?.groupBindings = updated
        }
        webTerminalHost.onRelayStateChange = { [weak self] newState in
            guard let self else { return }
            // In server mode the relay status is the server's (`applyServerFeishuStatus`).
            if !self.isServerMode {
                self.webTerminalRelayState = newState
            }
        }
        webTerminalHost.onServerEndpointChanged = { [weak self] in
            guard let self, !self.boundTopics.isEmpty else { return }
            Task { await self.syncEngine.refreshBoundTopicCardsForControlToggle() }
        }

        if defaults === UserDefaults.standard {
            let avatarURL = Self.avatarCacheURL()
            Task.detached(priority: .utility) { [weak self] in
                guard let image = NSImage(contentsOf: avatarURL) else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.botAvatarImage == nil else { return }
                    self.botAvatarImage = image
                }
            }
        }

        wsClient.onStateChange = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectionState = newState
            }
        }
        wsClient.onInboundEvent = { [weak self] event in
            guard let self else { return nil }
            return await self.handleInboundEvent(event)
        }

        preferencesObservation = NotificationCenter.default.publisher(for: FeishuBridgePreferences.didChange, object: defaults)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isSavingPreferences else { return }
                let loaded = FeishuBridgePreferences.load(self.defaults)
                if loaded != self.preferences {
                    let previousWorkspaceName = self.preferences.resolvedScheduleWorkspaceName
                    let revokedViewers = FeishuWebTerminalHost.viewAudiencesRevoked(from: self.preferences, to: loaded)
                    // Saved by another part of the app: a change of this app's, for the server too.
                    if let client = FugueServerRuntime.shared, client.isConnected {
                        self.pushFeishuPreferenceChange(from: self.preferences, to: loaded, client: client)
                    }
                    self.preferences = loaded
                    if loaded.resolvedScheduleWorkspaceName != previousWorkspaceName {
                        self.syncDedicatedScheduleWorkspaceName(to: loaded.resolvedScheduleWorkspaceName)
                    }
                    self.webTerminalHost.revokeViewAccess(revokedViewers)
                    let relayChanged = self.webTerminalHost.syncRelayConfiguration(preferences: loaded)
                    self.applyLifecycle(forceRelayRestart: relayChanged)
                    self.refreshBotIdentity()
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

        if self.preferences.hasCredentials {
            refreshBotIdentity()
        }
    }

    deinit {
        wsClient.stop()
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
        // that would take the server's tunnel off the relay. Clearing it is
        // `setServerRelayAuthToken`'s job.
        let token = prefs.trimmedWebTerminalRelayAuthToken
        if !token.isEmpty {
            patch["relay_auth_token"] = token
            serverRelayAuthToken = token
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try client.serverSetConfig(patch)
            } catch {
                DispatchQueue.main.async {
                    self?.webTerminalRelayState = .failed(error.localizedDescription)
                }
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
            ? FeishuWebTerminalRelayClient.persistedIdentityIfAny(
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

    /// Settings › Remote Hosts changed the server's relay (`server.set_config`): this app's copy
    /// follows, so the next connection does not send the old relay back.
    func serverRelayConfigDidChange(_ server: ServerConfigDTO) {
        adoptServerRelay(server)
    }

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

    /// The relay's registration token (`fugue_relay.py --auth-token`), kept by the server.
    func setServerRelayAuthToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        serverRelayAuthToken = trimmed
        guard let client = FugueServerRuntime.shared, client.isConnected else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try client.serverSetConfig(["relay_auth_token": trimmed])
            } catch {
                DispatchQueue.main.async {
                    self?.webTerminalRelayState = .failed(error.localizedDescription)
                }
            }
        }
    }

    var isServerMode: Bool {
        FugueServerRuntime.shared?.isConnected ?? false
    }

    /// Whether this app runs its own web terminal and relay tunnel: outside server mode whenever
    /// Feishu or Web Shell is on, never in server mode, where fugue-server serves Feishu's links
    /// and the permanent Web Shell through its own tunnel (one tunnel per Mac).
    nonisolated static func appRunsWebTerminal(_ prefs: FeishuBridgePreferences, serverMode: Bool) -> Bool {
        if serverMode { return false }
        return (prefs.enabled && prefs.hasCredentials) || prefs.webShellEnabled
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
            webShellURLRevision &+= 1
        }
        if webShellActiveSessionCount != status.active_sessions {
            webShellActiveSessionCount = status.active_sessions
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
            "themes": FeishuWebTerminalHTMLTemplate.themesPayload(),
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
              let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client,
              let blockID = pane.serverBlockID else { return nil }
        return (client, blockID)
    }

    /// Sends fugue-server the routes of this app's topics when they changed (or `force`): the
    /// server owns the Feishu connection and types a reply in a topic into the terminal its route
    /// names. Without them it knows no topic of this app's.
    func syncTopicRoutesToServer(force: Bool = false) {
        guard let client = FugueServerRuntime.shared, client.isConnected else { return }
        // A server that streams the topics itself owns their routes (`feishu_sync.v1`).
        guard !client.supportsFeishuSync else { return }
        let routes = FeishuServerTopicRoutes.routes(for: topicStore.boundTopics) { paneID in
            guard let pane = syncEngine.locatePane(paneID)?.1, pane.serverClient === client else { return nil }
            return pane.serverBlockID
        }
        let flatGroups = topicStore.groupBindings.keys.sorted()
        guard force || routes != lastSentTopicRoutes || flatGroups != lastSentFlatGroups else { return }
        lastSentTopicRoutes = routes
        lastSentFlatGroups = flatGroups
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                try client.feishuSetTopicRoutes(routes, flatGroups: flatGroups)
            } catch {
                FeishuBridgeLogger.sync.error("Could not send the topic routes to fugue-server: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async { self?.lastSentTopicRoutes = nil }
            }
        }
    }

    /// Whether the server's count of routed message ids says it lost the routes sent to it (it
    /// restarted). False for a server too old to report them.
    nonisolated static func serverLostTopicRoutes(reported: Int?, sent: [ServerFeishuTopicRouteDTO]?) -> Bool {
        guard let reported, let sent else { return false }
        return reported != Set(sent.flatMap(\.message_ids)).count
    }

    func applyServerFeishuStatus(_ status: ServerFeishuStatusDTO) {
        serverOwnedBlockIDs = Set(status.server_owned_blocks ?? [])
        noteServerScheduleRevision(status.schedule_revision)
        noteServerGrantsRevision(status.grants_revision)
        noteServerGroups(status)
        attachServerSyncIfNeeded()
        attachServerRoutesIfNeeded()
        attachServerOAuthIfNeeded(revision: status.user_oauth_revision)
        attachServerExitCacheIfNeeded()
        // A restarted server (or a new connection) has no app taking its events: take them again.
        if status.app_inbound_connected == false, let client = serverInboundClient, client.isConnected {
            requestServerInboundSubscription(client)
        }
        // Panes come and go (a restored tab gets its terminal): send routes that changed, and all
        // of them again to a server that lost them.
        syncTopicRoutesToServer(
            force: Self.serverLostTopicRoutes(reported: status.topic_route_count, sent: lastSentTopicRoutes)
        )
        switch status.connection_state {
        case "connected": connectionState = .connected
        case "connecting": connectionState = .connecting
        case "disabled", "disconnected", "unconfigured": connectionState = .disconnected
        case let s where s.hasPrefix("reconnecting"): connectionState = .reconnecting(s)
        default: connectionState = .failed(status.last_error ?? status.connection_state)
        }
        if status.relay_state == "connected", let url = status.web_terminal_url {
            webTerminalRelayState = .connected(publicBaseURL: url)
        } else if status.relay_state == "connecting" {
            webTerminalRelayState = .connecting
        } else if status.relay_state.hasPrefix("reconnecting") {
            webTerminalRelayState = .reconnecting(status.relay_state)
        } else {
            webTerminalRelayState = .disconnected
        }
        if let name = status.bot_name, !name.isEmpty {
            botDisplayName = name
        }
        if let oid = status.bot_open_id, !oid.isEmpty {
            botOpenID = oid
        }
    }


    // MARK: - Lifecycle & Configuration

    func startIfEnabled() {
        lifecycleStarted = true
        applyLifecycle()
    }

    func applyLifecycle(forceRelayRestart: Bool = false) {
        // In separated client-server mode `fugue-server` owns the Feishu long connection, the card
        // pump, the web terminal (Feishu's one-time links and the permanent Web Shell) and the
        // one relay tunnel of this Mac. The app runs neither a web terminal nor a tunnel.
        if let serverClient = FugueServerRuntime.shared, serverClient.isConnected {
            wsClient.stop()
            webTerminalRelayClient.stop()
            webTerminalServer.stop()
            webShellURLRevision &+= 1
            followServerSettings()
            reconcileFeishuConfigWithServer(client: serverClient)
            reconcileWebShellWithServer(client: serverClient)
            syncTopicRoutesToServer(force: true)
            reconcileRelayWithServerConfig(client: serverClient)
            startServerFeishuStatusPolling(client: serverClient)
            // The server passes this app what its Feishu connection receives, and the app handles
            // it as it would its own connection's: the launcher, slash commands, images and
            // files, group bindings, collaborators, schedules all live here.
            attachServerInbound(client: serverClient)
            if let grantsClient = serverGrantsClient {
                attachServerGrants(client: grantsClient)
            }
            if preferences.enabled && preferences.hasCredentials {
                startAppFeishuEngines()
            } else {
                stopAppFeishuEngines()
            }
            return
        }
        detachServerInbound()
        serverStatusTimer?.invalidate(); serverStatusTimer = nil
        // Release builds never take Feishu or the web terminal over from a missing server: they
        // wait for it (`FugueServerRuntime.didConnectNotification` runs this again).
        guard FugueServerRuntime.allowsLocalPTY else {
            stop()
            return
        }
        let feishuActive = preferences.enabled && preferences.hasCredentials
        let webShellActive = preferences.webShellEnabled
        guard feishuActive || webShellActive else {
            stop()
            return
        }
        webTerminalHost.ensureServer(preferences: preferences)
        webTerminalHost.ensureRelay(preferences: preferences, forceRestart: forceRelayRestart)
        if feishuActive {
            wsClient.start(preferences: preferences)
            startAppFeishuEngines()
        } else {
            stopAppFeishuEngines()
            wsClient.stop()
            connectionState = .disconnected
        }
        webShellURLRevision &+= 1
    }

    /// What the bridge runs in the app whichever side holds the Feishu connection: streaming and
    /// auto-binding, scheduled tasks, launcher model catalogs, user OAuth keepalive.
    private func startAppFeishuEngines() {
        if let client = serverSyncClient {
            // fugue-server streams the topics; this app runs no streaming of its own.
            attachServerSync(client: client)
        } else {
            syncEngine.ensureTickTimer()
        }
        if let client = serverScheduleClient {
            // fugue-server runs the scheduled tasks; this app only shows them.
            attachServerSchedules(client: client)
        } else {
            scheduleEngine.start()
        }
        let promptStore = topicSharing.launchPromptStore
        Task.detached(priority: .utility) {
            _ = promptStore.cleanupExpiredFiles()
        }
        syncScheduleKeepAlive(bridgeRunning: true)
        // A server with its own launcher fetches the catalogs itself (`bridge::prewarm`).
        if !(FugueServerRuntime.shared?.features?.contains(Self.serverLauncherFeature) ?? false) {
            slashHandlers.prewarmModelCatalogsIfNeeded()
        }
        // The hosted user OAuth token is always kept fresh: by fugue-server when it hosts the
        // token, else by this app.
        if serverOAuthClient == nil {
            userOAuthService.startKeepaliveTimer { [weak self] in
                self?.preferences ?? .standard
            }
        } else {
            userOAuthService.stopKeepaliveTimer()
        }
    }

    private func stopAppFeishuEngines() {
        syncEngine.stop()
        askCoordinator.resetAll()
        scheduleEngine.stop()
        syncScheduleKeepAlive(bridgeRunning: false)
        slashHandlers.cancelPrewarm()
        userOAuthService.stopAll()
    }

    // MARK: - Inbound events from fugue-server

    /// Takes the inbound Feishu events `client`'s server receives. In server mode the server holds
    /// the only Feishu connection; it offers each event to this app, which claims it and handles
    /// it like an event of its own connection. An event the app does not claim in time is the
    /// server's to handle, so each one is handled once.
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

    /// Claims an event fugue-server offers and, once it is this app's, handles it as an event of
    /// its own connection; a card action's answer goes back to the server. Returns the handling
    /// task, or nil when the server kept the event (it handled it itself).
    @discardableResult
    func takeServerForwardedInbound(
        _ inbound: ServerFeishuInboundEvent,
        channel: FeishuServerInboundChannel
    ) async -> Task<Void, Never>? {
        guard await channel.claimInbound(id: inbound.id) else {
            FeishuBridgeLogger.transport.notice("fugue-server kept Feishu event \(inbound.id, privacy: .public)")
            return nil
        }
        // Claimed: this app is its only handler, even if it then ignores it.
        let event = FeishuInboundParser.parse(payload: inbound.payload)
        let active = preferences.enabled && preferences.hasCredentials
        return Task { @MainActor [weak self] in
            var answer: Data?
            if let event, active, let self, let response = await self.handleInboundEvent(event) {
                answer = try? JSONSerialization.data(withJSONObject: response)
            }
            if inbound.isCardAction {
                await channel.answerInbound(id: inbound.id, responseJSON: answer)
            }
        }
    }

    func stop() {
        syncEngine.stop()
        askCoordinator.resetAll()
        scheduleEngine.stop()
        topicSharing.cancelAllLaunchConfirmations()
        topicSharing.cancelAllPendingLocalClears()
        clearSilentScheduledPanes()
        syncScheduleKeepAlive(bridgeRunning: false)
        slashHandlers.cancelPrewarm()
        topicStore.flushForStop()
        wsClient.stop()
        userOAuthService.stopAll()
        webTerminalHost.stop()
        connectionState = .disconnected
        webTerminalRelayState = .disconnected
        webShellActiveSessionCount = 0
    }

    func reconnectWebTerminalRelay() {
        webTerminalHost.reconnectRelay(preferences: preferences)
    }

    var permanentWebShellURL: String? {
        permanentWebShellURL(for: nil)
    }

    /// In server mode the link fugue-server serves (from its last `webshell.status`), else this
    /// app's own web terminal's.
    func permanentWebShellURL(for paneID: UUID? = nil) -> String? {
        if isServerMode {
            guard let status = serverWebShellStatus, status.enabled else { return nil }
            return Self.webShellURL(status.url, pane: paneID.map(permanentWebShellPaneParameter(for:)))
        }
        return webTerminalHost.permanentPortalURL(preferences: preferences, paneID: paneID, includeToken: true)
    }

    func permanentWebShellDisplayURL(for paneID: UUID? = nil) -> String? {
        if isServerMode {
            guard let status = serverWebShellStatus, status.enabled else { return nil }
            return Self.webShellURL(status.display_url, pane: paneID.map(permanentWebShellPaneParameter(for:)))
        }
        return webTerminalHost.permanentPortalURL(preferences: preferences, paneID: paneID, includeToken: false)
    }

    /// The Web Shell relay state as `fugue web status` and Settings name it: in server mode the
    /// server's tunnel (`off` without a relay), else this app's.
    var webShellRelayStateLabel: String {
        if isServerMode {
            return serverWebShellStatus?.relay_state ?? "disconnected"
        }
        switch webTerminalRelayState {
        case .connected: return "connected"
        case .connecting: return "connecting"
        case .reconnecting: return "reconnecting"
        case .failed: return "failed"
        case .disconnected: return preferences.webTerminalRelayEnabled ? "disconnected" : "off"
        }
    }

    func setWebShellEnabled(_ enabled: Bool) {
        updatePreferences { $0.webShellEnabled = enabled }
    }

    /// A new permanent link: the old one and every browser session it opened stop working. In
    /// server mode fugue-server makes it (a blocking call, made for a user's action).
    @discardableResult
    func rotatePermanentWebShellURL() -> String? {
        if let client = FugueServerRuntime.shared, client.isConnected {
            guard let status = try? client.webShellRotate() else { return nil }
            applyServerWebShellStatus(status)
            webShellURLRevision &+= 1
            return status.enabled ? status.url : nil
        }
        let rotated = webTerminalHost.rotatePermanentAccessToken(preferences: preferences)
        webShellURLRevision &+= 1
        webShellActiveSessionCount = webTerminalHost.server.activePermanentSessionCount
        return rotated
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
            newValue.scheduleWorkspaceName != preferences.resolvedScheduleWorkspaceName
        let credentialsChanged =
            newValue.trimmedAppID != preferences.trimmedAppID ||
            newValue.trimmedAppSecret != preferences.trimmedAppSecret ||
            newValue.domain != preferences.domain ||
            newValue.enabled != preferences.enabled
        let webShellChanged = newValue.webShellEnabled != preferences.webShellEnabled
        let targetChanged =
            newValue.trimmedTargetID != preferences.trimmedTargetID ||
            newValue.effectiveReceiveIDType != preferences.effectiveReceiveIDType
        let inboundControlChanged = newValue.allowInboundControl != preferences.allowInboundControl
        let groupMentionRulesChanged = newValue.groupMentionFree != preferences.groupMentionFree
        let outputDisplayChanged =
            newValue.showToolCalls != preferences.showToolCalls ||
            newValue.showThinkingProcess != preferences.showThinkingProcess
        let cardFooterCommandChanged =
            newValue.trimmedCardFooterExtensionCommand != preferences.trimmedCardFooterExtensionCommand
        let cardFooterChanged =
            cardFooterCommandChanged ||
            newValue.cardFooterExtensionRefreshSeconds != preferences.cardFooterExtensionRefreshSeconds
        let webTerminalNetworkChanged =
            newValue.webTerminalBindAllInterfaces != preferences.webTerminalBindAllInterfaces ||
            newValue.webTerminalPort != preferences.webTerminalPort
        let webTerminalRelayChanged =
            newValue.webTerminalRelayEnabled != preferences.webTerminalRelayEnabled ||
            newValue.trimmedWebTerminalRelayHost != preferences.trimmedWebTerminalRelayHost ||
            newValue.webTerminalRelayPort != preferences.webTerminalRelayPort ||
            newValue.trimmedWebTerminalRelayAuthToken != preferences.trimmedWebTerminalRelayAuthToken ||
            newValue.trimmedWebTerminalRelayTunnelID != preferences.trimmedWebTerminalRelayTunnelID
        let webTerminalURLChanged =
            webTerminalNetworkChanged ||
            webTerminalRelayChanged ||
            webShellChanged ||
            newValue.trimmedWebTerminalExternalBaseURL != preferences.trimmedWebTerminalExternalBaseURL

        let revokedViewers = FeishuWebTerminalHost.viewAudiencesRevoked(from: preferences, to: newValue)
        let previousGrants = preferences.collaboratorGrants

        preferences = newValue
        sendGrantChangesToServer(old: previousGrants, new: newValue.collaboratorGrants)
        isSavingPreferences = true
        newValue.save(defaults)
        isSavingPreferences = false
        if scheduleWorkspaceNameChanged {
            syncDedicatedScheduleWorkspaceName(to: newValue.scheduleWorkspaceName)
        }
        // Every way a collaborator grant or guest viewing ends goes through here (/revoke, Revoke
        // All, expiry and quota pruning, pane closure), so their read-only links end with them.
        webTerminalHost.revokeViewAccess(revokedViewers)
        let relayClientUpdated = webTerminalHost.syncRelayConfiguration(preferences: newValue)
        if inboundControlChanged && !newValue.allowInboundControl {
            webTerminalHost.revokeWorkspaceSessions()
            askCoordinator.resetAll()
        }
        if webShellChanged {
            webTerminalHost.syncPermanentAccessToken(preferences: newValue)
        }

        if targetChanged || credentialsChanged {
            let nextMode = (newValue.effectiveReceiveIDType == .openID && !newValue.trimmedTargetID.isEmpty) ? "p2p" : nil
            boundChatName = nil
            boundChatMode = nextMode
            defaults.removeObject(forKey: Self.chatNameDefaultsKey)
            if let nextMode {
                defaults.set(nextMode, forKey: Self.chatModeDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.chatModeDefaultsKey)
            }
        }

        // In server mode fugue-server holds the Feishu connection, the web terminal and the relay;
        // the app's own reactions below (cards, engines, OAuth) still apply.
        let serverClient = FugueServerRuntime.shared.flatMap { $0.isConnected ? $0 : nil }
        // The server's own values adopted here are not sent back (`settings_events.v1`).
        if let serverClient, !adoptingServerSettings {
            pushFeishuPreferenceChange(from: previous, to: newValue, client: serverClient)
            if webTerminalRelayChanged {
                pushRelayToServerConfig(newValue, client: serverClient)
            }
            if webShellChanged {
                pushWebShellEnabledToServer(newValue.webShellEnabled, client: serverClient)
            }
        }

        if credentialsChanged || webShellChanged {
            if credentialsChanged {
                Task { await FeishuAuthClient.shared.invalidate() }
            }
            applyLifecycle(forceRelayRestart: webTerminalRelayChanged || relayClientUpdated)
            if credentialsChanged {
                refreshBotIdentity()
            }
        } else {
            let webActive = webTerminalHost.shouldRunWebTerminal(preferences: newValue)
            if webActive {
                let appWebTerminal = Self.appRunsWebTerminal(newValue, serverMode: serverClient != nil)
                if appWebTerminal && webTerminalNetworkChanged {
                    webTerminalHost.ensureServer(preferences: newValue, forceRestart: true)
                }
                if appWebTerminal && (webTerminalRelayChanged || relayClientUpdated) {
                    webTerminalHost.ensureServer(preferences: newValue)
                    webTerminalHost.ensureRelay(preferences: newValue, forceRestart: true)
                }
                if newValue.enabled && newValue.hasCredentials {
                    syncEngine.ensureTickTimer()
                    if inboundControlChanged || webTerminalURLChanged {
                        Task { await self.syncEngine.refreshBoundTopicCardsForControlToggle() }
                    }
                }
            }
            if newValue.enabled && newValue.hasCredentials && groupMentionRulesChanged {
                // Group cards tell members whether they need to @mention the bot.
                Task { await self.syncEngine.refreshBoundTopicCardsForControlToggle() }
            }
            if cardFooterCommandChanged {
                syncEngine.cardFooterCache.reset()
            }
            if newValue.enabled && newValue.hasCredentials && (outputDisplayChanged || cardFooterChanged) {
                Task { await self.syncEngine.refreshBoundTopicsForOutputDisplayToggle() }
            }
            if targetChanged {
                refreshBotIdentity()
            }
        }
        if webTerminalURLChanged || relayClientUpdated {
            webShellURLRevision &+= 1
        }
    }

    func disconnectBot() {
        cancelOneClickBotRegistration()
        cancelPermissionTopUp()
        syncEngine.stop()
        scheduleEngine.stop()
        topicSharing.cancelAllLaunchConfirmations()
        topicSharing.cancelAllPendingLocalClears()
        clearSilentScheduledPanes()
        syncScheduleKeepAlive(bridgeRunning: false)
        slashHandlers.cancelPrewarm()
        topicStore.flushForStop()
        wsClient.stop()
        connectionState = .disconnected
        let oldAppID = preferences.trimmedAppID
        if !oldAppID.isEmpty {
            FeishuCredentialStore.saveSecret("", for: oldAppID, defaults: defaults)
        }
        var cleared = FeishuBridgePreferences.standard
        cleared.autoBindAgentPanes = preferences.autoBindAgentPanes
        cleared.allowInboundControl = preferences.allowInboundControl
        cleared.showToolCalls = preferences.showToolCalls
        cleared.showThinkingProcess = preferences.showThinkingProcess
        cleared.cardFooterExtensionCommand = preferences.cardFooterExtensionCommand
        cleared.cardFooterExtensionRefreshSeconds = preferences.cardFooterExtensionRefreshSeconds
        cleared.webShellEnabled = preferences.webShellEnabled
        cleared.webTerminalRelayEnabled = preferences.webTerminalRelayEnabled
        cleared.webTerminalRelayHost = preferences.webTerminalRelayHost
        cleared.webTerminalRelayPort = preferences.webTerminalRelayPort
        cleared.webTerminalRelayAuthToken = preferences.webTerminalRelayAuthToken
        cleared.webTerminalRelayTunnelID = preferences.webTerminalRelayTunnelID
        cleared.groupSessionLayout = preferences.groupSessionLayout
        cleared.groupMentionFree = preferences.groupMentionFree
        cleared.repostFinishedTurnCards = preferences.repostFinishedTurnCards
        cleared.userOAuthCallbackPort = preferences.userOAuthCallbackPort
        setPreferences(cleared)
        botDisplayName = nil
        botOpenID = nil
        botAvatarImage = nil
        boundChatName = nil
        boundChatMode = nil
        hasGroupAllMessageScope = nil
        permissionAudit = FeishuBotPermissionAudit()
        permissionTopUpState = .idle
        discoveredChats = []
        syncEngine.resetForDisconnect()
        askCoordinator.resetAll()
        userOAuthService.stopAll()
        userOAuthFeedback = nil
        userOAuthRevision &+= 1
        authPolicy.resetCaches()
        inboundRouter.resetCaches()
        let modelGen = slashHandlers.resetForDisconnect()
        topicStore.resetForDisconnect(advancingModelCatalogGeneration: modelGen)
        accountService.clearPersistedIdentityMetadata()
        FeishuBridgeLogger.lifecycle.info("Feishu bot disconnected and coordinator state cleared")
        statusBanner = nil
    }

    func sendWelcomeCard() {
        guard preferences.isConfigured else {
            statusBanner = (L("Configure App ID, App Secret, and Target ID first."), true)
            return
        }
        let snapshotPrefs = preferences
        let boundCount = boundTopics.count
        Task {
            do {
                let cardData = try FeishuStreamingCardBuilder.buildConnectionReadyCardData(boundAgentCount: boundCount)
                _ = try await messaging.postCard(
                    cardData: cardData,
                    preferences: snapshotPrefs,
                    receiveIDOverride: nil,
                    receiveIDTypeOverride: nil
                )
            } catch {
                self.statusBanner = (error.localizedDescription, true)
            }
        }
    }

    func testCardFooterExtensionCommand(_ rawCommand: String) async -> [String]? {
        guard let config = FeishuCardFooterExtensionConfig(
            command: rawCommand,
            refreshSeconds: preferences.cardFooterExtensionRefreshSeconds
        ) else {
            return nil
        }
        let context = FeishuCardFooterContext(
            appID: preferences.trimmedAppID,
            agentName: "Agent"
        )
        return await syncEngine.cardFooterCache.refreshNow(config: config, context: context)
    }

    // MARK: - Hosted User OAuth Actions (Settings UI)

    var currentUserOAuthRecord: FeishuUserOAuthRecord? {
        _ = userOAuthRevision
        guard preferences.hasCredentials else { return nil }
        if serverOAuthClient != nil {
            return Self.serverUserOAuthRecord(fromStatus: serverUserOAuthStatus)
        }
        let openID = userOAuthService.resolvedOpenID(explicit: nil, preferences: preferences)
        if !openID.isEmpty,
           let direct = userOAuthService.store.record(appID: preferences.trimmedAppID, domain: preferences.domain, openID: openID) {
            return direct
        }
        return userOAuthService.store.listRecords(appID: preferences.trimmedAppID, domain: preferences.domain).first
    }

    var userOAuthRedirectURI: String {
        FeishuUserOAuthService.redirectURI(port: preferences.userOAuthCallbackPort)
    }

    func startUserOAuthFromSettings(forceReauth: Bool = false) {
        if let client = serverOAuthClient {
            startServerUserOAuth(client: client, forceReauth: forceReauth)
            return
        }
        let snapshotPrefs = preferences
        userOAuthFeedback = nil
        Task {
            do {
                let result = try await userOAuthService.ensureAuthorized(
                    requestedScopes: [],
                    openID: nil,
                    preferences: snapshotPrefs,
                    forceReauth: forceReauth
                )
                switch result {
                case .reused(let rec):
                    userOAuthFeedback = (L(format: "Reusing valid user OAuth for %@ (%d scopes).", rec.userName ?? rec.openID, rec.grantedScopes.count), false)
                case .refreshed(let rec):
                    userOAuthFeedback = (L(format: "Refreshed user OAuth for %@ (%d scopes).", rec.userName ?? rec.openID, rec.grantedScopes.count), false)
                case .authorizationRequired(let authURL, _, _, _, _, _):
                    if let url = URL(string: authURL) {
                        NSWorkspace.shared.open(url)
                        userOAuthFeedback = (L("Opened Feishu authorization in your browser. Complete consent to finish."), false)
                    }
                }
            } catch {
                userOAuthFeedback = (error.localizedDescription, true)
            }
        }
    }

    func refreshUserOAuthFromSettings() {
        if let client = serverOAuthClient {
            refreshServerUserOAuthToken(client: client)
            return
        }
        guard let record = currentUserOAuthRecord else {
            userOAuthFeedback = (FeishuUserOAuthError.notAuthorized.localizedDescription, true)
            return
        }
        let secret = preferences.trimmedAppSecret
        isRefreshingUserOAuth = true
        userOAuthFeedback = nil
        Task {
            defer { isRefreshingUserOAuth = false }
            do {
                let refreshed = try await userOAuthService.refreshRecord(record, appSecret: secret)
                userOAuthFeedback = (L(format: "Refreshed user OAuth for %@ (%d scopes).", refreshed.userName ?? refreshed.openID, refreshed.grantedScopes.count), false)
            } catch {
                userOAuthFeedback = (error.localizedDescription, true)
            }
        }
    }

    func revokeUserOAuthFromSettings() {
        if let client = serverOAuthClient {
            revokeServerUserOAuth(client: client)
            return
        }
        let openID = currentUserOAuthRecord?.openID
        let removed = userOAuthService.revoke(openID: openID, preferences: preferences)
        userOAuthFeedback = (
            removed ? L("Revoked your stored Feishu user OAuth token.") : L("No stored Feishu user OAuth token was found."),
            false
        )
    }

    // MARK: - Account, Sync & Authorization Facade

    func connectManualBot(domain: FeishuBridgeDomain, appID: String, appSecret: String, onSuccess: (() -> Void)? = nil) {
        accountService.connectManualBot(domain: domain, appID: appID, appSecret: appSecret, onSuccess: onSuccess)
    }

    func refreshDiscoveredChats() {
        accountService.refreshDiscoveredChats()
    }

    // MARK: - Flat Group Bindings (tab menu)

    /// Whether the tab menu offers binding tabs to Feishu groups.
    var offersGroupBinding: Bool {
        preferences.enabled && preferences.isConfigured && preferences.allowInboundControl && preferences.isGroupFlatChatEnabled
    }

    func groupBinding(forPane paneID: UUID) -> FeishuGroupBinding? {
        if let client = serverGroupsClient {
            return serverGroupBinding(forPane: paneID, client: client)
        }
        return topicStore.groupBinding(forPane: paneID)
    }

    /// Binds a Feishu group to a tab from Fugue; reports failures in the Feishu settings banner.
    func bindGroupFromTabMenu(chatID: String, chatName: String, paneID: UUID) async {
        if let client = serverGroupsClient {
            await bindGroupOnServer(chatID: chatID, chatName: chatName, paneID: paneID, client: client)
            return
        }
        if isScheduleDedicatedGroup(chatID) {
            statusBanner = (FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage, true)
            return
        }
        guard let (model, pane) = syncEngine.locatePane(paneID),
              await topicSharing.bindGroup(
                  chatID: chatID,
                  chatName: chatName,
                  pane: pane,
                  in: model,
                  requesterOpenID: preferences.trimmedOwnerOpenID
              ) else {
            statusBanner = (L("Could not bind this group to the terminal tab."), true)
            return
        }
    }

    /// Creates a Feishu group named after the tab, with the owner in it, and binds it to the tab.
    func createGroupAndBindFromTabMenu(paneID: UUID) async {
        if let client = serverGroupsClient {
            await createGroupAndBindOnServer(paneID: paneID, client: client)
            return
        }
        guard let (model, pane) = syncEngine.locatePane(paneID) else { return }
        do {
            let group = try await topicSharing.createGroupChat(for: pane, in: model, ownerOpenID: preferences.trimmedOwnerOpenID)
            await bindGroupFromTabMenu(chatID: group.id, chatName: group.name, paneID: paneID)
        } catch {
            statusBanner = (L(format: "Could not create a Feishu group (the bot needs the im:chat:create permission): %@", error.localizedDescription), true)
        }
    }

    func unbindGroupFromTabMenu(chatID: String) async {
        if let client = serverGroupsClient {
            await unbindGroupOnServer(chatID: chatID, client: client)
            return
        }
        await topicSharing.unbindGroup(chatID: chatID, announce: true)
    }

    /// Updates the bot's target conversation (`oc_...` group chat_id or `ou_...` DM open_id).
    /// Passing an empty string clears the target and returns to automatic DM pairing.
    /// Preserves any established `ownerOpenID` when switching away from a DM target.
    @discardableResult
    func updateTargetID(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let preservedOwner = preferences.trimmedOwnerOpenID
            updatePreferences { next in
                if next.ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !preservedOwner.isEmpty {
                    next.ownerOpenID = preservedOwner
                }
                next.targetID = ""
                next.receiveIDType = .openID
            }
            statusBanner = (L("Cleared target conversation. Send a direct message to the bot in Feishu to pair automatically."), false)
            return nil
        }

        let isValidFormat = trimmed.count >= 4
            && trimmed.count <= 128
            && trimmed.allSatisfy { $0.isASCII && !$0.isWhitespace && !$0.isNewline }
            && (trimmed.hasPrefix("oc_") || trimmed.hasPrefix("ou_"))
        guard isValidFormat else {
            return L("Enter a valid Feishu Chat ID (oc_…) or Open ID (ou_…), or leave empty to pair via DM.")
        }

        let preservedOwner = preferences.trimmedOwnerOpenID
        let nextReceiveType: FeishuReceiveIDType = trimmed.hasPrefix("oc_") ? .chatID : .openID
        updatePreferences { next in
            if next.ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !preservedOwner.isEmpty {
                    next.ownerOpenID = preservedOwner
                } else if nextReceiveType == .openID {
                    next.ownerOpenID = trimmed
                }
            }
            next.targetID = trimmed
            next.receiveIDType = nextReceiveType
        }
        statusBanner = (
            nextReceiveType == .openID
                ? L("Switched target to Direct Message.")
                : L(format: "Switched target Chat ID to %@.", trimmed),
            false
        )
        return nil
    }

    /// Switches target back to the owner's Direct Message when known, or enters DM auto-pairing mode.
    func switchTargetToDirectMessage() {
        let owner = preferences.trimmedOwnerOpenID
        if !owner.isEmpty {
            _ = updateTargetID(owner)
        } else {
            _ = updateTargetID("")
        }
    }

    func refreshBotIdentity() {
        accountService.refreshBotIdentity()
    }

    static func avatarCacheURL() -> URL {
        FeishuBotAccountService.avatarCacheURL()
    }

    func testConnection() {
        accountService.testConnection()
    }

    func startOneClickBotRegistration(preferredDomain: FeishuBridgeDomain? = nil) {
        accountService.startOneClickBotRegistration(preferredDomain: preferredDomain)
    }

    func cancelOneClickBotRegistration() {
        accountService.cancelOneClickBotRegistration()
    }

    func auditBotPermissions(userInitiated: Bool = true) {
        accountService.auditBotPermissions(userInitiated: userInitiated)
    }

    func startPermissionTopUp() {
        accountService.startPermissionTopUp()
    }

    func cancelPermissionTopUp() {
        accountService.cancelPermissionTopUp()
    }

    func syncSpecificPane(_ pane: TerminalPane, in model: WorkspaceModel) {
        guard preferences.isConfigured, !pane.isClosed else { return }
        guard Self.isAgentCandidatePane(pane) else {
            statusBanner = (L("Only coding agent panes are synced to Feishu."), true)
            return
        }
        isSyncingPane = true
        statusBanner = nil
        Task {
            do {
                try await syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
                self.isSyncingPane = false
                self.statusBanner = (L("Synced active pane to Feishu streaming card."), false)
            } catch {
                self.isSyncingPane = false
                self.statusBanner = (error.localizedDescription, true)
            }
        }
    }

    func syncPane(_ paneID: UUID, force: Bool = true) {
        syncEngine.syncPane(paneID, force: force)
    }

    @discardableResult
    func syncPaneInternal(pane: TerminalPane, in model: WorkspaceModel, force: Bool, allowCreateTopic: Bool) async throws -> FeishuTopicBinding? {
        try await syncEngine.syncPaneInternal(pane: pane, in: model, force: force, allowCreateTopic: allowCreateTopic)
    }

    func unbindPane(_ paneID: UUID) {
        topicSharing.cancelPendingLocalClear(for: paneID)
        syncEngine.unbindPane(paneID)
    }
    func tickStreamingLoop() async { await syncEngine.tickStreamingLoop() }
    func adjustTickTimerCadence(sawCandidateAgentPane: Bool, hasActiveActivity: Bool = true) {
        syncEngine.adjustTickTimerCadence(sawCandidateAgentPane: sawCandidateAgentPane, hasActiveActivity: hasActiveActivity)
    }
    func finalizeExitedTopic(paneID: UUID, livePane: TerminalPane?) async {
        topicSharing.cancelPendingLocalClear(for: paneID)
        await syncEngine.finalizeExitedTopic(paneID: paneID, livePane: livePane)
    }
    func archiveActiveBindingsForShutdown() {
        syncEngine.archiveActiveBindingsForShutdown()
        scheduleEngine.syncSettledTabsActivityForShutdown()
    }
    func finalizeAllBoundTopicsForShutdown(resumedPaneIDs: Set<UUID> = []) async {
        await syncEngine.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: resumedPaneIDs)
    }
    func dropBindingsLeftForResume(_ paneIDs: Set<UUID>) { syncEngine.dropBindingsLeftForResume(paneIDs) }

    func handleIncomingAskOpen(
        paneID: UUID,
        agent: String,
        hookEventName: String,
        callID: String?,
        questions: [AgentAskQuestion]
    ) {
        // A server that streams the topics posts their cards; this app posts no Ask card of its own.
        guard !serverRunsSync else { return }
        askCoordinator.handleIncomingHookOpen(
            paneID: paneID,
            agent: agent,
            hookEventName: hookEventName,
            callID: callID,
            questions: questions
        )
    }

    func handleIncomingAskClose(
        paneID: UUID,
        agent: String,
        callID: String?,
        failed: Bool,
        summary: String?
    ) {
        askCoordinator.handleIncomingHookClose(
            paneID: paneID,
            agent: agent,
            callID: callID,
            failed: failed,
            summary: summary
        )
    }

    /// Whether this app streams the pane's topic, and so handles the pane's `/clear` itself
    /// (`FeishuBridgeLocalClear`). Not with a server that streams the topics: this app's copy of
    /// the store is then only kept, and the tab is renamed by `LocalTabSessionClearMonitor`.
    func hasActiveBinding(for paneID: UUID) -> Bool {
        preferences.enabled && preferences.isConfigured && !serverRunsSync && topicStore.binding(for: paneID) != nil
    }

    @discardableResult
    func handleAgentHook(
        paneID: UUID,
        agent: String,
        event: String,
        source: String? = nil,
        sessionID: String? = nil
    ) -> Bool {
        let lowerEvent = event.lowercased()
        if lowerEvent == "stop" || lowerEvent == "done" {
            if syncEngine.mismatchesActivePaneAgent(hookAgent: agent, paneID: paneID, normalizedEvent: lowerEvent) {
                return false
            }
            if syncEngine.shouldIgnoreClearedStopHook(for: paneID, agent: agent, sessionID: sessionID) {
                return false
            }
            askCoordinator.handleAgentTurnStopped(paneID: paneID)
        }
        return syncEngine.handleAgentHook(
            paneID: paneID,
            agent: agent,
            event: event,
            source: source,
            sessionID: sessionID
        )
    }

    @discardableResult
    func handleInboundEvent(_ event: FeishuInboundEvent) async -> [String: Any]? {
        await inboundRouter.handleInboundEvent(event)
    }

    func revokeCollaboratorGrant(id: String) {
        authPolicy.revokeGrant(id: id, updatePreferences: updatePreferences)
    }

    func revokeAllCollaboratorGrants() {
        authPolicy.revokeAllGrants(preferences: preferences, updatePreferences: updatePreferences)
    }

    func isVerifiedOwner(openID: String) -> Bool {
        authPolicy.isVerifiedOwner(openID: openID, preferences: preferences)
    }

    func isOwnerMessage(_ msg: FeishuInboundMessage) -> Bool {
        authPolicy.isOwnerMessage(msg, preferences: preferences)
    }

    func isOwnerCardAction(_ action: FeishuInboundCardAction) -> Bool {
        authPolicy.isOwnerCardAction(action, preferences: preferences)
    }

    func isAuthorizedInboundEvent(_ event: FeishuInboundEvent) -> Bool {
        authPolicy.isAuthorizedInboundEvent(
            event,
            preferences: preferences,
            bindingForMessage: topicStore.findBinding(forMessage:),
            bindingForCardAction: topicStore.findBinding(forCardAction:),
            updatePreferences: updatePreferences
        )
    }

    func exitCacheFileURL(for paneID: UUID) -> URL {
        topicStore.exitCacheFileURL(for: paneID)
    }

    static func isAgentCandidatePane(_ pane: TerminalPane) -> Bool {
        FeishuBridgeSyncEngine.isAgentCandidatePane(pane)
    }

    static func resolveAgentDisplayName(for pane: TerminalPane) -> String {
        FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
    }

    static func looksLikeResumedSessionOnBind(cleanLines: [String], rawActivityLines: [String] = []) -> Bool {
        FeishuBridgeSyncEngine.looksLikeResumedSessionOnBind(cleanLines: cleanLines, rawActivityLines: rawActivityLines)
    }

    nonisolated static func cappedExitCacheText(_ text: String, maxBytes: Int = maxExitCacheBytes) -> String {
        FeishuTopicStore.cappedExitCacheText(text, maxBytes: maxBytes)
    }

    // MARK: - Scheduled Tasks

    @discardableResult
    func addScheduledTask(
        name: String,
        trigger: FeishuScheduleTrigger,
        calendarID: String? = nil,
        calendarDayType: FeishuCalendarDayType = .workday,
        agent: FeishuLauncherAgent = .claude,
        model: String? = nil,
        effort: String? = nil,
        workingDirectory: String = "~",
        prompt: String,
        targetChatID: String? = nil,
        target: FeishuScheduleTarget? = nil,
        deliveryMode: FeishuScheduledTask.DeliveryMode = .launchAgent,
        titleTemplate: String? = nil,
        precondition: FeishuSchedulePrecondition? = nil,
        silent: Bool = false,
        missedAlert: Bool = true,
        tabIdleCloseHours: Double? = nil
    ) throws -> FeishuScheduledTask {
        if let client = serverScheduleClient {
            return try withServerSchedules(client) {
                try $0.feishuScheduleAdd(
                    name: name,
                    trigger: trigger,
                    calendarID: calendarID,
                    calendarDayType: calendarDayType,
                    agent: agent,
                    model: model,
                    effort: effort,
                    workingDirectory: workingDirectory,
                    prompt: prompt,
                    targetChatID: targetChatID,
                    target: target,
                    deliveryMode: deliveryMode,
                    titleTemplate: titleTemplate,
                    precondition: precondition,
                    silent: silent,
                    missedAlert: missedAlert,
                    tabIdleCloseHours: tabIdleCloseHours
                )
            }
        }
        return try scheduleEngine.addTask(
            name: name,
            trigger: trigger,
            calendarID: calendarID,
            calendarDayType: calendarDayType,
            agent: agent,
            model: model,
            effort: effort,
            workingDirectory: workingDirectory,
            prompt: prompt,
            targetChatID: targetChatID,
            target: target,
            deliveryMode: deliveryMode,
            titleTemplate: titleTemplate,
            precondition: precondition,
            silent: silent,
            missedAlert: missedAlert,
            tabIdleCloseHours: tabIdleCloseHours
        )
    }

    @discardableResult
    func updateScheduledTask(idOrName: String, patch: FeishuScheduledTaskPatch) throws -> FeishuScheduledTask {
        if let client = serverScheduleClient {
            return try withServerSchedules(client) { try $0.feishuScheduleUpdate(idOrName: idOrName, patch: patch) }
        }
        return try scheduleEngine.updateTask(idOrName: idOrName, patch: patch)
    }

    func findScheduledTask(matching idOrName: String) -> FeishuScheduledTask? {
        scheduleEngine.findTask(matching: idOrName)
    }

    enum ScheduleDefaultTimeZoneUpdate: Equatable, Sendable {
        case set(String)
        case useSystem
    }

    func updateScheduleDefaults(
        target: FeishuScheduleTarget? = nil,
        titleTemplate: String? = nil,
        timeZone: ScheduleDefaultTimeZoneUpdate? = nil,
        tabIdleCloseHours: Double? = nil,
        maxRunHours: Double? = nil,
        failureAlertThreshold: Int? = nil,
        useDedicatedWorkspace: Bool? = nil,
        workspaceName: String? = nil
    ) throws {
        var validatedTarget: FeishuScheduleTarget?
        if let target {
            guard target.isValidDefaultTarget else {
                throw FeishuScheduleEngine.LocalScheduleError.invalidDefaultTarget
            }
            if case .group(let rawChatID) = target {
                let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard FeishuScheduleTarget.isValidGroupChatID(chatID) else {
                    throw FeishuScheduleEngine.LocalScheduleError.invalidGroupTarget(rawChatID)
                }
                if let rejection = scheduleEngine.groupTargetValidator?(chatID), !rejection.isEmpty {
                    throw FeishuScheduleEngine.LocalScheduleError.groupTargetRejected(rejection)
                }
                validatedTarget = .group(chatID: chatID)
            } else {
                validatedTarget = target
            }
        }
        var validatedTemplate: String?
        if let titleTemplate {
            let trimmed = titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw FeishuScheduleEngine.LocalScheduleError.emptyTitleTemplate
            }
            try FeishuScheduleTitleTemplate.validate(trimmed)
            validatedTemplate = trimmed
        }
        var validatedTimeZoneUpdate: ScheduleDefaultTimeZoneUpdate?
        if let timeZone {
            switch timeZone {
            case .useSystem:
                validatedTimeZoneUpdate = .useSystem
            case .set(let rawTZ):
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw FeishuScheduleEngine.LocalScheduleError.invalidTimeZone(rawTZ)
                }
                validatedTimeZoneUpdate = .set(validTZ)
            }
        }
        if let tabIdleCloseHours {
            guard tabIdleCloseHours.isFinite && tabIdleCloseHours >= 0 else {
                throw FeishuScheduleEngine.LocalScheduleError.invalidTabIdleCloseHours
            }
        }
        if let maxRunHours {
            guard maxRunHours.isFinite && maxRunHours > 0 else {
                throw FeishuScheduleEngine.LocalScheduleError.invalidMaxRunHours
            }
        }
        if let failureAlertThreshold {
            guard failureAlertThreshold >= 1 else {
                throw FeishuScheduleEngine.LocalScheduleError.invalidFailureAlertThreshold
            }
        }
        var validatedWorkspaceName: String?
        if let workspaceName {
            validatedWorkspaceName = try FeishuBridgePreferences.validateScheduleWorkspaceName(workspaceName)
        }
        updatePreferences { prefs in
            if let validatedTarget { prefs.scheduleDefaultTarget = validatedTarget }
            if let validatedTemplate { prefs.scheduleDefaultTitleTemplate = validatedTemplate }
            if let validatedTimeZoneUpdate {
                switch validatedTimeZoneUpdate {
                case .useSystem:
                    prefs.scheduleDefaultTimeZone = nil
                case .set(let tz):
                    prefs.scheduleDefaultTimeZone = tz
                }
            }
            if let tabIdleCloseHours { prefs.scheduleTabIdleCloseHours = tabIdleCloseHours }
            if let maxRunHours { prefs.scheduleMaxRunHours = maxRunHours }
            if let failureAlertThreshold { prefs.scheduleFailureAlertThreshold = failureAlertThreshold }
            if let useDedicatedWorkspace { prefs.scheduleUseDedicatedWorkspace = useDedicatedWorkspace }
            if let validatedWorkspaceName { prefs.scheduleWorkspaceName = validatedWorkspaceName }
        }
        if let validatedWorkspaceName {
            syncDedicatedScheduleWorkspaceName(to: validatedWorkspaceName)
        }
    }

    func scheduleDedicatedWorkspaceStatus() -> FeishuScheduleDedicatedWorkspaceStatus {
        FeishuScheduleWorkspaceResolver.status(
            rememberedID: scheduleDedicatedWorkspaceID,
            liveSessions: slashHandlers.liveLauncherSessions()
        )
    }

    func rememberDedicatedScheduleWorkspaceID(_ id: UUID?) {
        scheduleDedicatedWorkspaceID = id
        if let id {
            defaults.set(id.uuidString, forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.scheduleDedicatedWorkspaceIDDefaultsKey)
        }
    }

    private func syncDedicatedScheduleWorkspaceName(to name: String) {
        guard let session = FeishuScheduleWorkspaceResolver.findLiveSession(
            id: scheduleDedicatedWorkspaceID,
            in: slashHandlers.liveLauncherSessions()
        ) else {
            return
        }
        if session.workspaceName != name {
            _ = try? session.setWorkspaceName(name)
        }
    }

    @discardableResult
    func setScheduledTaskPaused(_ paused: Bool, idOrName: String) -> FeishuScheduledTask? {
        if let client = serverScheduleClient {
            return withServerSchedules(client) { try? $0.feishuScheduleSetPaused(paused, idOrName: idOrName) }
        }
        return scheduleEngine.setPaused(paused, idOrName: idOrName)
    }

    @discardableResult
    func deleteScheduledTask(idOrName: String) -> FeishuScheduledTask? {
        if let client = serverScheduleClient {
            return withServerSchedules(client) { try? $0.feishuScheduleDelete(idOrName: idOrName) }
        }
        return scheduleEngine.deleteTask(idOrName: idOrName)
    }

    @discardableResult
    func runScheduledTaskNow(idOrName: String, skipPrecondition: Bool = false) async -> FeishuScheduleRunRecord? {
        if let client = serverScheduleClient {
            let run: FeishuScheduleRunRecord? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: try? client.feishuScheduleRunNow(idOrName: idOrName, skipPrecondition: skipPrecondition))
                }
            }
            refreshServerSchedules(client: client)
            return run
        }
        return await scheduleEngine.runTaskNow(idOrName: idOrName, skipPrecondition: skipPrecondition)
    }

    func availableWorkCalendars() -> [FeishuWorkCalendarSummary] {
        FeishuWorkCalendarRegistry.listCalendars(
            localFileURL: scheduleEngine.calendarFileURL,
            autoFileURL: scheduleEngine.autoCalendarFileURL
        )
    }

    func workCalendarAutoUpdateStatus() -> FeishuWorkCalendarAutoUpdateStatus {
        scheduleEngine.workCalendarAutoUpdateStatus()
    }

    @discardableResult
    func refreshWorkCalendars() async -> FeishuWorkCalendarAutoUpdateStatus {
        if let client = serverScheduleClient {
            // The server keeps its own holiday calendars and moves its tasks' next runs.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    _ = try? client.feishuScheduleRefreshCalendars()
                    continuation.resume()
                }
            }
            refreshServerSchedules(client: client)
            return scheduleEngine.workCalendarAutoUpdateStatus()
        }
        return await scheduleEngine.refreshWorkCalendars()
    }

    func isSessionBoundGroup(_ chatID: String) -> Bool {
        FeishuScheduleRouting.isSessionBoundGroup(
            chatID: chatID,
            groupBindings: topicStore.groupBindings,
            boundTopics: topicStore.boundTopics,
            exitedRootMessageIDs: Set(topicStore.exitedRootMessageIDs)
        )
    }

    func isScheduleDedicatedGroup(_ chatID: String) -> Bool {
        guard !isSessionBoundGroup(chatID) else { return false }
        return FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: chatID,
            defaultTarget: preferences.scheduleDefaultTarget,
            tasks: scheduleEngine.tasks
        )
    }

    func validateScheduleGroupTarget(_ chatID: String) -> String? {
        guard isSessionBoundGroup(chatID) else { return nil }
        return FeishuScheduleRouting.sessionBoundGroupRejectionMessage(chatID: chatID)
    }

    func hasPendingSilentScheduledTopic(for paneID: UUID) -> Bool {
        silentScheduledPanes[paneID] != nil
    }

    func removeSilentScheduledPane(_ paneID: UUID) {
        if let removed = silentScheduledPanes.removeValue(forKey: paneID) {
            removed.statusSubscription?.cancel()
        }
    }

    func clearSilentScheduledPanes() {
        let existing = silentScheduledPanes
        silentScheduledPanes.removeAll()
        for entry in existing.values {
            entry.statusSubscription?.cancel()
        }
    }

    private func registerSilentScheduledPane(
        pane: TerminalPane,
        task: FeishuScheduledTask,
        destination: FeishuResolvedScheduleDestination,
        renderedTitle: String,
        desiredTabLabel: String,
        requesterOpenID: String,
        workspaceName: String,
        displayPath: String,
        launchedCmd: String,
        launchedAt: Date
    ) {
        removeSilentScheduledPane(pane.id)
        let paneID = pane.id
        let subscription = pane.$statuses.sink { [weak self] statuses in
            let hasWorkingAgentHook = statuses.values.contains { status in
                status.state == 1 && (
                    FeishuBridgeSyncEngine.matchesAgentHeading(status.app)
                    || FeishuBridgeSyncEngine.matchesAgentHeading(status.title)
                    || FeishuBridgeSyncEngine.matchesAgentHeading(status.id)
                )
            }
            guard hasWorkingAgentHook else { return }
            let markObserved: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if var ctx = self.silentScheduledPanes[paneID], !ctx.hasObservedForegroundAgent {
                    ctx.hasObservedForegroundAgent = true
                    self.silentScheduledPanes[paneID] = ctx
                }
                self.scheduleEngine.markActiveRunObservedWorking(paneID: paneID)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    markObserved()
                }
            } else {
                Task { @MainActor in
                    markObserved()
                }
            }
        }
        silentScheduledPanes[paneID] = SilentScheduledPaneContext(
            taskID: task.id,
            taskName: task.name,
            agent: task.agent,
            destination: destination,
            renderedTitle: renderedTitle,
            desiredTabLabel: desiredTabLabel,
            requesterOpenID: requesterOpenID,
            workspaceName: workspaceName,
            displayPath: displayPath,
            launchedCmd: launchedCmd,
            launchedAt: launchedAt,
            hasObservedForegroundAgent: hasObservedScheduledAgent(pane: pane, binding: nil, silentContext: nil),
            statusSubscription: subscription
        )
    }

    /// Lazily creates and binds a Feishu topic (`.topic` layout) on the first `fugue feishu send`
    /// invoked from a silent scheduled task pane, using the run's rendered title and resolved target.
    @discardableResult
    func materializeSilentScheduledTopic(for paneID: UUID) async throws -> FeishuTopicBinding? {
        if let existing = topicStore.binding(for: paneID) {
            removeSilentScheduledPane(paneID)
            return existing
        }
        guard silentScheduledPanes[paneID] != nil else { return nil }

        await topicStore.waitForPaneIdleAndLock(paneID)
        defer { topicStore.unlockPane(paneID) }

        if let existing = topicStore.binding(for: paneID) {
            removeSilentScheduledPane(paneID)
            return existing
        }
        guard let context = silentScheduledPanes[paneID] else { return nil }

        let prefs = preferences
        let located = syncEngine.locatePane(paneID)
        let liveModel = located?.0
        let livePane = located?.1

        let agentName = context.agent.displayName
        let tab = liveModel?.tabs.first { $0.paneIDs.contains(paneID) }
        let tabTitle = tab?.label
            ?? (livePane.flatMap { $0.title.isEmpty ? nil : $0.title })
            ?? context.desiredTabLabel
        let workspaceName = liveModel?.workspaceName ?? context.workspaceName
        let displayPath = livePane.map { $0.displayPath.isEmpty ? $0.cwd : $0.displayPath } ?? context.displayPath
        let blockID = "block:" + paneID.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let normalizedTopicTitle: String? = {
            let truncated = FeishuStreamingCardBuilder.truncatedTopicTitle(context.renderedTitle)
            return truncated.isEmpty ? nil : truncated
        }()
        let chatID = context.destination.groupChatID ?? ""
        let chatType = context.destination.chatType
        let isGroupLaunch = syncEngine.isGroupConversation(chatType: chatType, chatID: chatID)
        if isGroupLaunch, hasGroupAllMessageScope == nil, !chatID.isEmpty,
           let granted = await messaging.probeGroupAllMessageScope(chatID: chatID, preferences: prefs) {
            hasGroupAllMessageScope = granted
        }
        let requiresMention = await syncEngine.groupRequiresBotMention(isGroup: isGroupLaunch, chatID: chatID)
        let webOpts = syncEngine.webTerminalCardOptions(
            for: paneID,
            chatType: chatType,
            chatID: chatID.isEmpty ? nil : chatID
        )
        let mentionID = authPolicy.resolvedMentionOpenID(
            preferred: context.requesterOpenID,
            preferences: prefs,
            botOpenID: botOpenID
        )
        let currentState: FeishuAgentActivityState = {
            guard let livePane else { return .working }
            let osc = FeishuBridgeSyncEngine.resolveActivityStatus(from: livePane)
            return osc != .idle ? osc : .working
        }()

        let rootCardObject = FeishuStreamingCardBuilder.buildTopicRootCardObject(
            agentName: agentName,
            tabTitle: tabTitle,
            workspaceName: workspaceName,
            displayPath: displayPath,
            activityState: currentState,
            blockID: blockID,
            allowInboundControl: allowInbound,
            webTerminalURL: webOpts.url,
            enableWebTerminalCallback: webOpts.enableCallback,
            enableShareToGroupCallback: allowInbound,
            requiresGroupBotMention: requiresMention,
            botMentionName: botDisplayName,
            mentionScopeMissing: syncEngine.groupMentionScopeMissing,
            layout: .topic,
            customTitle: normalizedTopicTitle
        )
        let rootData = try JSONSerialization.data(withJSONObject: rootCardObject, options: [.withoutEscapingSlashes])
        let rootID = try await messaging.postCard(
            cardData: rootData,
            preferences: prefs,
            receiveIDOverride: context.destination.receiveID,
            receiveIDTypeOverride: context.destination.receiveIDType.rawValue
        )

        let cleanLines = livePane.map { syncEngine.captureCleanedTerminalLines(from: $0) } ?? []
        var buffer = FeishuTerminalStreamBuffer()
        buffer.initializeOnBind(cleanLines: cleanLines, initialCardID: nil)

        let observedForeground = context.hasObservedForegroundAgent
            || (livePane.map { FeishuBridgeSyncEngine.isAgentRunningInForeground($0) } ?? false)
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: blockID,
            rootMessageID: rootID,
            streamingMessageID: rootID,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            agentName: agentName,
            displayPath: displayPath,
            activityState: currentState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: chatID.isEmpty ? nil : chatID,
            chatType: chatType,
            turnLaunchCommand: context.launchedCmd,
            notifyOpenID: mentionID,
            hasObservedTurnWorkingOrOutput: currentState == .working ? true : nil,
            hasObservedForegroundAgent: observedForeground ? true : nil,
            launchedFromShellAt: context.launchedAt,
            autoAssignedPaneLabel: context.desiredTabLabel,
            scheduledTaskID: context.taskID,
            customTopicTitle: normalizedTopicTitle
        )
        binding.recordRootThread(
            messageID: rootID,
            chatID: chatID.isEmpty ? nil : chatID,
            chatType: chatType,
            layout: .topic
        )

        topicStore.paneStates[paneID, default: FeishuPaneState()].streamBuffer = buffer
        topicStore.paneStates[paneID, default: FeishuPaneState()].lastPatchTime = Date()
        if let livePane {
            topicStore.paneStates[paneID, default: FeishuPaneState()].lastSyncedSnapshot = FeishuSyncedPaneRevision(
                generation: livePane.terminalGeneration,
                title: livePane.title,
                customLabel: livePane.label,
                tabTitle: tabTitle,
                cwd: livePane.cwd,
                programName: livePane.programName,
                foregroundGroup: livePane.foregroundGroup,
                oscActivityState: FeishuBridgeSyncEngine.resolveActivityStatus(from: livePane),
                isClosed: livePane.isClosed
            )
        }
        removeSilentScheduledPane(paneID)
        topicStore.setBinding(binding, for: paneID)
        syncEngine.ensureTickTimer()
        topicStore.persistBindings(immediate: true)
        scheduleEngine.markActiveRunObservedWorking(paneID: paneID)
        scheduleEngine.recordTopicRootMessageID(rootID, forPaneID: paneID)
        return binding
    }

    private func effectiveActivityStateForCleanup(pane: TerminalPane) -> FeishuAgentActivityState? {
        let bindingState = topicStore.binding(for: pane.id)?.activityState
        let liveOSCState = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane)
        if bindingState == .working || liveOSCState == .working {
            return .working
        }
        if bindingState == .blocked || liveOSCState == .blocked {
            return .blocked
        }
        if let bindingState {
            return bindingState
        }
        return liveOSCState == .idle ? nil : liveOSCState
    }

    private func isIdleInteractiveShellForCleanup(pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil, pane.controlMetrics.pid > 0 else { return false }
        if let live = pane.liveForegroundProcessForAgentCheck() {
            let liveProgram = ProgramIconCatalog.normalized(live.program)
            guard live.interactiveShell,
                  FeishuBridgeSyncEngine.interactiveShellNames.contains(liveProgram) else {
                return false
            }
            return live.foregroundGroup <= 0 || live.foregroundGroup == pane.controlMetrics.pid
        }
        let program = ProgramIconCatalog.normalized(pane.programName)
        guard FeishuBridgeSyncEngine.interactiveShellNames.contains(program) else { return false }
        let groupMatches = pane.foregroundGroup <= 0 || pane.foregroundGroup == pane.controlMetrics.pid
        if pane.isServerBacked {
            return groupMatches
        }
        return pane.isForegroundInteractiveShell(live: false) && groupMatches
    }

    private func isRecognizedAgentInForegroundForCleanup(pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil, pane.controlMetrics.pid > 0 else { return false }
        if let live = pane.liveForegroundProcessForAgentCheck() {
            if live.interactiveShell {
                return false
            }
            let liveProgram = ProgramIconCatalog.normalized(live.program)
            if !FeishuBridgeSyncEngine.interactiveShellNames.contains(liveProgram),
               FeishuBridgeSyncEngine.isAgentProgramName(live.program) {
                return true
            }
            return FeishuBridgeSyncEngine.foregroundGroupRunsAgent(group: live.foregroundGroup)
        }
        if pane.isServerBacked {
            if let serverAgent = pane.serverActivity?.agent?.trimmingCharacters(in: .whitespacesAndNewlines),
               !serverAgent.isEmpty {
                return true
            }
        }
        return FeishuBridgeSyncEngine.isAgentProgramName(pane.programName)
    }

    private func hasExplicitQuiescentAgentStateForCleanup(pane: TerminalPane) -> Bool {
        if pane.exited != nil { return true }
        if let activity = pane.serverActivity {
            switch activity.phase {
            case "working", "blocked":
                return false
            case "done", "error":
                return true
            case "idle":
                if (activity.source ?? "process") != "process" || activity.turn > 0 {
                    return true
                }
            default:
                break
            }
        }
        if !pane.statuses.isEmpty {
            let oscState = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane)
            return oscState == .idle || oscState == .done || oscState == .error || oscState == .exited
        }
        if let bindingState = topicStore.binding(for: pane.id)?.activityState {
            return bindingState == .done || bindingState == .error || bindingState == .exited
        }
        return false
    }

    /// True when the live foreground process is neither an idle interactive shell nor a recognized
    /// coding agent whose reported state is explicitly quiescent (`idle`/`done`/`error`/`exited`).
    func hasBusyForegroundProcessForCleanup(pane: TerminalPane) -> Bool {
        if pane.isClosed || pane.exited != nil {
            return false
        }
        if pane.starting {
            return true
        }
        if isIdleInteractiveShellForCleanup(pane: pane) {
            return false
        }
        if isRecognizedAgentInForegroundForCleanup(pane: pane) {
            return !hasExplicitQuiescentAgentStateForCleanup(pane: pane)
        }
        return true
    }

    func liveScheduledPanesForCleanupReclaim() -> [FeishuScheduleLiveBoundPane] {
        var result: [FeishuScheduleLiveBoundPane] = []
        var seenPaneIDs = Set<UUID>()
        for model in modelsProvider() where !model.isClosed {
            for tab in model.tabs {
                for paneID in tab.paneIDs {
                    guard let pane = model.panes[paneID], !pane.isClosed else { continue }
                    guard seenPaneIDs.insert(pane.id).inserted else { continue }
                    if let binding = topicStore.binding(for: pane.id) {
                        result.append(FeishuScheduleLiveBoundPane(
                            paneID: pane.id,
                            scheduledTaskID: binding.scheduledTaskID,
                            rootMessageID: binding.rootMessageID,
                            allRootMessageIDs: binding.allRootMessageIDs,
                            restoredFromPaneID: pane.restoredFromPaneID
                        ))
                    } else if let prevID = pane.restoredFromPaneID {
                        result.append(FeishuScheduleLiveBoundPane(
                            paneID: pane.id,
                            scheduledTaskID: nil,
                            rootMessageID: "",
                            allRootMessageIDs: [],
                            restoredFromPaneID: prevID
                        ))
                    }
                }
            }
        }
        return result
    }

    func inspectScheduledTabForCleanup(_ paneID: UUID) -> FeishuScheduleTabCleanupSnapshot? {
        guard let (model, pane) = syncEngine.locatePane(paneID), !pane.isClosed else {
            removeSilentScheduledPane(paneID)
            return nil
        }
        guard let tab = model.tabs.first(where: { $0.paneIDs.contains(pane.id) }) else {
            return nil
        }
        let state = effectiveActivityStateForCleanup(pane: pane)
        let lastAgentActivityAt: Date?
        if state == .working || state == .blocked {
            lastAgentActivityAt = scheduleEngine.now()
        } else if let activity = pane.serverActivity, activity.turn > 0, activity.since_ms > 0 {
            lastAgentActivityAt = Date(timeIntervalSince1970: Double(activity.since_ms) / 1000.0)
        } else {
            lastAgentActivityAt = nil
        }
        let genuineActivity = [pane.lastUserInputAt, lastAgentActivityAt].compactMap { $0 }.max()
            ?? Date(timeIntervalSince1970: 0)
        return FeishuScheduleTabCleanupSnapshot(
            paneCountInTab: tab.paneIDs.count,
            activityState: state,
            lastActivityAt: genuineActivity,
            restoredAt: pane.restoredAt,
            lastUserInputAt: pane.lastUserInputAt,
            lastAgentActivityAt: lastAgentActivityAt,
            lastOutputAt: pane.lastOutputAt,
            isAwaitingRestoreStabilization: pane.hasPendingFirstPromptInput,
            hasBusyForegroundProcess: hasBusyForegroundProcessForCleanup(pane: pane)
        )
    }

    func closeScheduledIdleTab(_ paneID: UUID) async -> Bool {
        guard !scheduleEngine.hasActiveRun(forPaneID: paneID) else {
            return false
        }
        guard let (model, pane) = syncEngine.locatePane(paneID), !pane.isClosed else {
            removeSilentScheduledPane(paneID)
            return false
        }
        guard !pane.hasPendingFirstPromptInput else {
            return false
        }
        guard let tab = model.tabs.first(where: { $0.paneIDs.contains(pane.id) }),
              tab.paneIDs.count == 1 else {
            return false
        }
        let hasAnotherLiveTab = modelsProvider().contains { candidate in
            guard !candidate.isClosed else { return false }
            return candidate.tabs.contains { $0.id != tab.id }
        }
        guard hasAnotherLiveTab else {
            return false
        }
        if let state = effectiveActivityStateForCleanup(pane: pane),
           state == .working || state == .blocked {
            return false
        }
        if hasBusyForegroundProcessForCleanup(pane: pane) {
            return false
        }

        let hadBinding = topicStore.binding(for: pane.id) != nil
        removeSilentScheduledPane(pane.id)
        model.closeTab(tab.id)
        if hadBinding {
            await syncEngine.finalizeExitedTopic(
                paneID: pane.id,
                livePane: nil,
                reason: "scheduled idle tab closed"
            )
        }
        return true
    }

    private static func hasActiveAgentStatusHook(in pane: TerminalPane) -> Bool {
        pane.statuses.values.contains { status in
            status.state != 0 && (
                FeishuBridgeSyncEngine.matchesAgentHeading(status.app)
                || FeishuBridgeSyncEngine.matchesAgentHeading(status.title)
                || FeishuBridgeSyncEngine.matchesAgentHeading(status.id)
            )
        }
    }

    func hasObservedScheduledAgent(
        pane: TerminalPane?,
        binding: FeishuTopicBinding?,
        silentContext: SilentScheduledPaneContext?
    ) -> Bool {
        if binding?.hasObservedForegroundAgent == true {
            return true
        }
        if silentContext?.hasObservedForegroundAgent == true {
            return true
        }
        if let sessionKey = binding?.agentSessionKey, !sessionKey.isEmpty {
            return true
        }
        if let pane {
            if let activeKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey, !activeKey.isEmpty {
                return true
            }
            if FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) {
                return true
            }
            if Self.hasActiveAgentStatusHook(in: pane) {
                return true
            }
        }
        return false
    }

    private func handleScheduledAgentObservedRunning(paneID: UUID) {
        let livePane = syncEngine.locatePane(paneID)?.1
        let existingBinding = topicStore.binding(for: paneID)
        let existingSilent = silentScheduledPanes[paneID]
        guard hasObservedScheduledAgent(pane: livePane, binding: existingBinding, silentContext: existingSilent) else {
            return
        }
        if var binding = existingBinding, binding.hasObservedForegroundAgent != true {
            binding.hasObservedForegroundAgent = true
            topicStore.setBinding(binding, for: paneID)
        }
        if var silentContext = existingSilent, !silentContext.hasObservedForegroundAgent {
            silentContext.hasObservedForegroundAgent = true
            silentScheduledPanes[paneID] = silentContext
        }
        scheduleEngine.markActiveRunObservedWorking(paneID: paneID)
    }

    private func handleScheduledAgentDidNotStart(paneID: UUID) async {
        let detail = L("Agent did not start.")
        await scheduleEngine.failActiveRun(paneID: paneID, detail: detail)
        removeSilentScheduledPane(paneID)
        if topicStore.binding(for: paneID) != nil {
            let livePane = syncEngine.locatePane(paneID)?.1
            await syncEngine.finalizeExitedTopic(
                paneID: paneID,
                livePane: livePane,
                reason: "scheduled agent did not start"
            )
        }
    }

    func probeScheduledRunPane(_ paneID: UUID) -> FeishuSchedulePaneActivityProbeResult {
        if let (_, pane) = syncEngine.locatePane(paneID) {
            if pane.isClosed {
                removeSilentScheduledPane(paneID)
                return .unavailable(reason: L("Scheduled agent pane was closed before completion."))
            }
            if pane.exited != nil {
                removeSilentScheduledPane(paneID)
                return .unavailable(reason: L("Scheduled agent process exited before completion."))
            }
            if var binding = topicStore.binding(for: paneID) {
                let observedAgent = hasObservedScheduledAgent(pane: pane, binding: binding, silentContext: nil)
                if observedAgent && binding.hasObservedForegroundAgent != true {
                    binding.hasObservedForegroundAgent = true
                    topicStore.setBinding(binding, for: paneID)
                }
                if !observedAgent {
                    if binding.activityState == .error || binding.activityState == .exited {
                        return .activity(binding.activityState)
                    }
                    return .awaitingAgent
                }
                return .activity(binding.activityState)
            }
            if var silentContext = silentScheduledPanes[paneID] {
                let observedAgent = hasObservedScheduledAgent(pane: pane, binding: nil, silentContext: silentContext)
                if observedAgent && !silentContext.hasObservedForegroundAgent {
                    silentContext.hasObservedForegroundAgent = true
                    silentScheduledPanes[paneID] = silentContext
                }
                let oscState = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane)
                if oscState == .error {
                    return .activity(.error)
                }
                guard observedAgent else {
                    return .awaitingAgent
                }
                if oscState != .idle {
                    return .activity(oscState)
                }
                if pane.controlMetrics.pid > 0,
                   !FeishuBridgeSyncEngine.isAgentRunningInForeground(pane),
                   pane.isForegroundInteractiveShell(),
                   !topicSharing.isAwaitingLaunchConfirmation(for: paneID) {
                    return .activity(.exited)
                }
                let rawText = syncEngine.captureTerminalText(from: pane)
                let snapshot = syncEngine.terminalCaptureProvider == nil ? pane.viewportCursorSnapshot() : nil
                let rawActivityLines = FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
                    from: rawText,
                    viewportSnapshot: snapshot,
                    maxActivityLines: 24
                ).rawActivityLines
                let effective = FeishuBridgeSyncEngine.resolveEffectiveActivityState(
                    from: pane,
                    activityLines: rawActivityLines,
                    pendingTurnSentAt: nil
                )
                return .activity(effective)
            }
            return .unavailable(reason: L("Scheduled agent topic binding is no longer active."))
        }
        removeSilentScheduledPane(paneID)
        // Check if a session-restored pane claimed `paneID` and already has a live topic binding.
        for model in modelsProvider() where !model.isClosed {
            for pane in model.panes.values where !pane.isClosed && pane.exited == nil && pane.restoredFromPaneID == paneID {
                if let binding = topicStore.binding(for: pane.id) {
                    let observedAgent = hasObservedScheduledAgent(pane: pane, binding: binding, silentContext: nil)
                    if !observedAgent && binding.activityState != .error && binding.activityState != .exited {
                        return .awaitingAgent
                    }
                    return .activity(binding.activityState)
                }
            }
        }
        return .unavailable(reason: L("Scheduled agent pane no longer exists."))
    }

    private func validateScheduleAlertGroupTarget(_ chatID: String) -> String? {
        if isSessionBoundGroup(chatID) {
            return FeishuScheduleRouting.sessionBoundGroupExecutionRejectionMessage(chatID: chatID)
        }
        if let rejection = scheduleEngine.groupTargetValidator?(chatID), !rejection.isEmpty {
            return rejection
        }
        return nil
    }

    func resolveScheduleAlertDestination(
        for target: FeishuScheduleTarget,
        preferences prefs: FeishuBridgePreferences,
        logFallback: Bool = true
    ) -> FeishuResolvedAlertDestination? {
        do {
            let resolved = try FeishuScheduleRouting.resolveAlertDestination(
                for: target,
                preferences: prefs,
                groupValidator: { [weak self] chatID in
                    self?.validateScheduleAlertGroupTarget(chatID)
                }
            )
            if logFallback && resolved.usedFallbackToDirect {
                FeishuBridgeLogger.lifecycle.warning(
                    "Schedule alert target unavailable (\(resolved.fallbackReason ?? "unknown", privacy: .public)); falling back to owner DM"
                )
            }
            return resolved
        } catch {
            if logFallback {
                FeishuBridgeLogger.lifecycle.warning(
                    "Failed to resolve schedule alert destination: \(error.localizedDescription, privacy: .public)"
                )
            }
            return nil
        }
    }

    private func missedAlertDestinationKey(for task: FeishuScheduledTask) -> String {
        let prefs = preferences
        if let resolved = resolveScheduleAlertDestination(for: task.target, preferences: prefs, logFallback: false) {
            switch resolved.destination {
            case .direct:
                return "direct"
            case .group(let chatID):
                return chatID
            }
        }
        return task.target.resolved(defaultTarget: prefs.scheduleDefaultTarget).jsonValue
    }

    private func resolvedScheduleAlertMentionOpenID(preferences prefs: FeishuBridgePreferences) -> String? {
        let directOwner = FeishuScheduleRouting.resolvedDirectOpenID(preferences: prefs)
        return authPolicy.resolvedMentionOpenID(
            preferred: directOwner.isEmpty ? nil : directOwner,
            preferences: prefs,
            botOpenID: botOpenID
        )
    }

    private static func isGroupChatUnavailableError(_ error: Error) -> Bool {
        guard case let FeishuBridgeError.apiError(code, message) = error else {
            return false
        }
        switch code {
        case 230001, 230002, 230006, 230013, 230027, 232001, 232002, 232025:
            return true
        default:
            let lowered = message.lowercased()
            return lowered.contains("not in chat")
                || lowered.contains("chat not exist")
                || lowered.contains("disband")
                || lowered.contains("invalid chat_id")
                || lowered.contains("invalid receive_id")
        }
    }

    private func postScheduleAlertCard(
        target: FeishuScheduleTarget,
        alertKind: String,
        title: String,
        tagText: String,
        tagColor: String,
        bodyMarkdown: String,
        maxTitleLength: Int = FeishuStreamingCardBuilder.maxHeaderTitleLength
    ) async -> Bool {
        let prefs = preferences
        guard prefs.enabled && prefs.hasCredentials else { return false }
        guard let resolved = resolveScheduleAlertDestination(for: target, preferences: prefs) else {
            return false
        }
        let mentionOpenID = resolvedScheduleAlertMentionOpenID(preferences: prefs)
        let cardData: Data
        do {
            cardData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                title: title,
                tagText: tagText,
                tagColor: tagColor,
                bodyMarkdown: bodyMarkdown,
                mentionOpenID: mentionOpenID,
                maxTitleLength: maxTitleLength
            )
        } catch {
            FeishuBridgeLogger.lifecycle.warning(
                "Failed to build schedule \(alertKind, privacy: .public) alert card: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }

        do {
            _ = try await messaging.postCard(
                cardData: cardData,
                preferences: prefs,
                receiveIDOverride: resolved.destination.receiveID,
                receiveIDTypeOverride: resolved.destination.receiveIDType.rawValue
            )
            return true
        } catch {
            if case .group = resolved.destination, Self.isGroupChatUnavailableError(error) {
                FeishuBridgeLogger.lifecycle.warning(
                    "Schedule \(alertKind, privacy: .public) alert failed for unavailable group (\(error.localizedDescription, privacy: .public)); falling back to owner DM"
                )
                if let fallbackDirect = try? FeishuScheduleRouting.resolveDestination(for: .direct, preferences: prefs) {
                    do {
                        _ = try await messaging.postCard(
                            cardData: cardData,
                            preferences: prefs,
                            receiveIDOverride: fallbackDirect.receiveID,
                            receiveIDTypeOverride: fallbackDirect.receiveIDType.rawValue
                        )
                        return true
                    } catch let fallbackError {
                        FeishuBridgeLogger.lifecycle.warning(
                            "Schedule \(alertKind, privacy: .public) alert fallback to owner DM failed: \(fallbackError.localizedDescription, privacy: .public)"
                        )
                        return false
                    }
                }
                FeishuBridgeLogger.lifecycle.warning(
                    "Schedule \(alertKind, privacy: .public) alert could not fall back to owner DM because no owner is configured"
                )
                return false
            }
            FeishuBridgeLogger.lifecycle.warning(
                "Failed to send schedule \(alertKind, privacy: .public) alert: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    func sendScheduledFailureAlertCard(_ context: FeishuScheduleFailureAlertContext) async -> Bool {
        let escapedName = FeishuStreamingCardBuilder.escapeMarkdownInline(context.task.name)
        var lines: [String] = [
            L(
                format: "Task **%@** (%@) has failed %d times in a row (threshold: %d).",
                escapedName,
                "`\(context.task.shortID)`",
                context.consecutiveFailures,
                context.threshold
            )
        ]
        if !context.recentFailures.isEmpty {
            lines.append("")
            lines.append("**\(L("Recent Failures"))**")
            for failure in context.recentFailures.prefix(3) {
                let ts = FeishuScheduleTrigger.formatLocalTimestamp(failure.completedAt ?? failure.finishedAt)
                let rawDetail = failure.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = rawDetail.isEmpty ? failure.outcome.rawValue : rawDetail
                lines.append("• `\(ts)` [`\(failure.outcome.rawValue)`] \(FeishuStreamingCardBuilder.escapeMarkdownInline(summary))")
            }
        }
        lines.append("")
        lines.append(L(format: "Run %@ to inspect full history.", "`fugue feishu schedule runs \(context.task.shortID)`"))

        return await postScheduleAlertCard(
            target: context.task.target,
            alertKind: "failure",
            title: "🚨 \(L(format: "Scheduled Task Failing: %@", context.task.name))",
            tagText: L(format: "%d consecutive failures", context.consecutiveFailures),
            tagColor: "red",
            bodyMarkdown: lines.joined(separator: "\n")
        )
    }

    func sendScheduledBlockedReminderCard(_ context: FeishuScheduleBlockedReminderContext) async -> Bool {
        let escapedName = FeishuStreamingCardBuilder.escapeMarkdownInline(context.task.name)
        let minutes = max(1, Int(floor(context.blockedDuration / 60.0)))
        let lines: [String] = [
            L(
                format: "Scheduled task **%@** (%@) has been waiting for input for %d minutes.",
                escapedName,
                "`\(context.task.shortID)`",
                minutes
            ),
            L("Check the task's topic thread or terminal tab in Fugue to respond and let it continue.")
        ]
        return await postScheduleAlertCard(
            target: context.task.target,
            alertKind: "blocked",
            title: "⏳ \(L(format: "Action Needed: %@", context.task.name))",
            tagText: L("Waiting for you"),
            tagColor: "orange",
            bodyMarkdown: lines.joined(separator: "\n")
        )
    }

    nonisolated static func formatScheduleRunArgument(_ taskName: String) -> String {
        let trimmed = taskName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let needsQuotes = trimmed.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" })
        if needsQuotes {
            let escaped = trimmed.replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        return trimmed
    }

    nonisolated static func buildScheduledMissedAlertCardContent(
        _ context: FeishuScheduleMissedAlertContext
    ) -> (title: String, tagText: String, tagColor: String, bodyMarkdown: String)? {
        guard !context.items.isEmpty else { return nil }

        if context.items.count == 1, let item = context.items.first {
            let escapedName = FeishuStreamingCardBuilder.escapeMarkdownInline(item.task.name)
            let missedTime = FeishuScheduleTrigger.formatLocalTimestamp(item.scheduledFor)
            let nextTime = item.nextRunAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("None")
            let runArg = formatScheduleRunArgument(item.task.name)
            var lines: [String] = [
                "**\(escapedName)** (`\(item.task.shortID)`)",
                "• \(L("Missed scheduled time")): `\(missedTime)`",
                "• \(L("Possible cause: Fugue was not running, or your Mac was asleep or offline."))",
                "• \(L("Next scheduled run")): `\(nextTime)`"
            ]
            if item.task.precondition?.enabled == true {
                lines.append("• \(L("This task has a precondition and multiple triggers configured; a later trigger may catch it up automatically."))")
            }
            lines.append("")
            lines.append(L(
                format: "To catch up now, send %@ in Feishu or run %@ in terminal.",
                "`/schedule run \(runArg)`",
                "`fugue feishu schedule run \(runArg)`"
            ))
            return (
                title: "⏰ \(L(format: "Missed Scheduled Task: %@", item.task.name))",
                tagText: L("Missed"),
                tagColor: "orange",
                bodyMarkdown: lines.joined(separator: "\n")
            )
        }

        var lines: [String] = [
            L("Possible cause: Fugue was not running, or your Mac was asleep or offline."),
            ""
        ]
        for item in context.items {
            let escapedName = FeishuStreamingCardBuilder.escapeMarkdownInline(item.task.name)
            let missedTime = FeishuScheduleTrigger.formatLocalTimestamp(item.scheduledFor)
            let nextTime = item.nextRunAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("None")
            let preNote = (item.task.precondition?.enabled == true)
                ? " · \(L("This task has a precondition and multiple triggers configured; a later trigger may catch it up automatically."))"
                : ""
            lines.append(L(
                format: "• **%@** (%@) — missed `%@` · next `%@`%@",
                escapedName,
                "`\(item.task.shortID)`",
                missedTime,
                nextTime,
                preNote
            ))
        }
        lines.append("")
        let placeholder = L("<task name>")
        lines.append(L(
            format: "To catch up a task now, send %@ in Feishu or run %@ in terminal.",
            "`/schedule run \(placeholder)`",
            "`fugue feishu schedule run \(placeholder)`"
        ))
        return (
            title: "⏰ \(L(format: "Missed %d Scheduled Tasks", context.items.count))",
            tagText: L(format: "%d missed", context.items.count),
            tagColor: "orange",
            bodyMarkdown: lines.joined(separator: "\n")
        )
    }

    func sendScheduledMissedAlertCard(_ context: FeishuScheduleMissedAlertContext) async -> Bool {
        guard let first = context.items.first,
              let content = Self.buildScheduledMissedAlertCardContent(context) else {
            return false
        }

        let target: FeishuScheduleTarget
        if context.items.count == 1 {
            target = first.task.target
        } else if context.destinationKey == "direct" {
            let prefs = preferences
            for item in context.items {
                _ = resolveScheduleAlertDestination(for: item.task.target, preferences: prefs, logFallback: true)
            }
            target = .direct
        } else if let parsed = FeishuScheduleTarget.parse(context.destinationKey, allowInherit: false) {
            target = parsed
        } else {
            target = first.task.target
        }

        return await postScheduleAlertCard(
            target: target,
            alertKind: "missed",
            title: content.title,
            tagText: content.tagText,
            tagColor: content.tagColor,
            bodyMarkdown: content.bodyMarkdown
        )
    }

    func sendScheduledCalendarAlertCard(_ context: FeishuScheduleCalendarAlertContext) async -> Bool {
        let escapedCalName = FeishuStreamingCardBuilder.escapeMarkdownInline(context.calendarDisplayName)
        let title: String
        let tagText: String
        let tagColor: String
        var lines: [String] = []

        switch context.kind {
        case .expiringSoon:
            let days = max(0, context.daysRemaining ?? 0)
            let endDate = context.coverageEnd ?? ""
            title = "📅 \(L(format: "Work Calendar Expiring Soon: %@", context.calendarDisplayName))"
            tagText = days == 0 ? L("Expires today") : L(format: "%d days left", days)
            tagColor = days <= FeishuScheduleEngine.calendarExpiryDailyThresholdDays ? "red" : "orange"

            if days == 0 {
                lines.append(L(
                    format: "Work calendar **%@** (%@) expires today (**%@**) and has no data for the next year yet.",
                    escapedCalName,
                    "`\(context.calendarID)`",
                    endDate
                ))
            } else {
                lines.append(L(
                    format: "Work calendar **%@** (%@) expires on **%@** (%d days left) and has no data for the next year yet.",
                    escapedCalName,
                    "`\(context.calendarID)`",
                    endDate,
                    days
                ))
            }

            if !context.affectedTasks.isEmpty {
                lines.append("")
                lines.append("**\(L("Affected Tasks"))**")
                for task in context.affectedTasks.prefix(10) {
                    lines.append("• **\(FeishuStreamingCardBuilder.escapeMarkdownInline(task.name))** (`\(task.shortID)`)")
                }
            }

            lines.append("")
            let isCustomCalendar = (context.calendarSource == .local)
                || (context.calendarSource == nil && context.calendarID != FeishuWorkCalendarRegistry.chinaCalendarID)
            if !isCustomCalendar && context.calendarID == FeishuWorkCalendarRegistry.chinaCalendarID {
                if context.autoUpdateEnabled {
                    lines.append(L("Automatic updates will fetch next year's schedule once published, or you can run `fugue feishu schedule calendars --refresh`, or add a custom definition to `~/Library/Application Support/Fugue/feishu-work-calendars.json`."))
                } else {
                    lines.append(L("Enable automatic calendar updates or add next year's schedule to `~/Library/Application Support/Fugue/feishu-work-calendars.json`."))
                }
            } else {
                lines.append(L("Update this custom calendar in `~/Library/Application Support/Fugue/feishu-work-calendars.json` to extend its coverage."))
            }

        case .outOfCoverage:
            title = "⚠️ \(L(format: "Work Calendar Out of Coverage: %@", context.calendarDisplayName))"
            tagText = L("Calendar Expired")
            tagColor = "red"

            let failedDate = context.outOfCoverageDate ?? ""
            let endDate = context.coverageEnd ?? ""
            if let task = context.affectedTasks.first {
                let escapedTask = FeishuStreamingCardBuilder.escapeMarkdownInline(task.name)
                if !endDate.isEmpty {
                    lines.append(L(
                        format: "Scheduled task **%@** (%@) failed because **%@** is outside work calendar **%@** (%@) coverage (ended **%@**).",
                        escapedTask,
                        "`\(task.shortID)`",
                        failedDate,
                        escapedCalName,
                        "`\(context.calendarID)`",
                        endDate
                    ))
                } else {
                    lines.append(L(
                        format: "Scheduled task **%@** (%@) failed because **%@** is outside work calendar **%@** (%@) coverage.",
                        escapedTask,
                        "`\(task.shortID)`",
                        failedDate,
                        escapedCalName,
                        "`\(context.calendarID)`"
                    ))
                }
            }
            lines.append(L("The task will remain active and automatically recover once updated calendar data is available."))
            lines.append("")
            let isCustomCalendar = (context.calendarSource == .local)
                || (context.calendarSource == nil && context.calendarID != FeishuWorkCalendarRegistry.chinaCalendarID)
            if !isCustomCalendar && context.calendarID == FeishuWorkCalendarRegistry.chinaCalendarID {
                lines.append(L("Run `fugue feishu schedule calendars --refresh` to check for updates, or add updated data to `~/Library/Application Support/Fugue/feishu-work-calendars.json`."))
            } else {
                lines.append(L("Update this custom calendar in `~/Library/Application Support/Fugue/feishu-work-calendars.json` to extend its coverage."))
            }
        }

        return await postScheduleAlertCard(
            target: .inherit,
            alertKind: "calendar",
            title: title,
            tagText: tagText,
            tagColor: tagColor,
            bodyMarkdown: lines.joined(separator: "\n")
        )
    }

    func updateTopicRootTitle(
        paneID: UUID,
        title: String
    ) async throws -> (binding: FeishuTopicBinding, updatedRootMessageIDs: [String]) {
        try await syncEngine.updateTopicRootTitle(paneID: paneID, title: title)
    }

    func dispatchScheduledTask(
        _ task: FeishuScheduledTask,
        triggerKind: FeishuScheduleRunRecord.TriggerKind,
        calendarCheck: FeishuCalendarCheck?,
        scheduledAt: Date? = nil
    ) async -> FeishuScheduleEngine.DispatchResult {
        let prefs = preferences
        guard prefs.enabled && prefs.hasCredentials else {
            return FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                detail: L("Feishu bridge is not enabled or configured.")
            )
        }

        let destination: FeishuResolvedScheduleDestination
        do {
            destination = try FeishuScheduleRouting.resolveDestination(for: task, preferences: prefs)
        } catch {
            return FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                detail: error.localizedDescription
            )
        }

        if case .group(let groupChatID) = destination {
            if isSessionBoundGroup(groupChatID) {
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .failed,
                    detail: FeishuScheduleRouting.sessionBoundGroupExecutionRejectionMessage(chatID: groupChatID)
                )
            }
            if let rejection = scheduleEngine.groupTargetValidator?(groupChatID), !rejection.isEmpty {
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .failed,
                    detail: rejection
                )
            }
        }

        let effectiveScheduledAt = scheduledAt ?? scheduleEngine.now()
        let runNumber = scheduleEngine.nextDispatchedRunNumber(for: task.id)
        let taskTimeZoneID = scheduleEngine.runtimeTimeZoneIdentifier(for: task)
        let renderedTitle = FeishuScheduleTitleTemplate.preview(
            for: task,
            nextRunAt: effectiveScheduledAt,
            defaultTemplate: prefs.scheduleDefaultTitleTemplate,
            defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
            systemTimeZone: scheduleEngine.systemTimeZoneProvider(),
            nextRunNumber: runNumber
        )

        if task.deliveryMode == .notifyOnly {
            var lines: [String] = [task.prompt]
            if let calCheck = calendarCheck {
                lines.append("")
                lines.append("<font color='grey'>📅 \(FeishuStreamingCardBuilder.escapeMarkdownInline(calCheck.localizedSummary))</font>")
            }
            let mentionOpenID = authPolicy.resolvedMentionOpenID(
                preferred: prefs.trimmedOwnerOpenID,
                preferences: prefs,
                botOpenID: botOpenID
            )
            do {
                let cardData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                    title: renderedTitle,
                    tagText: triggerKind == .manual ? L("Manual") : L("Scheduled"),
                    tagColor: "blue",
                    bodyMarkdown: lines.joined(separator: "\n"),
                    mentionOpenID: mentionOpenID,
                    maxTitleLength: FeishuStreamingCardBuilder.maxCustomHeaderTitleLength
                )
                let messageID = try await messaging.postCard(
                    cardData: cardData,
                    preferences: prefs,
                    receiveIDOverride: destination.receiveID,
                    receiveIDTypeOverride: destination.receiveIDType.rawValue
                )
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .completed,
                    messageID: messageID,
                    detail: L("Sent scheduled reminder card.")
                )
            } catch {
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .failed,
                    detail: error.localizedDescription
                )
            }
        }

        let expandedDir = FeishuBridgeSlashHandlers.expandUserPath(task.workingDirectory)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
            return FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                detail: L(format: "Directory does not exist: %@", task.workingDirectory)
            )
        }

        let targetSession: WorkspaceModel
        let targetPane: TerminalPane
        let desiredTabLabel = "⏰ \(task.name)"
        if prefs.scheduleUseDedicatedWorkspace {
            let workspaceName = prefs.resolvedScheduleWorkspaceName
            let liveSessions = slashHandlers.liveLauncherSessions()
            switch FeishuScheduleWorkspaceResolver.resolve(
                rememberedID: scheduleDedicatedWorkspaceID,
                workspaceName: workspaceName,
                liveSessions: liveSessions
            ) {
            case .reuseExisting(let existing, let matchedByName):
                if matchedByName {
                    rememberDedicatedScheduleWorkspaceID(existing.controlID)
                }
                guard let spawned = topicSharing.spawnPaneInNewTab(
                    in: existing,
                    cwd: expandedDir,
                    label: desiredTabLabel,
                    focus: false
                ) else {
                    return FeishuScheduleEngine.DispatchResult(
                        outcome: .failed,
                        detail: L("Failed to create terminal Tab.")
                    )
                }
                targetSession = existing
                targetPane = spawned

            case .createNew(let newWorkspaceName):
                guard let created = topicSharing.createNewFugueSession(
                    directory: expandedDir,
                    sessionName: newWorkspaceName,
                    focus: false
                ) else {
                    return FeishuScheduleEngine.DispatchResult(
                        outcome: .failed,
                        detail: L("No Fugue workspace available to launch scheduled agent.")
                    )
                }
                rememberDedicatedScheduleWorkspaceID(created.controlID)
                if let initial = created.focusedPane, !initial.isClosed {
                    if let idx = created.tabs.firstIndex(where: { $0.paneIDs.contains(initial.id) }) {
                        created.tabs[idx].label = desiredTabLabel
                    } else if !created.tabs.isEmpty {
                        created.tabs[0].label = desiredTabLabel
                    }
                    targetPane = initial
                } else if let spawned = topicSharing.spawnPaneInNewTab(
                    in: created,
                    cwd: expandedDir,
                    label: desiredTabLabel,
                    focus: false
                ) {
                    targetPane = spawned
                } else {
                    return FeishuScheduleEngine.DispatchResult(
                        outcome: .failed,
                        detail: L("Failed to create terminal Tab.")
                    )
                }
                targetSession = created
            }
        } else if let existing = slashHandlers.liveLauncherSessions().first {
            guard let spawned = topicSharing.spawnPaneInNewTab(in: existing, cwd: expandedDir, label: desiredTabLabel) else {
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .failed,
                    detail: L("Failed to create terminal Tab.")
                )
            }
            targetSession = existing
            targetPane = spawned
        } else if let created = topicSharing.createNewFugueSession(directory: expandedDir, sessionName: task.name) {
            if let initial = created.focusedPane, !initial.isClosed {
                if !created.tabs.isEmpty {
                    created.tabs[0].label = desiredTabLabel
                }
                targetPane = initial
            } else if let spawned = topicSharing.spawnPaneInNewTab(in: created, cwd: expandedDir, label: desiredTabLabel) {
                targetPane = spawned
            } else {
                return FeishuScheduleEngine.DispatchResult(
                    outcome: .failed,
                    detail: L("Failed to create terminal Tab.")
                )
            }
            targetSession = created
        } else {
            return FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                detail: L("No Fugue workspace available to launch scheduled agent.")
            )
        }

        await topicStore.waitForPaneIdleAndLock(targetPane.id)
        defer { topicStore.unlockPane(targetPane.id) }

        _ = try? targetPane.setLabel(desiredTabLabel)

        if task.silent {
            let effectiveLaunchPrompt = FeishuScheduleEngine.effectiveLaunchPrompt(for: task)
            let launchedCmd = topicSharing.prepareLaunchCommand(
                for: task.agent,
                model: task.model,
                effort: task.effort,
                fastMode: false,
                initialPrompt: effectiveLaunchPrompt,
                timeZoneID: taskTimeZoneID
            )
            await topicSharing.waitForShellReady(for: targetPane)
            let displayPath = targetPane.displayPath.isEmpty ? targetPane.cwd : targetPane.displayPath
            registerSilentScheduledPane(
                pane: targetPane,
                task: task,
                destination: destination,
                renderedTitle: renderedTitle,
                desiredTabLabel: desiredTabLabel,
                requesterOpenID: prefs.trimmedOwnerOpenID,
                workspaceName: targetSession.workspaceName,
                displayPath: displayPath,
                launchedCmd: launchedCmd,
                launchedAt: scheduleEngine.now()
            )
            topicSharing.deliverText(to: targetPane, text: launchedCmd, submit: true, userInitiated: false)
            topicSharing.startLaunchConfirmationMonitor(for: targetPane, isScheduledTask: true)
            return FeishuScheduleEngine.DispatchResult(
                outcome: .dispatched,
                messageID: nil,
                paneID: targetPane.id,
                detail: L(format: "Started %@ silently in %@", task.agent.displayName, targetSession.workspaceName)
            )
        }

        let baselineCleanLines = syncEngine.captureCleanedTerminalLines(from: targetPane)

        guard let launched = await topicSharing.launchAgentAndBindTopic(
            selectedAgent: task.agent,
            resolvedModel: task.model,
            resolvedEffort: task.effort,
            resolvedFastMode: false,
            effectiveLaunchPrompt: task.prompt,
            effectivePendingPrompt: "⏰ \(task.name) — \(task.prompt)",
            targetPane: targetPane,
            targetSession: targetSession,
            chatID: destination.groupChatID ?? "",
            chatType: destination.chatType,
            requesterOpenID: prefs.trimmedOwnerOpenID,
            messageID: "",
            baselineCleanLines: baselineCleanLines,
            desiredTabLabel: desiredTabLabel,
            launchTimeZoneID: taskTimeZoneID,
            receiveIDOverride: destination.receiveID,
            receiveIDTypeOverride: destination.receiveIDType,
            layoutOverride: .topic,
            topicTitleOverride: renderedTitle,
            scheduledTaskID: task.id
        ) else {
            let startedAgent = !targetPane.isClosed
                && targetPane.exited == nil
                && (
                    FeishuBridgeSyncEngine.isAgentRunningInForeground(targetPane)
                    || hasObservedScheduledAgent(pane: targetPane, binding: nil, silentContext: nil)
                    || {
                        guard let state = effectiveActivityStateForCleanup(pane: targetPane) else { return false }
                        return state == .working || state == .blocked || state == .done
                    }()
                )
            var keptPaneID: UUID? = targetPane.isClosed ? nil : targetPane.id
            if !startedAgent,
               !targetPane.isClosed,
               let tab = targetSession.tabs.first(where: { $0.paneIDs.contains(targetPane.id) }),
               tab.paneIDs.count == 1 {
                let hasAnotherLiveTab = modelsProvider().contains { candidate in
                    guard !candidate.isClosed else { return false }
                    return candidate.tabs.contains { $0.id != tab.id }
                }
                if hasAnotherLiveTab {
                    targetSession.closeTab(tab.id)
                    keptPaneID = nil
                }
            }
            return FeishuScheduleEngine.DispatchResult(
                outcome: .failed,
                paneID: keptPaneID,
                detail: L("Failed to initialize Feishu topic card.")
            )
        }

        return FeishuScheduleEngine.DispatchResult(
            outcome: .dispatched,
            messageID: launched.binding.rootMessageID,
            paneID: targetPane.id,
            detail: L(format: "Started %@ in %@", launched.agentName, launched.workspaceName)
        )
    }
}
