import AppKit
import SwiftUI

enum ActivePaneHighlightColor: String, CaseIterable, Codable, Equatable {
    case accent
    case cursor
    case foreground
    case custom

    var label: String {
        switch self {
        case .accent: return "Accent"
        case .cursor: return "Cursor"
        case .foreground: return "Foreground"
        case .custom: return "Custom"
        }
    }
}

enum ActivePaneHighlightAnimation: String, CaseIterable, Codable, Equatable {
    case fade
    case move
    case off

    var label: String {
        switch self {
        case .fade: return "Fade"
        case .move: return "Move"
        case .off: return "Off"
        }
    }
}

struct PaneBehaviorPreferences: Codable, Equatable {
    static let currentFormat = "fugue-pane-behavior-v1"
    static let standard = PaneBehaviorPreferences()
    static let defaultCustomHex = "#4C8BF5"
    static let didChange = Notification.Name("FuguePaneBehaviorPreferencesChanged")

    static func load(_ defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: "paneBehavior"),
           let decoded = try? JSONDecoder().decode(Self.self, from: data),
           decoded.format == currentFormat {
            return decoded
        }
        if let json = defaults.string(forKey: "paneBehavior"),
           let decoded = Self.decoded(from: json),
           decoded.format == currentFormat {
            return decoded
        }
        return .standard
    }

    let format: String
    var focusFollowsMouse: Bool
    var highlightActivePane: Bool
    var highlightColor: ActivePaneHighlightColor
    var customHighlightHex: String
    var highlightOpacity: Double
    var highlightAnimation: ActivePaneHighlightAnimation

    init(
        focusFollowsMouse: Bool = false,
        highlightActivePane: Bool = false,
        highlightColor: ActivePaneHighlightColor = .accent,
        customHighlightHex: String = PaneBehaviorPreferences.defaultCustomHex,
        highlightOpacity: Double = 0.85,
        highlightAnimation: ActivePaneHighlightAnimation = .fade
    ) {
        format = Self.currentFormat
        self.focusFollowsMouse = focusFollowsMouse
        self.highlightActivePane = highlightActivePane
        self.highlightColor = highlightColor
        self.customHighlightHex = Self.normalizedHex(customHighlightHex) ?? Self.defaultCustomHex
        self.highlightOpacity = Self.clampedOpacity(highlightOpacity)
        self.highlightAnimation = highlightAnimation
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case focusFollowsMouse
        case highlightActivePane
        case highlightColor
        case customHighlightHex
        case highlightOpacity
        case highlightAnimation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let format = try container.decode(String.self, forKey: .format)
        guard format == Self.currentFormat else {
            throw DecodingError.dataCorruptedError(
                forKey: .format,
                in: container,
                debugDescription: "Unsupported pane behavior preferences format \(format)"
            )
        }
        self.init(
            focusFollowsMouse: try container.decodeIfPresent(Bool.self, forKey: .focusFollowsMouse) ?? false,
            highlightActivePane: try container.decodeIfPresent(Bool.self, forKey: .highlightActivePane) ?? false,
            highlightColor: try container.decodeIfPresent(ActivePaneHighlightColor.self, forKey: .highlightColor) ?? .accent,
            customHighlightHex: try container.decodeIfPresent(String.self, forKey: .customHighlightHex) ?? Self.defaultCustomHex,
            highlightOpacity: try container.decodeIfPresent(Double.self, forKey: .highlightOpacity) ?? 0.85,
            highlightAnimation: try container.decodeIfPresent(ActivePaneHighlightAnimation.self, forKey: .highlightAnimation) ?? .fade
        )
    }

    static func clampedOpacity(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0.85 }
        return min(1.0, max(0.15, (raw * 100).rounded() / 100))
    }

    static func normalizedHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return String(format: "#%06X", value)
    }

    var customRGB: UInt32 {
        let digits = customHighlightHex.hasPrefix("#") ? String(customHighlightHex.dropFirst()) : customHighlightHex
        return UInt32(digits, radix: 16) ?? 0x4C8BF5
    }

    func resolvedColor(theme: TerminalTheme, dark: Bool) -> Color {
        switch highlightColor {
        case .accent:
            return Color(nsColor: .controlAccentColor)
        case .cursor:
            return Color(hex: theme.colors.cursor)
        case .foreground:
            return Color(hex: theme.colors.foreground)
        case .custom:
            return Color(hex: customRGB)
        }
    }

    static func decoded(from json: String?) -> PaneBehaviorPreferences? {
        guard let data = json?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PaneBehaviorPreferences.self, from: data)
    }

    var debugSnapshot: [String: Any] {
        [
            "format": format,
            "focusFollowsMouse": focusFollowsMouse,
            "highlightActivePane": highlightActivePane,
            "highlightColor": highlightColor.rawValue,
            "customHighlightHex": customHighlightHex,
            "highlightOpacity": highlightOpacity,
            "highlightAnimation": highlightAnimation.rawValue
        ]
    }
}
