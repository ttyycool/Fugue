import Foundation
import FugueSettingsUI

/// One server setting the sidebar's search finds, as the Terminal's Settings index its own: the
/// page and section it is in, its title and a one-line description, and extra words to match.
/// Choosing a result opens its page, scrolled to `target` when the page has sections.
///
/// They are rows of the table the Terminal's Settings and the Windows client search too
/// (`shared/resources/Tables/settings-search.json`), and every target is an id its page has. Target
/// Chat ID and the card footer script are rows inside Feishu's Advanced disclosure: their targets
/// are the rows' own ids, which open it (`FeishuAdvancedDisclosure`).
public struct ServerSettingsSearchEntry: Identifiable {
    public let id: String
    public var target: String? = nil
    public let page: ServerSettingsPage
    public let section: String?
    public let title: String
    public let detail: String
    public var keywords: String = ""

    /// "Remote Hosts › Relay Server", in the settings language.
    public var breadcrumb: String { SL(page.title) + (section.map { " › " + SL($0) } ?? "") }

    /// The entries whose words (English or the settings language) hold every word of `query`;
    /// those whose title holds them all come first, each group in index order.
    public static func matches(_ query: String) -> [ServerSettingsSearchEntry] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        func both(_ english: String) -> String { english + " " + SL(english) }
        let matches = all.filter { entry in
            let haystack = [entry.title, entry.page.title, entry.section ?? "", entry.detail, entry.keywords].map(both)
                .joined(separator: " ")
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
        let titled = matches.filter { entry in words.allSatisfy { both(entry.title).localizedCaseInsensitiveContains($0) } }
        return titled + matches.filter { entry in !titled.contains { $0.id == entry.id } }
    }

    static let all: [ServerSettingsSearchEntry] = SettingsSearchRecord.all.compactMap { record in
        guard record.only != .terminal,
              let page = record.subpage == .agentCommands ? .agentCommands : ServerSettingsPage(rawValue: record.page)
        else { return nil }
        return .init(id: record.id, target: record.target, page: page, section: record.section,
                     title: record.title, detail: record.detail, keywords: record.keywords)
    }
}
