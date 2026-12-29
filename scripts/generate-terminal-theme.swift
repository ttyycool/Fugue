import CryptoKit
import Foundation

struct Theme: Decodable {
    struct Source: Decodable {
        let foreground, background, cursor, selectionBackground, selectionForeground: String
        let ansi: [String]
        let paletteGenerate, paletteHarmonious: Bool
        let paletteBase, paletteOverrides: [String: String]
    }
    let id, appearance: String
    let source: Source
    let cssVariables: [String: String]
}

struct ThemeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct NativeChromeReference: Decodable {
    struct Roles: Decodable {
        let windowSurface, paneHeader, terminalBackground, selectedTab: String
        let inactivePaneSurface: String?
        let compactInactivePaneSurface: String?
        let compactInactiveHeaderSurface: String?
        let floatingInactivePaneSurface: String?
        let horizontalTabTrack, horizontalTabDivider, horizontalTabStrokeOuter, horizontalTabStrokeInner: String?
    }
    let format, colorSpace: String
    let themes: [String: Roles]
}

func validateNativeReferenceShape(_ data: Data) throws {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          Set(object.keys).isSubset(of: ["format", "colorSpace", "themes", "unobservedThemePolicy"]),
          let themes = object["themes"] as? [String: Any] else {
        throw ThemeError("Invalid native chrome reference object")
    }
    if let policy = object["unobservedThemePolicy"], !(policy is String) {
        throw ThemeError("Native unobserved-theme policy must be a string")
    }
    for (_, value) in themes {
        guard let roles = value as? [String: Any],
              Set(roles.keys).isSubset(of: ["windowSurface", "paneHeader", "terminalBackground", "selectedTab", "inactivePaneSurface", "compactInactivePaneSurface", "compactInactiveHeaderSurface", "floatingInactivePaneSurface", "horizontalTabTrack", "horizontalTabDivider", "horizontalTabStrokeOuter", "horizontalTabStrokeInner", "reference", "corroboration"]) else {
            throw ThemeError("Invalid native chrome role object or field")
        }
        for key in ["reference", "corroboration"] {
            if let metadata = roles[key], !(metadata is [String: Any]) {
                throw ThemeError("Native \(key) metadata must be an object")
            }
        }
        if let color = roles["inactivePaneSurface"], !(color is String) {
            throw ThemeError("Native inactivePaneSurface must be a color string when present")
        }
        if let color = roles["compactInactivePaneSurface"], !(color is String) {
            throw ThemeError("Native compactInactivePaneSurface must be a color string when present")
        }
        if let color = roles["compactInactiveHeaderSurface"], !(color is String) {
            throw ThemeError("Native compactInactiveHeaderSurface must be a color string when present")
        }
        for key in ["horizontalTabTrack", "horizontalTabDivider", "horizontalTabStrokeOuter", "horizontalTabStrokeInner"] {
            if let color = roles[key], !(color is String) { throw ThemeError("Native \(key) must be a color string when present") }
        }
        if let color = roles["floatingInactivePaneSurface"], !(color is String) {
            throw ThemeError("Native floatingInactivePaneSurface must be a color string when present")
        }
    }
}

func hexColor(_ value: String) throws -> UInt32 {
    guard value.count == 7, value.first == "#",
          value.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
          let color = UInt32(value.dropFirst(), radix: 16) else { throw ThemeError("Invalid sRGB hex color: \(value)") }
    return color
}

func cssColor(_ theme: Theme, _ key: String) throws -> UInt32 {
    guard let value = theme.cssVariables[key] else { throw ThemeError("Missing \(key) in \(theme.id)") }
    if value.hasPrefix("#") { return try hexColor(value) }
    let parts = value.split(separator: " ")
    let components = parts.compactMap { UInt32($0) }
    guard parts.count == 3, components.count == 3, components.allSatisfy({ $0 <= 255 }) else { throw ThemeError("Invalid CSS RGB: \(value)") }
    return components[0] << 16 | components[1] << 8 | components[2]
}

func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func literal(_ color: UInt32) -> String { String(format: "0x%06x", color) }

