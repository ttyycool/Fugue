import AppKit
import SwiftUI

/// The pages of the server settings: everything fugue-server keeps for all its clients. After
/// Server, which only these settings have, the pages are the Terminal's Settings' own, with its
/// names, art and order: Integrations (Coding Agents, Web Shell, Feishu), Scheduled Tasks and
/// Remote Hosts.
public enum ServerSettingsPage: String, CaseIterable, Identifiable, Sendable {
    case server, integrations, agentCommands, schedules, remoteHosts
    public var id: String { rawValue }

    /// The page `name` stands for: a raw value, or a page of an earlier version (`webShell`,
    /// `feishu` and `agents` are sections of Integrations now), as another app's `--page` or
    /// notification may still say.
    public static func named(_ name: String) -> ServerSettingsPage? {
        if let page = ServerSettingsPage(rawValue: name) { return page }
        return legacyTargets[name] != nil ? .integrations : nil
    }

    /// The section of Integrations an earlier version's page became.
    public static let legacyTargets: [String: String] = [
        "webShell": "web-shell", "feishu": "feishu-bridge", "agents": "coding-agents",
    ]

    /// The page whose sidebar row stands for this one: Agent Commands opens from Integrations.
    public var sidebarPage: ServerSettingsPage { self == .agentCommands ? .integrations : self }

    public var title: String {
        switch self {
        case .server: return "Server"
        case .integrations: return "Integrations"
        case .agentCommands: return "Agent Commands"
        case .schedules: return "Scheduled Tasks"
        case .remoteHosts: return "Remote Hosts"
        }
    }

    var symbol: String {
        switch self {
        case .server: return "server.rack"
        case .integrations, .agentCommands: return "puzzlepiece.extension.fill"
        case .schedules: return "calendar.badge.clock"
        case .remoteHosts: return "globe"
        }
    }

    /// The icon tiles' colours (top, bottom): the Terminal's for its pages, grey for Server.
    var gradient: [Color] {
        switch self {
        case .server: return [Color(red: 0.45, green: 0.47, blue: 0.53), Color(red: 0.30, green: 0.32, blue: 0.38)]
        case .integrations, .agentCommands, .schedules, .remoteHosts: return SettingsSidebarItem.defaultGradient
        }
    }

    /// The Terminal Settings' art for the same page, named as its `SettingsPage.asset` names it.
    var art: String? {
        switch self {
        case .server: return nil
        case .integrations, .agentCommands: return "SettingsIconIntegrations"
        case .schedules: return "SettingsIconSchedules"
        case .remoteHosts: return "SettingsIconRemote"
        }
    }

    /// The sidebar's groups: the server itself, then its pages in the Terminal's order.
    public static var sidebarGroups: [[ServerSettingsPage]] {
        [[.server], [.integrations, .schedules, .remoteHosts]]
    }

    public var sidebarItem: SettingsSidebarItem {
        SettingsSidebarItem(
            id: id, title: title, symbol: symbol, gradient: gradient,
            art: art.map { name in { dark in SettingsArtwork.image(name, dark: dark, in: SettingsArtwork.fugueResources) } })
    }
}


/// A place in the server settings' history: a page, or the search results.
public struct ServerSettingsDestination: SettingsRouteDestination {
    public let page: ServerSettingsPage
    public var search = false
    public var isSearch: Bool { search }
    public var searchDestination: ServerSettingsDestination { ServerSettingsDestination(page: page, search: true) }
    public static var home: ServerSettingsDestination { ServerSettingsDestination(page: .server) }
}

/// The server settings' navigation: FugueSettingsUI's history, query and Back/Forward (the
/// Terminal's Settings use the same), with the server settings' pages and search index.
public final class ServerSettingsNavigation: SettingsNavigator<ServerSettingsDestination> {
    public init(page: ServerSettingsPage = .server) {
        super.init(start: ServerSettingsDestination(page: page))
    }

    public var page: ServerSettingsPage { route.current.page }

    /// The page's title, or "Search" on the results (English; the views localize it).
    public var title: String { route.search ? "Search" : page.title }

    /// Opens `page` from outside the window (the helper's menu, Deck), scrolled to the setting
    /// `target` names when there is one: ends any search first.
    public func show(_ page: ServerSettingsPage, target: String? = nil) {
        query = ""
        open(ServerSettingsDestination(page: page), target: target)
    }

