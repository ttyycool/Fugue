import Foundation

enum TerminalSelectionColorSource: String, Codable, CaseIterable {
    case theme, cellForeground, cellBackground
    var label: String {
        switch self {
        case .theme: return "Theme"
        case .cellForeground: return "Cell Foreground"
        case .cellBackground: return "Cell Background"
        }
    }
    func resolve(theme: UInt32, foreground: UInt32, background: UInt32) -> UInt32 {
        switch self {
        case .theme: return theme
        case .cellForeground: return foreground
        case .cellBackground: return background
        }
    }
}
struct TerminalSelectionPreferences: Codable, Equatable {
    var format = "fugue-terminal-selection-v1"
    var copyOnSelection = false
    var playAnimationOnCopy = true
    var roundedCorners = true
    var foreground = TerminalSelectionColorSource.theme
    var background = TerminalSelectionColorSource.theme
    init() {}
    private enum CodingKeys: String, CodingKey {
        case format, copyOnSelection, playAnimationOnCopy, roundedCorners, foreground, background
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        copyOnSelection = try values.decode(Bool.self, forKey: .copyOnSelection)
        playAnimationOnCopy = try values.decodeIfPresent(Bool.self, forKey: .playAnimationOnCopy) ?? true
        roundedCorners = try values.decode(Bool.self, forKey: .roundedCorners)
        foreground = try values.decodeIfPresent(TerminalSelectionColorSource.self, forKey: .foreground) ?? .theme
        background = try values.decodeIfPresent(TerminalSelectionColorSource.self, forKey: .background) ?? .theme
    }
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalSelectionPreferencesChanged")
    var jsonObject: [String: Any] {
        [
            "format": format,
            "copyOnSelection": copyOnSelection,
            "playAnimationOnCopy": playAnimationOnCopy,
            "roundedCorners": roundedCorners,
            "foreground": foreground.rawValue,
            "background": background.rawValue
        ]
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalSelection"),
            let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format
        else { return standard }
        return value
    }
}
