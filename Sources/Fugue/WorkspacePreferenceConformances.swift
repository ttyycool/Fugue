import Foundation
import FugueFoundation

// MARK: - Workspace Preference Conformances

extension DeveloperPreferences: CodablePreference {
    static var defaultsKey: String { "developer" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension AgentRelayPreferences: CodablePreference {
    var isValidPreference: Bool { format == Self.currentFormat }
}

extension TerminalTypography: CodablePreference {
    static var defaultsKey: String { "terminalTypography" }
    func normalizedPreference() -> Self { normalized() }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension TerminalSelectionPreferences: CodablePreference {
    static var defaultsKey: String { "terminalSelection" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension WorkspaceLocalPreferences: CodablePreference {
    static var defaultsKey: String { "workspaceLocalPreferences" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension ChromeButtonPreferences: CodablePreference {
    static var defaultsKey: String { "chromeButtonPreferences" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension PaneBehaviorPreferences: CodablePreference {
    static var defaultsKey: String { "paneBehavior" }
    var isValidPreference: Bool { format == Self.currentFormat }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension TerminalBehaviorPreferences: CodablePreference {
    static var defaultsKey: String { "terminalBehavior" }
    var isValidPreference: Bool { format == Self.standard.format }
    func normalizedPreference() -> Self { normalized() }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension TerminalInputPreferences: CodablePreference {
    static var defaultsKey: String { "terminalInput" }
    var isValidPreference: Bool { format == Self.standard.format }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension NotificationPreferences: CodablePreference {
    static var defaultsKey: String { "notifications" }
    var isValidPreference: Bool { isValid }
}

extension TerminalPaddingPreferences: CodablePreference {
    static var defaultsKey: String { "terminalPadding" }
    var isValidPreference: Bool { format == Self.standard.format }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension TerminalColorPreferences: CodablePreference {
    static var defaultsKey: String { "terminalColors" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension TerminalSessionPreferences: CodablePreference {
    static var defaultsKey: String { "terminalSession" }
    var isValidPreference: Bool { isValid }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension TabIconPreferences: CodablePreference {
    static var defaultsKey: String { "tabIcons" }
    var isValidPreference: Bool { isValid }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}

extension WorkspaceInterfaceAppearance: CodablePreference {
    static var defaultsKey: String { "interfaceAppearance" }
    var isValidPreference: Bool { format == Self.standard.format }
}

extension WorkspaceThemePreferences: CodablePreference {
    static var defaultsKey: String { "workspaceThemePreferences" }
    static var didChange: Notification.Name { WorkspaceThemeSelection.didChange }
    static func loadPreference(from defaults: UserDefaults) -> Self { load(defaults) }
}
