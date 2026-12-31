import AppKit
import FugueServerSettingsKit
import FugueSettingsUI
import SwiftUI

/// Pages in Fugue Agents' Settings window (Fugue Agents › 设置…, ⌘,):
/// - General (`通用`): Deck's own app-level preferences (such as composer send shortcut).
/// - Server / Integrations / Scheduled Tasks / Remote Hosts: this Mac's `fugue-server` settings,
///   shared with the Terminal app and the menu bar helper via `FugueServerSettingsKit`.
public enum DeckSettingsPage: Hashable, Identifiable, Sendable {
    case general
    case server(ServerSettingsPage)

    public var id: String {
        switch self {
        case .general: return "general"
        case .server(let page): return page.id
        }
    }

    public var title: String {
        switch self {
        case .general: return "通用"
        case .server(let page): return SL(page.title)
        }
    }

    /// The page whose sidebar row stands for this one.
    var sidebarPage: DeckSettingsPage {
        switch self {
        case .general: return self
        case .server(let page): return .server(page.sidebarPage)
        }
    }

    var sidebarItem: SettingsSidebarItem {
        switch self {
        case .general:
            return SettingsSidebarItem(
                id: id,
                title: "通用",
                symbol: "gearshape.fill",
                gradient: SettingsSidebarItem.defaultGradient
            )
        case .server(let page):
            return page.sidebarItem
        }
    }

    public static var sidebarGroups: [[DeckSettingsPage]] {
        [[.general]] + ServerSettingsPage.sidebarGroups.map { $0.map(DeckSettingsPage.server) }
    }
}

/// One searchable entry in Fugue Agents' Settings window: either a Deck-local preference or a
/// `ServerSettingsSearchEntry` mapped onto `.server(page)`.
public struct DeckSettingsSearchEntry: Identifiable, Equatable {
    public let id: String
    public let target: String?
    public let page: DeckSettingsPage
    public let breadcrumb: String
    public let title: String
    public let detail: String
    public let keywords: String

    static let localEntries: [DeckSettingsSearchEntry] = [
        .init(
            id: "deck-send-shortcut",
            target: DeckGeneralSettingsPage.sendShortcutSectionID,
            page: .general,
            breadcrumb: "通用 › 输入框",
            title: "发送消息",
            detail: "选择发送消息的快捷键（回车或 Command+Enter）；选 Command+Enter 时单按回车换行。",
            keywords: "general composer input send message enter return command cmd ⌘ shift newline 通用 输入框 发送 消息 回车 换行 快捷键"
        ),
    ]

    public static func matches(_ query: String) -> [DeckSettingsSearchEntry] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }

        let localMatches = localEntries.filter { entry in
            let haystack = [entry.title, entry.breadcrumb, entry.detail, entry.keywords].joined(separator: " ")
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
        let serverMatches = ServerSettingsSearchEntry.matches(query).map { entry in
            DeckSettingsSearchEntry(
                id: entry.id,
                target: entry.target,
                page: .server(entry.page),
                breadcrumb: entry.breadcrumb,
                title: SL(entry.title),
                detail: SL(entry.detail),
                keywords: entry.keywords
            )
        }
        let all = localMatches + serverMatches
        let titled = all.filter { entry in
            words.allSatisfy { entry.title.localizedCaseInsensitiveContains($0) }
        }
        return titled + all.filter { entry in !titled.contains { $0.id == entry.id } }
    }
}

public struct DeckSettingsDestination: SettingsRouteDestination {
    public let page: DeckSettingsPage
    public var search = false
    public var isSearch: Bool { search }
    public var searchDestination: DeckSettingsDestination { DeckSettingsDestination(page: page, search: true) }
    public static var home: DeckSettingsDestination { DeckSettingsDestination(page: .general) }
}

public final class DeckSettingsNavigation: SettingsNavigator<DeckSettingsDestination> {
    public init(page: DeckSettingsPage = .general) {
        super.init(start: DeckSettingsDestination(page: page))
    }