    func select(_ page: ServerSettingsPage, target: String? = nil) { open(ServerSettingsDestination(page: page), target: target) }

    var results: [ServerSettingsSearchEntry] { ServerSettingsSearchEntry.matches(query) }
    var resultPages: Set<ServerSettingsPage> { Set(results.map(\.page.sidebarPage)) }

    /// The sidebar's groups; nil stands for "All Settings" while searching.
    var sidebarGroups: [[ServerSettingsPage?]] {
        let matching = searching ? resultPages : []
        var groups: [[ServerSettingsPage?]] = searching ? [[nil]] : []
        for group in ServerSettingsPage.sidebarGroups {
            let pages = searching ? group.filter { matching.contains($0) } : group
            if !pages.isEmpty { groups.append(pages) }
        }
        return groups
    }
}

/// The server settings' sidebar: FugueSettingsUI's, as the Terminal's Settings draw it. `header`
/// goes under the search field (Deck's "open in the menu bar" link).
public struct ServerSettingsSidebar<Header: View>: View {
    @ObservedObject var navigation: ServerSettingsNavigation
    let header: Header

    public init(navigation: ServerSettingsNavigation, @ViewBuilder header: () -> Header) {
        self.navigation = navigation
        self.header = header()
    }

    public var body: some View {
        SettingsSidebar(
            query: $navigation.query, searching: navigation.searching,
            searchFocusRevision: navigation.searchFocusRevision, groups: navigation.sidebarGroups,
            item: { $0.sidebarItem },
            isSelected: { navigation.page.sidebarPage == $0 && !navigation.route.search },
            searchSelected: navigation.route.search,
            select: { navigation.select($0) },
            showResults: { navigation.back() },
            allSettingsLabel: Text(SL("All Settings")),
            identifierPrefix: "fugue-server-settings"
        ) { header }
            .environment(\.settingsLocalizer, .serverSettings)
            .environment(\.locale, ServerSettingsLocalization.language.locale)
    }
}

extension ServerSettingsSidebar where Header == EmptyView {
    public init(navigation: ServerSettingsNavigation) {
        self.init(navigation: navigation) { EmptyView() }
    }
}

/// The server settings window's content without the window: the sidebar and the page side by side
/// at the Terminal Settings' proportions (offscreen renders, embedding). Windows use
/// `ServerSettingsWindowController`, which puts the same two in the Terminal's window chrome.
public struct ServerSettingsView<Header: View>: View {
    @ObservedObject var store: ServerSettingsStore
    @StateObject private var navigation: ServerSettingsNavigation
    let header: Header

    public init(store: ServerSettingsStore, page: ServerSettingsPage = .server, @ViewBuilder header: () -> Header) {
        self.store = store
        _navigation = StateObject(wrappedValue: ServerSettingsNavigation(page: page))
        self.header = header()
    }

    public var body: some View {
        HStack(spacing: 0) {
            ServerSettingsSidebar(navigation: navigation) { header }
                .frame(width: SettingsWindowChrome.sidebarWidth)
            Divider()
            ServerSettingsDetail(store: store, navigation: navigation)
        }
    }
}

extension ServerSettingsView where Header == EmptyView {
    public init(store: ServerSettingsStore, page: ServerSettingsPage = .server) {
        self.init(store: store, page: page) { EmptyView() }
    }
}

/// The page pane: the page the navigation is at, or the search results.
public struct ServerSettingsDetail: View {
    @ObservedObject var store: ServerSettingsStore
    @ObservedObject var navigation: ServerSettingsNavigation

    public init(store: ServerSettingsStore, navigation: ServerSettingsNavigation) {
        self.store = store
        self.navigation = navigation
    }

