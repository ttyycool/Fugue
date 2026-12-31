import AppKit
import XCTest
@testable import Fugue

final class WindowRoutingTests: XCTestCase {
    private func windows() throws -> (AppDelegate, WorkspaceWindow, WorkspaceWindow) {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        let first = try XCTUnwrap(delegate.windows.last)
        delegate.newWindow(nil)
        let second = try XCTUnwrap(delegate.windows.last)
        first.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        return (delegate, first, second)
    }

    private func panel() -> (NSPanel, NSTextField) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 20, y: 30, width: 250, height: 24))
        panel.contentView?.addSubview(field)
        return (panel, field)
    }

    func testKeySheetCommandsCannotMutateAnotherWorkspace() throws {
        let (delegate, first, second) = try windows()
        let (sheet, field) = panel()
        defer {
            if sheet.sheetParent === first { first.endSheet(sheet) }
            sheet.orderOut(nil); sheet.close()
            first.close(); second.close()
        }
        first.beginSheet(sheet)
        sheet.makeKeyAndOrderFront(nil)
        sheet.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(sheet.sheetParent === first)
        delegate.windowContext = { AppWindowContext(key: sheet, main: first, modal: nil) }
        let editor = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        editor.insertText("keep dialog input", replacementRange: NSRange(location: NSNotFound, length: 0))
        delegate.find(nil)
        delegate.newTab(nil)
        delegate.closeTab(nil)
        delegate.closeWindow(nil)
        delegate.previousPane(nil)
        assertWorkspaceMenus(delegate, enabled: false)
        XCTAssertFalse(first.model.panes.values.contains { $0.searchOpen })
        XCTAssertFalse(second.model.panes.values.contains { $0.searchOpen },
                       "Find from a modal sheet must not open a field in a different workspace")
        XCTAssertEqual(first.model.tabs.count, 1)
        XCTAssertEqual(second.model.tabs.count, 1, "A modal dialog must not create a tab in the newest background window")
        XCTAssertEqual(delegate.windows.count, 2, "Close shortcuts must not close a workspace behind its sheet")
        XCTAssertTrue(sheet.firstResponder === editor)
        XCTAssertEqual(editor.string, "keep dialog input")
    }

    func testAuxiliaryKeyPanelRoutesToOwnedMainWindowNotCreationOrder() throws {
        let (delegate, first, second) = try windows()
        let (auxiliary, field) = panel()
        defer { auxiliary.close(); first.close(); second.close() }
        auxiliary.makeKeyAndOrderFront(nil)
        auxiliary.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(auxiliary.sheetParent)
        delegate.windowContext = { AppWindowContext(key: auxiliary, main: first, modal: nil) }
        assertWorkspaceMenus(delegate, enabled: true)
        delegate.newTab(nil)
        XCTAssertEqual(first.model.tabs.count, 2, "A modeless utility panel must route to the owning main workspace")
        XCTAssertEqual(second.model.tabs.count, 1, "Window creation order is not menu ownership")
    }

    func testKeyWorkspaceTakesPrecedenceOverDifferentMainWindow() throws {
        let (delegate, first, second) = try windows()
        defer { first.close(); second.close() }
        delegate.windowContext = { AppWindowContext(key: first, main: second, modal: nil) }
        assertWorkspaceMenus(delegate, enabled: true)
        delegate.newTab(nil)
        XCTAssertEqual(first.model.tabs.count, 2)
        XCTAssertEqual(second.model.tabs.count, 1)
    }

    func testMainWorkspaceWithAttachedSheetRejectsCommandsBeforeSheetBecomesKey() throws {
        let (delegate, first, second) = try windows()
        let (sheet, _) = panel()
        defer {
            if sheet.sheetParent === first { first.endSheet(sheet) }
            sheet.close(); first.close(); second.close()
        }
        first.beginSheet(sheet)
        XCTAssertTrue(first.attachedSheet === sheet)
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: nil) }
        assertWorkspaceMenus(delegate, enabled: false)
        delegate.newTab(nil)
        delegate.splitColumns(nil)
        delegate.find(nil)
        delegate.settings(nil)
        XCTAssertEqual(first.model.tabs.count, 1)
        XCTAssertEqual(first.model.panes.count, 1)
        XCTAssertFalse(first.model.showSettings)
        XCTAssertFalse(first.model.panes.values.contains { $0.searchOpen })
        XCTAssertEqual(second.model.tabs.count, 1)
    }

    func testApplicationModalWindowRejectsMainWorkspaceFallback() throws {
        let (delegate, first, second) = try windows()
        let (modal, _) = panel()
        defer { modal.close(); first.close(); second.close() }
        delegate.windowContext = { AppWindowContext(key: modal, main: first, modal: modal) }
        assertWorkspaceMenus(delegate, enabled: false)
        delegate.newTab(nil)
        delegate.find(nil)
        delegate.palette(nil)
        XCTAssertEqual(first.model.tabs.count, 1)
        XCTAssertEqual(second.model.tabs.count, 1)
        XCTAssertFalse(first.model.showPalette)
        XCTAssertFalse(first.model.panes.values.contains { $0.searchOpen })
        XCTAssertFalse(second.model.panes.values.contains { $0.searchOpen })
    }

    func testMissingOrClosedWorkspaceNeverFallsBackToCreationOrder() throws {
        let (delegate, first, second) = try windows()
        let (auxiliary, _) = panel()
        defer { auxiliary.close(); first.close(); second.close() }
        first.close()
        XCTAssertFalse(delegate.windows.contains { $0 === first })
        for context in [AppWindowContext(key: nil, main: nil, modal: nil),
                        AppWindowContext(key: auxiliary, main: nil, modal: nil),
                        AppWindowContext(key: first, main: second, modal: nil)] {
            delegate.windowContext = { context }
            assertWorkspaceMenus(delegate, enabled: false)
            delegate.newTab(nil)
            delegate.find(nil)
            XCTAssertEqual(second.model.tabs.count, 1)
            XCTAssertFalse(second.model.panes.values.contains { $0.searchOpen })
        }
    }

    func testOwnedMainWorkspaceRoutesWhenKeyWindowIsAbsent() throws {
        let (delegate, first, second) = try windows()
        defer { first.close(); second.close() }
        delegate.windowContext = { AppWindowContext(key: nil, main: first, modal: nil) }
        assertWorkspaceMenus(delegate, enabled: true)
        delegate.newTab(nil)
        XCTAssertEqual(first.model.tabs.count, 2)
        XCTAssertEqual(second.model.tabs.count, 1)
    }

    func testClosedModelInAnOwnedWindowRejectsWorkspaceCommands() throws {
        let (delegate, first, second) = try windows()
        defer { first.close(); second.close() }
        first.model.closeAll()
        delegate.windowContext = { AppWindowContext(key: first, main: second, modal: nil) }
        assertWorkspaceMenus(delegate, enabled: false)
        delegate.newTab(nil)
        delegate.closeTab(nil)
        delegate.closeWindow(nil)
        XCTAssertTrue(first.model.tabs.isEmpty)
        XCTAssertEqual(second.model.tabs.count, 1)
    }

    func testMovementAndReorderingTargetOwnedWindowAndRejectModalContext() throws {
        let (delegate, first, second) = try windows()
        let (utility, _) = panel()
        defer { utility.close(); first.close(); second.close() }
        first.model.newTab(cwd: "/tmp")
        first.model.split(.columns)
        let moved = try XCTUnwrap(first.model.focusedPane?.id)
        let selected = first.model.selectedTab
        let move = NSMenuItem(title: "Move Left", action: #selector(AppDelegate.movePaneDirection(_:)), keyEquivalent: "")
        move.tag = 0
        let tab = NSMenuItem(title: "Move Tab Left", action: #selector(AppDelegate.moveTabLeft(_:)), keyEquivalent: "")
        delegate.windowContext = { AppWindowContext(key: utility, main: first, modal: nil) }
        XCTAssertTrue(delegate.validateMenuItem(move))
        XCTAssertTrue(delegate.validateMenuItem(tab))
        delegate.movePaneDirection(move)
        delegate.moveTabLeft(nil)
        XCTAssertEqual(first.model.currentTab?.layout.panes.first, moved)
        XCTAssertEqual(first.model.tabs.first?.id, selected)
        XCTAssertEqual(second.model.tabs.count, 1)
        XCTAssertEqual(second.model.panes.count, 1)
        let layout = first.model.currentTab?.layout
        let order = first.model.tabs.map(\.id)
        delegate.windowContext = { AppWindowContext(key: utility, main: first, modal: utility) }
        XCTAssertFalse(delegate.validateMenuItem(move))
        XCTAssertFalse(delegate.validateMenuItem(tab))
        delegate.movePaneDirection(move)
        delegate.moveTabRight(nil)
        XCTAssertEqual(first.model.currentTab?.layout, layout)
        XCTAssertEqual(first.model.tabs.map(\.id), order)
        XCTAssertEqual(first.model.selectedTab, selected)
    }

    func testFloatMenuTargetsOwnedWindowAndRejectsSheetsAndModalContexts() throws {
        let (delegate, first, second) = try windows()
        let (utility, _) = panel()
        defer { utility.close(); first.close(); second.close() }
        let item = NSMenuItem(title: "Float / Dock Pane", action: #selector(AppDelegate.floatPane(_:)), keyEquivalent: "")
        delegate.windowContext = { AppWindowContext(key: utility, main: first, modal: nil) }
        XCTAssertFalse(delegate.validateMenuItem(item))
        first.model.split(.columns)
        let pane = try XCTUnwrap(first.model.focusedPane)
        XCTAssertTrue(delegate.validateMenuItem(item))
        delegate.floatPane(nil)
        XCTAssertEqual(first.model.currentTab?.floating.first?.layout, .terminal(pane.id))
        XCTAssertTrue(second.model.currentTab?.floating.isEmpty == true)
        delegate.windowContext = { AppWindowContext(key: utility, main: first, modal: utility) }
        XCTAssertFalse(delegate.validateMenuItem(item))
        delegate.floatPane(nil)
        XCTAssertEqual(first.model.currentTab?.floating.count, 1)
        first.beginSheet(utility)
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: nil) }
        XCTAssertFalse(delegate.validateMenuItem(item))
        delegate.floatPane(nil)
        XCTAssertEqual(first.model.currentTab?.floating.count, 1)
        first.endSheet(utility)
        utility.orderOut(nil)
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: nil) }
        delegate.floatPane(nil)
        XCTAssertTrue(first.model.currentTab?.floating.isEmpty == true)
        XCTAssertTrue(first.model.focusedPane === pane)
    }

    private func assertWorkspaceMenus(_ delegate: AppDelegate, enabled: Bool,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let actions = [#selector(AppDelegate.newTab(_:)), #selector(AppDelegate.openFolder(_:)),
                       #selector(AppDelegate.closePane(_:)), #selector(AppDelegate.closeTab(_:)),
                       #selector(AppDelegate.closeWindow(_:)), #selector(AppDelegate.splitColumns(_:)),
                       #selector(AppDelegate.splitRows(_:)),
                       #selector(AppDelegate.splitLeft(_:)), #selector(AppDelegate.splitUp(_:)),
                       #selector(AppDelegate.splitBestFit(_:)), #selector(AppDelegate.balanceSplits(_:)),
                       #selector(AppDelegate.focusPaneDirection(_:)),
                       #selector(AppDelegate.nextPane(_:)), #selector(AppDelegate.previousPane(_:)), #selector(AppDelegate.nextTab(_:)),
                       #selector(AppDelegate.previousTab(_:)), #selector(AppDelegate.chooseTab(_:)),
                       #selector(AppDelegate.find(_:)), #selector(AppDelegate.findOlder(_:)),
                       #selector(AppDelegate.findNewer(_:)), #selector(AppDelegate.scrollTop(_:)),
                       #selector(AppDelegate.scrollBottom(_:)), #selector(AppDelegate.palette(_:)),
                       #selector(AppDelegate.settings(_:)), #selector(AppDelegate.largerFont(_:)),
                       #selector(AppDelegate.smallerFont(_:)), #selector(AppDelegate.resetFont(_:))]
        for action in actions {
            let item = NSMenuItem(title: NSStringFromSelector(action), action: action, keyEquivalent: "")
            item.target = delegate
            XCTAssertEqual(delegate.validateMenuItem(item), enabled, item.title, file: file, line: line)
        }
        let zoom = NSMenuItem(title: "Zoom / Restore Pane", action: #selector(AppDelegate.zoomPane(_:)), keyEquivalent: "")
        XCTAssertFalse(delegate.validateMenuItem(zoom), "These routing fixtures have only one pane", file: file, line: line)
        let newWindow = NSMenuItem(title: "New Window", action: #selector(AppDelegate.newWindow(_:)), keyEquivalent: "n")
        XCTAssertTrue(delegate.validateMenuItem(newWindow), "New Window remains an application-level action", file: file, line: line)
    }

    func testNewWindowCreatesBrandNewIsolatedSessionStoreAndPreservesCrossWindowRouting() throws {
        let (delegate, first, second) = try windows()
        var closedInDefer = false
        defer {
            if !closedInDefer {
                first.close()
                second.close()
            }
        }

        XCTAssertFalse(first.model.sessionStore === second.model.sessionStore,
                       "Each top-level window must own an independent session store like Ghostty")
        XCTAssertEqual(first.model.sessionStore.sessions.map(\.controlID), [first.model.controlID])
        XCTAssertEqual(second.model.sessionStore.sessions.map(\.controlID), [second.model.controlID])
        XCTAssertNotEqual(first.model.workspaceName, second.model.workspaceName,
                          "Auto-generated workspace slugs must remain unique across independent windows")

        let extra = first.model.createSession(name: "WindowOneExtra", cwd: first.model.initialDirectory, select: false)
        let extraTab = try XCTUnwrap(extra.newTab(
            cwd: first.model.initialDirectory,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: "SecondTab",
            focus: false
        ))

        XCTAssertEqual(first.model.sessionStore.sessions.map(\.controlID), [first.model.controlID, extra.controlID])
        XCTAssertEqual(second.model.sessionStore.sessions.map(\.controlID), [second.model.controlID],
                       "Adding a session to window 1 must not mirror into window 2")
        XCTAssertTrue(delegate.allLiveModels.contains { $0.controlID == extra.controlID })
        XCTAssertTrue(delegate.hostWindow(for: extra) === first)

        second.model.selectTabInSession(sessionID: extra.controlID, tabID: extraTab.id)
        XCTAssertTrue(first.model === extra, "Cross-window tab/session selection must activate the owning window's session")
        XCTAssertEqual(extra.selectedTab, extraTab.id)
        XCTAssertTrue(second.model.sessionStore.sessions.map(\.controlID) == [second.model.controlID],
                      "Cross-window routing must not move a session into another window's sidebar store")

        second.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertFalse(first.model.isClosed, "Closing window 2 must not close window 1's active session")
        XCTAssertFalse(extra.isClosed, "Closing window 2 must not close window 1's background sessions")
        XCTAssertTrue(first.model.sessionStore.sessions.contains { $0.controlID == first.model.controlID })
        first.close()
        closedInDefer = true
    }
}
