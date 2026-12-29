import Foundation
import CTerminal

enum TerminalCursorStyle: String, Codable, CaseIterable {
    case block, bar, underline
    var label: String { rawValue.capitalized }
    var vtStyle: Int32 { switch self { case .bar: return 0; case .block: return 1; case .underline: return 2 } }
}
enum TerminalBlinkSpeed: String, Codable, CaseIterable {
    case off, slow, normal, fast, custom
    var label: String { rawValue.capitalized }
    var presetMilliseconds: Double? {
        switch self { case .slow: return 750; case .normal: return 500; case .fast: return 250; default: return nil }
    }
}
enum ApplicationLinkPolicy: String, Codable, CaseIterable {
    case askFirst, alwaysOpen, neverOpen
    var label: String { switch self { case .askFirst: return "Ask First"; case .alwaysOpen: return "Always Open"; case .neverOpen: return "Never Open" } }
}
struct TerminalCursorPreferences: Codable, Equatable {
    var style = TerminalCursorStyle.block
    var blinkSpeed = TerminalBlinkSpeed.normal
    var blinkIntervalMilliseconds: Double = 500
    var forceStyle = false
    static let standard = Self()
    var interval: TimeInterval? { blinkSpeed == .off ? nil : normalized().blinkIntervalMilliseconds / 1000 }
    func normalized() -> Self {
        var value = self
        value.blinkIntervalMilliseconds = blinkSpeed.presetMilliseconds ?? (blinkIntervalMilliseconds.isFinite ? min(60_000, max(1, blinkIntervalMilliseconds.rounded())) : 500)
        return value
    }
    func resolve(_ cursor: TCCursor) -> TCCursor {
        var value = cursor
        if forceStyle { value.style = style.vtStyle }
        if blinkSpeed == .off { value.blinking = false }
        return value
    }
    var jsonObject: [String: Any] {
        ["style": style.rawValue, "blinkSpeed": blinkSpeed.rawValue,
         "blinkIntervalMilliseconds": blinkIntervalMilliseconds, "forceStyle": forceStyle]
    }
}
struct TerminalBehaviorPreferences: Codable, Equatable {
    var format = "fugue-terminal-behavior-v1"
    var cursor = TerminalCursorPreferences.standard
    var applicationLinks = ApplicationLinkPolicy.askFirst
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalBehaviorPreferencesChanged")
    func normalized() -> Self { var value = self; value.cursor = cursor.normalized(); return value }
    var jsonObject: [String: Any] { ["format": format, "cursor": cursor.jsonObject, "applicationLinks": applicationLinks.rawValue] }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalBehavior"),
              let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format else { return standard }
        return value.normalized()
    }
}
