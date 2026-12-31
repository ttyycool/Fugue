import AppKit

struct ConfigurationKey: Equatable, Codable {
    let key: String
    let modifiers: UInt8
    let physicalCode: UInt16?
    var canonical: String {
        let prefix = [(UInt8(2), "ctrl"), (4, "alt"), (8, "shift"), (1, "cmd")].compactMap {
            modifiers & $0.0 != 0 ? $0.1 : nil
        }
        return (prefix + [key]).joined(separator: "+")
    }
    func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, ShortcutStroke.flags(event.modifierFlags) == modifiers else { return false }
        if let code = physicalCode { return event.keyCode == code }
        let actual = ShortcutStroke.unshiftedCharacters(event) ?? ""
        return Self.logicalValue(key) == ShortcutStroke.normalized(actual)
    }
    static let physical: [String: UInt16] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
        "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19,
        "Digit3": 20, "Digit4": 21, "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
        "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33, "KeyI": 34,
        "KeyP": 35, "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40, "Semicolon": 41, "Backslash": 42,
        "Comma": 43, "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50,
        "Backspace": 51, "Escape": 53, "NumpadDecimal": 65, "NumpadMultiply": 67, "NumpadAdd": 69, "NumpadDivide": 75,
        "NumpadEnter": 76, "NumpadSubtract": 78, "NumpadEqual": 81, "Numpad0": 82, "Numpad1": 83, "Numpad2": 84,
        "Numpad3": 85, "Numpad4": 86, "Numpad5": 87, "Numpad6": 88, "Numpad7": 89, "Numpad8": 91, "Numpad9": 92,
        "NumpadComma": 95, "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98, "F8": 100,
        "F9": 101, "F10": 109, "F11": 103, "F12": 111, "F13": 105, "F14": 107, "F15": 113, "F16": 106, "F17": 64,
        "F18": 79, "F19": 80, "F20": 90, "Home": 115, "PageUp": 116, "Delete": 117, "End": 119, "PageDown": 121,
        "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126
    ]
    private static let names: [String: String] = ["esc": "escape"]
    private static let logical: [String: String] = [
        "enter": "\r", "escape": "\u{1b}", "tab": "\t", "space": " ", "backspace": "\u{7f}",
        "delete": String(UnicodeScalar(NSDeleteFunctionKey)!), "left": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        "right": String(UnicodeScalar(NSRightArrowFunctionKey)!), "up": String(UnicodeScalar(NSUpArrowFunctionKey)!),
        "down": String(UnicodeScalar(NSDownArrowFunctionKey)!), "home": String(UnicodeScalar(NSHomeFunctionKey)!),
        "end": String(UnicodeScalar(NSEndFunctionKey)!), "pageup": String(UnicodeScalar(NSPageUpFunctionKey)!),
        "pagedown": String(UnicodeScalar(NSPageDownFunctionKey)!)
    ]
    static func logicalValue(_ key: String) -> String {
        if let value = logical[key] { return value }
        if key.hasPrefix("f"), let number = Int(key.dropFirst()), (1...25).contains(number) {
            return String(UnicodeScalar(UInt32(NSF1FunctionKey) + UInt32(number - 1))!)
        }
        return key
    }
    static func parse(_ raw: String) throws -> Self {
        let components = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        let plus = raw == "+" || raw.hasSuffix("++")
        let final = plus ? "+" : (components.last ?? "")
        guard !final.isEmpty else { throw ConfigurationKeyError("Expected a key") }
        let aliases: [String: UInt8] = [
            "cmd": 1, "command": 1, "super": 1, "meta": 1, "win": 1, "ctrl": 2, "control": 2, "alt": 4, "opt": 4,
            "option": 4, "shift": 8
        ]
        var modifiers: UInt8 = 0
        for component in components.dropLast(plus ? 2 : 1) {
            guard let mask = aliases[component.lowercased()] else {
                throw ConfigurationKeyError("unknown modifier \"\(component)\"")
            }
            modifiers |= mask
        }
        if final.hasPrefix("["), final.hasSuffix("]") {
            let name = String(final.dropFirst().dropLast())
            guard let physical = physical.first(where: { $0.key.lowercased() == name.lowercased() }) else {
                throw ConfigurationKeyError("unknown physical key \"\(final)\"")
            }
            return Self(key: "[" + physical.key + "]", modifiers: modifiers, physicalCode: physical.value)
        }
        let lower = final.lowercased()
        let key = names[lower] ?? lower
        let function = key.hasPrefix("f") && Int(key.dropFirst()).map { (1...25).contains($0) } == true
        guard key.unicodeScalars.count == 1 || logical[key] != nil || function else {
            throw ConfigurationKeyError("unknown key \"\(final)\"")
        }
        return Self(key: key, modifiers: modifiers, physicalCode: nil)
    }
}
struct ConfigurationKeyPath: Equatable, Codable {
    let mode: String?
    let keys: [ConfigurationKey]
    var canonical: String { (mode.map { $0 + "/" } ?? "") + keys.map(\.canonical).joined(separator: ">") }
    static func validMode(_ name: String) -> Bool {
        !name.isEmpty && name != "root"
            && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }
    }
    static func parse(_ raw: String) throws -> Self {
        guard !raw.contains("\0") else { throw ConfigurationKeyError("key contains a NUL byte") }
        guard !raw.isEmpty, raw.utf8.count <= 2048 else {
            throw ConfigurationKeyError("Expected a key of at most 2048 bytes")
        }
        var mode: String?
        var sequence = raw
        if let slash = raw.firstIndex(of: "/"), slash != raw.startIndex {
            let candidate = String(raw[..<slash])
            if !candidate.contains("+") {
                if candidate == "root" {
                    throw ConfigurationKeyError("mode name \"root\" is reserved for bindings outside every mode")
                }
                guard validMode(candidate) else { throw ConfigurationKeyError("Invalid mode \(candidate)") }
                mode = candidate
                sequence = String(raw[raw.index(after: slash)...])
            }
        }
        let components = sequence.split(separator: ">", omittingEmptySubsequences: false)
        guard components.count <= 32 else { throw ConfigurationKeyError("A sequence can contain at most 32 keys") }
        return Self(mode: mode, keys: try components.map { try ConfigurationKey.parse(String($0)) })
    }
}
struct ConfigurationKeyError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
