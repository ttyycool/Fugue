import AppKit

struct TerminalKeyBinding {
    let code: UInt16
    let modifiers: UInt8
    let text: String
    let unshifted: UInt32
    let logicalAlt: Bool
    init(code: UInt16, modifiers: UInt8, text: String, unshifted: UInt32, logicalAlt: Bool? = nil) {
        self.code = code; self.modifiers = modifiers; self.text = text; self.unshifted = unshifted
        self.logicalAlt = logicalAlt ?? (modifiers & 4 != 0)
    }

    static func shellEditing(for event: NSEvent) -> TerminalKeyBinding? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (modifiers, event.keyCode) {
        case (.command, 123): return TerminalKeyBinding(code: 0, modifiers: 2, text: "a", unshifted: 97)
        case (.command, 124): return TerminalKeyBinding(code: 14, modifiers: 2, text: "e", unshifted: 101)
        case (.command, 51): return TerminalKeyBinding(code: 32, modifiers: 2, text: "u", unshifted: 117)
        case (.option, 123): return TerminalKeyBinding(code: 11, modifiers: 4, text: "b", unshifted: 98)
        case (.option, 124): return TerminalKeyBinding(code: 3, modifiers: 4, text: "f", unshifted: 102)
        default: return nil
        }
    }

    /// Parses a key name such as `ctrl+u`, `alt+b`, `shift+tab` or `f5`
    /// (the `key` argument of `pane.send_key`).
    static func parse(_ name: String) -> TerminalKeyBinding? {
        var parts = name.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), !last.isEmpty || name.hasSuffix("++") else { return nil }
        let key = last.isEmpty ? "+" : last
        var modifiers: UInt8 = 0
        for part in parts {
            switch part {
            case "shift": modifiers |= 1
            case "ctrl", "control": modifiers |= 2
            case "alt", "opt", "option": modifiers |= 4
            case "cmd", "command", "super": modifiers |= 8
            default: return nil
            }
        }
        let named: [String: (UInt16, String)] = [
            "enter": (36, "\r"), "return": (36, "\r"), "tab": (48, "\t"), "escape": (53, "\u{1b}"), "esc": (53, "\u{1b}"),
            "backspace": (51, "\u{7f}"), "delete": (117, ""), "space": (49, " "), "up": (126, ""), "down": (125, ""),
            "left": (123, ""), "right": (124, ""), "home": (115, ""), "end": (119, ""), "pageup": (116, ""), "page-up": (116, ""),
            "pagedown": (121, ""), "page-down": (121, ""), "insert": (114, ""),
            "f1": (122, ""), "f2": (120, ""), "f3": (99, ""), "f4": (118, ""), "f5": (96, ""), "f6": (97, ""), "f7": (98, ""),
            "f8": (100, ""), "f9": (101, ""), "f10": (109, ""), "f11": (103, ""), "f12": (111, "")]
        if let (code, text) = named[key] {
            return TerminalKeyBinding(code: code, modifiers: modifiers, text: modifiers & 2 == 0 ? text : "", unshifted: text.unicodeScalars.first?.value ?? 0)
        }
        let codes: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
            "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
            "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
            "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50]
        guard key.count == 1, let character = key.first, let code = codes[character],
              let scalar = character.unicodeScalars.first else { return nil }
        let text = modifiers & 1 != 0 ? key.uppercased() : key
        return TerminalKeyBinding(code: code, modifiers: modifiers, text: text, unshifted: scalar.value)
    }
}
