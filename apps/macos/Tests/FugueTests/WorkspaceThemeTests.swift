import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class WorkspaceThemeTests: XCTestCase {
    func testBundledDefaultsRetainEveryMeasuredNativeRole() throws {
        XCTAssertEqual(WorkspaceThemes.all.count, 41)
        XCTAssertEqual(WorkspaceThemes.all.filter(\.nativeRolesMeasured).map(\.id).sorted(), ["lavender-postcard", "merino-dark"])
        for (id, dark) in [("lavender-postcard", false), ("merino-dark", true)] {
            let bundled = try XCTUnwrap(WorkspaceThemes.theme(id)).resolvedRoles
            XCTAssertEqual(bundled, WorkspaceThemeRoles.defaults(dark: dark), id)
            let vt = tc_vt_theme_colors(dark)
            XCTAssertEqual(bundled.foreground, vt.foreground, id)
            XCTAssertEqual(bundled.background, vt.background, id)
            XCTAssertEqual(bundled.cursor, vt.cursor, id)
        }
    }
    func testAllThemePalettesReachVTAndPreserveProgramOverridesUntilReset() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(18, 1))
        let isolated = try XCTUnwrap(tc_terminal_new(18, 1))
        defer { tc_terminal_free(terminal); tc_terminal_free(isolated) }
        func colors(_ terminal: OpaquePointer) -> ([UInt32], TCCursor) {
            let values = NSMutableArray(); var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
                guard let context, let cell else { return }
                let values = Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue()
                values.add(NSNumber(value: cell.pointee.foreground)); values.add(NSNumber(value: cell.pointee.background))
            }, &cursor)
            return (values.compactMap { ($0 as? NSNumber)?.uint32Value }, cursor)
        }
        let content = (0..<16).map { "\u{1b}[38;5;\($0)mX" }.joined() + "\u{1b}[0mY"
        feed(terminal, content); feed(isolated, content)
        let isolatedBefore = colors(isolated).0
        for theme in WorkspaceThemes.all {
            feed(terminal, "\u{1b}]10;#010203\u{7}\u{1b}]11;#040506\u{7}\u{1b}]12;#070809\u{7}\u{1b}]4;3;#112233\u{7}")
            theme.apply(to: terminal)
            let overrides = colors(terminal)
            XCTAssertEqual(overrides.0[6], 0x112233, theme.id)
            XCTAssertEqual(overrides.0[32], 0x010203, theme.id)
            XCTAssertEqual(overrides.0[33], 0x040506, theme.id)
            XCTAssertEqual(overrides.1.color, 0x070809, theme.id)
            feed(terminal, "\u{1b}]110\u{7}\u{1b}]111\u{7}\u{1b}]112\u{7}\u{1b}]104\u{7}")
            let reset = colors(terminal)
            XCTAssertEqual(stride(from: 0, to: 32, by: 2).map { reset.0[$0] }, theme.ansi, theme.id)
            XCTAssertEqual(reset.0[32], theme.resolvedRoles.foreground, theme.id)
            XCTAssertEqual(reset.0[33], theme.resolvedRoles.background, theme.id)
            XCTAssertEqual(reset.1.color, theme.resolvedRoles.cursor, theme.id)
            XCTAssertEqual(colors(isolated).0, isolatedBefore, "A different terminal must retain its palette")
        }
    }
    func testSelectionPersistenceRecoveryAndSharedWindowPropagation() throws {
        _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-theme-test-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let other = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll(); other.closeAll() }
        var selection = WorkspaceThemeSelection.standard
        selection.light = try XCTUnwrap(WorkspaceThemes.all.first { $0.appearance == "light" && $0.id != selection.light }).id
        selection.dark = try XCTUnwrap(WorkspaceThemes.all.first { $0.appearance == "dark" && $0.id != selection.dark }).id
        model.themeSelection = selection
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(other.themeSelection, selection)
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults).selection, selection)
        model.dark = false; XCTAssertEqual(model.themeID, selection.light)
        model.dark = true; XCTAssertEqual(model.themeID, selection.dark)
        var wrong = selection; wrong.light = selection.dark; wrong.dark = "unknown-theme"
        XCTAssertEqual(wrong.normalized(), .standard)
        defaults.set(Data("{\"format\":\"future\"}".utf8), forKey: "workspaceThemePreferences")
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults).selection, .standard)
        model.closeAll(); model.themeSelection = .standard
        XCTAssertEqual(model.themeSelection, selection, "Closed workspaces must not write preferences")
    }
    func testExtendedPaletteSwitchIsIndependentPerAppearanceAndReachesRealVTDefaults() throws {
        _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-extended-palette-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.dark = false
        let themed = try XCTUnwrap(model.theme)
        let terminal = try XCTUnwrap(tc_terminal_new(2, 1))
        defer { tc_terminal_free(terminal) }
        func firstColor() -> UInt32? {
            let result = NSMutableArray(); var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(result).toOpaque(), { context, cell in
                guard let context, let cell, cell.pointee.column == 0 else { return }
                Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue().add(NSNumber(value: cell.pointee.foreground))
            }, &cursor)
            return (result.firstObject as? NSNumber)?.uint32Value
        }
        feed(terminal, "\u{1b}[38;5;42mX")
        themed.apply(to: terminal)
        XCTAssertEqual(firstColor(), themed.palette[42])
        model.themeSelection.lightExtendedPalette = false
        let standard = try XCTUnwrap(model.theme)
        XCTAssertEqual(standard.id, themed.id); XCTAssertEqual(standard.ansi, themed.ansi)
        XCTAssertEqual(standard.colors, themed.colors); XCTAssertFalse(standard.paletteGenerate)
        standard.apply(to: terminal)
        XCTAssertEqual(firstColor(), 0x00d787, "Index 42 uses the standard xterm cube when the theme extension is off")
        feed(terminal, "\u{1b}]4;42;#123456\u{7}")
        model.themeSelection.lightExtendedPalette = true
        try XCTUnwrap(model.theme).apply(to: terminal)
        XCTAssertEqual(firstColor(), 0x123456, "Changing defaults must retain program OSC overrides")
        feed(terminal, "\u{1b}]104;42\u{7}")
        XCTAssertEqual(firstColor(), themed.palette[42])
        model.themeSelection.lightExtendedPalette = false
        XCTAssertTrue(model.themeSelection.darkExtendedPalette)
        model.dark = true; XCTAssertTrue(try XCTUnwrap(model.theme).paletteGenerate)
        XCTAssertFalse(WorkspaceThemePreferences.load(defaults).selection.lightExtendedPalette)
        XCTAssertTrue(WorkspaceThemePreferences.load(defaults).selection.darkExtendedPalette)
        let old = Data("{\"format\":\"fugue-theme-selection-v1\",\"light\":\"lavender-postcard\",\"dark\":\"merino-dark\"}".utf8)
        let migrated = try JSONDecoder().decode(WorkspaceThemeSelection.self, from: old)
        XCTAssertTrue(migrated.lightExtendedPalette); XCTAssertTrue(migrated.darkExtendedPalette)
    }

    func testDisplayP3CatalogIsCompactAndGeneratesFull256WidePalette() throws {
        XCTAssertEqual(TerminalDisplayP3Catalog.entries.count, WorkspaceThemes.all.count)
        for (id, entry) in TerminalDisplayP3Catalog.entries {
            XCTAssertTrue(entry.valid, id)
            XCTAssertEqual(entry.palette.count, 16, "Pruned display-p3.json stores only ANSI 0..15 entries: \(id)")
        }
        let theme = try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        let srgbOnly = TerminalRenderTheme(theme: theme, dark: false, wide: false)
        XCTAssertNil(srgbOnly.native)
        XCTAssertEqual(srgbOnly.srgbPalette.count, 256)
        let wide = TerminalRenderTheme(theme: theme, dark: false, wide: true)
        XCTAssertNotNil(wide.native)
        XCTAssertEqual(wide.widePalette.count, 256)
        XCTAssertEqual(wide.ansi(space: .displayP3).count, 16)
    }

}
