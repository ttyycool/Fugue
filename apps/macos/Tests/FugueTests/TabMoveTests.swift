import AppKit
import CTerminal
import XCTest
@testable import Fugue

/// A tab moves between sessions with its panes and their running programs. A tab pulled out of its
/// window gets a window and a session of its own; windows never share a session.
final class TabMoveTests: XCTestCase {
    private var shell: String?
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        let drained = expectation(description: "Tab move fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
                for window in NSApp.windows.compactMap({ $0 as? WorkspaceWindow }) where !window.model.isClosed {
                    window.contentView?.needsLayout = true; window.contentView?.layoutSubtreeIfNeeded()
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    private func workspace() throws -> (AppDelegate, WorkspaceWindow) {
        let delegate = AppDelegate()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { delegate.debugExecutionMode = .background }
        delegate.newWindow(nil)
        let source = try XCTUnwrap(delegate.windows.first)
        delegate.windowContext = { AppWindowContext(key: source, main: source, modal: nil) }
        waitUntil { source.model.focusedPane?.view?.window === source }
        return (delegate, source)
    }
    private func close(_ delegate: AppDelegate) {
        for window in Array(delegate.windows) { window.close() }
    }
    /// A window with a second tab selected, and that tab pulled out into a window of its own.
    private func pulledOut(prepare: (WorkspaceModel) -> Void = { _ in }) throws -> (AppDelegate, WorkspaceWindow, WorkspaceWindow, UUID) {
        let (delegate, source) = try workspace()
        XCTAssertNotNil(source.model.newTab(cwd: "/tmp"))
        waitUntil { source.model.focusedPane?.view?.window === source }
        prepare(source.model)
        let tab = try XCTUnwrap(source.model.selectedTab)
        delegate.windowContext = { AppWindowContext(key: source, main: source, modal: nil) }
        delegate.moveTabToWindow(nil)
        let destination = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(destination === source)
        waitUntil { destination.model.focusedPane?.view?.window === destination }
        return (delegate, source, destination, tab)
    }

    func testMovingATabToAnotherSessionCarriesItsPanesAndLeavesTheSource() throws {
        let (delegate, window) = try workspace()
        defer { close(delegate) }
        let source = window.model
        let kept = try XCTUnwrap(source.currentTab)
        let pane = try XCTUnwrap(source.newTab())
        let moved = try XCTUnwrap(source.currentTab)
        XCTAssertNotEqual(kept.id, moved.id)
        source.toggleTabMuted(moved.id)
        let other = source.createSession(name: "Other", startShell: true, select: false)
        let first = try XCTUnwrap(other.tabs.first)

        XCTAssertTrue(source.moveTab(moved.id, to: other, at: 0))

        XCTAssertEqual(source.tabs.map(\.id), [kept.id])
        XCTAssertEqual(source.selectedTab, kept.id)
        XCTAssertNil(source.panes[pane.id])
        XCTAssertEqual(other.tabs.map(\.id), [moved.id, first.id])
        XCTAssertEqual(other.selectedTab, moved.id)
        XCTAssertTrue(other.panes[pane.id] === pane, "The same terminal moves; nothing is restarted")
        XCTAssertFalse(pane.isClosed)
        XCTAssertTrue(other.isTabMuted(moved.id))
        XCTAssertFalse(source.isTabMuted(moved.id))

        // The pane now answers to its new session.
        other.closeTab(moved.id)
        XCTAssertTrue(pane.isClosed)
        XCTAssertFalse(source.isClosed)
    }

    func testMovingTheLastTabClosesTheEmptiedSession() throws {
        let (delegate, window) = try workspace()
        defer { close(delegate) }
        let first = window.model
        let other = first.createSession(name: "Other", startShell: true, select: true)
        waitUntil { window.model === other }
        let tab = try XCTUnwrap(other.currentTab)
        let pane = try XCTUnwrap(other.focusedPane)

        XCTAssertTrue(other.moveTab(tab.id, to: first))

        XCTAssertTrue(other.isClosed)
        XCTAssertTrue(window.model === first, "The window shows a session that is left")
        XCTAssertEqual(first.tabs.last?.id, tab.id)
        XCTAssertFalse(pane.isClosed)
        XCTAssertFalse(first.moveTab(tab.id, to: first), "A tab does not move into its own session")
        XCTAssertFalse(first.moveTab(UUID(), to: other), "Nor into a closed one")
    }

    func testATabPulledOutGetsAWindowAndASessionOfItsOwn() throws {
        let (delegate, source) = try workspace()
        defer { close(delegate) }
        try source.model.setWorkspaceName("origin")
        let kept = try XCTUnwrap(source.model.currentTab)
        let pane = try XCTUnwrap(source.model.newTab())
        let moved = try XCTUnwrap(source.model.currentTab)

        delegate.moveTabToWindow(nil)

        XCTAssertEqual(delegate.windows.count, 2)
        let destination = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(destination === source)
        XCTAssertFalse(destination.model.sessionStore === source.model.sessionStore, "Windows do not share sessions")
        XCTAssertEqual(destination.model.sessionStore.sessions.count, 1)
        XCTAssertEqual(destination.model.workspaceName, "origin")
        XCTAssertEqual(destination.model.tabs.map(\.id), [moved.id])
        XCTAssertTrue(destination.model.panes[pane.id] === pane)
        XCTAssertEqual(source.model.tabs.map(\.id), [kept.id], "The source keeps no placeholder")
        XCTAssertEqual(source.model.sessionStore.sessions.count, 1)
        waitUntil { pane.view?.window === destination }

        // Closing the new window ends its terminals; nothing returns to the source.
        destination.close()
        XCTAssertTrue(pane.isClosed)
        XCTAssertEqual(source.model.tabs.map(\.id), [kept.id])
        XCTAssertFalse(source.model.isClosed)
    }

    func testTheOnlyTabOfAWindowCannotBePulledOut() throws {
        let (delegate, source) = try workspace()
        defer { close(delegate) }
        XCTAssertFalse(source.model.canPresentTab, "That would only reopen the same window")
        delegate.moveTabToWindow(nil)
        XCTAssertEqual(delegate.windows.count, 1)

        // With another session in the window, a session's only tab can leave: the session closes.
        let other = source.model.createSession(name: "Other", startShell: true, select: true)
        waitUntil { source.model === other }
        XCTAssertTrue(other.canPresentTab)
        delegate.moveTabToWindow(nil)
        XCTAssertEqual(delegate.windows.count, 2)
        XCTAssertTrue(other.isClosed)
        XCTAssertEqual(delegate.windows.last?.model.workspaceName, "Other")
    }

    func testAPulledOutTabKeepsItsTerminalAndClosesWithItsWindow() throws {
        var original: TerminalPane?, engine: OpaquePointer?
        let (delegate, source, destination, tab) = try pulledOut { model in
            original = model.focusedPane; engine = original?.engine
            let bytes = Array("\u{1b}[?25lMOVE_SENTINEL".utf8)
            tc_terminal_write(engine, bytes, bytes.count)
        }
        defer { close(delegate) }
        let pane = try XCTUnwrap(original)
        XCTAssertTrue(destination.model.focusedPane === pane)
        XCTAssertEqual(destination.model.currentTab?.id, tab)
        XCTAssertEqual(pane.engine, engine)
        XCTAssertTrue(pane.acceptsInput)
        XCTAssertTrue(pane.capture().contains("MOVE_SENTINEL"))
        XCTAssertFalse(source.model.tabs.contains { $0.id == tab })
        XCTAssertTrue(source.model.focusedPane?.view?.window === source)

        destination.close()
        XCTAssertFalse(pane.acceptsInput)
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertEqual(source.model.tabs.count, 1)
        XCTAssertTrue(source.model.focusedPane?.acceptsInput == true)
    }

    func testSplitsAndFloatingLayersMoveWithTheTab() throws {
        var docked: TerminalPane?, floating: TerminalPane?
        let (delegate, source, destination, _) = try pulledOut { model in
            docked = model.focusedPane
            model.split(.columns)
            floating = model.focusedPane
            model.toggleFloating()
        }
        defer { close(delegate) }
        let first = try XCTUnwrap(docked), second = try XCTUnwrap(floating)
        XCTAssertEqual(Set(destination.model.currentTab?.paneIDs ?? []), [first.id, second.id])
        XCTAssertEqual(destination.model.currentTab?.floating.count, 1)
        destination.model.split(.down)
        let added = try XCTUnwrap(destination.model.focusedPane)
        XCTAssertTrue([first, second, added].allSatisfy(\.acceptsInput))
        XCTAssertTrue([first, second, added].allSatisfy { source.model.panes[$0.id] == nil })

        // A pane moved to a tab of its own stays in the window it is in.
        destination.model.movePaneToNewTab()
        XCTAssertEqual(destination.model.tabs.count, 2)
        XCTAssertEqual(source.model.tabs.count, 1)
    }

    func testClosingTheWindowItCameFromLeavesThePulledOutTabRunning() throws {
        let (delegate, source, destination, _) = try pulledOut()
        defer { close(delegate) }
        let pane = try XCTUnwrap(destination.model.focusedPane)
        source.close()
        XCTAssertTrue(source.model.isClosed)
        XCTAssertFalse(destination.model.isClosed)
        XCTAssertTrue(pane.acceptsInput)
        XCTAssertEqual(delegate.windows.count, 1)
    }

    func testClosingTheMovedTabClosesItsWindowOnly() throws {
        let (delegate, source, destination, tab) = try pulledOut()
        defer { close(delegate) }
        let moved = try XCTUnwrap(destination.model.focusedPane)
        let survivor = try XCTUnwrap(source.model.focusedPane)
        source.model.closeTab(tab)
        XCTAssertTrue(moved.acceptsInput, "The tab is no longer the old window's to close")
        destination.model.closeTab(tab)
        XCTAssertFalse(moved.acceptsInput)
        XCTAssertTrue(destination.model.isClosed)
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertTrue(survivor.acceptsInput)
    }

    func testModalAndRepeatedRequestsDoNotCreateExtraWindows() throws {
        let (delegate, source) = try workspace()
        defer { close(delegate) }
        XCTAssertNotNil(source.model.newTab(cwd: "/tmp"))
        source.model.showSettings = true
        delegate.moveTabToWindow(nil)
        XCTAssertEqual(delegate.windows.count, 1)
        source.model.showSettings = false
        waitUntil { source.attachedSheet == nil }
        delegate.moveTabToWindow(nil)
        XCTAssertEqual(delegate.windows.count, 2)
        let destination = try XCTUnwrap(delegate.windows.last)
        // Each window is down to its only tab.
        source.model.presentTab()
        destination.model.presentTab()
        XCTAssertEqual(delegate.windows.count, 2)
    }

    func testTheOldWindowsViewCannotPasteComposeOrResizeTheMovedTerminal() throws {
        var retiredView: TerminalView?, original: TerminalPane?
        let (delegate, _, destination, _) = try pulledOut { model in
            original = model.focusedPane; retiredView = original?.view
        }
        defer { close(delegate) }
        let pane = try XCTUnwrap(original), retired = try XCTUnwrap(retiredView)
        XCTAssertFalse(pane.view === retired)
        XCTAssertFalse(retired.restoreOwnedPresentation(), "The old window cannot reclaim the moved terminal")
        XCTAssertFalse(retired.sendPastedText("STALE_INPUT"))
        retired.setMarkedText("stale", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(retired.hasMarkedText())
        var before = TCScrollbar(), after = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &before))
        retired.setFrameSize(NSSize(width: 180, height: 100))
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &after))
        XCTAssertEqual(before.visible, after.visible)
        XCTAssertTrue(pane.view?.window === destination)
    }

    func testAPulledOutWindowIsSavedAsAWindowOfItsOwn() throws {
        let (delegate, source, destination, _) = try pulledOut()
        defer { close(delegate) }
        try source.model.setWorkspaceName("origin")
        let snapshot = delegate.sessionRestoreSnapshot()
        XCTAssertEqual(snapshot.windows.count, 2)
        XCTAssertEqual(snapshot.windows.map { $0.sessions.map(\.tabs.count) }.sorted { $0.count < $1.count }, [[1], [1]])
        XCTAssertEqual(Set(snapshot.windows.flatMap { $0.sessions.map(\.name) }), ["origin", destination.model.workspaceName])
    }

    func testATabCanMoveToANewSessionOrToASessionOfAnotherWindow() throws {
        let (delegate, window) = try workspace()
        defer { close(delegate) }
        let source = window.model
        let kept = try XCTUnwrap(source.currentTab)
        let pane = try XCTUnwrap(source.newTab(cwd: "/tmp"))
        let moved = try XCTUnwrap(source.currentTab)
        XCTAssertTrue(source.tabMoveDestinations.here.isEmpty)

        // A new session of the same window, shown at once.
        let created = try XCTUnwrap(source.moveTabToNewSession(moved.id))
        XCTAssertTrue(window.model === created)
        XCTAssertEqual(created.tabs.map(\.id), [moved.id])
        XCTAssertEqual(source.tabs.map(\.id), [kept.id])
        XCTAssertTrue(source.tabMoveDestinations.here.contains { $0 === created })
        XCTAssertNil(source.moveTabToNewSession(kept.id), "A session's only tab would only rename the session")

        // A session of another window.
        delegate.newWindow(nil)
        let other = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(other === window)
        XCTAssertTrue(created.tabMoveDestinations.elsewhere.contains { $0 === other.model })
        XCTAssertFalse(created.tabMoveDestinations.here.contains { $0 === other.model })
        XCTAssertTrue(created.moveTab(moved.id, to: other.model))
        XCTAssertTrue(created.isClosed, "Its last tab left")
        XCTAssertTrue(window.model === source)
        XCTAssertEqual(other.model.tabs.last?.id, moved.id)
        XCTAssertTrue(other.model.panes[pane.id] === pane)
        waitUntil { pane.view?.window === other }
        XCTAssertTrue(pane.acceptsInput)
    }
}
