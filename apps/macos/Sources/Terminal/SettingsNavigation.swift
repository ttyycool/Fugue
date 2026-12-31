import Combine
import Foundation
import FugueSettingsUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case interface, themes, terminal, shortcuts, integrations, schedules, remoteHosts, notifications, developer
    var id: String { rawValue }
    var title: String {
        switch self {
        case .schedules: return "Scheduled Tasks"
        case .remoteHosts: return "Remote Hosts"
        default: return rawValue.capitalized
        }
    }
    var symbol: String {
        switch self {
        case .interface: return "macwindow"
        case .themes: return "paintpalette.fill"
        case .terminal: return "terminal.fill"
        case .shortcuts: return "keyboard"
        case .integrations: return "puzzlepiece.extension.fill"
        case .schedules: return "calendar.badge.clock"
        case .remoteHosts: return "globe"
        case .notifications: return "bell.badge"
        case .developer: return "hammer.fill"
        }
    }
    var asset: String { self == .remoteHosts ? "SettingsIconRemote" : "SettingsIcon" + rawValue.capitalized }
}

/// One Settings search result per setting, as Build 1853's index: a breadcrumb
/// ("Terminal › Typography"), the setting's title and a one-line description (taken
/// from the strings; remote, server, update and font-weight entries are left out).
struct SettingsSearchEntry: Identifiable {
    let id: String, target: String, title: String, page: SettingsPage, section: String?, detail: String,
        keywords: String
    var paneBehavior: Bool = false
    var advancedFont: Bool = false
    var agentCommands: Bool = false
    var breadcrumb: String { page.title + (section.map { " › " + $0 } ?? "") }
    /// The shared table's rows on the Terminal's pages (`shared/resources/Tables/settings-search.json`).
    static let all: [Self] = SettingsSearchRecord.all.compactMap { record in
        guard record.only != .server, let page = SettingsPage(rawValue: record.page) else { return nil }
        return .init(
            id: record.id, target: record.target ?? record.id, title: record.title, page: page,
            section: record.section, detail: record.detail, keywords: record.keywords,
            paneBehavior: record.subpage == .paneBehavior, advancedFont: record.subpage == .advancedFont,
            agentCommands: record.subpage == .agentCommands)
    }
}

struct SettingsDestination: SettingsRouteDestination {
    let page: SettingsPage
    var activity: ProgramActivityState? = nil
    var paneBehavior: Bool = false
    var advancedFont: Bool = false
    /// Integrations' Agent Commands.
    var agentCommands: Bool = false
    var search: Bool = false
    var isSearch: Bool { search }
    var searchDestination: SettingsDestination { SettingsDestination(page: page, search: true) }
    static var home: SettingsDestination { SettingsDestination(page: .interface) }
}

/// The Settings window's history (FugueSettingsUI's `SettingsHistory`, shared with the server
/// settings of Deck and the menu bar helper) with the Terminal's pages and subpages.
typealias SettingsRoute = SettingsHistory<SettingsDestination>

extension SettingsHistory where Destination == SettingsDestination {
    var history: [SettingsPage] { destinations.map(\.page) }
    var page: SettingsPage { current.page }
    var activity: ProgramActivityState? { current.activity }
    var paneBehavior: Bool { current.paneBehavior }
    var advancedFont: Bool { current.advancedFont }
    var agentCommands: Bool { current.agentCommands }
    var title: String {
        search
            ? "Search"
            : paneBehavior ? "Pane Behavior" : advancedFont ? "Advanced Font Settings"
            : agentCommands ? "Agent Commands" : (activity?.label ?? page.title)
    }
    var identity: String {
        search
            ? "search"
            : page.id + "/"
                + (paneBehavior ? "pane-behavior" : advancedFont ? "advanced-font"
                    : agentCommands ? "agent-commands" : (activity?.rawValue ?? "root"))
    }
}

/// Navigation is UI state only. Settings retain their existing model bindings
/// and persisted contracts; visiting/searching a page never changes a setting.
/// The history, the query and Back/Forward are FugueSettingsUI's `SettingsNavigator`.
final class SettingsNavigation: SettingsNavigator<SettingsDestination> {
    /// Recordable shortcut actions (id, title), listed after the settings
    /// ("Shortcuts › Shortcuts", "Record, remove, or reset the keys bound to …").
    var shortcutActions: [(id: String, title: String)] = []
    /// Pages the sidebar lists while searching: those with results, in sidebar order.
    var resultPages: Set<SettingsPage> { Set(results.map(\.page)) }
    var page: SettingsPage { route.page }
    var title: String { route.title }
    var results: [SettingsSearchEntry] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        // Matches the interface language and English alike (see `Localization.searchable`).
        let l10n = Localization.shared
        func text(_ entry: SettingsSearchEntry) -> String {
            [entry.title, entry.page.title, entry.section ?? "", entry.detail, entry.keywords].map {
                l10n.searchable($0)
            }.joined(separator: " ")
        }
        let matches = SettingsSearchEntry.all.filter { entry in
            let haystack = text(entry)
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
        // Settings whose title holds every word come first, then the rest, each in catalog order.
        let titled = matches.filter { entry in
            let title = l10n.searchable(entry.title)
            return words.allSatisfy { title.localizedCaseInsensitiveContains($0) }
        }
        let shortcuts = shortcutActions.filter { action in
            let title = l10n.searchable(action.title)
            return words.allSatisfy { title.localizedCaseInsensitiveContains($0) }
        }.map { action in
            SettingsSearchEntry(
                id: "shortcut-" + action.id, target: "shortcuts", title: action.title, page: .shortcuts,
                section: "Shortcuts",
                detail: L(format: "Record, remove, or reset the keys bound to %@.", L(action.title)), keywords: "")
        }
        return titled + matches.filter { entry in !titled.contains { $0.id == entry.id } } + shortcuts
    }
    func select(_ page: SettingsPage, target: String? = nil) {
        select(SettingsDestination(page: page), target: target)
    }
    func selectPaneBehavior(target: String? = nil) {
        select(SettingsDestination(page: .interface, paneBehavior: true), target: target)
    }
    func selectAdvancedFont(target: String? = nil) {
        select(SettingsDestination(page: .terminal, advancedFont: true), target: target)
    }
    func selectAgentCommands(target: String? = nil) {
        select(SettingsDestination(page: .integrations, agentCommands: true), target: target)
    }
    func selectActivity(_ state: ProgramActivityState) {
        select(SettingsDestination(page: .notifications, activity: state), target: nil)
    }
    /// Opens a page from outside Settings (menus, the palette, URLs): ends any search first.
    func open(_ page: SettingsPage) {
        query = ""
        select(page)
    }
    /// The setting that stands for the Agent Commands page where one is asked for by page and
    /// setting (`pendingSettingsTarget`).
    static let agentCommandsTarget = "agent-commands"
    func openAgentCommands() {
        query = ""
        selectAgentCommands()
    }
    func openActivity(_ state: ProgramActivityState) {
        query = ""
        selectActivity(state)
    }
    private func select(_ destination: SettingsDestination, target: String?) {
        open(destination, target: target)
    }
}
