import SwiftUI

/// How the shared Settings views turn their English source strings into the interface language.
/// Each app brings its own table: the Terminal app its `L()`, the server settings kit its `SL()`.
/// A view tree sets it with `.environment(\.settingsLocalizer, …)`; views outside such a tree use
/// `SettingsLocalizer.fallback`, which the app that owns the process sets once.
public struct SettingsLocalizer: Sendable {
    private let translate: @Sendable (String) -> String

    public init(_ translate: @escaping @Sendable (String) -> String) { self.translate = translate }

    public func callAsFunction(_ english: String) -> String { translate(english) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var fallbackTranslate: (@Sendable (String) -> String)?

    /// The localizer of views that no tree gave one: the process owner's table, else English.
    public static var fallback: SettingsLocalizer {
        get {
            let translate: (@Sendable (String) -> String)? = lock.withLock { fallbackTranslate }
            return SettingsLocalizer(translate ?? { $0 })
        }
        set { lock.withLock { fallbackTranslate = newValue.translate } }
    }
}

private struct SettingsLocalizerKey: EnvironmentKey {
    static let defaultValue: SettingsLocalizer? = nil
}

extension EnvironmentValues {
    /// The localizer for the shared Settings views; nil means `SettingsLocalizer.fallback`.
    public var settingsLocalizer: SettingsLocalizer {
        get { self[SettingsLocalizerKey.self] ?? .fallback }
        set { self[SettingsLocalizerKey.self] = newValue }
    }
}
