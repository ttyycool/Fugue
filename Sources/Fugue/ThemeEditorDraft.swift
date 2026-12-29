import Foundation

/// A private editing transaction. No workspace preference is written until Save.
struct ThemeEditorDraft: Identifiable, Equatable {
    enum BaseRole: String, CaseIterable, Identifiable {
        case background
        case foreground
        case cursor
        case cursorText
        case selection
        case selectionForeground = "selection_foreground"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .background: return "Background"
            case .foreground: return "Text"
            case .cursor: return "Cursor"
            case .cursorText: return "Cursor Text"
            case .selection: return "Selection"
            case .selectionForeground: return "Selected Text"
            }
        }
    }

    struct BaseColors: Equatable {
        var background: UInt32
        var foreground: UInt32
        var cursor: UInt32
        var cursorText: UInt32
        var selection: UInt32
        var selectionForeground: UInt32

        subscript(role: BaseRole) -> UInt32 {
            get {
                switch role {
                case .background: return background
                case .foreground: return foreground
                case .cursor: return cursor
                case .cursorText: return cursorText
                case .selection: return selection
                case .selectionForeground: return selectionForeground
                }
            }
            set {
                switch role {
                case .background: background = newValue
                case .foreground: foreground = newValue
                case .cursor: cursor = newValue
                case .cursorText: cursorText = newValue
                case .selection: selection = newValue
                case .selectionForeground: selectionForeground = newValue
                }
            }
        }

        var dictionary: [String: UInt32] {
            [
                BaseRole.background.rawValue: background,
                BaseRole.foreground.rawValue: foreground,
                BaseRole.cursor.rawValue: cursor,
                BaseRole.cursorText.rawValue: cursorText,
                BaseRole.selection.rawValue: selection,
                BaseRole.selectionForeground.rawValue: selectionForeground,
            ]
        }
    }

    private struct Baseline: Equatable {
        let name: String
        let baseColors: BaseColors
        let ansi: [UInt32]
        let extended: Bool
        let automatic: Bool
        let harmonious: Bool
        let frozen: [String: UInt32]
        let overrides: [String: UInt32]
    }

    let id: UUID
    let original: WorkspaceTheme
    let editingID: String?
    private let initialName: String
    private let baseline: Baseline
    var name: String
    private(set) var baseColors: BaseColors
    var basic: [String: UInt32] { baseColors.dictionary }
    private(set) var ansi: [UInt32]
    private(set) var extended: Bool
    private(set) var automatic: Bool
    private(set) var harmonious: Bool
    private(set) var frozen: [String: UInt32]
    private(set) var overrides: [String: UInt32]
    static let ansiNames = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]

    init(theme: WorkspaceTheme, editing: Bool = false, name: String? = nil, id: UUID = UUID()) {
        self.id = id; original = theme; editingID = editing && theme.isCustom ? theme.id : nil
        initialName = name ?? theme.name; self.name = initialName
        let roles = theme.resolvedRoles
        let resolvedBaseColors = BaseColors(
            background: roles.background,
            foreground: roles.foreground,
            cursor: roles.cursor,
            cursorText: theme.cursorText ?? roles.background,
            selection: roles.selection,
            selectionForeground: roles.selectionForeground
        )
        let resolvedANSI = theme.ansi
        let resolvedExtended = theme.paletteEnabled ?? true
        let resolvedAutomatic = theme.paletteGenerate && theme.paletteBase == nil
        let resolvedHarmonious = theme.paletteHarmonious
        let resolvedOverrides = theme.paletteOverrides ?? [:]
        var base = theme; base.paletteOverrides = [:]; base.paletteEnabled = true
        let values = base.palette
        let resolvedFrozen = theme.paletteBase ?? Dictionary(uniqueKeysWithValues: (16..<256).map { (String($0), values[$0]) })

        baseColors = resolvedBaseColors
        ansi = resolvedANSI
        extended = resolvedExtended
        automatic = resolvedAutomatic
        harmonious = resolvedHarmonious
        overrides = resolvedOverrides
        frozen = resolvedFrozen
        baseline = Baseline(
            name: initialName,
            baseColors: resolvedBaseColors,
            ansi: resolvedANSI,
            extended: resolvedExtended,
            automatic: resolvedAutomatic,
            harmonious: resolvedHarmonious,
            frozen: resolvedFrozen,
            overrides: resolvedOverrides
        )
    }
    var hasChanges: Bool {
        name != baseline.name ||
        baseColors != baseline.baseColors ||
        ansi != baseline.ansi ||
        extended != baseline.extended ||
        automatic != baseline.automatic ||
        harmonious != baseline.harmonious ||
        frozen != baseline.frozen ||
        overrides != baseline.overrides
    }
    var dark: Bool { TerminalTheme.headerDark(background: baseColors.background) }
    var theme: WorkspaceTheme {
        let originalRoles = original.resolvedRoles
        var colors = original.colors
        if baseColors.background != originalRoles.background ||
            baseColors.foreground != originalRoles.foreground ||
            baseColors.cursor != originalRoles.cursor {
            colors = ThemeImporter.semanticColors(
                background: baseColors.background,
                foreground: baseColors.foreground,
                cursor: baseColors.cursor,
                selection: baseColors.selection,
                selectionForeground: baseColors.selectionForeground
            )
        }
        colors[BaseRole.background.rawValue] = baseColors.background
        colors[BaseRole.foreground.rawValue] = baseColors.foreground
        colors[BaseRole.cursor.rawValue] = baseColors.cursor
        colors[BaseRole.selection.rawValue] = baseColors.selection
        colors[BaseRole.selectionForeground.rawValue] = baseColors.selectionForeground
        return WorkspaceTheme(id: editingID ?? "custom-" + id.uuidString, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            appearance: dark ? "dark" : "light", colors: colors, ansi: ansi, paletteGenerate: automatic,
            paletteHarmonious: harmonious, nativeRolesMeasured: false, paletteOverrides: overrides,
            cursorText: baseColors.cursorText, sourceFileName: editingID != nil ? original.sourceFileName : nil,
            paletteBase: automatic ? nil : frozen, paletteEnabled: extended)
    }
    func color(_ key: String) -> UInt32? {
        if let role = BaseRole(rawValue: key) { return baseColors[role] }
        if key.hasPrefix("ansi-"), let index = Int(key.dropFirst(5)), ansi.indices.contains(index) { return ansi[index] }
        if key.hasPrefix("extended-"), let index = Int(key.dropFirst(9)), (16..<256).contains(index) { return theme.palette[index] }
        return nil
    }
    mutating func setColor(_ value: UInt32, for key: String) {
        guard value <= 0xffffff else { return }
        if let role = BaseRole(rawValue: key) { baseColors[role] = value }
        else if key.hasPrefix("ansi-"), let index = Int(key.dropFirst(5)), ansi.indices.contains(index) { ansi[index] = value }
        else if key.hasPrefix("extended-"), let index = Int(key.dropFirst(9)), (16..<256).contains(index) { overrides[String(index)] = value }
    }
    mutating func swap(_ from: String, _ to: String) -> Bool {
        guard from != to, let first = color(from), let second = color(to) else { return false }
        setColor(second, for: from); setColor(first, for: to); return true
    }
    mutating func setExtended(_ value: Bool) { extended = value }
    mutating func setAutomatic(_ value: Bool) {
        guard value != automatic else { return }
        if !value { regenerate() }
        automatic = value
    }
    mutating func setHarmonious(_ value: Bool) { harmonious = value }
    mutating func regenerate() {
        var base = theme; base.paletteBase = nil; base.paletteOverrides = [:]; base.paletteEnabled = true
        // Generate explicitly, even while automatic regeneration is disabled.
        base = WorkspaceTheme(id: base.id, name: base.name, appearance: base.appearance, colors: base.colors, ansi: base.ansi,
            paletteGenerate: true, paletteHarmonious: base.paletteHarmonious, nativeRolesMeasured: false,
            paletteOverrides: [:], cursorText: base.cursorText)
        let values = base.palette
        frozen = Dictionary(uniqueKeysWithValues: (16..<256).map { (String($0), values[$0]) })
    }
    mutating func resetOverrides() { overrides.removeAll() }
    mutating func revert() {
        name = baseline.name
        baseColors = baseline.baseColors
        ansi = baseline.ansi
        extended = baseline.extended
        automatic = baseline.automatic
        harmonious = baseline.harmonious
        frozen = baseline.frozen
        overrides = baseline.overrides
    }
}

enum ThemeHex {
    static func string(_ value: UInt32) -> String { String(format: "#%06X", value) }
    static func parse(_ value: String) -> UInt32? {
        let digits = value.hasPrefix("#") ? value.dropFirst() : value[...]
        guard digits.count == 6, digits.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value) }) else { return nil }
        return UInt32(digits, radix: 16)
    }
}
