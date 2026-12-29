import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class ThemeEditorTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited) }
    func seed() throws -> WorkspaceTheme { try XCTUnwrap(WorkspaceThemes.theme("merino-light")) }
    func testDraftCancelRevertAndManualSaveDoNotChangeTheBuiltin() throws {
        let suite = TestDefaults.name("fugue-editor-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let source = try seed(), selection = model.themeSelection
        var draft = ThemeEditorDraft(theme: source, name: "My Light Theme")
        XCTAssertFalse(draft.hasChanges); XCTAssertEqual(draft.basic["cursorText"], 0xb6d8ff)
        draft.setColor(0xf2e4d6, for: "background"); draft.name = "Changed"
        XCTAssertTrue(draft.hasChanges); XCTAssertNil(defaults.data(forKey: "workspaceThemePreferences"))
        XCTAssertEqual(model.themeSelection, selection, "Preview and discarded drafts must not mutate the workspace")
        let identity = draft.id; draft.revert()
        XCTAssertEqual(draft.id, identity); XCTAssertFalse(draft.hasChanges); XCTAssertEqual(draft.name, "My Light Theme")
        draft.setColor(0xf2e4d6, for: "background")
        let saved = try model.saveThemeDraft(draft)
        XCTAssertTrue(saved.isCustom); XCTAssertFalse(saved.isImported); XCTAssertEqual(saved.colors["background"], 0xf2e4d6)
        XCTAssertEqual(model.themeSelection.light, saved.id); XCTAssertEqual(model.customThemes.count, 1); XCTAssertTrue(model.importedThemes.isEmpty)
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults).customThemes, [saved])
        XCTAssertEqual(WorkspaceThemes.theme(source.id), source, "Built-in source data must remain immutable")
        XCTAssertEqual(model.theme?.id, saved.id)
    }
    func testAutomaticFrozenRegenerateAndOverridesKeepIndependentSemantics() throws {
        var draft = ThemeEditorDraft(theme: try seed(), name: "Palette")
        let initial = draft.theme.palette
        draft.setAutomatic(false)
        draft.setColor(0x112233, for: "background")
        draft.setColor(0xabcdef, for: "ansi-1")
        XCTAssertEqual(Array(draft.theme.palette[16...]), Array(initial[16...]), "Frozen extended colors must survive base/ANSI changes")
        XCTAssertEqual(draft.theme.palette[1], 0xabcdef)
        XCTAssertEqual(draft.theme.paletteBase?.count, 240)
        draft.regenerate()
        let generated = draft.theme.palette
        XCTAssertNotEqual(Array(generated[16...]), Array(initial[16...]))
        draft.setColor(0x123456, for: "extended-42")
        draft.setColor(0x334455, for: "background")
        XCTAssertEqual(draft.theme.palette[42], 0x123456)
        draft.resetOverrides(); XCTAssertEqual(draft.theme.palette[42], generated[42])
        draft.setExtended(false)
        XCTAssertEqual(draft.theme.palette[42], 0x00d787)
        XCTAssertEqual(draft.theme.palette[1], 0xabcdef)
        draft.setExtended(true); XCTAssertEqual(draft.theme.palette[42], generated[42])
        draft.setAutomatic(true)
        draft.setColor(0x556677, for: "background")
        XCTAssertNil(draft.theme.paletteBase); XCTAssertNotEqual(draft.theme.palette, generated)
        let decoded = try JSONDecoder().decode(WorkspaceTheme.self, from: JSONEncoder().encode(draft.theme))
        XCTAssertEqual(decoded.palette, draft.theme.palette)
    }
    func testNameConflictStaleEditAndSharedScopeUpdateCannotOverwriteAnotherEdit() throws {
        let suite = TestDefaults.name("fugue-editor-conflict-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false), second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        var draft = ThemeEditorDraft(theme: try seed(), name: "Manual Theme")
        let saved = try first.saveThemeDraft(draft)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(second.customThemes, [saved])
        var edit = ThemeEditorDraft(theme: saved, editing: true)
        let stale = edit
        edit.setColor(0x112233, for: "background")
        let changed = try second.saveThemeDraft(edit)
        XCTAssertEqual(changed.id, saved.id); XCTAssertEqual(changed.appearance, "dark")
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertThrowsError(try first.saveThemeDraft(stale))
        XCTAssertEqual(first.themeSelection.light, "lavender-postcard", "A theme moved to dark appearance cannot remain selected as light")
        XCTAssertEqual(first.themeSelection.dark, changed.id)
        draft.name = "  Merino Light  "; XCTAssertNotNil(first.themeDraftValidation(draft))
        draft.name = ""; XCTAssertNotNil(first.themeDraftValidation(draft))
        first.removeCustomTheme(changed.id)
        XCTAssertTrue(first.customThemes.isEmpty); XCTAssertEqual(first.themeSelection.dark, "merino-dark")
        XCTAssertThrowsError(try first.saveThemeDraft(ThemeEditorDraft(theme: changed, editing: true)))
        first.themeEditorDraft = draft; first.closeAll(); XCTAssertNil(first.themeEditorDraft); draft.name = "Later"; XCTAssertThrowsError(try first.saveThemeDraft(draft))
    }
    func testSwapsHexAndInvalidFrozenRecordRecovery() throws {
        var draft = ThemeEditorDraft(theme: try seed(), name: "Swap")
        let background = draft.basic["background"], red = draft.ansi[1]
        XCTAssertTrue(draft.swap("background", "ansi-1")); XCTAssertEqual(draft.basic["background"], red); XCTAssertEqual(draft.ansi[1], background)
        let extended = draft.theme.palette[42], cursor = draft.basic["cursor"]
        XCTAssertTrue(draft.swap("extended-42", "cursor")); XCTAssertEqual(draft.basic["cursor"], extended); XCTAssertEqual(draft.theme.palette[42], cursor)
        XCTAssertFalse(draft.swap("unknown", "cursor")); XCTAssertFalse(draft.swap("cursor", "cursor"))
        XCTAssertEqual(ThemeHex.parse("#aBc123"), 0xabc123); XCTAssertEqual(ThemeHex.parse("AABBCC"), 0xaabbcc)
        for value in ["#fff", "#12345678", "#GGGGGG", "#12345", " 123456"] { XCTAssertNil(ThemeHex.parse(value)) }
        var bad = draft.theme; bad.paletteBase = ["16": 0x123456]
        var preferences = WorkspaceThemePreferences.standard; preferences.customThemes = [bad]
        XCTAssertTrue(preferences.normalized().customThemes.isEmpty)
    }
}
