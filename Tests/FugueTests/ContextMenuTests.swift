import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class ContextMenuTests: XCTestCase {
    private func hostedWorkspace(_ body: (WorkspaceWindow) throws -> Void) throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let window = WorkspaceWindow(directory: "/tmp")
        defer {
            window.close()
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        try body(window)
    }
    private func event(_ view: TerminalView, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let cell = view.cellRect(0, 0)
        return try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
            location: view.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil),
            modifierFlags: modifiers, timestamp: 1, windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    func testLocalMenuTargetsItsOwnTerminalAndTracksSelection() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        feed(view, "menu selection")
        let menu = try XCTUnwrap(view.menu(for: event(view)))
        let actions = menu.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(actions.map(\.title), ["Copy", "Paste", "Split Right", "Split Left", "Split Down", "Split Up",
                                             "Float Pane", "Zoom Pane", "Close Pane", "Reset Terminal"])
        XCTAssertEqual(Array(actions.prefix(2)).map(\.keyEquivalent), ["c", "v"])
        XCTAssertFalse(menu.allowsContextMenuPlugIns)
        if #available(macOS 15.2, *) { XCTAssertEqual(menu.writingToolsItemsAutomaticallyInserted, false) }
        for item in actions { XCTAssertTrue(item.target as? TerminalView === view) }
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Copy")).isEnabled)
        view.selectAll(nil)
        let selectedMenu = try XCTUnwrap(view.menu(for: event(view)))
        XCTAssertTrue(try XCTUnwrap(selectedMenu.item(withTitle: "Copy")).isEnabled)
        XCTAssertEqual(view.selectionText(), "menu selection", "Opening the menu must retain the selection")
    }

    func testMouseTrackingKeepsTUIRightClicksUnlessShiftOverrides() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        feed(view, "\u{1b}[?1000h\u{1b}[?1006h")
        XCTAssertNil(view.menu(for: try event(view)))
        XCTAssertNotNil(view.menu(for: try event(view, modifiers: .shift)))
        feed(view, "\u{1b}[?1000l")
        XCTAssertNotNil(view.menu(for: try event(view)))
    }

    func testHeaderResetPreservesActivePaneAndRejectsAnotherTabOrWindowOwner() throws {
        try hostedWorkspace { window in
            let model = window.model
            let target = try XCTUnwrap(model.focusedPane)
            waitUntil { target.view?.window === window }
            model.split(.columns)
            let active = try XCTUnwrap(model.focusedPane)
            waitUntil { active.view?.window === window }
            let targetView = try XCTUnwrap(target.view), activeView = try XCTUnwrap(active.view)
            feed(targetView, "\u{1b}[2J\u{1b}[HHEADER_TARGET")
            feed(activeView, "\u{1b}[2J\u{1b}[HACTIVE_RETAINED")
            model.resetPaneFromControl(target.id)
            XCTAssertFalse(target.capture().contains("HEADER_TARGET"))
            XCTAssertTrue(active.capture().contains("ACTIVE_RETAINED"))
            XCTAssertTrue(model.focusedPane === active)
            XCTAssertTrue(window.firstResponder === activeView)
            XCTAssertTrue(target.view === targetView)
            XCTAssertTrue(target.acceptsInput)
            feed(targetView, "INACTIVE_TARGET")
            let oldTab = try XCTUnwrap(model.selectedTab)
            model.newTab(cwd: "/tmp")
            let count = model.panes.count
            model.resetPaneFromControl(target.id)
            model.splitPaneFromControl(.rows, pane: target.id)
            XCTAssertTrue(target.capture().contains("INACTIVE_TARGET"))
            XCTAssertEqual(model.panes.count, count)
            model.selectTab(oldTab)
            waitUntil { target.view?.window === window }
            let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            defer { other.close() }
            // An old source header must not follow a terminal into a different window.
            let otherView = TerminalView(pane: target)
            other.contentView = otherView
            model.resetPaneFromControl(target.id)
            model.splitPaneFromControl(.columns, pane: target.id)
            XCTAssertTrue(target.capture().contains("INACTIVE_TARGET"))
            XCTAssertEqual(model.panes.count, count)
        }
    }

    func testHeaderSplitRequiresRestoredLayoutWhileKeyboardSplitsRemainAvailable() throws {
        try hostedWorkspace { window in
            let model = window.model
            let original = try XCTUnwrap(model.focusedPane)
            waitUntil { original.view?.window === window }
            model.splitPaneFromControl(.columns, pane: original.id)
            let second = try XCTUnwrap(model.focusedPane)
            XCTAssertNotEqual(original.id, second.id)
            waitUntil { second.view?.window === window }
            model.zoom(second.id)
            let layout = model.currentTab?.layout
            let count = model.panes.count
            model.splitPaneFromControl(.rows, pane: second.id)
            XCTAssertEqual(model.currentTab?.layout, layout)
            XCTAssertEqual(model.panes.count, count)
            XCTAssertEqual(model.zoomed, second.id)
            // The installed menu's header admission is separate from keyboard split semantics.
            model.split(.rows, pane: second.id)
            XCTAssertEqual(model.panes.count, count + 1)
            XCTAssertNil(model.zoomed)
        }
    }

    func testPaneMenuActionsUseTheirPaneAndRejectRetiredTabTargets() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") } }
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let pane = try XCTUnwrap(model.focusedPane)
        let view = try XCTUnwrap(pane.view)
        let menu = try XCTUnwrap(view.menu(for: event(view)))
        func invoke(_ title: String) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        try invoke("Split Left")
        XCTAssertEqual(model.currentTab?.layout.panes.last, pane.id)
        XCTAssertEqual(model.currentTab?.paneIDs.count, 2)
        XCTAssertTrue(pane.view === view)
        try invoke("Float Pane")
        XCTAssertNotNil(model.floatingGroup(for: pane.id))
        try invoke("Zoom Pane")
        XCTAssertEqual(model.zoomed, pane.id)
        model.newTab(cwd: "/tmp")
        let current = model.selectedTab
        let count = model.panes.count
        for title in ["Split Down", "Close Pane", "Reset Terminal"] {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertFalse(view.validateUserInterfaceItem(item))
            try invoke(title)
        }
        XCTAssertEqual(model.selectedTab, current)
        XCTAssertEqual(model.panes.count, count)
        XCTAssertTrue(pane.acceptsInput)
    }

    func testResetMenuClearsStateWithoutReplacingThePTY() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        pane.send(Data("stty -echo; printf '\\033[?1000h\\033[?2004hOLD_RESET_READY'; read answer; printf '\\nAFTER_RESET:%s\\n' \"$answer\"\n".utf8))
        waitUntil(timeout: 30) { tc_terminal_mouse_tracking(pane.engine) && pane.capture().contains("OLD_RESET_READY") }
        pane.openSearch(); pane.updateSearchQuery("OLD_RESET_READY")
        let menu = try XCTUnwrap(view.menu(for: event(view, modifiers: .shift)))
        let reset = try XCTUnwrap(menu.item(withTitle: "Reset Terminal"))
        XCTAssertTrue(reset.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(reset.action), to: reset.target, from: reset))
        XCTAssertFalse(pane.capture().contains("OLD_RESET_READY"))
        XCTAssertFalse(pane.searchOpen)
        XCTAssertEqual(pane.searchQuery, "")
        XCTAssertFalse(tc_terminal_mouse_tracking(pane.engine))
        XCTAssertTrue(pane.acceptsInput)
        XCTAssertTrue(pane.view === view)
        XCTAssertTrue(view.sendPastedText("alive\n"))
        waitUntil(timeout: 30) { pane.capture().contains("AFTER_RESET:alive") }
    }

    func testCopyUsesPrivatePasteboardAndPreservesItWithoutSelection() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane, pasteboard: board)
        board.setString("keep clipboard", forType: .string)
        view.copy(nil)
        XCTAssertEqual(board.string(forType: .string), "keep clipboard")
        feed(view, "\u{1b}[2J\u{1b}[HUnicode: \u{4e2d}\u{6587}\u{1f642}e\u{301}")
        view.selectAll(nil)
        let selected = try XCTUnwrap(view.selectionText())
        view.copy(nil)
        XCTAssertEqual(board.string(forType: .string), selected)
        let menu = try XCTUnwrap(view.menu(for: event(view)))
        let copy = try XCTUnwrap(menu.item(withTitle: "Copy"))
        XCTAssertTrue(copy.isEnabled)
        tc_terminal_selection_clear(pane.engine)
        menu.update()
        XCTAssertFalse(copy.isEnabled, "Existing menu items must revalidate after selection changes")
    }

    func testPasteValidationRejectsMissingTextAndClosedPTYWithoutClearingSelection() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane, pasteboard: board)
        let paste = NSMenuItem(title: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "")
        XCTAssertFalse(view.validateUserInterfaceItem(paste))
        board.setData(Data([0]), forType: .png)
        XCTAssertFalse(view.validateUserInterfaceItem(paste), "An image-only clipboard is not terminal input")
        board.clearContents()
        board.setString("", forType: .string)
        XCTAssertFalse(view.validateUserInterfaceItem(paste))
        board.setString("input", forType: .string)
        XCTAssertTrue(view.validateUserInterfaceItem(paste))
        feed(view, "retained output")
        view.selectAll(nil)
        pane.close()
        XCTAssertFalse(view.validateUserInterfaceItem(paste))
        view.paste(nil)
        XCTAssertEqual(view.selectionText(), "retained output", "Failed paste must not erase a useful selection")
        XCTAssertEqual(board.string(forType: .string), "input")
    }

    func testOpeningMenuFocusesClickedPaneAndCopyDoesNotUseOtherPane() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let firstPane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let secondPane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { firstPane.close(); secondPane.close() }
        let first = TerminalView(pane: firstPane, pasteboard: board)
        let second = TerminalView(pane: secondPane, pasteboard: board)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: window.contentLayoutRect)
        window.contentView = content
        first.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
        second.frame = NSRect(x: 300, y: 0, width: 300, height: 400)
        content.addSubview(first); content.addSubview(second)
        feed(first, "first pane"); feed(second, "second pane")
        first.selectAll(nil); second.selectAll(nil)
        window.makeFirstResponder(second)
        let menu = try XCTUnwrap(first.menu(for: event(first)))
        XCTAssertTrue(window.firstResponder === first)
        let copy = try XCTUnwrap(menu.item(withTitle: "Copy"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertEqual(board.string(forType: .string), "first pane")
        XCTAssertEqual(second.selectionText(), "second pane")
    }

    func testMenuPasteSendsExactBracketedUnicodeBytesThroughRealPTY() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane, pasteboard: board)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let text = "\u{4e2d}\u{6587}\u{1f642}\nsecond"
        let expected = Data("\u{1b}[200~\(text)\u{1b}[201~".utf8)
        board.setString(text, forType: .string)
        pane.send(Data("stty raw -echo; printf '\\033[?2004h\\nPASTE_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nPASTE_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY enables bracketed paste")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nPASTE_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let menu = try XCTUnwrap(view.menu(for: event(view)))
        let paste = try XCTUnwrap(menu.item(withTitle: "Paste"))
        XCTAssertTrue(paste.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(paste.action), to: paste.target, from: paste))
        let exited = expectation(description: "Paste reaches the real program")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "PASTE_READY\n").last ?? "")
            .components(separatedBy: "PASTE_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
        menu.update()
        XCTAssertFalse(paste.isEnabled, "The same menu must disable paste after the shell exits")
        XCTAssertEqual(board.string(forType: .string), text)
    }

    func testDynamicWritingToolsDisableHelperWorksOnMacOS15_2AndLater() {
        let menu = NSMenu(title: "Test")
        guard #available(macOS 15.2, *) else { return }
        XCTAssertEqual(menu.writingToolsItemsAutomaticallyInserted, true)
        menu.disableWritingToolsItemsDynamically()
        XCTAssertEqual(menu.writingToolsItemsAutomaticallyInserted, false)
        #if compiler(>=6.1)
        XCTAssertFalse(menu.automaticallyInsertsWritingToolsItems)
        #endif
    }
}
