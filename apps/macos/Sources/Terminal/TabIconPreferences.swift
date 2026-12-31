import Foundation

enum TabIconColorMode: String, Codable, CaseIterable {
    case always, activePanes, activeTabs, never
    var label: String {
        switch self {
        case .always: return "Always"
        case .activePanes: return "For active panes"
        case .activeTabs: return "For active tabs"
        case .never: return "Never"
        }
    }
    func usesColor(selectedTab: Bool, frontPane: Bool) -> Bool {
        switch self {
        case .always: return true
        case .activePanes: return selectedTab && frontPane
        case .activeTabs: return selectedTab
        case .never: return false
        }
    }
}

struct TabIconPreferences: Codable, Equatable {
    var format = "fugue-tab-icons-v1"
    var maximumIcons = 3
    var colorMode = TabIconColorMode.always
    static let standard = Self()
    static let didChange = Notification.Name("FugueTabIconPreferencesChanged")
    var isValid: Bool { format == Self.standard.format && (0...5).contains(maximumIcons) }
    var jsonObject: [String: Any] { ["format": format, "maximumIcons": maximumIcons, "colorMode": colorMode.rawValue] }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "tabIcons"), let value = try? JSONDecoder().decode(Self.self, from: bytes), value.isValid else { return standard }
        return value
    }
}
