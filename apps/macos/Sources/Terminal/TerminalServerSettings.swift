import AppKit
import FugueCodingAgents
import FugueServerSettingsKit
import SwiftUI

/// The Terminal's side of the shared server settings (FugueServerSettingsKit): the one
/// `ServerSettingsStore` behind Settings › Integrations, Scheduled Tasks and Remote Hosts and
/// behind the Add / Edit Remote Host dialog, on this app's own fugue-server. The store is made the
/// first time one of them is shown and kept for the app's life, so a page opened again draws what
/// it already read.
///
/// The settings on those pages are the server's: a change made there reaches the rest of this app
/// the way a change made in Fugue Agents or the menu bar helper does, through the server's
/// `settings.changed` and `remote_hosts.changed` events (`FugueServerSettingsEvents`,
/// `FeishuBridgeCoordinator.serverSettingsDidChange`, `AgentIntegrationController`,
/// `RemoteHostManager.attachRegistry`). Remote hosts are the exception: the dialog saves and
/// removes through `RemoteHostManager`, which connects before it saves.
@MainActor
final class TerminalServerSettings {
    static let shared = TerminalServerSettings()

    private(set) var store: ServerSettingsStore?
    /// The socket `store` was made for.
    private var socketPath: String?
    /// How many stores were made: one, however many pages are visited.
    private(set) var storesMade = 0
    /// Tests: the server in place of this app's (`FugueServerRuntime`), and its store's options.
    var serverForTesting: (server: LocalFugueServer, options: ServerSettingsStore.Options)?
    private var hostings: [ObjectIdentifier: ServerSettingsHosting] = [:]
    private var languageObserver: NSObjectProtocol?

    private init() {
        // Settings › Interface › Language switches the shared pages with the rest of the app.
        languageObserver = NotificationCenter.default.addObserver(forName: Localization.didChange, object: nil, queue: nil) { _ in
            Self.followLanguage()
        }
        Self.followLanguage()
    }

    /// The shared pages speak the Terminal's language (they read it outside SwiftUI, as `L()`).
    nonisolated static func followLanguage() {
        let language: ServerSettingsLanguage = Localization.shared.usesChinese ? .simplifiedChinese : .english
        if ServerSettingsLocalization.language != language { ServerSettingsLocalization.language = language }
    }

    /// Whether this launch keeps its settings in a fugue-server. Release builds always do; a
    /// Debug or test launch on local terminals (`FUGUE_USE_LOCAL_PTY=1`, or no server found) does
    /// not, and the three pages say so instead of showing settings nothing would read.
    var runsOnServer: Bool {
        serverForTesting != nil || FugueServerRuntime.shared != nil || !FugueServerRuntime.allowsLocalPTY
    }

    /// Where this app installs its agent integrations (the app delegate's controller), so the
    /// page's switch writes the hooks the rest of the app reads.
    var agentContext: () -> AgentIntegrationContext? = { (NSApp?.delegate as? AppDelegate)?.agentIntegrations?.context }

    /// The store's options in the app: the bot's picture where the Terminal keeps it, and the agent
    /// integrations installed where the app's own controller installs and reads them (the same
    /// home, scope and `fugue` command line tool).
    static func storeOptions(agents: AgentIntegrationContext?) -> ServerSettingsStore.Options {
        var options = ServerSettingsStore.Options(botAvatarPath: ServerSettingsStore.Options.terminalBotAvatarPath)
        if let agents {
            options.integrationCLIPath = agents.cli.path
            options.integrationRoot = agents.root.path
            options.integrationProject = agents.project
        }
        return options
    }

    /// The store, made now when this is the first use.
    func sharedStore() -> ServerSettingsStore {
        Self.followLanguage()
        let agents = agentContext()
        let server: LocalFugueServer
        let options: ServerSettingsStore.Options
        if let serverForTesting {
            (server, options) = serverForTesting
        } else {
            server = LocalFugueServer(
                stateDirectory: FugueServerRuntime.activeStateDirectory?.path ?? LocalFugueServer.standard().stateDirectory,
                socketPath: FugueServerRuntime.shared?.socketPath)
            options = Self.storeOptions(agents: agents)
        }
        if let store, socketPath == server.socketPath { return store }
        // The app's server moved to another socket (a Debug launch that found its server after
        // the dialog was first opened): the settings are that server's.
        store?.stop()
        let made = ServerSettingsStore(localServer: server, options: options)
        store = made
        socketPath = server.socketPath
        storesMade += 1
        return made
    }