func generate(_ path: String, nativePath: String) throws -> String {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let themes = try JSONDecoder().decode([Theme].self, from: data)
    let nativeData = try Data(contentsOf: URL(fileURLWithPath: nativePath))
    try validateNativeReferenceShape(nativeData)
    let native = try JSONDecoder().decode(NativeChromeReference.self, from: nativeData)
    guard native.format == "fugue-reference-native-chrome-colors-v1", native.colorSpace == "srgb",
          !native.themes.isEmpty,
          Set(native.themes.keys).isSubset(of: ["lavender-postcard", "merino-dark"]) else {
        throw ThemeError("Unsupported native chrome reference format, color space or theme")
    }
    var lines = ["#ifndef FUGUE_THEME_DATA_H", "#define FUGUE_THEME_DATA_H", "",
                 "/* Generated by scripts/generate-terminal-theme.swift; do not edit manually.",
                 "   Source themes.json SHA-256: \(digest(data))",
                 "   Native Classic reference SHA-256: \(digest(nativeData))",
                 "   Uses declared sRGB source colors and palette generation configuration.",
                 "   Native window surfaces use measured overrides where available, otherwise CSS canvas.",
                 "   The separately declared Display P3 palette is not reinterpreted as sRGB. */", ""]
    for (mode, id) in [("light", "lavender-postcard"), ("dark", "merino-dark")] {
        let matching = themes.filter { $0.id == id }
        guard matching.count == 1, let theme = matching.first, theme.appearance == mode,
              theme.source.ansi.count == 16, theme.source.paletteBase.isEmpty,
              theme.source.paletteOverrides.isEmpty else { throw ThemeError("Missing or unsupported source configuration for \(id)") }
        let ansi = try theme.source.ansi.map(hexColor)
        for index in 0..<16 {
            guard try cssColor(theme, "--super-tt-\(index)") == ansi[index] else { throw ThemeError("CSS ANSI differs at \(id):\(index)") }
        }
        // CSS surfaces are distinct from VT defaults (notably the light terminal background).
        for (key, value) in [("--super-tt-fg", theme.source.foreground),
                             ("--super-tt-cursor", theme.source.cursor), ("--super-tt-selection", theme.source.selectionBackground),
                             ("--super-tt-selection-foreground", theme.source.selectionForeground)] {
            guard try cssColor(theme, key) == hexColor(value) else { throw ThemeError("CSS/source mismatch at \(id):\(key)") }
        }
        if let roles = native.themes[id] {
            guard try hexColor(roles.paneHeader) == hexColor(theme.source.background),
                  try hexColor(roles.terminalBackground) == hexColor(theme.source.background) else {
                throw ThemeError("Native reference is not associated with the selected theme: \(id)")
            }
            for color in [
                roles.windowSurface,
                roles.selectedTab,
                roles.inactivePaneSurface,
                roles.compactInactivePaneSurface,
                roles.compactInactiveHeaderSurface,
                roles.floatingInactivePaneSurface,
                roles.horizontalTabTrack,
                roles.horizontalTabDivider,
                roles.horizontalTabStrokeOuter,
                roles.horizontalTabStrokeInner,
            ].compactMap({ $0 }) {
                _ = try hexColor(color)
            }
        }
        let fields: [(String, UInt32)] = try [
            ("foreground", hexColor(theme.source.foreground)),
            ("background", hexColor(theme.source.background)),
            ("cursor", hexColor(theme.source.cursor)),
        ]
        let bytes = Data(ansi.flatMap { [UInt8(($0 >> 16) & 255), UInt8(($0 >> 8) & 255), UInt8($0 & 255)] })
        lines += ["/* \(id), source ANSI RGB SHA-256: \(digest(bytes)) */", "static const TCVTThemeColors fugue_\(mode)_theme = {"]
        lines += fields.map { "    .\($0.0) = \(literal($0.1))," }
        lines += ["};", "static const uint32_t fugue_\(mode)_palette[16] = {"]
        for start in stride(from: 0, to: 16, by: 8) {
            lines.append("    " + ansi[start..<(start + 8)].map(literal).joined(separator: ", ") + ",")
        }
        lines += ["};", "static const bool fugue_\(mode)_palette_generate = \(theme.source.paletteGenerate);",
                  "static const bool fugue_\(mode)_palette_harmonious = \(theme.source.paletteHarmonious);", ""]
    }
    return (lines + ["#endif", ""]).joined(separator: "\n")
}

do {
    guard (2...3).contains(CommandLine.arguments.count) else {
        throw ThemeError("Usage: swift scripts/generate-terminal-theme.swift <themes.json> [native-chrome-reference.json]")
    }
    let defaultReference = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("data/reference-native-chrome-colors.json").path
    let output = try generate(CommandLine.arguments[1],
                              nativePath: CommandLine.arguments.count == 3 ? CommandLine.arguments[2] : defaultReference)
    FileHandle.standardOutput.write(Data(output.utf8))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
