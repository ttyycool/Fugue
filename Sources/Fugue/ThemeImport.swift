import AppKit
import CTerminal
import CoreFoundation

struct ThemeImportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ThemeImporter {
    static let maximumFileBytes = 1_048_576
    static func read(_ url: URL) throws -> WorkspaceTheme {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try parse(data: readData(url), fileName: url.lastPathComponent, baseURL: url.deletingLastPathComponent())
    }
    private static func readData(_ url: URL) throws -> Data {
        let resolved = url.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ThemeImportFailure(message: L("Choose a Ghostty theme or an iTerm color file."))
        }
        let file = try FileHandle(forReadingFrom: resolved)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumFileBytes + 1) ?? Data()
        guard data.count <= maximumFileBytes else { throw ThemeImportFailure(message: L("Theme files must be smaller than 1 MiB.")) }
        return data
    }
    static func color(_ text: String) -> UInt32? {
        let bytes = Array(text.utf8); var result: UInt32 = 0
        return bytes.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return nil }
            return tc_color_parse(UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self), bytes.count, &result) ? result : nil
        }
    }
    static func parse(data: Data, fileName: String, baseURL: URL? = nil) throws -> WorkspaceTheme {
        guard data.count <= maximumFileBytes else { throw ThemeImportFailure(message: L("Theme files must be smaller than 1 MiB.")) }
        if (fileName as NSString).pathExtension.lowercased() == "itermcolors" || data.starts(with: Data("bplist".utf8)) || data.starts(with: Data("<?xml".utf8)) {
            return try iTerm(data: data, fileName: fileName)
        }
        return try ghostty(data: data, fileName: fileName, baseURL: baseURL)
    }
    private static func unquote(_ value: String) -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.first == "\"", value.last == "\"" { return String(value.dropFirst().dropLast()) }
        return value
    }
    private static func index(_ text: String) -> Int? {
        for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where text.hasPrefix(prefix) { return Int(text.dropFirst(2), radix: radix) }
        return Int(text)
    }
    private static func ghostty(data: Data, fileName: String, baseURL: URL?) throws -> WorkspaceTheme {
        var values: [String: String] = [:], palette: [Int: UInt32] = [:]
        var totalBytes = 0
        func parse(_ data: Data, base: URL?, depth: Int) throws {
            totalBytes += data.count
            guard depth <= 8, totalBytes <= maximumFileBytes * 8 else { throw ThemeImportFailure(message: L("Ghostty configuration includes are nested too deeply or are too large.")) }
            guard let text = String(data: data, encoding: .utf8) else { throw ThemeImportFailure(message: L("Expected a UTF-8 Ghostty theme or an iTerm color file.")) }
            for line in text.replacingOccurrences(of: "\u{feff}", with: "").components(separatedBy: .newlines) {
                let line = line.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#"), let equal = line.firstIndex(of: "=") else { continue }
                let key = line[..<equal].trimmingCharacters(in: .whitespaces)
                let value = unquote(String(line[line.index(after: equal)...]))
                if key == "config-file" {
                    let optional = value.hasPrefix("?")
                    let path = optional ? String(value.dropFirst()) : value
                    guard let base else { throw ThemeImportFailure(message: L("A relative configuration include requires a source file.")) }
                    let expanded = (path as NSString).expandingTildeInPath
                    let target = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)
                    if optional && !FileManager.default.fileExists(atPath: target.path) { continue }
                    try parse(readData(target), base: target.deletingLastPathComponent(), depth: depth + 1)
                } else if key == "palette", let separator = value.firstIndex(of: "="),
                          let slot = index(value[..<separator].trimmingCharacters(in: .whitespaces)), (0...255).contains(slot) {
                    palette[slot] = color(String(value[value.index(after: separator)...]))
                } else { values[key] = value }
            }
        }
        try parse(data, base: baseURL, depth: 0)
        let background = values["background"].flatMap(color), foreground = values["foreground"].flatMap(color)
        var missing: [String] = []
        if background == nil { missing.append("background") }; if foreground == nil { missing.append("foreground") }
        missing += (0..<16).filter { palette[$0] == nil }.map { "palette \($0)" }
        guard let background, let foreground, missing.isEmpty else { throw ThemeImportFailure(message: L("The theme is missing valid colors for: ") + missing.joined(separator: ", ") + ".") }
        return make(fileName: fileName, background: background, foreground: foreground,
            cursor: values["cursor-color"].flatMap(color) ?? foreground,
            cursorText: values["cursor-text"].flatMap(color) ?? background,
            selection: values["selection-background"].flatMap(color) ?? blend(background, foreground, 0.3),
            selectionForeground: values["selection-foreground"].flatMap(color) ?? foreground,
            ansi: (0..<16).map { palette[$0]! }, generate: values["palette-generate"] == "true",
            harmonious: values["palette-harmonious"] == "true",
            overrides: Dictionary(uniqueKeysWithValues: palette.filter { $0.key >= 16 }.map { (String($0.key), $0.value) }))
    }
    private static func iTerm(data: Data, fileName: String) throws -> WorkspaceTheme {
        guard let object = try? PropertyListSerialization.propertyList(from: data, format: nil), let colors = object as? [String: Any] else {
            throw ThemeImportFailure(message: L("Expected an iTerm color property list."))
        }
        func color(_ key: String) -> UInt32? {
            guard let value = colors[key] as? [String: Any] else { return nil }
            func number(_ key: String) -> Double? {
                guard let number = value[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                      (0...1).contains(number.doubleValue) else { return nil }
                return number.doubleValue
            }
            guard let red = number("Red Component"), let green = number("Green Component"), let blue = number("Blue Component") else { return nil }
            let declared = (value["Color Space"] as? String ?? "sRGB").lowercased()
            let native: NSColor
            switch declared {
            case "srgb", "calibrated", "devicergb", "genericrgb": native = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            case "display p3", "displayp3", "p3": native = NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
            default: return nil
            }
            guard let converted = native.usingColorSpace(.sRGB) else { return nil }
            func channel(_ x: CGFloat) -> UInt32 { UInt32((min(1, max(0, x)) * 255).rounded()) }
            return channel(converted.redComponent) << 16 | channel(converted.greenComponent) << 8 | channel(converted.blueComponent)
        }
        var missing = ["Background Color", "Foreground Color"].filter { color($0) == nil }
        missing += (0..<16).map { "Ansi \($0) Color" }.filter { color($0) == nil }
        guard let background = color("Background Color"), let foreground = color("Foreground Color"), missing.isEmpty else {
            throw ThemeImportFailure(message: L("The theme is missing valid colors for: ") + missing.joined(separator: ", ") + ".")
        }
        return make(fileName: fileName, background: background, foreground: foreground, cursor: color("Cursor Color") ?? foreground,
            cursorText: color("Cursor Text Color") ?? background, selection: color("Selection Color") ?? blend(background, foreground, 0.3),
            selectionForeground: color("Selected Text Color") ?? foreground, ansi: (0..<16).map { color("Ansi \($0) Color")! },
            generate: true, harmonious: true, overrides: [:])
    }
    static func blend(_ a: UInt32, _ b: UInt32, _ fraction: Double) -> UInt32 {
        [16, 8, 0].reduce(0) { result, shift in
            let x = Double((a >> shift) & 255), y = Double((b >> shift) & 255)
            return result | UInt32((x + (y - x) * fraction).rounded()) << shift
        }
    }
    private static func make(fileName: String, background: UInt32, foreground: UInt32, cursor: UInt32, cursorText: UInt32,
                             selection: UInt32, selectionForeground: UInt32, ansi: [UInt32], generate: Bool, harmonious: Bool,
                             overrides: [String: UInt32]) -> WorkspaceTheme {
        let dark = TerminalTheme.headerDark(background: background)
        let roles = semanticColors(background: background, foreground: foreground, cursor: cursor, selection: selection, selectionForeground: selectionForeground)
        let name = (fileName as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkspaceTheme(id: "custom-" + UUID().uuidString, name: name.isEmpty ? "Imported Theme" : name,
            appearance: dark ? "dark" : "light", colors: roles, ansi: ansi, paletteGenerate: generate,
            paletteHarmonious: harmonious, nativeRolesMeasured: false, paletteOverrides: overrides, cursorText: cursorText,
            sourceFileName: fileName)
    }
    static func semanticColors(background: UInt32, foreground: UInt32, cursor: UInt32, selection: UInt32, selectionForeground: UInt32) -> [String: UInt32] {
        let dark = TerminalTheme.headerDark(background: background)
        // Terminal colors are imported exactly. Chrome is derived in sRGB; exact
        // Custom-theme material/token parity remains an independent gate.
        let mix: (Double) -> UInt32 = { blend(background, foreground, $0) }
        let chrome = dark ? blend(background, 0, 0.08) : background
        let window = dark ? blend(background, 0, 0.15) : mix(0.025)
        let border = mix(dark ? 0.16 : 0.12), raised = dark ? mix(0.06) : blend(background, 0xffffff, 0.35)
        var roles = Dictionary(uniqueKeysWithValues: WorkspaceThemes.requiredRoles.map { ($0, background) })
        roles.merge(["foreground": foreground, "background": background, "cursor": cursor, "selection": selection,
            "selection_foreground": selectionForeground, "chrome": chrome, "window_surface": window, "surface": raised,
            "inactive_surface": mix(0.035), "compact_inactive_surface": window, "compact_inactive_header_surface": window,
            "floating_inactive_surface": window, "border": border, "raised_surface": raised, "selected_tab_surface": raised,
            "secondary": mix(0.7), "tertiary": mix(0.5), "accent_solid": cursor, "accent_on_solid": background,
            "horizontal_tab_track": dark ? raised : border, "horizontal_tab_divider": mix(0.2),
            "horizontal_tab_stroke_inner": border, "horizontal_tab_stroke_outer": border]) { _, value in value }
        return roles
    }

}

struct WorkspaceThemePreferences: Codable, Equatable {
    var format = "fugue-theme-preferences-v1"
    var selection = WorkspaceThemeSelection.standard
    var customThemes: [WorkspaceTheme] = []
    static let standard = Self()
    var themes: [WorkspaceTheme] { (WorkspaceThemes.all + customThemes).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    func normalized() -> Self {
        var value = self; value.format = Self.standard.format
        var ids = Set(WorkspaceThemes.all.map(\.id))
        value.customThemes = customThemes.prefix(256).filter { theme in
            theme.valid && theme.id.hasPrefix("custom-") && UUID(uuidString: String(theme.id.dropFirst(7))) != nil &&
            !theme.nativeRolesMeasured && theme.cursorText != nil && theme.paletteOverrides != nil &&
            (theme.sourceFileName == nil || theme.sourceFileName.map { (1...255).contains($0.count) && ($0 as NSString).lastPathComponent == $0 && !$0.unicodeScalars.contains { $0.value < 32 } } == true) && ids.insert(theme.id).inserted
        }
        value.selection = selection.format == WorkspaceThemeSelection.standard.format ? selection.normalized(themes: value.themes) : .standard
        return value
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "workspaceThemePreferences") else {
            var value = Self.standard; value.selection = WorkspaceThemeSelection.load(defaults); return value
        }
        guard let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format else { return standard }
        return value.normalized()
    }
    mutating func insert(_ theme: WorkspaceTheme) throws -> WorkspaceTheme {
        guard theme.valid else { throw ThemeImportFailure(message: L("The imported theme has an invalid name or color data.")) }
        var selected = theme
        if let index = customThemes.firstIndex(where: { $0.name == theme.name && $0.sourceFileName == theme.sourceFileName }) {
            selected.id = customThemes[index].id
            customThemes[index] = selected
        } else {
            guard customThemes.count < 256 else { throw ThemeImportFailure(message: L("Remove an imported theme before adding another.")) }
            customThemes.append(theme)
        }
        selection = selection.normalized(themes: themes)
        if selected.appearance == "dark" { selection.dark = selected.id } else { selection.light = selected.id }
        return selected
    }
}