    public var body: some View {
        Group {
            if navigation.route.search {
                ScrollView {
                    searchResults
                        .padding(.leading, 20).padding(.trailing, 20).padding(.top, 12).padding(.bottom, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ServerSettingsPageView(store: store, page: navigation.page, target: navigation.route.focusTarget,
                                       targetRevision: navigation.route.revision,
                                       select: { navigation.select($0, target: $1) })
            }
        }
        .id(navigation.route.identity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .task { await store.start() }
    }

    private var searchResults: some View {
        let results = navigation.results
        return SettingsSearchResults(
            results: results.map {
                SettingsSearchResultRow(id: $0.id, breadcrumb: $0.breadcrumb, title: SL($0.title), detail: SL($0.detail))
            },
            heading: Text(SL("All Settings")),
            countText: results.count == 1 ? SL("1 result") : SL(format: "%d results", results.count),
            emptyText: SL(format: "No settings found for “%@”", navigation.query),
            identifierPrefix: "fugue-server-settings",
            open: { id in
                if let entry = results.first(where: { $0.id == id }) { navigation.select(entry.page, target: entry.target) }
            })
            .font(.system(size: 13))
    }
}

extension SettingsHistory where Destination == ServerSettingsDestination {
    var identity: String { search ? "search" : current.page.id }
}

/// One page, with the connection's state above it when it is not connected, laid out as the
/// Terminal's Settings pages: grouped forms for Server and Remote Hosts, cards in a scroll view
/// for the rest, 13 pt text on the window background.
public struct ServerSettingsPageView: View {
    @ObservedObject var store: ServerSettingsStore
    let page: ServerSettingsPage
    /// The setting to scroll to (a section's or a row's id, as the search index names it).
    var target: String?
    /// The request's number (`SettingsHistory.revision`): it changes with every request, so
    /// asking for the same setting again scrolls to it again.
    var targetRevision: UInt64
    var select: (ServerSettingsPage, String?) -> Void = { _, _ in }
    @Environment(\.serverSettingsHosting) private var hosting

    public init(store: ServerSettingsStore, page: ServerSettingsPage, target: String? = nil, targetRevision: UInt64 = 0,
                select: @escaping (ServerSettingsPage, String?) -> Void = { _, _ in }) {
        self.store = store
        self.page = page
        self.target = target
        self.targetRevision = targetRevision
        self.select = select
    }

    public var body: some View {
        Group {
            switch store.connection {
            case .connected:
                content
            case .idle, .connecting:
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(SL("Reading Fugue Server's settings…")).settingsDetail()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                VStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(SL("Cannot reach Fugue Server")).font(.system(size: 13, weight: .semibold))
                    Text(reason).settingsDetail().multilineTextAlignment(.center).textSelection(.enabled)
                    Button(SL("Try Again")) { Task { await store.start() } }
                        .accessibilityIdentifier("fugue-server-settings-retry")
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: 13))
        .buttonStyle(SettingsCapsuleButtonStyle())
        .toggleStyle(SettingsSwitchToggleStyle())
        .scrollContentBackground(.hidden)
        .settingsInputsWithoutFocusRing()
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
    }

    @ViewBuilder private var content: some View {
        switch page {
        // Grouped forms (each starts 8 pt higher, as the Terminal's do).
        case .server: ServerPage(store: store)
        case .remoteHosts: following { RemoteHostsPage(store: store) }
        // The Terminal's Integrations page: Coding Agents, Web Shell, Feishu.
        case .integrations:
            scrolling {
                AgentsPage(store: store, openCommands: { select(.agentCommands, nil) }).id("coding-agents")
                WebShellPage(store: store, openRemoteHosts: { select(.remoteHosts, hosting.webShellRemoteHostsTarget) }).id("web-shell")
                FeishuPage(store: store, openSchedules: { select(.schedules, nil) },
                           openRemoteHosts: { select(.remoteHosts, "remote-hosts-relay") },
                           focusTarget: target, focusRevision: targetRevision)
            }
        case .agentCommands: scrolling { AgentCommandsPage(store: store) }
        case .schedules: scrolling { SchedulesPage(store: store, openFeishu: { select(.integrations, "feishu-bridge") }) }
        }
    }

    private func scrolling<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let sections = content()
        return following {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) { sections }
                    .padding(.leading, 20).padding(.trailing, 20).padding(.top, 12).padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// A page that scrolls by itself (a scroll view of cards, or a grouped form), scrolled to
    /// `target` when it opens and whenever a setting is asked for, the same one again included
    /// (the Terminal's Settings scroll on every change of their route).
    private func following<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let page = content()
        return ScrollViewReader { proxy in
            page
                .onAppear {
                    if let target { DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) } }
                }
                .onChange(of: ScrollRequest(target: target, revision: targetRevision)) { _, request in
                    if let target = request.target { DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) } }
                }
        }
    }

    private struct ScrollRequest: Equatable {
        var target: String?
        var revision: UInt64
    }
}