    /// The Terminal's hosting of the shared pages for the session whose Feishu coordinator is
    /// `feishu`: one value per coordinator, so the pages are not handed new slots on every redraw.
    func hosting(feishu: FeishuBridgeCoordinator, preferences: WorkspacePreferencesStore? = nil) -> ServerSettingsHosting {
        let key = ObjectIdentifier(feishu)
        if let hosting = hostings[key] { return hosting }
        if hostings.count > 8 { hostings.removeAll() }
        let hosting = TerminalServerSettingsHosting.hosting(feishu: feishu, preferences: preferences)
        hostings[key] = hosting
        return hosting
    }

    /// Tests: forgets the store and the server given in place of the app's.
    func resetForTesting() {
        store?.stop()
        store = nil
        socketPath = nil
        storesMade = 0
        serverForTesting = nil
        hostings = [:]
    }
}

/// Settings › Integrations, Scheduled Tasks or Remote Hosts: the shared page on this app's
/// server, in the Terminal's hosting. In a launch without a server, one line that says so.
struct TerminalHostedServerSettingsPage: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation
    let page: ServerSettingsPage
    /// Redrawn when the app's server connects (a Debug launch whose server came up later).
    @State private var serverRevision = 0

    static func page(for page: SettingsPage) -> ServerSettingsPage? {
        switch page {
        case .integrations: return .integrations
        case .schedules: return .schedules
        case .remoteHosts: return .remoteHosts
        default: return nil
        }
    }

    static func page(for page: ServerSettingsPage) -> SettingsPage? {
        switch page {
        case .integrations, .agentCommands: return .integrations
        case .schedules: return .schedules
        case .remoteHosts: return .remoteHosts
        case .server: return nil
        }
    }

    static let noServerIdentifier = "fugue-settings-needs-server"

    var body: some View {
        Group {
            if TerminalServerSettings.shared.runsOnServer {
                Hosted(store: TerminalServerSettings.shared.sharedStore(),
                       hosting: TerminalServerSettings.shared.hosting(feishu: model.resolvedFeishuBridge, preferences: model.preferencesStore),
                       navigation: navigation, page: page)
            } else {
                ScrollView {
                    Text("These settings are kept by Fugue Server, and this launch runs without it.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 20).padding(.trailing, 20).padding(.top, 12).padding(.bottom, 24)
                        .accessibilityIdentifier(Self.noServerIdentifier)
                }
            }
        }
        .id(serverRevision)
        .onReceive(NotificationCenter.default.publisher(for: FugueServerRuntime.didConnectNotification)) { _ in serverRevision += 1 }
        // As the Terminal's own Integrations page did: the app's controller (behind onboarding and
        // the update badge) reads the hooks again, which picks up a change made outside Fugue.
        .onAppear { if page == .integrations { model.agentIntegrations?.refresh() } }
    }

    private struct Hosted: View {
        @ObservedObject var store: ServerSettingsStore
        let hosting: ServerSettingsHosting
        @ObservedObject var navigation: SettingsNavigation
        let page: ServerSettingsPage

        var body: some View {
            // A setting is scrolled to once the page has every row above it: a store still
            // reading for the first time holds the request until it has read everything.
            ServerSettingsPageView(
                store: store, page: page,
                target: store.hasReadEverything ? navigation.route.focusTarget : nil,
                targetRevision: navigation.route.revision,
                select: { page, target in
                    if page == .agentCommands {
                        navigation.selectAgentCommands(target: target)
                    } else if let page = TerminalHostedServerSettingsPage.page(for: page) { navigation.select(page, target: target) }
                })
                .serverSettingsHosting(hosting)
                // Connects on the first visit, and again when the server went away meanwhile.
                .task { await store.start() }
        }
    }
}
