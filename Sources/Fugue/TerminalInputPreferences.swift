import AppKit
import Carbon

enum TerminalOptionKey: String, Codable, CaseIterable {
    case automatic, composesCharacters, sendsAlt, leftSendsAlt, rightSendsAlt
    var label: String {
        switch self {
        case .automatic: return "Automatic (by keyboard layout)"
        case .composesCharacters: return "Composes characters"
        case .sendsAlt: return "Sends Alt"
        case .leftSendsAlt: return "Left sends Alt"
        case .rightSendsAlt: return "Right sends Alt"
        }
    }
    // Device-dependent flags from Apple's IOLLEvent.h. Do not discard them
    // with deviceIndependentFlagsMask before deciding which Option was held.
    static let leftMask: UInt = 0x20, rightMask: UInt = 0x40
    func sendsAlt(flags: NSEvent.ModifierFlags, layout: String?) -> Bool {
        guard flags.contains(.option) else { return false }
        switch self {
        case .automatic: return layout == "com.apple.keylayout.US" || layout == "com.apple.keylayout.ABC"
        case .composesCharacters: return false
        case .sendsAlt: return true
        case .leftSendsAlt: return flags.rawValue & Self.leftMask != 0
        case .rightSendsAlt: return flags.rawValue & Self.rightMask != 0
        }
    }
}
enum TerminalKeyboardLayout {
    static func currentID() -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
    }
}
struct TerminalInputPreferences: Codable, Equatable {
    var format = "fugue-terminal-input-v1"
    var optionKey = TerminalOptionKey.automatic
    var smoothScrolling = false
    var showKeySequenceHints = true
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalInputPreferencesChanged")
    var jsonObject: [String: Any] {
        [
            "format": format, "optionKey": optionKey.rawValue, "smoothScrolling": smoothScrolling,
            "showKeySequenceHints": showKeySequenceHints
        ]
    }
    private enum CodingKeys: String, CodingKey { case format, optionKey, smoothScrolling, showKeySequenceHints }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalInput"),
            let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format
        else { return standard }
        return value
    }
}
extension TerminalInputPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        optionKey = try values.decode(TerminalOptionKey.self, forKey: .optionKey)
        smoothScrolling = try values.decode(Bool.self, forKey: .smoothScrolling)
        showKeySequenceHints = try values.decodeIfPresent(Bool.self, forKey: .showKeySequenceHints) ?? true
    }
}
