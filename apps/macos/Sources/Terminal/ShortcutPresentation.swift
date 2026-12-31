import AppKit

/// Presentation reads the resolver's identities and key spelling, never a second
/// collection of bindings maintained by Settings or the command palette.
struct ShortcutModeSection: Identifiable {
    var id: String { name }
    let name: String
    let exclusive: Bool
    let rows: [ShortcutModeRow]
    let blocked: [[ShortcutStroke]]
}
struct ShortcutModeRow: Identifiable {
    let id: String
    let title: String
    let keys: [ShortcutStroke]
    let source: String
    let warnings: [ConfigurationDiagnostic]
}
struct ShortcutPaletteAction: Identifiable {
    let id: String
    let title: String
    let description: String?
    let shortcut: String
    let revision: UInt64
}

struct ShortcutSearch {
    let scope: String?
    private let text: String
    private let words: [String]
    private let strokes: [Stroke]?
    private struct Stroke {
        let modifiers: UInt8
        let key: ShortcutStroke?
        func matches(_ stroke: ShortcutStroke) -> Bool {
            if let key { return key.matches(stroke) }
            return stroke.modifiers & modifiers == modifiers
        }
    }
    init(_ query: String) {
        var content = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slash = content.firstIndex(of: "/"), slash != content.startIndex {
            let prefix = String(content[..<slash])
            if prefix == "root" || ConfigurationKeyPath.validMode(prefix) {
                scope = prefix
                content = String(content[content.index(after: slash)...]).trimmingCharacters(
                    in: .whitespacesAndNewlines)
            } else {
                scope = nil
            }
        } else {
            scope = nil
        }
        text = content
        words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var expanded = text
        for (symbol, name) in [
            ("⌘", "cmd+"), ("⌃", "ctrl+"), ("⌥", "alt+"), ("⇧", "shift+"),
            ("←", "left"), ("→", "right"), ("↑", "up"), ("↓", "down"), ("↩", "enter"), ("⇥", "tab"), ("⎋", "escape"),
            ("⌫", "backspace")
        ] {
            expanded = expanded.replacingOccurrences(of: symbol, with: name)
        }
        expanded = expanded.replacingOccurrences(of: "page up", with: "pageup").replacingOccurrences(
            of: "page down", with: "pagedown")
        let parts = expanded.split(whereSeparator: { $0 == ">" || $0.isWhitespace }).map(String.init)
        let modifiers: [String: UInt8] = [
            "cmd": 1, "command": 1, "super": 1, "meta": 1, "win": 1, "ctrl": 2, "control": 2, "alt": 4, "opt": 4,
            "option": 4, "shift": 8
        ]
        var parsed: [Stroke] = []
        for part in parts {
            let fields = part.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            if fields.allSatisfy({ modifiers[$0] != nil }) {
                parsed.append(Stroke(modifiers: fields.reduce(0) { $0 | modifiers[$1]! }, key: nil))
            } else {
                var key = part
                if fields.last == "return" {
                    key = fields.dropLast().joined(separator: "+") + (fields.count > 1 ? "+" : "") + "enter"
                }
                if fields.last == "plus" {
                    key = fields.dropLast().joined(separator: "+") + (fields.count > 1 ? "+" : "") + "+"
                }
                guard let value = try? ConfigurationKey.parse(key) else {
                    strokes = nil
                    return
                }
                parsed.append(Stroke(modifiers: value.modifiers, key: value.shortcutStroke))
            }
        }
        strokes = parsed.isEmpty ? nil : parsed
    }
    var isEmpty: Bool { text.isEmpty }
    var isKeyQuery: Bool { strokes != nil }
    func matchesScope(_ mode: String?) -> Bool { scope.map { $0 == "root" ? mode == nil : mode == $0 } ?? true }
    func matchesText(_ value: String) -> Bool { words.allSatisfy { value.localizedCaseInsensitiveContains($0) } }
    func matchesKeys(_ sequence: [ShortcutStroke]) -> Bool {
        guard let strokes, !strokes.isEmpty, sequence.count >= strokes.count else { return false }
        // A multi-key search must describe one contiguous sequence. Separate
        // aliases for the same action must not satisfy different query keys.
        return (0...(sequence.count - strokes.count)).contains { offset in
            zip(strokes, sequence.dropFirst(offset)).allSatisfy { $0.0.matches($0.1) }
        }
    }
}