    public var page: DeckSettingsPage { route.current.page }

    public func show(_ page: DeckSettingsPage, target: String? = nil) {
        query = ""
        open(DeckSettingsDestination(page: page), target: target)
    }

    func select(_ page: DeckSettingsPage, target: String? = nil) {
        open(DeckSettingsDestination(page: page), target: target)
    }

    var results: [DeckSettingsSearchEntry] { DeckSettingsSearchEntry.matches(query) }
    var resultPages: Set<DeckSettingsPage> { Set(results.map(\.page.sidebarPage)) }

    var sidebarGroups: [[DeckSettingsPage?]] {
        let matching = searching ? resultPages : []
        var groups: [[DeckSettingsPage?]] = searching ? [[nil]] : []
        for group in DeckSettingsPage.sidebarGroups {
            let pages = searching ? group.filter { matching.contains($0) } : group
            if !pages.isEmpty { groups.append(pages) }
        }
        return groups
    }
}

struct DeckSettingsSidebar: View {
    @ObservedObject var navigation: DeckSettingsNavigation

    var body: some View {
        SettingsSidebar(
            query: $navigation.query,
            searching: navigation.searching,
            searchFocusRevision: navigation.searchFocusRevision,
            groups: navigation.sidebarGroups,
            item: { $0.sidebarItem },
            isSelected: { navigation.page.sidebarPage == $0 && !navigation.route.search },
            searchSelected: navigation.route.search,
            select: { navigation.select($0) },
            showResults: { navigation.back() },
            allSettingsLabel: Text(SL("All Settings")),
            identifierPrefix: "fugue-deck-settings"
        )
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
    }
}

/// General preferences that belong to Fugue Agents itself (stored in `UserDefaults` via `DeckStore`).
struct DeckGeneralSettingsPage: View {
    static let sendShortcutSectionID = "composer-send-shortcut"

    @Bindable var store: DeckStore
    var target: String? = nil
    var targetRevision: UInt64 = 0

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    Picker("发送消息", selection: Binding(
                        get: { store.sendShortcut },
                        set: { store.setSendShortcut($0) }
                    )) {
                        ForEach(DeckSendShortcut.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .accessibilityIdentifier("fugue-deck-send-shortcut")
                } header: {
                    SettingsSectionHeader("输入框")
                } footer: {
                    Text(store.sendShortcut.settingsDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .id(Self.sendShortcutSectionID)
            }
            .formStyle(.grouped)
            .padding(.top, -8)
            .onAppear {
                if let target { DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) } }
            }
            .onChange(of: ScrollRequest(target: target, revision: targetRevision)) { _, request in
                if let target = request.target { DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) } }
            }
        }
        .font(.system(size: 13))
        .buttonStyle(SettingsCapsuleButtonStyle())
        .toggleStyle(SettingsSwitchToggleStyle())
        .scrollContentBackground(.hidden)
        .settingsInputsWithoutFocusRing()
    }

    private struct ScrollRequest: Equatable {
        var target: String?
        var revision: UInt64
    }
}

struct DeckSettingsDetail: View {
    @Bindable var deckStore: DeckStore
    @ObservedObject var serverStore: ServerSettingsStore
    @ObservedObject var navigation: DeckSettingsNavigation

    /// The agents' tiles as Fugue Agents draws them everywhere else.
    private static let hosting: ServerSettingsHosting = {
        var hosting = ServerSettingsHosting.standard
        hosting.agentTile = { agent, side in AnyView(DeckSettingsAgentTile(agent: agent, side: side)) }
        return hosting
    }()

