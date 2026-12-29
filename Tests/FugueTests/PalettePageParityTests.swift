import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Build 1853 palette secondary pages: Rename Pane is a palette page like Rename Tab.
final class PalettePageParityTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared }
    private func workspace() -> WorkspaceWindow {
        let window = WorkspaceWindow(directory: "/tmp")
        window.makeKeyAndOrderFront(nil)
        waitUntil { window.model.paletteSearchField?.window === window && window.model.focusedPane?.view?.window === window }
        return window
    }
    private func editor(_ model: WorkspaceModel) throws -> NSTextView {
        waitUntil { model.paletteSearchField?.currentEditor() != nil }
        return try XCTUnwrap(model.paletteSearchField?.currentEditor() as? NSTextView)
    }
    private func type(_ text: String, _ editor: NSTextView) {
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testRenamePaneOpensPalettePageAndRenamesOnReturn() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        model.renamePane()
        XCTAssertNil(window.attachedSheet, "Rename Pane is not a sheet")
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .renamePane(pane.id))
        XCTAssertEqual(model.paletteSubpage?.chip, "Rename Pane")
        let field = try editor(model)
        type("build logs", field)
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        waitUntil { pane.label == "build logs" }
        XCTAssertFalse(model.showPalette)
        // An empty name restores the default title.
        model.renamePane(pane.id)
        let again = try editor(model)
        XCTAssertEqual(again.string, "")
        again.doCommand(by: NSSelectorFromString("insertNewline:"))
        waitUntil { pane.label == nil }
        XCTAssertFalse(model.showPalette)
    }

    func testRenamePaneEscapeLeavesLabelAlone() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        try pane.setLabel("keep")
        model.renamePane()
        let field = try editor(model)
        type("discard", field)
        field.doCommand(by: NSSelectorFromString("cancelOperation:"))
        field.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(pane.label, "keep")
    }

    func testStatusPageTogglesInPlaceAndOpensSoundPage() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        model.showPalette = true
        let field = try editor(model)
        type("Change Blocked Status", field)
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertTrue(model.showPalette, "The status row opens a page instead of Settings")
        XCTAssertFalse(model.showSettings)
        XCTAssertEqual(model.paletteSubpage, .activityStatus(.blocked))
        XCTAssertEqual(model.paletteSubpage?.chip, "Blocked Status")
        XCTAssertEqual(model.paletteSubpage?.placeholder, "Search Blocked Status…")
        let before = model.notifications[.blocked].tabs
        type("Show activity", field)
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertTrue(model.showPalette, "Toggles stay on the page")
        XCTAssertEqual(model.notifications[.blocked].tabs, !before)
        var next = model.notifications; next[.blocked].sound = true; model.notifications = next
        type("Sound", field)
        // "Play sound" and "Sound" both match; pick the page row.
        field.doCommand(by: NSSelectorFromString("moveDown:"))
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertEqual(model.paletteSubpage, .activitySound(.blocked))
        type("Warning", field)
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertEqual(model.notifications.selectedSound(.blocked), .warning)
        XCTAssertEqual(model.paletteSubpage, .activityStatus(.blocked), "Choosing a sound returns to the status page")
        model.openNestedPaletteSubpage(.activitySound(.blocked))
        field.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertEqual(model.paletteSubpage, .activityStatus(.blocked), "Escape from Sound goes back to the status page")
        field.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertNil(model.paletteSubpage)
        XCTAssertTrue(model.showPalette)
    }

    func testChangeShortcutPageListsActionsAndRecords() throws {
        let suite = TestDefaults.name("fugue-palette-shortcuts-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = workspace()
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        delegate.buildMenu()
        defer { window.close(); defaults.removeTestSuite(named: suite); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.shortcutController = delegate.shortcutController
        XCTAssertNotNil(model.shortcutController)
        model.openPaletteSubpage(.changeShortcut)
        XCTAssertEqual(model.paletteSubpage?.chip, "Change Shortcut")
        let sections = ShortcutCatalog.paletteSections
        XCTAssertEqual(sections.first?.title, "Window", "the reference app lists Window first, without a Global section")
        let app = sections.first { $0.title == "App" }?.items ?? []
        let grant = try XCTUnwrap(app.firstIndex(of: .action("grantPermissions")))
        if case .action(let id, _, _)? = app[safe: grant + 1] { XCTAssertEqual(id, "toggleVisibility") } else { XCTFail("Toggle Visibility follows Grant System Permissions") }
        let field = try editor(model)
        type("New Window", field)
        field.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertEqual(model.paletteRecordingActionID, "newWindow")
        XCTAssertTrue(model.showPalette)
        model.finishPaletteShortcutRecording()
        XCTAssertEqual(model.paletteSubpage, .changeShortcut, "Finishing a recording returns to the page")
        XCTAssertEqual(model.paletteQuery, "New Window")
    }

    func testValuePagesParseReferenceRangesAndApply() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        typealias E = PaletteChoice.ValueEntry
        XCTAssertEqual(PaletteChoice.placeholder("fontSize"), "8 pt–64 pt")
        XCTAssertEqual(PaletteChoice.placeholder("characterSpacing"), "-5–20 px or -50–100%")
        XCTAssertEqual(PaletteChoice.placeholder("lineHeight"), "-25%–100%")
        XCTAssertEqual(PaletteChoice.placeholder("horizontalPadding"), "0–48 pt")
        XCTAssertEqual(E("fontSize")?.hint, "Type a terminal font size")
        XCTAssertEqual(E("fontSize")?.invalid, "Enter a size from 8 pt to 64 pt")
        XCTAssertTrue(model.paletteChoices("fontSize").isEmpty, "Typed pages list no presets")
        for bad in ["1499", "7", "abc", "14 px"] { XCTAssertNil(model.paletteValueOption("fontSize", query: bad), bad) }
        let size = try XCTUnwrap(model.paletteValueOption("fontSize", query: "14"))
        XCTAssertEqual(size.label, "Set Terminal Font Size to 14 pt")
        size.apply(); XCTAssertEqual(model.fontSize, 14)
        XCTAssertEqual(model.paletteValueOption("characterSpacing", query: "2")?.label, "Set Character Spacing to 2 px")
        let percent = try XCTUnwrap(model.paletteValueOption("characterSpacing", query: "25%"))
        XCTAssertEqual(percent.label, "Set Character Spacing to 25%")
        percent.apply()
        XCTAssertEqual(model.typography.characterSpacingUnit, .percent); XCTAssertEqual(model.typography.characterSpacing, 25)
        XCTAssertNil(model.paletteValueOption("characterSpacing", query: "21"))
        XCTAssertEqual(model.paletteValueOption("lineHeight", query: "10")?.label, "Set Line Height to 10%")
        XCTAssertNil(model.paletteValueOption("lineHeight", query: "-26"))
        let padding = try XCTUnwrap(model.paletteValueOption("horizontalPadding", query: "48"))
        XCTAssertEqual(padding.label, "Set Horizontal Padding to 48 pt")
        padding.apply(); XCTAssertEqual(model.terminalPadding.horizontal, 48)
        XCTAssertEqual(model.paletteValueOption("blinkInterval", query: "300")?.label, "Set Cursor Blink Interval to 300 ms")
        XCTAssertNil(model.paletteValueOption("blinkInterval", query: "300no"))
        XCTAssertNil(model.paletteValueOption("blinkInterval", query: "2001"))
        model.paletteValueOption("blinkInterval", query: "300")?.apply()
        XCTAssertEqual(model.terminalBehavior.cursor.blinkSpeed, .custom)
        XCTAssertEqual(model.terminalBehavior.cursor.blinkIntervalMilliseconds, 300)
        let presets = model.paletteChoices("blinkInterval")
        XCTAssertEqual(presets.map(\.label), ["Off", "Fast", "Normal", "Slow"])
        XCTAssertEqual(presets.map(\.detail), ["0 ms", "250 ms", "500 ms", "750 ms"])
    }

    /// Language is Fugue's own setting, so no the reference app list names it; the palette offers it like the others.
    func testCommandPaletteChangesTheInterfaceLanguage() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        defer { model.language = .system }
        model.language = .system
        XCTAssertEqual(model.paletteMainListValue("choice.language"), "System")
        XCTAssertEqual(model.paletteChoices("language").map(\.label), ["System", "English", "简体中文"])
        XCTAssertEqual(PaletteChoice.placeholder("language"), "Select Language…")
        model.paletteChoices("language")[2].apply()
        XCTAssertEqual(model.language, .simplifiedChinese)
        XCTAssertEqual(model.paletteChoices("language").map(\.selected), [false, false, true])
        XCTAssertEqual(L("Change Language"), "更改语言")
    }

    /// The palette's material and system colors come from the window, so the window must carry the
    /// chosen scheme: a Dark scheme on a light system used to leave a light grey palette.
    func testWindowAppearanceFollowsTheColorScheme() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        defer { model.colorScheme = .auto }
        model.colorScheme = .dark
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        model.colorScheme = .light
        XCTAssertEqual(window.appearance?.name, .aqua)
        model.colorScheme = .auto
        XCTAssertNil(window.appearance)
    }

    func testCommandListShowsReferenceValuesAndOrdersPages() throws {
        let window = workspace()
        defer { window.close() }
        let model = window.model
        model.appIcon = .dynamic
        XCTAssertEqual(model.paletteMainListValue("choice.appIcon"), "Default")
        var padding = model.terminalPadding; padding.vertical = 6; model.terminalPadding = padding
        XCTAssertEqual(model.paletteMainListValue("choice.verticalPadding"), "6 pt")
        var typography = model.typography; typography.lineHeightAdjustment = 0; typography.characterSpacing = 0; typography.characterSpacingUnit = .pixels
        model.typography = typography
        XCTAssertEqual(model.paletteMainListValue("choice.lineHeight"), "0%")
        XCTAssertEqual(model.paletteMainListValue("choice.characterSpacing"), "0 px")
        XCTAssertEqual(model.paletteMainListValue("status.done"), model.notifications[.done].enabled ? "On" : "Off")
        for none in ["choice.fontSize", "choice.terminalFont", "choice.lightTheme", "choice.boldItalic"] {
            XCTAssertNil(model.paletteMainListValue(none), none)
        }
        XCTAssertEqual(model.paletteChoices("tabIconCount").first?.label, "0")
        XCTAssertEqual(model.paletteChoices("copyOnSelection").map(\.label), ["Off", "On"])
        XCTAssertEqual(model.paletteChoices("sidebarTextSize").map(\.label), ["System", "13 pt", "14 pt", "15 pt"])
        XCTAssertEqual(PaletteChoice.chip("cursorShader"), "Cursor Shader")
        XCTAssertEqual(PaletteChoice.placeholder("cursorShader"), "Select Cursor Shader…")
        let shaderChoices = model.paletteChoices("cursorShader")
        XCTAssertEqual(shaderChoices.map(\.label), CursorShaderChoice.allCases.map(\.label))
        try XCTUnwrap(shaderChoices.first { $0.label == "Blaze" }).apply()
        XCTAssertEqual(model.cursorShader, .blaze)
        let light = model.paletteThemes(dark: false), dark = model.paletteThemes(dark: true)
        XCTAssertEqual(light.first?.name, "Merino Light")
        XCTAssertEqual(dark.first?.name, "Merino Dark")
        XCTAssertTrue(light.allSatisfy { $0.appearance == "light" })
        let rest = light.dropFirst().map(\.name)
        XCTAssertEqual(rest, rest.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    func testShortcutRecordingUpdatesPlaceholderAndDirectSubpageSelectsCheckedRow() throws {
        let window = workspace()
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.animationStyle = .off
        model.appIcon = .twilight
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Direct open into a subpage from closed state must select the checked current item.
        XCTAssertFalse(model.showPalette)
        model.openPaletteSubpage(.choice("appIcon"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let checkedIndex = try XCTUnwrap(model.paletteChoices("appIcon").firstIndex(where: \.selected))
        XCTAssertGreaterThan(checkedIndex, 0)
        XCTAssertEqual(model.paletteSelection.index, checkedIndex, "direct subpage open must highlight the checked current item")

        // Entering shortcut recording sets paletteRecordingActionID != nil (disabling text input),
        // yet the search field placeholder must still refresh to the recording prompt.
        let suite = TestDefaults.name("fugue-palette-record-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        delegate.buildMenu()
        defer { defaults.removeTestSuite(named: suite); withExtendedLifetime(delegate) {} }
        model.shortcutController = delegate.shortcutController
        model.cancelPalette()
        model.beginPaletteShortcutRecording(actionID: "newWindow", title: "New Window")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let field = try XCTUnwrap(model.paletteSearchField)
        XCTAssertEqual(field.placeholderString, "Press shortcut for “New Window”…")
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
