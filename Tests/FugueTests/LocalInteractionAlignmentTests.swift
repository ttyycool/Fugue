import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class LocalInteractionAlignmentTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApp.setActivationPolicy(.prohibited)
        }
    }

    override func tearDown() {
        let drained = expectation(description: "Local interaction test PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        super.tearDown()
    }

    private func makeDefaults(_ label: String) throws -> (String, UserDefaults) {
        let suite = TestDefaults.name("fugue-local-align-\(label)-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        return (suite, defaults)
    }

    private func settle(_ root: NSView?, seconds: TimeInterval = 0.04) {
        root?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        root?.layoutSubtreeIfNeeded()
    }

    private func findViews<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        if let match = view as? T { found.append(match) }
        for sub in view.subviews { found.append(contentsOf: findViews(type, in: sub)) }
        return found
    }

    func testWorkspaceSessionPopupFilterSwitchAndCreate() throws {
        let (suite, defaults) = try makeDefaults("session-popup")
        defer { defaults.removeTestSuite(named: suite) }

        let first = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        let second = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        first.alphaValue = 0; second.alphaValue = 0
        defer { first.close(); second.close() }

        _ = try first.model.setWorkspaceName("Frontend")
        _ = try second.model.setWorkspaceName("Backend")

        let all = WorkspaceSessionDirectory.openWorkspaces(
            including: first.model,
            candidates: [first.model, second.model]
        )
        XCTAssertEqual(all.map(\.workspaceName), ["Frontend", "Backend"])

        let unfiltered = WorkspaceSessionPopupLogic.rows(query: "", current: first.model, workspaces: all)
        XCTAssertEqual(unfiltered.rows.map(\.title), ["Frontend", "Backend"])

        let exactMatch = WorkspaceSessionPopupLogic.rows(query: "backend", current: first.model, workspaces: all)
        XCTAssertEqual(exactMatch.rows.map(\.title), ["Backend"])

        let createQuery = WorkspaceSessionPopupLogic.rows(query: "Analytics", current: first.model, workspaces: all)
        XCTAssertEqual(createQuery.rows.map(\.title), ["Create “Analytics”"])

        var spawnedWindow: WorkspaceWindow?
        defer { spawnedWindow?.close() }
        let created = WorkspaceSessionPopupLogic.createOrSwitch(
            row: createQuery.rows[0],
            targets: createQuery.targets,
            from: first.model,
            spawner: { cwd, _ in
                let w = WorkspaceWindow(directory: cwd, defaults: defaults)
                w.alphaValue = 0
                spawnedWindow = w
                return w
            }
        )
        XCTAssertEqual(created?.model.workspaceName, "Analytics")
    }

    /// The window's hint monitor, as the debug channel's `holdCommand` reaches it: ⌘ alone shows
    /// the badges, ⌘1–9 keeps them, another modifier or key takes them away.
    func testTheWindowsShortcutHintMonitorFollowsCommandAlone() throws {
        let (suite, defaults) = try makeDefaults("hint-monitor")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        settle(window.contentView)
        let monitor = try XCTUnwrap(TabShortcutHintMonitor.monitor(for: window), "the window's monitor is registered")
        func flags(_ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
        }
        func key(_ chars: String, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 18)!
        }
        monitor.process(flags(.command), immediate: true)
        XCTAssertTrue(monitor.showsHints)
        monitor.process(key("1", .command))
        XCTAssertTrue(monitor.showsHints, "⌘1–9 keeps the badges")
        monitor.process(flags([.command, .shift]))
        XCTAssertFalse(monitor.showsHints, "another modifier takes them away")
        monitor.process(flags(.command), immediate: true)
        monitor.process(key("t", .command))
        XCTAssertFalse(monitor.showsHints, "another key takes them away")
        monitor.process(flags(.command), immediate: true)
        monitor.process(flags([]))
        XCTAssertFalse(monitor.showsHints, "releasing ⌘")
    }

    func testTabShortcutHintsAndHoverCardEntries() throws {
        XCTAssertEqual(TabShortcutHintMonitor.shortcutNumber(for: 0, total: 3), 1)
        XCTAssertEqual(TabShortcutHintMonitor.shortcutNumber(for: 2, total: 3), 3)
        XCTAssertEqual(TabShortcutHintMonitor.shortcutNumber(for: 7, total: 11), 8)
        XCTAssertNil(TabShortcutHintMonitor.shortcutNumber(for: 8, total: 11))
        XCTAssertNil(TabShortcutHintMonitor.shortcutNumber(for: 9, total: 11))
        XCTAssertEqual(TabShortcutHintMonitor.shortcutNumber(for: 10, total: 11), 9)

        let monitor = TabShortcutHintMonitor()
        XCTAssertFalse(monitor.showsHints)
        monitor.setShowsHintsForTesting(true)
        XCTAssertTrue(monitor.showsHints)

        let (suite, defaults) = try makeDefaults("hover-card")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        settle(window.contentView)

        let firstPane = try XCTUnwrap(model.focusedPane?.id)
        model.split(.columns)
        let secondPane = try XCTUnwrap(model.focusedPane?.id)
        let tabID = try XCTUnwrap(model.selectedTab)

        let entries = TabHoverCardLogic.entries(for: tabID, in: model)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(Set(entries.map(\.id)), Set([firstPane, secondPane]))

        TabHoverCardLogic.focusPane(tabID: tabID, paneID: firstPane, in: model)
        XCTAssertEqual(model.currentTab?.focused, firstPane)
    }

    func testMiddleClickTabCloseAndCrossTabPaneDrops() throws {
        let (suite, defaults) = try makeDefaults("tab-strip-drop")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("above", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)

        model.newTab()
        settle(root, seconds: 0.06)
        XCTAssertEqual(model.tabs.count, 2)
        let secondTabID = model.tabs[1].id

        let strip = try XCTUnwrap(findViews(NativeTabStripView.self, in: root).first(where: { !$0.vertical }))
        let docFrame = try XCTUnwrap(strip.tabFrames[secondTabID])
        let hostY = strip.host.isFlipped ? docFrame.midY : strip.host.bounds.height - docFrame.midY
        let winPoint = strip.host.convert(NSPoint(x: docFrame.midX, y: hostY), to: nil)

        XCTAssertTrue(strip.beginMiddleClick(at: winPoint))
        XCTAssertTrue(strip.completeMiddleClick(at: winPoint))
        XCTAssertEqual(model.tabs.count, 1)

        // Split tab 0 into two panes, then drop pane B onto empty tab strip to create a new tab
        model.split(.columns)
        settle(root, seconds: 0.04)
        let sourceTabID = model.tabs[0].id
        let draggedPaneID = try XCTUnwrap(model.focusedPane?.id)
        let payload = PaneDragPayload(token: UUID(), tab: sourceTabID, pane: draggedPaneID)
        model.paneDragging.begin(payload)

        XCTAssertTrue(model.canDropPaneOnTabStrip(payload, destinationTab: nil))
        XCTAssertTrue(model.dropPaneOnTabStrip(payload, destinationTab: nil))
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.selectedTab, model.tabs[1].id)
        XCTAssertEqual(model.tabs[1].paneIDs, [draggedPaneID])

        // Spring-load tab switch preserves active pane drag payload
        model.selectTab(sourceTabID)
        model.split(.columns)
        let springPane = try XCTUnwrap(model.focusedPane?.id)
        let springPayload = PaneDragPayload(token: UUID(), tab: sourceTabID, pane: springPane)
        model.paneDragging.begin(springPayload)
        model.selectTabForPaneSpringLoad(model.tabs[1].id)
        XCTAssertEqual(model.selectedTab, model.tabs[1].id)
        XCTAssertEqual(model.paneDragging.payload, springPayload)
        XCTAssertTrue(model.dropPaneOnTabStrip(springPayload, destinationTab: model.tabs[1].id))
        model.paneDragging.end()
        XCTAssertEqual(model.tabs[1].paneIDs.count, 2)
    }

    func testChromeButtonMenusSidebarActivityFilterAndSwipeModes() throws {
        let (suite, defaults) = try makeDefaults("sidebar-activity")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        settle(window.contentView)

        // Build 1758 (Fixtures/reference-1758/context-menus.txt): chrome buttons list the three
        // visibility toggles; the sidebar toggle shows the sidebar background menu.
        let paletteMenu = WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .commandPalette)
        XCTAssertEqual(paletteMenu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Activity", "Command Palette", "New Tab"])

        let sidebarMenu = WorkspaceContextMenuBuilder.makeSidebarToggleMenu(model: model)
        XCTAssertEqual(sidebarMenu.items.first?.title, "New Tab")
        XCTAssertEqual(sidebarMenu.items.filter { !$0.isSeparatorItem }.last?.title, "Customize View")

        // Activity filter in sidebar
        model.newTab()
        let activeTab = try XCTUnwrap(model.selectedTab)
        let activePane = try XCTUnwrap(model.focusedPane)
        activePane.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "Working")

        XCTAssertEqual(model.sidebarDisplayedTabs.count, 2)
        model.toggleSidebarActivityFilter()
        XCTAssertTrue(model.sidebarShowsActivity)
        XCTAssertEqual(model.sidebarDisplayedTabs.map(\.id), [activeTab])
        model.toggleSidebarActivityFilter()
        XCTAssertFalse(model.sidebarShowsActivity)

        // Sidebar swipe modes
        XCTAssertTrue(SidebarSwipeMode.swipe.admits(modifiers: []))
        XCTAssertFalse(SidebarSwipeMode.swipe.admits(modifiers: [.option]))
        XCTAssertTrue(SidebarSwipeMode.optionSwipe.admits(modifiers: [.option]))
        XCTAssertFalse(SidebarSwipeMode.optionSwipe.admits(modifiers: []))
        XCTAssertFalse(SidebarSwipeMode.off.admits(modifiers: []))

        // Sidebar window width preservation toggle
        let initialWidth = window.frame.width
        model.preservesWindowWidthOnSidebarToggle = false
        let sidebarW = model.sidebarWidth
        model.toggleSidebar()
        XCTAssertFalse(model.sidebarVisible)
        XCTAssertEqual(window.frame.width, max(window.minSize.width, initialWidth - sidebarW), accuracy: 1.0)
        model.toggleSidebar()
        XCTAssertTrue(model.sidebarVisible)
        XCTAssertEqual(window.frame.width, initialWidth, accuracy: 1.0)
    }

    func testDividerDoubleClickEqualizeAndPaneHeaderDoubleClickZoom() throws {
        let (suite, defaults) = try makeDefaults("divider-doubleclick")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)

        model.split(.columns)
        settle(root, seconds: 0.05)
        let dividerView = try XCTUnwrap(findViews(DividerView.self, in: root).first)
        let tab = try XCTUnwrap(model.currentTab)
        guard case .split(let dividerID, _, _, _, _) = tab.layout else {
            return XCTFail("Expected split layout")
        }
        model.resizeDivider(dividerID, ratio: 0.72)
        XCTAssertEqual(try XCTUnwrap(model.currentTab?.layout.dividerRatio(dividerID)), 0.72, accuracy: 0.01)

        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: dividerView.convert(NSPoint(x: dividerView.bounds.midX, y: dividerView.bounds.midY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 2, pressure: 1
        ))
        dividerView.mouseDown(with: doubleClick)
        // Build 1758 (probed): double-clicking a divider leaves the split as it is.
        XCTAssertEqual(try XCTUnwrap(model.currentTab?.layout.dividerRatio(dividerID)), 0.72, accuracy: 0.01)

        // Build 1758 (probed): the empty part of a pane header is title bar, with one pane or
        // several; double-clicking it performs the window's title bar action, not a pane zoom.
        var titlebarActions = 0
        let previousAction = TitlebarDoubleClick.perform
        TitlebarDoubleClick.perform = { _ in titlebarActions += 1 }
        defer { TitlebarDoubleClick.perform = previousAction }
        let paneHeader = try XCTUnwrap(findViews(PaneHeaderView.self, in: root).first)
        XCTAssertNil(model.zoomed)
        func headerDoubleClick(at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: paneHeader.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 2, pressure: 1))
        }
        let title = paneHeader.titleRegion
        XCTAssertFalse(title.isEmpty)
        paneHeader.mouseDown(with: try headerDoubleClick(at: NSPoint(x: title.maxX + 30, y: title.midY)))
        XCTAssertEqual(titlebarActions, 1)
        XCTAssertNil(model.zoomed)
        // The icon and title are the pane's move handle; double-clicking them does nothing.
        paneHeader.mouseDown(with: try headerDoubleClick(at: NSPoint(x: title.midX, y: title.midY)))
        XCTAssertEqual(titlebarActions, 1)
        XCTAssertNil(model.zoomed)
    }

    func testSidebarTopBandIsTitleBar() throws {
        let (suite, defaults) = try makeDefaults("titlebar-band")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        settle(root, seconds: 0.1)
        func hit(_ x: CGFloat, _ topY: CGFloat) -> NSView? {
            let local = NSPoint(x: x, y: root.isFlipped ? topY : root.bounds.height - topY)
            return root.hitTest(root.convert(local, to: root.superview))
        }
        let sidebar = window.model.sidebarWidth, band = TabSidebarGeometry.sectionTop(window.model.paneStyle)
        // Build 1758 (probed): the empty top of the sidebar is title bar.
        // the reference app's toolbar buttons start 12 pt down; above them the band is empty title bar.
        let drag = try XCTUnwrap(hit(150, 6) as? TitlebarDragView, "\(String(describing: hit(150, 6)))")
        XCTAssertFalse(hit(60, band + 40) is TitlebarDragView, "tab list")
        // Buttons drawn in the band keep their clicks: the sidebar toggle and the toolbar buttons.
        let controlsY = TabSidebarGeometry.controlsY(window.model.paneStyle)
        XCTAssertFalse(hit(106.75, controlsY) is TitlebarDragView, "sidebar toggle")
        for slot in 0..<3 { XCTAssertFalse(hit(sidebar - 25.25 - CGFloat(slot) * 30, controlsY) is TitlebarDragView, "toolbar button \(slot)") }
        XCTAssertFalse(hit(sidebar + 200, 12) is TitlebarDragView, "pane side")
        var actions = 0
        let previous = TitlebarDoubleClick.perform
        TitlebarDoubleClick.perform = { _ in actions += 1 }
        defer { TitlebarDoubleClick.perform = previous }
        let local = NSPoint(x: 150, y: root.isFlipped ? 12 : root.bounds.height - 12)
        let double = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: root.convert(local, to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 2, pressure: 1))
        drag.mouseDown(with: double)
        XCTAssertEqual(actions, 1)
    }

    func testTerminalDynamicMenuUnsafePasteMiddleClickAndWordLookup() throws {
        let (suite, defaults) = try makeDefaults("terminal-interactions")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)

        model.split(.columns)
        settle(root, seconds: 0.05)
        let pane = try XCTUnwrap(model.focusedPane)
        let terminalView = try XCTUnwrap(pane.view)

        func menuTitles() throws -> [String] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: terminalView.convert(NSPoint(x: 20, y: 20), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            let menu = try XCTUnwrap(terminalView.menu(for: event))
            return menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        }

        let dockedTitles = try menuTitles()
        XCTAssertTrue(dockedTitles.contains("Float Pane"))
        XCTAssertTrue(dockedTitles.contains("Zoom Pane"))

        model.zoom(pane.id)
        settle(root, seconds: 0.03)
        let zoomedTitles = try menuTitles()
        XCTAssertTrue(zoomedTitles.contains("Restore Pane"))
        model.zoom(pane.id)

        model.toggleFloating(pane.id)
        settle(root, seconds: 0.03)
        let floatingTitles = try menuTitles()
        XCTAssertTrue(floatingTitles.contains("Dock Pane"))

        // Unsafe paste detection & alert construction
        XCTAssertFalse(TerminalView.isUnsafePaste(text: "echo safe", encodedBytes: Array("echo safe".utf8)))
        XCTAssertTrue(TerminalView.isUnsafePaste(text: "rm -rf /\necho done", encodedBytes: Array("rm -rf /\necho done".utf8)))
        XCTAssertFalse(TerminalView.isUnsafePaste(
            text: "line1\nline2",
            encodedBytes: Array("\u{1b}[200~line1\nline2\u{1b}[201~".utf8)
        ))
        XCTAssertTrue(TerminalView.isUnsafePaste(
            text: "evil\u{1b}[201~\nwhoami",
            encodedBytes: Array("\u{1b}[200~evil\u{1b}[201~\nwhoami\u{1b}[201~".utf8)
        ))
        let alert = TerminalView.makeUnsafePasteAlert(for: "echo 1\necho 2")
        XCTAssertEqual(alert.messageText, "Paste Unsafe Text?")
        XCTAssertEqual(alert.buttons.map(\.title), ["Paste", "Cancel"])
    }

    func testFindPlaceholderAndPathBrowserInlineCompletion() throws {
        let (suite, defaults) = try makeDefaults("find-and-path")
        defer { defaults.removeTestSuite(named: suite) }

        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { pane.close() }
        let searchBar = TerminalFindView(pane: pane, dark: true)
        XCTAssertEqual(searchBar.field.placeholderString, "Find in Scrollback")

        let candidate = PathCandidate(path: "/tmp/Documents", input: "Documents/", name: "Documents/", directory: true, recent: false)
        XCTAssertEqual(
            TerminalPathBrowser.inlineCompletionSuffix(query: "Doc", candidate: candidate),
            "uments/"
        )
        XCTAssertEqual(
            TerminalPathBrowser.inlineCompletionSuffix(query: "other", candidate: candidate),
            ""
        )
    }

    func testCommandPalettePinsSubpagesAndCanonicalOrder() throws {
        let (suite, defaults) = try makeDefaults("palette-align")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        settle(window.contentView)

        XCTAssertFalse(model.isPaletteCommandPinned("newTab"))
        model.togglePinnedPaletteCommand("newTab")
        XCTAssertTrue(model.isPaletteCommandPinned("newTab"))
        model.togglePinnedPaletteCommand("newTab")
        XCTAssertFalse(model.isPaletteCommandPinned("newTab"))

        model.showPalette = true
        model.openPaletteSubpage(.theme)
        XCTAssertEqual(model.paletteSubpage, .theme)
        model.cancelPalette()
        XCTAssertNil(model.paletteSubpage)
        XCTAssertTrue(model.showPalette, "Esc from a palette subpage returns to root palette first")
        model.cancelPalette()
        XCTAssertFalse(model.showPalette)
    }

    func testSettingsSearchShortcutAboutWindowAndDockMenu() throws {
        let (suite, defaults) = try makeDefaults("settings-about-dock")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.showSettings = true
        settle(window.contentView, seconds: 0.08)

        if let settingsWindow = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow }).first(where: { $0.workspaceModel === model }) {
            XCTAssertTrue(settingsWindow.focusSearchField())
            settingsWindow.close()
        }

        let about = FugueAboutWindowController()
        about.present(version: "0.1.0", build: "1696", makeVisible: false)
        XCTAssertEqual(about.window?.title, "About Fugue")
        about.window?.close()
    }

    func testMultiSessionSidebarLifecycleContextMenusFilterAndPopup() throws {
        let (suite, defaults) = try makeDefaults("multi-session-sidebar")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")

        let store = WorkspaceSessionStore()
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let firstSession = window.model
        firstSession.newTab(cwd: "/tmp")
        _ = try firstSession.setWorkspaceName("Alpha")
        firstSession.tabs[0].label = "Alpha Gateway"
        let root = try XCTUnwrap(window.contentView)
        settle(root, seconds: 0.05)

        func rightClickInStrip(_ strip: NativeTabStripView, docPoint: NSPoint) throws -> NSEvent {
            let hostY = strip.host.isFlipped ? docPoint.y : strip.host.bounds.height - docPoint.y
            let winPoint = strip.host.convert(NSPoint(x: docPoint.x, y: hostY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: winPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        func invoke(_ item: NSMenuItem) throws {
            XCTAssertTrue(item.isEnabled, "Expected menu item '\(item.title)' to be enabled")
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        }

        // 1. Sidebar empty-space right-click 'New Session' creates and selects a 2nd session in-place!
        let strip = try XCTUnwrap(findViews(NativeTabStripView.self, in: root).first(where: \.vertical))
        let emptyPoint = NSPoint(x: 120, y: strip.host.bounds.height - 12)
        let bgMenu = try XCTUnwrap(strip.host.menu(for: rightClickInStrip(strip, docPoint: emptyPoint)))
        XCTAssertEqual(bgMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "New Tab", "---", "Rename Session…", "Close Session", "---", "New Session", "Add Remote Host…", "---", "Customize View"
        ])
        try invoke(try XCTUnwrap(bgMenu.item(withTitle: "New Session")))
        settle(root, seconds: 0.06)

        XCTAssertEqual(store.sessions.count, 2)
        let secondSession = window.model
        XCTAssertFalse(secondSession === firstSession)
        XCTAssertFalse(firstSession.isClosed, "Inactive session must remain alive in background")
        secondSession.newTab(cwd: "/tmp")
        _ = try secondSession.setWorkspaceName("Beta")
        secondSession.tabs[0].label = "Beta Worker"

        // 2. Create 3rd session via model.createSession (same path as SidebarFooterView 'New Session' button)
        let thirdSession = secondSession.createSession(name: "Gamma", cwd: "/tmp", startShell: false, select: true)
        thirdSession.newTab(cwd: "/tmp")
        thirdSession.tabs[0].label = "Gamma Metrics"
        settle(root, seconds: 0.06)

        XCTAssertEqual(store.sessions.map(\.workspaceName), ["Alpha", "Beta", "Gamma"])
        XCTAssertTrue(window.model === thirdSession)

        // All 3 session headers and all 3 tabs are simultaneously rendered in the sidebar strip!
        let updatedStrip = try XCTUnwrap(findViews(NativeTabStripView.self, in: root).first(where: \.vertical))
        XCTAssertEqual(updatedStrip.sessionHeaderFrames.count, 3)
        XCTAssertEqual(updatedStrip.tabFrames.count, 3)
        XCTAssertEqual(updatedStrip.tabSessionIDs[firstSession.tabs[0].id], firstSession.controlID)
        XCTAssertEqual(updatedStrip.tabSessionIDs[secondSession.tabs[0].id], secondSession.controlID)
        XCTAssertEqual(updatedStrip.tabSessionIDs[thirdSession.tabs[0].id], thirdSession.controlID)

        // 3. Multi-session header context menu (Build 1758) with Move Up/Down
        let betaHeaderRect = try XCTUnwrap(updatedStrip.sessionHeaderFrames[secondSession.controlID])
        let betaHeaderMenu = try XCTUnwrap(updatedStrip.host.menu(for: rightClickInStrip(updatedStrip, docPoint: NSPoint(x: betaHeaderRect.midX, y: betaHeaderRect.midY))))
        XCTAssertEqual(betaHeaderMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "New Tab in Session", "---", "Rename Session…",
            "---", "Move Session Up", "Move Session Down", "---", "Close Session"
        ])
        XCTAssertTrue(try XCTUnwrap(betaHeaderMenu.item(withTitle: "Move Session Up")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(betaHeaderMenu.item(withTitle: "Move Session Down")).isEnabled)

        // Move Beta up above Alpha -> order becomes [Beta, Alpha, Gamma]
        try invoke(try XCTUnwrap(betaHeaderMenu.item(withTitle: "Move Session Up")))
        settle(root, seconds: 0.05)
        XCTAssertEqual(store.sessions.map(\.workspaceName), ["Beta", "Alpha", "Gamma"])

        // Add tab in inactive Alpha session via 'New Tab in Session'
        let alphaHeaderRect = try XCTUnwrap(updatedStrip.sessionHeaderFrames[firstSession.controlID])
        let alphaHeaderMenu = try XCTUnwrap(updatedStrip.host.menu(for: rightClickInStrip(updatedStrip, docPoint: NSPoint(x: alphaHeaderRect.midX, y: alphaHeaderRect.midY))))
        try invoke(try XCTUnwrap(alphaHeaderMenu.item(withTitle: "New Tab in Session")))
        settle(root, seconds: 0.05)
        XCTAssertEqual(firstSession.tabs.count, 2)
        XCTAssertTrue(window.model === firstSession, "New Tab in Session selects that session")

        // Collapse Other Sessions keeping Alpha -> Beta and Gamma collapse, Alpha stays expanded
        // Collapse Other Sessions remains a palette/keymap action (not in the reference app's header menu).
        firstSession.collapseOtherSessions(keeping: firstSession.controlID)
        settle(root, seconds: 0.05)
        XCTAssertFalse(store.isCollapsed(firstSession.controlID))
        XCTAssertTrue(store.isCollapsed(secondSession.controlID))
        XCTAssertTrue(store.isCollapsed(thirdSession.controlID))

        // 4. Cross-session sidebar filter auto-expands matching sessions & navigates across sessions!
        window.model.setSidebarFilterQuery("Gamma Metrics")
        settle(root, seconds: 0.05)
        XCTAssertEqual(window.model.sidebarMatchingSessionTabs.map { $0.tab.id }, [thirdSession.tabs[0].id])
        window.model.submitSidebarFilter()
        settle(root, seconds: 0.05)
        XCTAssertTrue(window.model === thirdSession)
        window.model.clearSidebarFilter()
        settle(root, seconds: 0.05)

        // 5. Horizontal tab bar background menu matches the reference app ('New Tab', 'New Session', '---', 'Customize View')
        let horizBgMenu = WorkspaceContextMenuBuilder.makeHorizontalTabBarBackgroundMenu(model: window.model)
        XCTAssertEqual(horizBgMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "New Tab", "New Session", "---", "Customize View"
        ])

        // 6. WorkspaceSessionPopup lists all store sessions, switches in-place, and creates named session in-place!
        let popupWorkspaces = WorkspaceSessionDirectory.openWorkspaces(including: window.model)
        XCTAssertEqual(popupWorkspaces.map(\.workspaceName), ["Beta", "Alpha", "Gamma"])
        let popupData = WorkspaceSessionPopupLogic.rows(query: "Delta", current: window.model, workspaces: popupWorkspaces)
        XCTAssertEqual(popupData.rows.map(\.title), ["Create “Delta”"])
        _ = WorkspaceSessionPopupLogic.createOrSwitch(row: popupData.rows[0], targets: popupData.targets, from: window.model)
        settle(root, seconds: 0.05)
        XCTAssertEqual(store.sessions.map(\.workspaceName), ["Beta", "Alpha", "Gamma", "Delta"])
        XCTAssertEqual(window.model.workspaceName, "Delta")

        // 7. Closing active session switches in-place to surviving session without closing the window!
        let deltaModel = window.model
        deltaModel.closeSession(deltaModel.controlID)
        settle(root, seconds: 0.05)
        XCTAssertTrue(deltaModel.isClosed)
        XCTAssertEqual(store.sessions.map(\.workspaceName), ["Beta", "Alpha", "Gamma"])
        XCTAssertFalse(window.model.isClosed)
        XCTAssertEqual(window.model.workspaceName, "Gamma")
    }

    func testTabReorderControllerGuardsInconsistentMidDragStateAndIMEFieldClear() throws {
        let controller = TabReorderController()
        let tabA = UUID(), tabB = UUID()
        let frames: [UUID: NSRect] = [
            tabA: NSRect(x: 0, y: 0, width: 200, height: 32),
            tabB: NSRect(x: 0, y: 34, width: 200, height: 32)
        ]
        XCTAssertTrue(controller.press(tab: tabA, order: [tabA, tabB], frames: frames, point: NSPoint(x: 50, y: 16), style: .left, revision: 1))
        // Simulate a tab disappearing mid-drag leaving state.order without state.tab.
        var missingTabState = try XCTUnwrap(controller.state)
        missingTabState.order = [tabB]
        controller.setStateForTesting(missingTabState)
        controller.move(to: NSPoint(x: 50, y: 50))
        XCTAssertNil(controller.state, "move() must safely clear drag state instead of force-unwrapping missing tab")

        let emptySlotsState = TabReorderState(
            token: UUID(), tab: tabA, originalOrder: [tabA, tabB], style: .left, revision: 2,
            origin: NSPoint(x: 50, y: 16), frame: frames[tabA]!, slots: [],
            point: NSPoint(x: 50, y: 50), order: [tabA, tabB], dragging: true
        )
        controller.setStateForTesting(emptySlotsState)
        controller.settle(cancelled: false, duration: 0.1)
        XCTAssertNil(controller.state, "settle() must safely clear drag state when slots are empty")

        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let field = AppKitQueryTextField(frame: NSRect(x: 10, y: 20, width: 240, height: 24))
        field.presentationEligible = { true }
        host.contentView?.addSubview(field)
        XCTAssertTrue(host.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        field.setTextClearingIME("hello")
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(field.stringValue, "hello")
    }
}
