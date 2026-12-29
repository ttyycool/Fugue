import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PaletteEligibilityTests: XCTestCase {
    func testOpeningPaletteDuringWindowResizeKeepsListAtTargetWidth() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        let suite = TestDefaults.name("fugue-palette-resize-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("natural", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            let drained = expectation(description: "Palette resize fixture PTY reaped")
            PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        }
        let root = try XCTUnwrap(window.contentView)
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        window.setContentSize(NSSize(width: 760, height: 440))
        root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        window.model.showPalette = true
        root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)); root.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(scrolls(root).first { !($0 is NativeTabStripView) })
        XCTAssertGreaterThanOrEqual(list.frame.width, 320, "Build 1758's 330-point palette; opening chrome must not animate the list's width from a stale window proposal")
        XCTAssertGreaterThan(list.documentView?.bounds.height ?? 0, list.contentView.bounds.height,
            "The command list must be laid out and scrollable while the palette fades in")
        XCTAssertEqual(root.bounds.size, NSSize(width: 760, height: 440))
    }

    func testShiftCommandPOpensAndClosesThroughNativeMenuAndWindowRouting() throws {
        _ = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1"
        if background {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else {
                throw NSError(domain: "PaletteShortcutFixture", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "A prohibited activation policy is required before creating the offscreen fixture"])
            }
        }
        let suite = TestDefaults.name("fugue-palette-shortcut-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        defer {
            XCTAssertFalse(window.isVisible)
            XCTAssertTrue(model.panes.isEmpty)
            if background { XCTAssertFalse(NSApp.isActive) }
            window.close(); delegate.windows.removeAll()
            NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu
            defaults.removeTestSuite(named: suite)
        }
        delegate.buildMenu()
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        for text in ["P", "p"] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: 35))
            XCTAssertTrue(menu.performKeyEquivalent(with: event))
            XCTAssertTrue(model.showPalette, "The exact diagnostic chord must open the native search, including uppercase text")
            XCTAssertNotNil(model.paletteSearchField?.currentEditor())
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertFalse(model.showPalette, "The same chord closes the palette through the native window route")
        }
        for flags: NSEvent.ModifierFlags in [.command, [.command, .option, .shift]] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "p",
                charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35))
            XCTAssertFalse(model.performNavigationKeyEquivalent(event))
            XCTAssertFalse(model.showPalette)
        }
        model.closeAll()
        let stale = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "P",
            charactersIgnoringModifiers: "P", isARepeat: false, keyCode: 35))
        XCTAssertFalse(model.performNavigationKeyEquivalent(stale))
        XCTAssertFalse(model.showPalette)
    }

    func testClosedPaletteCannotAcceptFocusOrLateEditorChanges() throws {
        _ = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1"
        if background {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else {
                throw NSError(domain: "PaletteBackgroundFixture", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "A prohibited activation policy is required before creating the offscreen fixture"])
            }
        }
        let suite = TestDefaults.name("fugue-palette-eligibility-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host; model.window = window
        defer { model.closeAll(); window.close(); defaults.removeTestSuite(named: suite) }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let field = try XCTUnwrap(model.paletteSearchField)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(model.panes.isEmpty, "The fixture must not spawn a terminal")
        XCTAssertFalse(field.acceptsFirstResponder, "An invisible command search must not enter the native focus loop")
        field.stringValue = "late closed input"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(model.paletteQuery, "", "A delayed editor notification must not edit a dismissed palette")
        XCTAssertEqual(field.stringValue, "")
        let handled = field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))) ?? false
        XCTAssertFalse(handled, "A dismissed search must not swallow navigation commands")
        model.showPalette = true
        XCTAssertTrue(field.acceptsFirstResponder, "Eligibility must change in the opening event, before a SwiftUI update")
        #if DEBUG
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setMarkedText("诊断🙂", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let queryBeforeObservation = model.paletteQuery
        let markedBeforeObservation = editor.markedRange()
        let observation = DebugInputObservation.snapshot(window: window, model: model)
        XCTAssertEqual(observation["kind"] as? String, "palette")
        let preedit = try XCTUnwrap(observation["preedit"] as? [String: Any])
        XCTAssertEqual(preedit["marked"] as? Bool, true)
        XCTAssertEqual(preedit["length"] as? Int, 4, "The observation reports UTF-16 units, not grapheme count")
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: observation), as: UTF8.self).contains("诊断"))
        XCTAssertEqual(model.paletteQuery, queryBeforeObservation)
        XCTAssertEqual(editor.markedRange(), markedBeforeObservation)
        XCTAssertTrue(window.firstResponder === editor)
        editor.unmarkText()
        #endif
        model.showPalette = false
        XCTAssertFalse(field.acceptsFirstResponder)
        XCTAssertFalse(window.firstResponder === field)
        if let editor = field.currentEditor() { XCTAssertFalse(window.firstResponder === editor) }
        XCTAssertFalse(window.isVisible)
        if background { XCTAssertFalse(NSApp.isActive) }
    }

    func testClosedPaletteClearsClosingActionsSkipsHiddenUpdatesAndReleasesClosedSession() throws {
        _ = NSApplication.shared
        _ = NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-palette-cleanup-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("snappy", forKey: "animationStyle")
        let store = WorkspaceSessionStore()
        var sessionA: WorkspaceModel? = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        weak var weakSessionA = sessionA
        let window = WorkspaceWindow(model: try XCTUnwrap(sessionA))
        defer { window.close(); defaults.removeTestSuite(named: suite) }

        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sessionA?.showPalette = true
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(sessionA?.paletteRenderedRows.isEmpty ?? true)

        // Closing with motion enabled waits past the 0.15s fade-out, then stops mutating hidden rows.
        sessionA?.showPalette = false
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        sessionA?.paletteRenderedRows = []
        sessionA?.fontSize = 15
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(sessionA?.paletteRenderedRows.isEmpty == true, "hidden palette must not rebuild rows or mutate paletteRenderedRows after fade-out completes")

        // Reopen on sessionA, then switch to sessionB and close sessionA: closingActions must not retain sessionA.
        sessionA?.showPalette = true
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        window.setActiveSession(sessionB)
        sessionA?.closeAll()
        sessionA = nil
        window.contentView?.layoutSubtreeIfNeeded()
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in weakSessionA == nil }, object: nil)
        wait(for: [released], timeout: 2)
    }

    func testTerminalFontChoicesAndGhosttyThemeSourceCaching() throws {
        _ = NSApplication.shared
        _ = NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-palette-cache-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll(); defaults.removeTestSuite(named: suite) }

        let fontChoices = model.paletteChoices("terminalFont").map(\.label)
        XCTAssertEqual(fontChoices, TerminalFontCatalog.monospacedFamilies)

        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-ghostty-cache-" + UUID().uuidString, isDirectory: true)
        let ghosttyDir = tempHome.appendingPathComponent(".config/ghostty", isDirectory: true)
        let themesDir = ghosttyDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let previousHome = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", tempHome.path, 1)
        defer {
            if let previousHome { setenv("HOME", previousHome, 1) } else { unsetenv("HOME") }
            GhosttyThemeSourceCache.invalidate()
        }
        GhosttyThemeSourceCache.invalidate()

        XCTAssertFalse(model.canMigrateGhosttyTheme)
        let configURL = ghosttyDir.appendingPathComponent("config")
        try "background = #112233\n".write(to: configURL, atomically: true, encoding: .utf8)

        let readsBefore = GhosttyThemeSourceCache.diskReadCount
        for _ in 0..<10 {
            XCTAssertTrue(model.canMigrateGhosttyTheme)
            XCTAssertEqual(model.ghosttyThemeSource?.standardizedFileURL, configURL.standardizedFileURL)
        }
        XCTAssertEqual(GhosttyThemeSourceCache.diskReadCount, readsBefore + 1, "unchanged Ghostty config must be read from disk only once")

        let namedTheme = themesDir.appendingPathComponent("custom-dark")
        try "background = #000000\n".write(to: namedTheme, atomically: true, encoding: .utf8)
        try "theme = custom-dark\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(model.ghosttyThemeSource?.standardizedFileURL, namedTheme.standardizedFileURL)

        try FileManager.default.removeItem(at: configURL)
        XCTAssertFalse(model.canMigrateGhosttyTheme)
    }
}