    var body: some View {
        Group {
            if navigation.route.search {
                ScrollView {
                    searchResults
                        .padding(.leading, 20).padding(.trailing, 20).padding(.top, 12).padding(.bottom, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                switch navigation.page {
                case .general:
                    DeckGeneralSettingsPage(
                        store: deckStore,
                        target: navigation.route.focusTarget,
                        targetRevision: navigation.route.revision
                    )
                case .server(let serverPage):
                    ServerSettingsPageView(
                        store: serverStore,
                        page: serverPage,
                        target: navigation.route.focusTarget,
                        targetRevision: navigation.route.revision,
                        select: { page, target in navigation.select(.server(page), target: target) }
                    )
                    .serverSettingsHosting(Self.hosting)
                }
            }
        }
        .id(navigation.route.identity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .task { await serverStore.start() }
    }

    private var searchResults: some View {
        let results = navigation.results
        return SettingsSearchResults(
            results: results.map {
                SettingsSearchResultRow(id: $0.id, breadcrumb: $0.breadcrumb, title: $0.title, detail: $0.detail)
            },
            heading: Text(SL("All Settings")),
            countText: results.count == 1 ? SL("1 result") : SL(format: "%d results", results.count),
            emptyText: SL(format: "No settings found for “%@”", navigation.query),
            identifierPrefix: "fugue-deck-settings",
            open: { id in
                if let entry = results.first(where: { $0.id == id }) {
                    navigation.select(entry.page, target: entry.target)
                }
            }
        )
        .font(.system(size: 13))
    }
}

private struct DeckSettingsAgentTile: View {
    let agent: String
    let side: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let preset = DeckAgentPreset(serverAgentID: agent) {
            DeckAgentIconView(preset: preset, style: .tile, size: side, palette: scheme == .dark ? DeckPalette.dark : DeckPalette.light)
        }
    }
}

extension SettingsHistory where Destination == DeckSettingsDestination {
    var identity: String { search ? "search" : current.page.id }
}

/// Deck's Settings (Fugue Agents › 设置…, ⌘,): Deck's own preferences (General) alongside the
/// server-level settings of this Mac's server (Server, Integrations, Scheduled Tasks, Remote
/// Hosts), in the Terminal's Settings window chrome (FugueSettingsUI).
@MainActor
final class DeckSettingsWindow {
    static let shared = DeckSettingsWindow()
    private var controller: SettingsWindowController<DeckSettingsDestination>?
    private var navigation: DeckSettingsNavigation?
    private var serverStore: ServerSettingsStore?

    /// The Settings window is open (Deck does not reopen itself under it after an update).
    var isOpen: Bool { controller != nil }

    func show(store: DeckStore, page: DeckSettingsPage? = nil) {
        if let controller {
            if let page { navigation?.show(page) }
            NSApp.activate(ignoringOtherApps: true)
            controller.show(center: false)
            return
        }
        let serverStore = DeckServerSettings.makeStore()
        let navigation = DeckSettingsNavigation(page: page ?? .general)
        let windowTitle = "Fugue Agents " + SL("Settings")
        let controller = SettingsWindowController(
            navigator: navigation,
            sidebar: DeckSettingsSidebar(navigation: navigation),
            detail: DeckSettingsDetail(deckStore: store, serverStore: serverStore, navigation: navigation),
            title: { route in route.search ? SL("Search") : route.current.page.title },
            windowTitle: { pageName in windowTitle + " - " + pageName },
            localize: .serverSettings,
            toolbarIdentifier: "fugue-deck-settings-toolbar"
        )
        controller.onClose = { [weak self] in
            self?.serverStore?.stop()
            self?.serverStore = nil
            self?.navigation = nil
            self?.controller = nil
        }
        self.serverStore = serverStore
        self.navigation = navigation
        self.controller = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.show(center: true)
    }
}

/// The settings of this Mac's server, as Deck reaches it.
@MainActor
enum DeckServerSettings {
    /// A store on this Mac's server. The agent integrations name the Terminal app's `fugue`, as
    /// the Terminal installs them.
    static func makeStore() -> ServerSettingsStore {
        let cli = FugueInstall.fugueApp().flatMap(FugueInstall.cliPath(in:))
        return ServerSettingsStore(localServer: DeckLocalServer.localServer, options: .init(
            integrationCLIPath: cli, botAvatarPath: ServerSettingsStore.Options.terminalBotAvatarPath))
    }
}
