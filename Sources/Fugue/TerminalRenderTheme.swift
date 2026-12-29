import AppKit
import CTerminal
import os

enum TerminalDisplayP3Catalog {
    struct Entry: Decodable {
        let id: String, roles: [String: [Double]], palette: [[Double]]
        var valid: Bool {
            Set(roles.keys) == Set(["foreground","background","cursor","cursorText","selection","selectionForeground"]) &&
                (palette.count == 16 || palette.count == 256) &&
                (Array(roles.values) + palette).allSatisfy { $0.count == 4 && $0[3] == 1 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }
        }
        static func bytes(_ components: [Double]) -> UInt32 {
            guard components.count >= 3 else { return 0 }
            return UInt32((components[0]*255).rounded()) << 16 | UInt32((components[1]*255).rounded()) << 8 | UInt32((components[2]*255).rounded())
        }
        func roleBytes(_ name: String) -> UInt32? {
            guard let components = roles[name], components.count >= 3 else { return nil }
            return Self.bytes(components)
        }
    }
    private struct Catalog: Decodable { let format, colorSpace: String; let themes: [Entry] }
    private static let loadedFlag = OSAllocatedUnfairLock(initialState: false)
    static let entries: [String: Entry] = {
        loadedFlag.withLock { $0 = true }
        guard let data = CompressedResource.data(forResource: "display-p3", withExtension: "json", subdirectory: "Themes"),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.format == "fugue-display-p3-theme-catalog-v1", catalog.colorSpace == "display-p3",
              catalog.themes.allSatisfy(\.valid), Set(catalog.themes.map(\.id)).count == catalog.themes.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: catalog.themes.map { ($0.id, $0) })
    }()
}
struct TerminalRenderTheme {
    let theme: WorkspaceTheme?
    let srgbPalette: [UInt32]
    let widePalette: [UInt32]
    let native: TerminalDisplayP3Catalog.Entry?
    init(theme: WorkspaceTheme?, dark: Bool, wide: Bool = false) {
        let resolved = theme ?? WorkspaceThemes.theme(dark ? "merino-dark" : "lavender-postcard")
        self.theme = resolved; srgbPalette = resolved?.palette ?? []
        native = wide ? resolved.flatMap { TerminalDisplayP3Catalog.entries[$0.id] } : nil
        var palette = srgbPalette
        if let native, let resolved {
            let ansi = native.palette.prefix(16).map(TerminalDisplayP3Catalog.Entry.bytes)
            let fallback = resolved.resolvedRoles
            var vtColors = TCVTThemeColors(
                foreground: native.roleBytes("foreground") ?? fallback.foreground,
                background: native.roleBytes("background") ?? fallback.background,
                cursor: native.roleBytes("cursor") ?? fallback.cursor
            )
            ansi.withUnsafeBufferPointer { tc_vt_theme_palette(&vtColors, $0.baseAddress, resolved.paletteEnabled != false && resolved.paletteGenerate, resolved.paletteHarmonious, &palette) }
        }
        widePalette = palette
    }
    func role(_ name: String, fallback: UInt32, space: TerminalRenderColorSpace) -> UInt32 {
        guard space == .displayP3, let components = native?.roles[name] else { return fallback }
        return TerminalDisplayP3Catalog.Entry.bytes(components)
    }
    func ansi(space: TerminalRenderColorSpace) -> [UInt32] { Array((space == .sRGB ? srgbPalette : widePalette).prefix(16)) }
}
