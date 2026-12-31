import Foundation
import FugueCodingAgents
import FugueServerSettingsKit
import FugueSettingsUI
import os
import SwiftUI

/// The language Fugue's interface uses: the system's, or one chosen in Settings ›
/// Interface › Language. English strings in the source are the keys; Simplified
/// Chinese comes from the table every client reads (`SharedResources.chinese`).
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english = "en", simplifiedChinese = "zh-Hans"
    var id: String { rawValue }
    /// Languages are named in their own language, as macOS does.
    var label: String {
        switch self {
        case .system: return L("System")
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        }
    }
    private static let isRunningUnderXCTest: Bool = {
        getenv("XCTestConfigurationFilePath") != nil || NSClassFromString("XCTestCase") != nil
    }()
    private static let systemResolvedCache = OSAllocatedUnfairLock<AppLanguage?>(initialState: nil)
    private static let localeObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSLocale.currentLocaleDidChangeNotification,
        object: nil,
        queue: nil
    ) { _ in
        systemResolvedCache.withLock { $0 = nil }
    }

    /// What `.system` means right now: Simplified Chinese when the first preferred
    /// language is Chinese written in simplified characters, English otherwise.
    var resolved: AppLanguage {
        guard self == .system else { return self }
        // Tests assert English text whatever the machine's language is.
        if Self.isRunningUnderXCTest { return .english }
        if let cached = Self.systemResolvedCache.withLock({ $0 }) {
            return cached
        }
        _ = Self.localeObserver
        let first = (SystemTextLanguage.preferred.first ?? "en").lowercased()
        let computed: AppLanguage = (first.hasPrefix("zh-hans") || first == "zh" || first.hasPrefix("zh-cn") || first.hasPrefix("zh-sg"))
            ? .simplifiedChinese
            : .english
        Self.systemResolvedCache.withLock { $0 = computed }
        return computed
    }
    var locale: Locale { resolved == .simplifiedChinese ? Locale(identifier: "zh-Hans") : Locale(identifier: "en_US") }
    static let defaultsKey = "language"
}

final class Localization: @unchecked Sendable {
    static let shared = Localization()
    static let didChange = Notification.Name("FugueLanguageDidChange")

    private struct State {
        var language: AppLanguage = .system
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private init() {
        AgentLocalization.setTranslator { [weak self] english in
            self?.string(english) ?? english
        }
        // The shared Settings views (FugueSettingsUI) speak the Terminal's language wherever no
        // view tree hands them a localizer.
        SettingsLocalizer.fallback = SettingsLocalizer { [weak self] english in
            self?.string(english) ?? english
        }
    }

    var language: AppLanguage { state.withLock { $0.language } }

    func set(_ language: AppLanguage) {
        let changed = state.withLock { s -> Bool in
            guard language != s.language else { return false }
            s.language = language
            return true
        }
        guard changed else { return }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    var usesChinese: Bool { language.resolved == .simplifiedChinese }
    var locale: Locale { language.locale }

    /// The interface text for an English source string.
    func string(_ english: String) -> String {
        guard usesChinese else { return english }
        return chinese[english] ?? english
    }

    /// The Simplified Chinese table, keyed by the English source string.
    var chinese: [String: String] { SharedResources.chinese }

    /// Text to search for a string: the interface text, plus the English source when
    /// the interface is translated, so either language finds it.
    func searchable(_ english: String) -> String {
        guard usesChinese, let translated = chinese[english], translated != english else { return english }
        return translated + " " + english
    }
}

/// Shorthand for `Localization.shared.string(_:)`.
func L(_ english: String) -> String { Localization.shared.string(english) }

/// Fills a translated format such as "%d results".
func L(format english: String, _ arguments: CVarArg...) -> String {
    String(format: Localization.shared.string(english), locale: Localization.shared.locale, arguments: arguments)
}
