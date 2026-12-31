import AppKit
import XCTest
import CTerminal
@testable import Fugue

final class WorkspaceShortcutTests: XCTestCase {
    private var originalMenu: NSMenu?
    private var originalWindowMenu: NSMenu?
    private var originalShell: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        originalMenu = NSApp.mainMenu
        originalWindowMenu = NSApp.windowsMenu
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }

    override func tearDownWithError() throws {
        NSApp.mainMenu = originalMenu
        NSApp.windowsMenu = originalWindowMenu
        if let originalShell { setenv("SHELL", originalShell, 1) }
        else { unsetenv("SHELL") }
        try super.tearDownWithError()
    }

    private func workspace() throws -> (AppDelegate, WorkspaceWindow, NSMenu) {
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let window = try XCTUnwrap(delegate.windows.last)
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        delegate.buildMenu()
        return (delegate, window, try XCTUnwrap(NSApp.mainMenu))
    }

    private func press(_ menu: NSMenu, _ characters: String, code: UInt16,
                       modifiers: NSEvent.ModifierFlags) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        return menu.performKeyEquivalent(with: event)
    }

    func testSinglePaneZoomShortcutIsConsumedWithoutZoomOrPTYInput() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        let zoom = NSMenuItem(title: "Zoom / Restore Pane", action: #selector(AppDelegate.zoomPane(_:)), keyEquivalent: "")
        XCTAssertFalse(delegate.validateMenuItem(zoom), "the reference app disables Zoom for a sole pane")
        XCTAssertTrue(try press(menu, "\r", code: 36, modifiers: [.command, .shift]))
        XCTAssertNil(model.zoomed)
        XCTAssertTrue(model.focusedPane === pane)
        XCTAssertEqual(pane.pendingInputBytes, 0)
        model.zoom(pane.id)
        XCTAssertNil(model.zoomed, "The model must reject a no-op zoom even outside menu dispatch")
        model.split(.columns)
        let target = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(delegate.validateMenuItem(zoom))
        XCTAssertTrue(try press(menu, "\r", code: 36, modifiers: [.command, .shift]))
        XCTAssertEqual(model.zoomed, target.id)
        model.closePane(pane.id)
        XCTAssertTrue(delegate.validateMenuItem(zoom), "Restore must remain available if another pane closes while zoomed")
        XCTAssertTrue(try press(menu, "\r", code: 36, modifiers: [.command, .shift]))
        XCTAssertNil(model.zoomed)
        XCTAssertFalse(delegate.validateMenuItem(zoom))
    }

    func testFindShortcutsUseDirectoryFallbackAndNavigateWhenOpen() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        let mounted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            pane.view?.window === window && pane.searchBar?.window === window
        }, object: nil)
        wait(for: [mounted], timeout: 3)
        XCTAssertTrue(try press(menu, "g", code: 5, modifiers: .command))
        XCTAssertFalse(model.showPalette)
        XCTAssertTrue(try press(menu, "G", code: 5, modifiers: [.command, .shift]))
        XCTAssertFalse(pane.searchOpen)
        XCTAssertEqual(model.paletteSubpage, .goToDirectory, "Go to Directory opens as a palette page")
        let initialQuery = model.paletteQuery
        model.paletteQuery = "/private/tmp/"
        XCTAssertTrue(try press(menu, "g", code: 5, modifiers: [.command, .shift]))
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertEqual(model.paletteQuery, initialQuery, "Repeating the shortcut restarts the page")
        model.showPalette = false
        let data = Array("\r\nneedle-old\r\nneedle-new".utf8)
        tc_terminal_write(pane.engine, data, data.count)
        model.find()
        XCTAssertNil(model.pathBrowser)
        pane.updateSearchQuery("needle")
        let scanned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !pane.searchState.busy && pane.searchState.selected == 0
        }, object: nil)
        wait(for: [scanned], timeout: 3)
        XCTAssertEqual(pane.searchState.total, 2)
        XCTAssertEqual(pane.searchState.selected, 0)
        XCTAssertTrue(try press(menu, "g", code: 5, modifiers: .command))
        XCTAssertEqual(pane.searchState.selected, 1)
        XCTAssertTrue(try press(menu, "G", code: 5, modifiers: [.command, .shift]))
        XCTAssertEqual(pane.searchState.selected, 0)
        XCTAssertFalse(model.showPalette, "Open Find takes priority over the directory shortcut")
        model.goToDirectory()
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertTrue(try press(menu, "G", code: 5, modifiers: [.command, .shift]))
        XCTAssertEqual(model.paletteSubpage, .goToDirectory, "The open directory page takes priority over Find behind it")
        XCTAssertEqual(pane.searchState.selected, 0)
        model.showPalette = false
        pane.closeSearch()
        XCTAssertEqual(pane.searchQuery, "")
        XCTAssertTrue(try press(menu, "g", code: 5, modifiers: .command))
        XCTAssertFalse(pane.searchOpen)
    }

    func testPaneCloseControlRejectsLastPaneAndStaleOwnership() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let first = try XCTUnwrap(model.focusedPane)
        XCTAssertFalse(model.canClosePaneControl(first.id))
        model.closePaneFromControl(first.id)
        XCTAssertTrue(model.focusedPane === first)
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(model.canClosePaneControl(first.id))
        XCTAssertTrue(model.canClosePaneControl(second.id))
        model.closePaneFromControl(second.id)
        XCTAssertNil(model.panes[second.id])
        XCTAssertFalse(model.canClosePaneControl(first.id))
        model.closePaneFromControl(first.id)
        XCTAssertTrue(model.focusedPane === first, "A stale enabled control cannot close the surviving terminal")
        model.newTab(cwd: "/tmp")
        model.split(.columns)
        let selected = model.selectedTab
        XCTAssertFalse(model.canClosePaneControl(first.id))
        model.closePaneFromControl(first.id)
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertTrue(model.panes[first.id] === first)
        XCTAssertFalse(model.canClosePaneControl(UUID()))
        model.closeAll()
        XCTAssertFalse(model.canClosePaneControl(first.id))
    }

    func testStaleZoomRequestCannotSelectAnotherTabOrHideTheCurrentPane() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.split(.columns)
        let inactive = try XCTUnwrap(model.focusedPane)
        model.newTab(cwd: "/tmp")
        model.split(.columns)
        let selected = model.selectedTab
        let current = try XCTUnwrap(model.focusedPane)
        model.zoom(inactive.id)
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertTrue(model.focusedPane === current)
        XCTAssertNil(model.zoomed)
        model.zoom(UUID())
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertNil(model.zoomed, "A removed pane must never blank the current workspace")
        model.closeAll()
        model.zoom(current.id)
        XCTAssertNil(model.zoomed)
        XCTAssertTrue(model.panes.isEmpty)
    }

    func testSinglePaneZoomIsAbsentFromPaletteAndSplitPaneZoomCanRestore() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let mounted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.paletteSearchField?.window === window && model.focusedPane?.view?.window === window
        }, object: nil)
        wait(for: [mounted], timeout: 2)
        func submitZoom(shouldRun: Bool) throws {
            model.showPalette = true
            let field = try XCTUnwrap(model.paletteSearchField)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            field.stringValue = "zoom"
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(field.delegate?.control?(field, textView: editor,
                doCommandBy: NSSelectorFromString("insertNewline:")), true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(model.showPalette, !shouldRun)
            if !shouldRun { model.showPalette = false }
        }
        try submitZoom(shouldRun: false)
        XCTAssertNil(model.zoomed)
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        try submitZoom(shouldRun: true)
        XCTAssertEqual(model.zoomed, pane.id)
        try submitZoom(shouldRun: true)
        XCTAssertNil(model.zoomed)
        XCTAssertTrue(model.focusedPane === pane)
    }

    func testCommandNineSelectsLastTabRatherThanNinthTab() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        for _ in 1..<12 { window.model.newTab(cwd: "/tmp") }
        let last = try XCTUnwrap(window.model.tabs.last?.id)
        window.model.selectTab(index: 0)
        XCTAssertTrue(try press(menu, "9", code: 25, modifiers: .command))
        XCTAssertEqual(window.model.selectedTab, last, "the reference app binds Command-9 to index -1, the last tab")
        XCTAssertTrue(try press(menu, "8", code: 28, modifiers: .command))
        XCTAssertEqual(window.model.selectedTab, window.model.tabs[7].id)
    }

    func testCommandPlusAliasesIncreaseFontOnShiftedAndUnshiftedLayouts() throws {
        let saved = UserDefaults.app.object(forKey: "fontSize")
        defer { UserDefaults.app.set(saved, forKey: "fontSize") }
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        window.model.fontSize = 12
        XCTAssertTrue(try press(menu, "+", code: 24, modifiers: [.command, .shift]))
        XCTAssertEqual(window.model.fontSize, 13)
        XCTAssertTrue(try press(menu, "+", code: 24, modifiers: .command))
        XCTAssertEqual(window.model.fontSize, 14)
    }

    func testControlTabAliasesWrapThroughTabs() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        window.model.newTab(cwd: "/tmp")
        window.model.newTab(cwd: "/tmp")
        let first = try XCTUnwrap(window.model.tabs.first?.id)
        let last = try XCTUnwrap(window.model.tabs.last?.id)
        XCTAssertTrue(try press(menu, "\t", code: 48, modifiers: .control))
        XCTAssertEqual(window.model.selectedTab, first)
        // Native Shift-Tab carries NSBackTabCharacter, not an ordinary Tab character.
        XCTAssertTrue(try press(menu, "\u{19}", code: 48, modifiers: [.control, .shift]))
        XCTAssertEqual(window.model.selectedTab, last)
    }

    func testShiftCommandBracketsStillNavigateTabs() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let first = try XCTUnwrap(window.model.selectedTab)
        window.model.newTab(cwd: "/tmp")
        let last = try XCTUnwrap(window.model.selectedTab)
        XCTAssertTrue(try press(menu, "}", code: 30, modifiers: [.command, .shift]))
        XCTAssertEqual(window.model.selectedTab, first)
        XCTAssertTrue(try press(menu, "{", code: 33, modifiers: [.command, .shift]))
        XCTAssertEqual(window.model.selectedTab, last)
    }

    func testCommandBracketsNavigatePanesInBothDirections() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        window.model.split(.columns)
        window.model.split(.rows)
        let order = try XCTUnwrap(window.model.currentTab?.layout.panes)
        window.model.focus(order[0])
        XCTAssertTrue(try press(menu, "]", code: 30, modifiers: .command))
        XCTAssertEqual(window.model.focusedPane?.id, order[1])
        XCTAssertTrue(try press(menu, "[", code: 33, modifiers: .command))
        XCTAssertEqual(window.model.focusedPane?.id, order[0])
        XCTAssertTrue(try press(menu, "[", code: 33, modifiers: .command))
        XCTAssertEqual(window.model.focusedPane?.id, order.last)
    }

    func testCloseTabAndCloseWindowHaveDistinctNativeShortcuts() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close() }
        let closing = try XCTUnwrap(window.model.selectedTab)
        window.model.split(.columns)
        let closedPanes = Array(window.model.panes.values)
        window.model.newTab(cwd: "/tmp")
        let survivor = try XCTUnwrap(window.model.selectedTab)
        window.model.selectTab(closing)
        let onePane = try XCTUnwrap(window.model.focusedPane)
        XCTAssertTrue(try press(menu, "w", code: 13, modifiers: .command))
        XCTAssertFalse(onePane.acceptsInput)
        XCTAssertEqual(window.model.currentTab?.paneIDs.count, 1)
        XCTAssertEqual(window.model.tabs.count, 2)
        XCTAssertTrue(try press(menu, "w", code: 13, modifiers: [.command, .option]))
        XCTAssertEqual(window.model.tabs.map(\.id), [survivor])
        XCTAssertEqual(window.model.panes.count, 1, "Closing a tab must end every pane it owns")
        XCTAssertTrue(closedPanes.allSatisfy { !$0.acceptsInput })
        XCTAssertTrue(try press(menu, "w", code: 13, modifiers: [.command, .shift]))
        XCTAssertTrue(delegate.windows.isEmpty)
        XCTAssertTrue(window.model.panes.isEmpty)
    }

    func testCloseWindowShortcutClosesAPulledOutTabWithItsWindowOnly() throws {
        let (delegate, source, _) = try workspace()
        defer { for window in Array(delegate.windows) { window.close() } }
        let resident = try XCTUnwrap(source.model.focusedPane)
        let tab = try XCTUnwrap(source.model.selectedTab)
        source.model.newTab(cwd: "/tmp")
        source.model.selectTab(tab)
        delegate.moveTabToWindow(nil)
        let detached = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(detached === source)
        delegate.windowContext = { AppWindowContext(key: detached, main: detached, modal: nil) }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: detached.windowNumber, context: nil, characters: "w",
            charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(detached.performKeyEquivalent(with: event))
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertTrue(detached.model.isClosed)
        XCTAssertEqual(source.model.tabs.count, 1)
        XCTAssertFalse(source.model.tabs.contains { $0.id == tab })
        XCTAssertFalse(resident.acceptsInput, "The pulled-out tab closes with its window")
        XCTAssertTrue(source.model.focusedPane?.acceptsInput == true, "The window it came from is untouched")
    }

    func testFourDirectionSplitShortcutsInsertOnRequestedSideAndFocusNewPane() throws {
        for (direction, code) in zip(PaneDirection.allCases, [UInt16(123), 124, 126, 125]) {
            let (delegate, window, menu) = try workspace()
            defer { window.close(); withExtendedLifetime(delegate) {} }
            let original = try XCTUnwrap(window.model.focusedPane?.id)
            XCTAssertTrue(try press(menu, direction.keyEquivalent, code: code, modifiers: [.command, .shift]))
            let added = try XCTUnwrap(window.model.focusedPane?.id)
            XCTAssertNotEqual(added, original)
            guard case .split(_, let axis, _, let first, let second) = window.model.currentTab?.layout else {
                return XCTFail("Missing directional split")
            }
            XCTAssertEqual(axis, direction.axis)
            XCTAssertEqual(first.panes, [direction.insertsBefore ? added : original])
            XCTAssertEqual(second.panes, [direction.insertsBefore ? original : added])
        }
    }

    func testBestFitNativeShortcutUsesOriginalPaneBoundsEvenWhenZoomed() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        window.setContentSize(NSSize(width: 1280, height: 800))
        XCTAssertTrue(try press(menu, "\r", code: 36, modifiers: .command))
        let right = try XCTUnwrap(window.model.focusedPane?.id)
        window.model.zoom(right)
        XCTAssertEqual(window.model.bestFitSplitDirection(), .down)
        XCTAssertTrue(try press(menu, "\r", code: 36, modifiers: .command))
        guard case .split(_, .columns, _, _, .split(_, .rows, _, let top, _)) = window.model.currentTab?.layout else {
            return XCTFail("Best fit must split the original tall right pane down, not use zoomed width")
        }
        XCTAssertEqual(top.panes, [right])
        XCTAssertNil(window.model.zoomed)
    }

    func testDirectionalFocusShortcutsNavigateAndWrapSpatiallyWithoutCreatingPanes() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let topLeft = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        let topRight = try XCTUnwrap(model.focusedPane?.id)
        model.split(.rows)
        let bottomRight = try XCTUnwrap(model.focusedPane?.id)
        model.split(.rows, pane: topLeft)
        let bottomLeft = try XCTUnwrap(model.focusedPane?.id)
        let ids = Set(model.panes.keys)
        let layout = model.currentTab?.layout
        model.focus(topLeft); model.zoom(topLeft)
        for (direction, code, target) in [(PaneDirection.right, UInt16(124), topRight),
            (.down, 125, bottomRight), (.left, 123, bottomLeft), (.up, 126, topLeft), (.up, 126, bottomLeft)] {
            XCTAssertTrue(try press(menu, direction.keyEquivalent, code: code, modifiers: [.command, .option]))
            XCTAssertEqual(model.focusedPane?.id, target)
            XCTAssertNil(model.zoomed)
            XCTAssertEqual(Set(model.panes.keys), ids)
            XCTAssertEqual(model.currentTab?.layout, layout)
        }
    }

    func testBestFitFallsBackToAdmittedAxisAndRejectsWithoutStartingShell() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        window.model.fontSize = 20
        window.setContentSize(NSSize(width: 760, height: 440))
        let model = window.model
        model.split(.columns)
        model.split(.rows)
        XCTAssertFalse(model.canSplit(.columns))
        XCTAssertEqual(model.bestFitSplitDirection(), .down, "The wide but minimum-width leaf must use its feasible row axis")
        model.splitBestFit()
        XCTAssertEqual(model.panes.count, 4)
        XCTAssertNil(model.bestFitSplitDirection())
        let layout = model.currentTab?.layout, focus = model.focusedPane?.id, ids = Set(model.panes.keys)
        model.splitBestFit()
        XCTAssertEqual(model.currentTab?.layout, layout)
        XCTAssertEqual(model.focusedPane?.id, focus)
        XCTAssertEqual(Set(model.panes.keys), ids)
        let item = NSMenuItem(title: "Split Best Fit", action: #selector(AppDelegate.splitBestFit(_:)), keyEquivalent: "\r")
        XCTAssertFalse(delegate.validateMenuItem(item))
    }

    func testDirectionalMovementSwapsLeavesWithoutChangingSplitsOrShellIdentity() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let a = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        let b = try XCTUnwrap(model.focusedPane?.id)
        model.split(.rows)
        let c = try XCTUnwrap(model.focusedPane?.id)
        guard case .split(let column, _, _, _, .split(let row, _, _, _, _)) = model.currentTab?.layout else {
            return XCTFail("Missing T layout")
        }
        model.resizeDivider(column, ratio: 0.31)
        let objects = model.panes
        let left = PaneDirection.left.keyEquivalent
        XCTAssertTrue(try press(menu, left, code: 123, modifiers: [.command, .option, .shift]))
        XCTAssertEqual(model.currentTab?.layout, .split(column, .columns, 0.31,
            .terminal(c), .split(row, .rows, 0.5, .terminal(b), .terminal(a))))
        XCTAssertEqual(model.focusedPane?.id, c)
        XCTAssertTrue(try press(menu, PaneDirection.right.keyEquivalent, code: 124,
                                modifiers: [.command, .option, .shift]))
        XCTAssertEqual(model.currentTab?.layout, .split(column, .columns, 0.31,
            .terminal(b), .split(row, .rows, 0.5, .terminal(c), .terminal(a))))
        for (direction, code, top, bottom) in [(PaneDirection.down, UInt16(125), a, c), (.up, 126, c, a)] {
            XCTAssertTrue(try press(menu, direction.keyEquivalent, code: code, modifiers: [.command, .option, .shift]))
            XCTAssertEqual(model.currentTab?.layout, .split(column, .columns, 0.31,
                .terminal(b), .split(row, .rows, 0.5, .terminal(top), .terminal(bottom))))
            XCTAssertEqual(model.focusedPane?.id, c)
        }
        XCTAssertEqual(Set(model.panes.keys), Set(objects.keys))
        for (id, pane) in objects { XCTAssertTrue(model.panes[id] === pane) }
    }

    func testNativeTabReorderMovesOnePositionAndRetainsSelectionFocusAndZoom() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let a = try XCTUnwrap(model.selectedTab)
        model.newTab(cwd: "/tmp")
        let b = try XCTUnwrap(model.selectedTab)
        model.newTab(cwd: "/tmp")
        let c = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        let focused = try XCTUnwrap(model.focusedPane?.id)
        model.zoom(focused)
        let layouts = Dictionary(uniqueKeysWithValues: model.tabs.map { ($0.id, $0.layout) })
        let objects = model.panes
        XCTAssertTrue(try press(menu, String(UnicodeScalar(NSPageUpFunctionKey)!), code: 116, modifiers: [.control, .shift]))
        XCTAssertEqual(model.tabs.map(\.id), [a, c, b])
        XCTAssertEqual(model.selectedTab, c)
        XCTAssertEqual(model.focusedPane?.id, focused)
        XCTAssertEqual(model.zoomed, focused)
        XCTAssertTrue(try press(menu, String(UnicodeScalar(NSPageDownFunctionKey)!), code: 121, modifiers: [.control, .shift]))
        XCTAssertEqual(model.tabs.map(\.id), [a, b, c])
        XCTAssertEqual(model.selectedTab, c)
        XCTAssertEqual(model.zoomed, focused)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: model.tabs.map { ($0.id, $0.layout) }), layouts)
        for (id, pane) in objects { XCTAssertTrue(model.panes[id] === pane) }
    }

    func testUnavailableMovementAndTabReorderChordsAreConsumedWithoutChangingLayout() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let layout = model.currentTab?.layout
        let tabs = model.tabs.map(\.id)
        for (code, characters, flags) in [(UInt16(123), PaneDirection.left.keyEquivalent, NSEvent.ModifierFlags([.command, .option, .shift])),
            (116, String(UnicodeScalar(NSPageUpFunctionKey)!), [.control, .shift]),
            (121, String(UnicodeScalar(NSPageDownFunctionKey)!), [.control, .shift])] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            XCTAssertTrue(window.performKeyEquivalent(with: event), "Reserved workspace chord must not leak to the terminal")
            XCTAssertEqual(model.currentTab?.layout, layout)
            XCTAssertEqual(model.tabs.map(\.id), tabs)
        }
    }

    func testMovementWhileZoomedDoesNotUnzoomOrFallThroughToDirectionalFocus() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.split(.columns)
        let focused = try XCTUnwrap(model.focusedPane?.id)
        model.zoom(focused)
        let layout = model.currentTab?.layout
        for (direction, code) in zip(PaneDirection.allCases, [UInt16(123), 124, 126, 125]) {
            XCTAssertTrue(try press(menu, direction.keyEquivalent, code: code, modifiers: [.command, .option, .shift]))
            XCTAssertNil(model.paneMovementTarget(direction))
            XCTAssertEqual(model.currentTab?.layout, layout)
            XCTAssertEqual(model.zoomed, focused)
            XCTAssertEqual(model.focusedPane?.id, focused)
            let item = NSMenuItem(title: "Move", action: #selector(AppDelegate.movePaneDirection(_:)), keyEquivalent: "")
            item.tag = try XCTUnwrap(PaneDirection.allCases.firstIndex(of: direction))
            XCTAssertFalse(delegate.validateMenuItem(item))
        }
        XCTAssertTrue(try press(menu, PaneDirection.left.keyEquivalent, code: 123, modifiers: [.command, .option]))
        XCTAssertNil(model.zoomed, "Focus and move are distinct even though AppKit conflates their function keys")
        XCTAssertNotEqual(model.focusedPane?.id, focused)
    }

    func testTabReorderingAtEdgesDoesNotWrapAndInvalidDirectionsAreIgnored() throws {
        let (delegate, window, menu) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.newTab(cwd: "/tmp")
        let order = model.tabs.map(\.id)
        XCTAssertTrue(try press(menu, String(UnicodeScalar(NSPageDownFunctionKey)!), code: 121, modifiers: [.control, .shift]))
        XCTAssertEqual(model.tabs.map(\.id), order)
        XCTAssertFalse(model.canMoveTab(1))
        model.selectTab(index: 0)
        XCTAssertTrue(try press(menu, String(UnicodeScalar(NSPageUpFunctionKey)!), code: 116, modifiers: [.control, .shift]))
        for direction in [Int.min, Int.max, 0, 2, -2] { model.moveTab(direction) }
        XCTAssertEqual(model.tabs.map(\.id), order)
        XCTAssertEqual(model.selectedTab, order[0])
        XCTAssertFalse(model.canMoveTab(-1))
        model.closeAll()
        for direction in PaneDirection.allCases { model.movePane(direction) }
        model.moveTab(1)
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertTrue(model.panes.isEmpty)
    }

    func testLaptopFnArrowPageEventsReorderAndConsumeEdges() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.newTab(cwd: "/tmp")
        let selected = model.selectedTab
        let original = model.tabs.map(\.id)
        func page(_ up: Bool) throws {
            let characters = String(UnicodeScalar(up ? NSPageUpFunctionKey : NSPageDownFunctionKey)!)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.control, .shift, .function, .numericPad], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: up ? 126 : 125))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(model.selectedTab, selected)
        }
        try page(true)
        XCTAssertEqual(model.tabs.map(\.id), Array(original.reversed()))
        try page(true)
        XCTAssertEqual(model.tabs.map(\.id), Array(original.reversed()))
        try page(false)
        XCTAssertEqual(model.tabs.map(\.id), original)
    }

    func testMovedTerminalRemountsWithFocusAndItsNativeFindField() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        let objects = model.panes
        model.movePane(.left)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, pane.id)
        XCTAssertTrue(pane.view?.window === window)
        model.find()
        pane.updateSearchQuery("keep query")
        model.movePane(.right)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.searchOpen)
        XCTAssertEqual(pane.searchQuery, "keep query")
        XCTAssertTrue(window.firstResponder === pane.searchBar?.field.currentEditor())
        for (id, object) in objects { XCTAssertTrue(model.panes[id] === object) }
    }

    func testPaletteMovementAndReorderingUseSameModelAndUnavailableCommandsStayHidden() throws {
        let (delegate, window, _) = try workspace()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let firstTab = try XCTUnwrap(model.selectedTab)
        model.newTab(cwd: "/tmp")
        let selected = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        func submit(_ query: String, shouldRun: Bool = true) throws {
            model.showPalette = true
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let field = try XCTUnwrap(model.paletteSearchField)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            field.stringValue = query
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(field.delegate?.control?(field, textView: editor,
                doCommandBy: NSSelectorFromString("insertNewline:")), true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(model.showPalette, !shouldRun)
            if !shouldRun { model.showPalette = false }
        }
        try submit("move pane left")
        XCTAssertEqual(model.currentTab?.layout.panes.first, pane.id)
        XCTAssertTrue(model.focusedPane === pane)
        try submit("move tab backward")
        XCTAssertEqual(model.tabs.map(\.id), [selected, firstTab])
        XCTAssertEqual(model.selectedTab, selected)
        let layout = model.currentTab?.layout
        model.zoom(pane.id)
        try submit("move pane right", shouldRun: false)
        try submit("move tab backward", shouldRun: false)
        XCTAssertEqual(model.currentTab?.layout, layout)
        XCTAssertEqual(model.zoomed, pane.id)
        XCTAssertEqual(model.tabs.map(\.id), [selected, firstTab])
    }
}
