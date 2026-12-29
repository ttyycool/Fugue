import Foundation
import SwiftUI

/// The language the server settings are shown in. English strings in the source are the keys;
/// Simplified Chinese comes from `ServerSettingsStrings.zhHans`, worded as the Terminal app's
/// Settings word the same items.
public enum ServerSettingsLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    /// The Terminal app's choice (Settings › Interface › Language, `language` in its defaults)
    /// when it made one, else the system's first preferred language.
    public static func resolve(fugueDefaults: UserDefaults? = UserDefaults(suiteName: "local.fugue.terminal"),
                               preferred: [String] = SystemTextLanguage.preferred) -> ServerSettingsLanguage {
        switch fugueDefaults?.string(forKey: "language") {
        case "en": return .english
        case "zh-Hans": return .simplifiedChinese
        default: break
        }
        let first = (preferred.first ?? "en").lowercased()
        return first.hasPrefix("zh-hans") || first == "zh" || first.hasPrefix("zh-cn") || first.hasPrefix("zh-sg")
            ? .simplifiedChinese : .english
    }

    public var locale: Locale { Locale(identifier: self == .simplifiedChinese ? "zh-Hans" : "en_US") }
}

/// The language the views use. Set once by the app (Deck: Chinese, as its interface; the helper:
/// `ServerSettingsLanguage.resolve()`); tests use English unless they set it.
public enum ServerSettingsLocalization {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: ServerSettingsLanguage = .english

    public static var language: ServerSettingsLanguage {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// The language of the texts macOS itself gives an app: why a request failed, open and save panels,
/// the items it adds to menus. They follow the Mac's language, whatever Fugue's own is set to, so a
/// Fugue set to Chinese on an English Mac said "The file couldn’t be opened…".
public enum SystemTextLanguage {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var before: [String]?

    /// The Mac's preferred languages, whatever `adopt` chose for this process.
    public static var preferred: [String] { lock.withLock { before } ?? Locale.preferredLanguages }

    /// Has this process get those texts in the language chosen in Fugue (`language` in `defaults`);
    /// with none chosen they stay the Mac's. Call before the app's first window or menu: macOS
    /// settles on a language once, so a later change shows after the next launch. Nothing is
    /// saved: the argument domain ends with the process, and wins over the Mac's own setting.
    public static func adopt(from defaults: UserDefaults?) {
        guard let chosen = defaults?.string(forKey: "language").flatMap(ServerSettingsLanguage.init(rawValue:)) else { return }
        let standard = UserDefaults.standard
        var arguments = standard.volatileDomain(forName: UserDefaults.argumentDomain)
        // `-AppleLanguages` given at launch wins.
        guard arguments["AppleLanguages"] == nil else { return }
        lock.withLock { before = Locale.preferredLanguages }
        arguments["AppleLanguages"] = [chosen.rawValue]
        standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}

/// `english` in the settings language.
public func SL(_ english: String) -> String {
    guard ServerSettingsLocalization.language == .simplifiedChinese else { return english }
    return ServerSettingsStrings.zhHans[english] ?? ServerSettingsStrings.zhHansParity[english]
        ?? ServerSettingsStrings.zhHansPermissions[english] ?? ServerSettingsStrings.zhHansLook[english]
        ?? ServerSettingsStrings.zhHansTerminal[english] ?? ServerSettingsStrings.zhHansInstall[english]
        ?? ServerSettingsStrings.zhHansAgentCommands[english] ?? english
}

/// `format` in the settings language, filled in with `arguments`.
public func SL(format: String, _ arguments: CVarArg...) -> String {
    String(format: SL(format), locale: ServerSettingsLocalization.language.locale, arguments: arguments)
}

/// A connection state as the server names it ("connected", "reconnecting (attempt 2)") for the
/// screen: its word translated, without the attempt's number. What follows a colon is the reason.
public func serverStateText(_ raw: String, _ translate: (String) -> String = { SL($0) }) -> String {
    let word = String(raw.prefix { $0.isLetter }), said = translate(word)
    guard said != word else { return raw }
    return said + (raw.firstIndex(of: ":").map { String(raw[$0...]) } ?? "")
}
