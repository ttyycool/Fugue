import Foundation

/// The files every Fugue client reads (`shared/resources` in the repository): translations, tables,
/// artwork. The Terminal carries them in its resource bundle; Fugue Agents and the menu bar helper,
/// which travel inside Fugue.app, read them from the Fugue.app they sit in.
public enum SharedResources {
    /// The resource bundle of the Fugue.app this process belongs to (`Contents/Resources/
    /// Fugue_Fugue.bundle`), else `Fugue_Fugue.bundle` beside the executable (SwiftPM builds and
    /// tests), else nil.
    public static let bundle: Bundle? = {
        if let packaged = packagedBundle(around: Bundle.main.bundleURL) { return packaged }
        let beside = (Bundle.main.executableURL ?? Bundle.main.bundleURL).deletingLastPathComponent()
        // Test bundles sit beside the resource bundles of the build.
        let module = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
        for candidate in [beside, Bundle.main.bundleURL.deletingLastPathComponent(), module] {
            if let bundle = Bundle(url: candidate.appendingPathComponent("Fugue_Fugue.bundle")) { return bundle }
        }
        return nil
    }()

    /// The bundle of the nearest app that has one, from the app at `url` outwards: Fugue.app itself,
    /// or the Fugue.app that Fugue Agents and Fugue Server are inside.
    static func packagedBundle(around url: URL) -> Bundle? {
        var url = url.standardizedFileURL
        while url.path != "/" {
            if url.pathExtension == "app",
               let bundle = Bundle(url: url.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle")) {
                return bundle
            }
            url = url.deletingLastPathComponent()
        }
        return nil
    }

    /// `Tables/<name>.json`, nil when it is missing or not of the expected form.
    public static func table<T: Decodable>(_ name: String, as type: T.Type = T.self) -> T? {
        guard let url = bundle?.url(forResource: name, withExtension: "json", subdirectory: "Tables"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: Simplified Chinese

    /// `Localizable.strings`: in the resource bundle of a SwiftPM build; a packaged Fugue.app has
    /// it as its own `zh-Hans.lproj` (SwiftUI looks literals up there), beside the bundle.
    public static var chineseStringsURL: URL? { bundle.flatMap(chineseStringsURL(in:)) }

    static func chineseStringsURL(in bundle: Bundle) -> URL? {
        let file = "zh-Hans.lproj/Localizable.strings"
        return [bundle.resourceURL?.appendingPathComponent("Localization/" + file),
                bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(file)]
            .compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var chineseTable: [String: String]?

    /// The interface's Simplified Chinese, keyed by the English source string: one table for the
    /// Terminal, Fugue Agents, the menu bar helper, the server and the Windows client. Read on
    /// first use; a read that fails (an update is replacing the app) is tried again.
    public static var chinese: [String: String] {
        lock.withLock {
            if let chineseTable { return chineseTable }
            guard let url = chineseStringsURL,
                  let table = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
            chineseTable = table
            return table
        }
    }
}

private final class BundleToken {}

/// One row of `Tables/settings-search.json`: a setting the Settings windows' search finds.
public struct SettingsSearchRecord: Decodable, Sendable {
    public enum Subpage: String, Decodable, Sendable { case paneBehavior, advancedFont, agentCommands }
    /// Only this window's search lists it (`terminal`: the Terminal's Settings; `server`: the
    /// server settings of Fugue Agents and the menu bar helper).
    public enum Only: String, Decodable, Sendable { case terminal, server }

    public let id: String
    /// The section or row to scroll to; nil for a page without sections.
    public let target: String?
    public let page: String
    /// A page opened from `page`.
    public let subpage: Subpage?
    public let section: String?
    public let title: String
    public let detail: String
    public let keywords: String
    public let only: Only?

    public static let all: [SettingsSearchRecord] = SharedResources.table("settings-search") ?? []
}
