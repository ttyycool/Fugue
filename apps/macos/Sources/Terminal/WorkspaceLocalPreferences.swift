import Foundation

/// Local presentation choices, independent of terminal colors and stored history.
struct WorkspaceLocalPreferences: Codable, Equatable {
    var format = "fugue-workspace-local-v1"
    var fillAvailableTabSpace = false
    var matchProgramBackgrounds = true
    var showRecentPaths = true
    var usesTrackpadGestures = true
    init() {}
    private enum CodingKeys: String, CodingKey { case format, fillAvailableTabSpace, matchProgramBackgrounds, showRecentPaths, usesTrackpadGestures }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        fillAvailableTabSpace = try values.decode(Bool.self, forKey: .fillAvailableTabSpace)
        matchProgramBackgrounds = try values.decode(Bool.self, forKey: .matchProgramBackgrounds)
        showRecentPaths = try values.decode(Bool.self, forKey: .showRecentPaths)
        usesTrackpadGestures = try values.decodeIfPresent(Bool.self, forKey: .usesTrackpadGestures) ?? true
    }
    static let standard = Self()
    static let didChange = Notification.Name("FugueWorkspaceLocalPreferencesChanged")

    var jsonObject: [String: Any] {
        ["format": format, "fillAvailableTabSpace": fillAvailableTabSpace,
         "matchProgramBackgrounds": matchProgramBackgrounds, "showRecentPaths": showRecentPaths, "usesTrackpadGestures": usesTrackpadGestures]
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "workspaceLocalPreferences"),
              let value = try? JSONDecoder().decode(Self.self, from: bytes),
              value.format == standard.format else { return standard }
        return value
    }
}
