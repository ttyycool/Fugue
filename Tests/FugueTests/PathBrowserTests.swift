import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PathBrowserTests: XCTestCase {
    private var root: String!
    private var defaults: UserDefaults!
    private var suite: String!
    private var shell: String?
    override func setUpWithError() throws {
        _ = NSApplication.shared
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FuguePaths-" + UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root + "/folder with space", withIntermediateDirectories: true)
        for name in ["hello world's.txt", ".hidden", "folder with space/child.txt"] {
            try Data().write(to: URL(fileURLWithPath: root + "/" + name))
        }
        suite = TestDefaults.name("FuguePathBrowser-" + UUID().uuidString)
        defaults = try XCTUnwrap(TestDefaults.suite(suite))
    }
    override func tearDownWithError() throws {
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        defaults.removeTestSuite(named: suite)
        try FileManager.default.removeItem(atPath: root)
    }
    private func window() -> WorkspaceWindow {
        let window = WorkspaceWindow(directory: root, defaults: defaults)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }
    func testRecentVisibilityUpdatesOpenBrowserWithoutDeletingHistoryOrChangingQuery() throws {
        NSApp.setActivationPolicy(.prohibited)
        let recent = root + "/hello world's.txt"
        LocalPathCatalog.remember(recent, defaults: defaults)
        let window = window(), model = window.model
        defer { window.close() }
        waitUntil { model.focusedPane?.view?.window === window }
        model.insertPath()
        let browser = try XCTUnwrap(model.pathBrowser)
        waitUntil { !browser.loading }
        XCTAssertTrue(browser.entries.contains { $0.path == recent && $0.recent })
        model.localPreferences.showRecentPaths = false
        waitUntil { !browser.loading }
        XCTAssertFalse(browser.entries.contains(where: \.recent))
        let canonicalRecent = URL(fileURLWithPath: recent).resolvingSymlinksInPath().path
        XCTAssertTrue(browser.entries.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == canonicalRecent }, "Normal filesystem entries remain available through the shell's physical directory spelling")
        XCTAssertEqual(LocalPathCatalog.recentPaths(defaults), [recent])
        XCTAssertEqual(browser.field.stringValue, "")
        XCTAssertTrue(model.pathBrowser === browser)
        model.localPreferences.showRecentPaths = true
        waitUntil { !browser.loading }
        XCTAssertTrue(browser.entries.contains { $0.path == recent && $0.recent })
    }
    private func query(_ value: String, browser: TerminalPathBrowser) {
        browser.field.stringValue = value
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.field))
        waitUntil { !browser.loading }
    }
    func testCatalogCurrentDirectoryPrefixHiddenFilesAndInvalidPaths() {
        func entries(_ value: String) -> [PathCandidate] {
            LocalPathCatalog.entries(query: value, base: root, home: "/unrelated-home", recents: [])
        }
        XCTAssertEqual(entries("").map(\.name), ["folder with space", "hello world's.txt"])
        XCTAssertEqual(entries(root + "/").first?.path, root)
        XCTAssertEqual(entries("HELLO").map(\.name), ["hello world's.txt"])
        XCTAssertEqual(entries(".").map(\.name), [".hidden"])
        XCTAssertEqual(entries("folder with space/").map(\.name), ["folder with space", "child.txt"])
        XCTAssertTrue(entries("/missing-fugue-directory-" + UUID().uuidString + "/").isEmpty)
        XCTAssertTrue(entries("bad\npath").isEmpty)
    }
    // Build 1853: Go to Directory is a palette page (chip "Go to Directory", the path in the
    // search field, section "Go to"), not a separate panel.
    private func paletteEditor(_ model: WorkspaceModel, window: NSWindow) throws -> NSTextView {
        waitUntil { model.paletteSearchField?.window === window && model.paletteSearchField?.currentEditor() != nil }
        return try XCTUnwrap(model.paletteSearchField?.currentEditor() as? NSTextView)
    }
    private func type(_ text: String, _ editor: NSTextView) {
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    func testGoToDirectoryOpensNewTabWithoutPastingOrChangingOriginalPane() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        let original = try XCTUnwrap(model.focusedPane)
        waitUntil { original.view?.window === window }
        let count = model.tabs.count
        let pending = original.pendingInputBytes
        model.goToDirectory()
        XCTAssertNil(model.pathBrowser, "Go to Directory no longer opens a separate panel")
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertEqual(model.paletteSubpage?.chip, "Go to Directory")
        XCTAssertTrue(model.paletteQuery.hasSuffix("/"))
        let seeded = model.goToDirectoryEntries
        XCTAssertFalse(seeded.isEmpty)
        XCTAssertTrue(seeded.allSatisfy(\.directory), "Files are not listed")
        XCTAssertEqual(URL(fileURLWithPath: seeded[0].path).resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: root).resolvingSymlinksInPath().path, "The typed folder comes first")
        let editor = try paletteEditor(model, window: window)
        type(root + "/folder", editor)
        XCTAssertEqual(model.goToDirectoryEntries.map(\.name), ["folder with space"])
        // Tab completes the selected folder into the field.
        editor.doCommand(by: NSSelectorFromString("insertTab:"))
        XCTAssertEqual(model.paletteQuery, root + "/folder with space/")
        XCTAssertEqual(editor.string, root + "/folder with space/")
        XCTAssertEqual(model.goToDirectoryEntries.first?.path, root + "/folder with space")
        editor.doCommand(by: NSSelectorFromString("insertNewline:"))
        waitUntil { model.tabs.count == count + 1 }
        XCTAssertFalse(model.showPalette)
        XCTAssertFalse(model.focusedPane === original)
        XCTAssertTrue(model.panes[original.id] === original)
        XCTAssertEqual(original.pendingInputBytes, pending)
        let physicalPath = try XCTUnwrap(realpath(root + "/folder with space", nil))
        defer { free(physicalPath) }
        let expectedDirectory = String(cString: physicalPath)
        waitUntil { model.focusedPane?.currentDirectory() == expectedDirectory }
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testGoToDirectoryEscapeClearsThenDismissesAndRejectsRemovedDirectory() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        waitUntil { model.focusedPane?.view?.window === window }
        model.goToDirectory()
        let editor = try paletteEditor(model, window: window)
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertEqual(model.paletteQuery, "")
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(model.goToDirectoryEntries.allSatisfy(\.directory))
        type(root + "/folder with space/", editor)
        let candidate = try XCTUnwrap(model.goToDirectoryEntries.first)
        let count = model.tabs.count
        try FileManager.default.removeItem(atPath: root + "/folder with space")
        model.submitGoToDirectory(candidate)
        XCTAssertEqual(model.tabs.count, count)
        XCTAssertTrue(model.showPalette)
        type("", editor)
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(model.showPalette)
        XCTAssertNil(model.paletteSubpage)
    }
    func testRepeatedGoToDirectoryRestartsQueryWithoutReachingTheTerminal() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        waitUntil { pane.view?.window === window }
        let tabs = model.tabs.count, pending = pane.pendingInputBytes
        model.goToDirectory()
        let initialQuery = model.paletteQuery
        let editor = try paletteEditor(model, window: window)
        type("zzzz", editor)
        XCTAssertEqual(model.paletteQuery, "zzzz")
        XCTAssertFalse(pane.capture().contains("zzzz"), "Directory query input cannot reach the terminal")
        model.goToDirectory()
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertEqual(model.paletteQuery, initialQuery)
        XCTAssertEqual(editor.string, initialQuery)
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(model.showPalette, "Opened by the shortcut, the page closes instead of returning to the command list")
        XCTAssertEqual(model.tabs.count, tabs)
        XCTAssertEqual(pane.pendingInputBytes, pending)
        XCTAssertTrue(model.focusedPane === pane)
    }
    func testGoToDirectoryFromCommandListReturnsToItOnEscape() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        waitUntil { model.focusedPane?.view?.window === window }
        model.showPalette = true
        let editor = try paletteEditor(model, window: window)
        type("Go to Directory", editor)
        editor.doCommand(by: NSSelectorFromString("insertNewline:"))
        XCTAssertTrue(model.showPalette, "The row opens its page in place")
        XCTAssertEqual(model.paletteSubpage, .goToDirectory)
        XCTAssertTrue(model.paletteQuery.hasSuffix("/"))
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        editor.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertTrue(model.showPalette)
        XCTAssertNil(model.paletteSubpage)
        XCTAssertEqual(model.paletteQuery, "Go to Directory")
    }
    func testGoToDirectoryIsUnavailableAfterClosedWorkspace() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        waitUntil { model.focusedPane?.view?.window === window }
        model.closeAll()
        model.goToDirectory()
        XCTAssertFalse(model.showPalette)
        XCTAssertTrue(model.tabs.isEmpty)
    }
    func testEscapingMatchesObservedSpaceAndQuoteWithoutAddedReturnOrWhitespace() {
        XCTAssertEqual(LocalPathCatalog.escaped("/tmp/hello world's.txt"), "/tmp/hello\\ world\\'s.txt")
        XCTAssertEqual(LocalPathCatalog.escaped("~/folder with space/"), "~/folder\\ with\\ space/")
        XCTAssertEqual(LocalPathCatalog.escaped("~/a^b~c"), "~/a\\^b\\~c")
        XCTAssertEqual(LocalPathCatalog.escaped("~"), "~")
        XCTAssertEqual(LocalPathCatalog.escaped("~other"), "\\~other")
        XCTAssertEqual(LocalPathCatalog.escaped("/tmp/$();&`x`\\file"), "/tmp/\\$\\(\\)\\;\\&\\`x\\`\\\\file")
        XCTAssertNil(LocalPathCatalog.escaped("/tmp/a\u{1b}[31m"))
        XCTAssertNil(LocalPathCatalog.escaped("/tmp/a\nfile"))
        XCTAssertNil(LocalPathCatalog.escaped(""))
    }
    func testCatalogRetainsTypedSymlinkAliasInChildrenAndRecents() throws {
        let alias = root + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: root + "/folder with space")
        let entries = LocalPathCatalog.entries(query: alias + "/", base: root, home: "/unrelated", recents: [])
        XCTAssertEqual(entries.map(\.path), [alias, alias + "/child.txt"])
        XCTAssertEqual(entries.last?.input, alias + "/child.txt")
        LocalPathCatalog.remember(alias + "/child.txt", defaults: defaults)
        let recent = LocalPathCatalog.entries(query: "", base: root, home: "/unrelated", recents: LocalPathCatalog.recentPaths(defaults))
        XCTAssertEqual(recent.first?.path, alias + "/child.txt")
        XCTAssertEqual(recent.first?.recent, true)
    }
    func testTildeResolutionAndRecentPathsAreDeduplicatedBoundedAndValidated() {
        let entries = LocalPathCatalog.entries(query: "~/", base: "/unrelated", home: root, recents: [])
        XCTAssertEqual(entries.first?.input, "~/")
        XCTAssertEqual(entries.last?.input, "~/hello world's.txt")
        defaults.set([root, root, "relative", "/bad\npath"], forKey: LocalPathCatalog.recentKey)
        XCTAssertEqual(LocalPathCatalog.recentPaths(defaults), [root])
        for index in 0..<25 { LocalPathCatalog.remember("/tmp/path-\(index)", defaults: defaults) }
        XCTAssertEqual(LocalPathCatalog.recentPaths(defaults).count, 20)
        LocalPathCatalog.remember("/tmp/path-24", defaults: defaults)
        XCTAssertEqual(LocalPathCatalog.recentPaths(defaults).first, "/tmp/path-24")
        LocalPathCatalog.removeRecent("/tmp/path-24", defaults: defaults)
        XCTAssertFalse(LocalPathCatalog.recentPaths(defaults).contains("/tmp/path-24"))
        defaults.set((0..<30).map { "/tmp/loaded-\($0)" }, forKey: LocalPathCatalog.recentKey)
        XCTAssertEqual(LocalPathCatalog.recentPaths(defaults).count, 20)
    }
    func testAbsoluteQueryUnderHomeDoesNotBecomeTildeOnCompletionOrInsertion() {
        let entries = LocalPathCatalog.entries(query: root + "/hello", base: root, home: root, recents: [])
        XCTAssertEqual(entries.first?.input, root + "/hello world's.txt")
        let recent = LocalPathCatalog.entries(query: "", base: root, home: root, recents: [root + "/hello world's.txt"])
        XCTAssertEqual(recent.first?.input, root + "/hello world's.txt")
        let relative = LocalPathCatalog.entries(query: "hello", base: root, home: root, recents: [])
        XCTAssertEqual(relative.first?.input, "~/hello world's.txt")
    }
    func testNativeFieldFocusTabDirectoryCompletionAndCancelRestoreTerminal() throws {
        let window = window()
        defer { window.close() }
        let pane = try XCTUnwrap(window.model.focusedPane)
        window.model.insertPath()
        let browser = try XCTUnwrap(window.model.pathBrowser)
        XCTAssertTrue(browser.panel.parent === window)
        XCTAssertTrue(browser.panel.firstResponder === browser.field.currentEditor())
        XCTAssertFalse(browser.field.cell?.wraps ?? true)
        XCTAssertTrue(browser.field.cell?.isScrollable == true)
        XCTAssertEqual(browser.field.maximumNumberOfLines, 1)
        waitUntil { !browser.loading }
        XCTAssertEqual(browser.selected?.name, "folder with space")
        let editor = try XCTUnwrap(browser.field.currentEditor() as? NSTextView)
        XCTAssertTrue(browser.control(browser.field, textView: editor, doCommandBy: NSSelectorFromString("insertTab:")))
        waitUntil { !browser.loading }
        XCTAssertEqual(browser.field.stringValue, pane.currentDirectory() + "/folder with space/")
        XCTAssertEqual(browser.entries.map(\.name), ["folder with space", "child.txt"])
        XCTAssertTrue(browser.control(browser.field, textView: editor, doCommandBy: NSSelectorFromString("cancelOperation:")))
        XCTAssertNil(window.model.pathBrowser)
        XCTAssertTrue(window.firstResponder === pane.view)
        XCTAssertNil(browser.panel.parent)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testQueriesReplaceStaleAsyncResultsAndClosingPreventsLateSubmit() throws {
        let window = window()
        defer { window.close() }
        window.model.insertPath()
        let browser = try XCTUnwrap(window.model.pathBrowser)
        browser.field.stringValue = "hello"; browser.reload()
        browser.field.stringValue = "folder"; browser.reload()
        waitUntil { !browser.loading }
        XCTAssertEqual(browser.entries.map(\.name), ["folder with space"])
        var submitted = false
        browser.onInsert = { _ in submitted = true; return true }
        browser.close()
        browser.submit()
        XCTAssertFalse(submitted)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testLongDirectoryCompletionUsesOneScrollableEditorLine() throws {
        let path = root + "/folder with space/" + String(repeating: "long-name-", count: 18)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let window = window()
        defer { window.close() }
        window.model.insertPath()
        let browser = try XCTUnwrap(window.model.pathBrowser)
        query(path + "/", browser: browser)
        browser.complete()
        waitUntil { !browser.loading }
        let editor = try XCTUnwrap(browser.field.currentEditor() as? NSTextView)
        XCTAssertEqual(browser.field.stringValue, path + "/")
        XCTAssertEqual(editor.string, path + "/")
        let container = try XCTUnwrap(editor.textContainer)
        let layout = try XCTUnwrap(editor.layoutManager)
        layout.ensureLayout(for: container)
        var lines = 0
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) {
            _, _, _, _, _ in lines += 1
        }
        XCTAssertEqual(lines, 1, "Long completion must scroll horizontally, not wrap behind a 22-point field")
        XCTAssertGreaterThan(layout.usedRect(for: container).width, browser.field.bounds.width)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).height, browser.field.bounds.height)
        browser.close()
        XCTAssertTrue(window.firstResponder is TerminalView)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testPaletteOpensBrowserAndNativeTableHasUsableRows() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        model.showPalette = true
        let search = try XCTUnwrap(model.paletteSearchField)
        search.stringValue = "Insert path"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(search.delegate?.control?(search, textView: editor, doCommandBy: NSSelectorFromString("insertNewline:")), true)
        waitUntil { model.pathBrowser != nil }
        let browser = try XCTUnwrap(model.pathBrowser)
        waitUntil { !browser.loading }
        XCTAssertFalse(model.showPalette)
        XCTAssertTrue(browser.panel.firstResponder === browser.field.currentEditor())
        browser.panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(browser.table.frame.width, 300)
        XCTAssertGreaterThan(browser.table.tableColumns[0].width, 300)
        XCTAssertNotNil(browser.table.view(atColumn: 0, row: 0, makeIfNecessary: true))
    }
    func testEmptyAndRejectedQueriesCannotInsertOrRememberAndNavigationClamps() throws {
        let window = window()
        defer { window.close() }
        window.model.insertPath()
        let browser = try XCTUnwrap(window.model.pathBrowser)
        waitUntil { !browser.loading }
        browser.move(-100)
        XCTAssertEqual(browser.table.selectedRow, 0)
        browser.move(100)
        XCTAssertEqual(browser.table.selectedRow, browser.entries.count - 1)
        var inserted = false
        browser.onInsert = { _ in inserted = true; return true }
        for value in ["missing-" + UUID().uuidString, "bad\npath", "bad\u{1b}path"] {
            query(value, browser: browser)
            XCTAssertTrue(browser.entries.isEmpty)
            browser.move(1); browser.complete(); browser.submit()
            XCTAssertTrue(browser.isOpen)
            XCTAssertFalse(inserted)
        }
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testRecentRemovalAndRejectedSourceDoNotWriteHistory() throws {
        let path = root + "/hello world's.txt"
        LocalPathCatalog.remember(path, defaults: defaults)
        let window = window()
        defer { window.close() }
        window.model.insertPath()
        let browser = try XCTUnwrap(window.model.pathBrowser)
        waitUntil { !browser.loading }
        XCTAssertTrue(browser.selected?.recent == true)
        XCTAssertTrue(browser.removeSelectedRecent())
        waitUntil { !browser.loading }
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
        XCTAssertFalse(browser.removeSelectedRecent())
        browser.onInsert = { _ in false }
        browser.submit()
        XCTAssertFalse(browser.isOpen)
        XCTAssertNil(window.model.pathBrowser)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testPaneFocusFindAndParentResizeDismissBrowser() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        let original = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        waitUntil { model.canInsertPath }
        model.insertPath()
        let first = try XCTUnwrap(model.pathBrowser)
        model.focus(original.id)
        XCTAssertFalse(first.isOpen)
        XCTAssertNil(model.pathBrowser)
        model.insertPath()
        let second = try XCTUnwrap(model.pathBrowser)
        model.find()
        XCTAssertFalse(second.isOpen)
        XCTAssertTrue(original.searchOpen)
        model.insertPath()
        let third = try XCTUnwrap(model.pathBrowser)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        XCTAssertFalse(third.isOpen)
        XCTAssertNil(model.pathBrowser)
    }
    func testTabSwitchPaneCloseAndApplicationLossDismissWithoutRedirectingInput() throws {
        let window = window()
        defer { window.close() }
        let model = window.model
        model.insertPath()
        let first = try XCTUnwrap(model.pathBrowser)
        model.newTab(cwd: root)
        XCTAssertFalse(first.isOpen)
        XCTAssertNil(model.pathBrowser)
        waitUntil { model.canInsertPath }
        model.insertPath()
        let second = try XCTUnwrap(model.pathBrowser)
        model.closePane()
        XCTAssertFalse(second.isOpen)
        waitUntil { model.canInsertPath }
        model.insertPath()
        let third = try XCTUnwrap(model.pathBrowser)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(third.isOpen)
        XCTAssertNil(model.pathBrowser)
        XCTAssertTrue(LocalPathCatalog.recentPaths(defaults).isEmpty)
    }
    func testPanelFitsScreenAndWindowCloseReleasesItAndEveryPTY() throws {
        let window = window()
        let model = window.model
        model.insertPath()
        let browser = try XCTUnwrap(model.pathBrowser)
        XCTAssertTrue((window.screen?.visibleFrame ?? window.frame).contains(browser.panel.frame))
        let pane = try XCTUnwrap(model.focusedPane)
        window.close()
        XCTAssertFalse(browser.isOpen)
        XCTAssertNil(model.pathBrowser)
        XCTAssertFalse(pane.acceptsInput)
    }
    func testPathMenuAndReservedShortcutRespectOwnedWindowAndModalInput() throws {
        let delegate = AppDelegate()
        let window = window()
        delegate.windows.append(window)
        defer { window.close() }
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        let item = NSMenuItem(title: "Insert Path", action: #selector(AppDelegate.insertPath(_:)), keyEquivalent: "i")
        XCTAssertTrue(delegate.validateMenuItem(item))
        delegate.insertPath(nil)
        let browser = try XCTUnwrap(window.model.pathBrowser)
        delegate.windowContext = { AppWindowContext(key: browser.panel, main: window, modal: nil) }
        delegate.insertPath(nil)
        XCTAssertFalse(browser.isOpen)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "i", charactersIgnoringModifiers: "i",
            isARepeat: false, keyCode: 34))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        XCTAssertNotNil(window.model.pathBrowser)
        window.model.dismissPathBrowser()
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: window) }
        XCTAssertFalse(delegate.validateMenuItem(item))
        delegate.insertPath(nil)
        XCTAssertNil(window.model.pathBrowser)
        window.model.closeAll()
        XCTAssertFalse(window.model.performNavigationKeyEquivalent(event))
    }
    func testPathInsertionSendsExactRawPTYBytesAndCancelsOnlyAdmittedPreedit() throws {
        for bracketed in [false, true] {
            let window = window()
            defer { window.close() }
            let model = window.model
            let pane = try XCTUnwrap(model.focusedPane)
            let view = try XCTUnwrap(pane.view)
            let path = root + "/hello world's.txt"
            let text = try XCTUnwrap(LocalPathCatalog.escaped(path))
            let expected = (bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text) + "END"
            let mode = bracketed ? "h" : "l"
            pane.send(Data("stty raw -echo; printf '\\033[?2004\(mode)\\nPATH_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\nPATH_DONE\\n'; exit\n".utf8))
            waitUntil { pane.capture().contains("\nPATH_READY") }
            view.setMarkedText("uncommitted", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            model.insertPath()
            let browser = try XCTUnwrap(model.pathBrowser)
            query(path, browser: browser)
            browser.submit()
            XCTAssertFalse(view.hasMarkedText())
            pane.send(Data("END".utf8))
            waitUntil { pane.exited != nil }
            let output = (pane.capture().components(separatedBy: "PATH_READY\n").last ?? "").components(separatedBy: "PATH_DONE").first ?? ""
            XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "))
            XCTAssertEqual(LocalPathCatalog.recentPaths(defaults).first, path)
            view.setMarkedText("retain rejected preedit", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(view.sendPastedText(text))
            XCTAssertTrue(view.hasMarkedText())
        }
    }

    func testAbbreviatedCachesHomeAliasResolutionAndPathBrowserReusesCells() throws {
        let symlinkHome = "/tmp/fugue-abbrev-cache-" + String(UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(atPath: symlinkHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: symlinkHome) }
        let canonicalHome = try XCTUnwrap(Darwin.realpath(symlinkHome, nil).map { ptr -> String in
            defer { free(ptr) }
            return String(cString: ptr)
        })

        LocalPathCatalog.resetHomeAliasCacheForTesting()
        for idx in 0..<10 {
            XCTAssertEqual(LocalPathCatalog.abbreviated("/var/log/item-\(idx)", home: symlinkHome), "/var/log/item-\(idx)")
        }
        XCTAssertEqual(LocalPathCatalog.abbreviated(canonicalHome + "/docs", home: symlinkHome), "~/docs")
        XCTAssertEqual(LocalPathCatalog.abbreviated(symlinkHome + "/docs", home: symlinkHome), "~/docs")
        XCTAssertEqual(
            LocalPathCatalog.homeAliasResolutionCountForTesting,
            1,
            "Repeated non-HOME abbreviations must reuse cached home realpath aliases"
        )

        // Preserve Swift canonical Unicode equivalence when home is NFD and path is NFC (equal UTF-8 byte count).
        let nfdHome = "/Users/cafe\u{0301}"
        let nfcPathSlash = "/Users/caf\u{00E9}/"
        let nfcPathChild = "/Users/caf\u{00E9}/projects"
        XCTAssertEqual(nfdHome.utf8.count, nfcPathSlash.utf8.count)
        XCTAssertEqual(LocalPathCatalog.abbreviated(nfcPathSlash, home: nfdHome), "~/")
        XCTAssertEqual(LocalPathCatalog.abbreviated(nfcPathChild, home: nfdHome), "~/projects")
        XCTAssertEqual(LocalPathCatalog.abbreviated("/Users/caf\u{00E9}2/projects", home: nfdHome), "/Users/caf\u{00E9}2/projects")

        // Verify NSTableCellView reuse and toolTip cleanup for non-recent rows.
        let recent = root + "/hello world's.txt"
        LocalPathCatalog.remember(recent, defaults: defaults)
        let window = window()
        defer { window.close() }
        let model = window.model
        waitUntil { model.focusedPane?.view?.window === window }
        model.insertPath()
        let browser = try XCTUnwrap(model.pathBrowser)
        waitUntil { !browser.loading }
        browser.panel.contentView?.layoutSubtreeIfNeeded()

        let recentCell = try XCTUnwrap(browser.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertNotNil(recentCell.identifier)
        XCTAssertNotNil(recentCell.toolTip)

        let nonRecentRow = try XCTUnwrap(browser.entries.firstIndex(where: { !$0.recent }))
        let regularCell = try XCTUnwrap(browser.table.view(atColumn: 0, row: nonRecentRow, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertEqual(regularCell.identifier, recentCell.identifier)
        XCTAssertNil(regularCell.toolTip)
    }

    func testCatalogSupportsMaxResultsCapAndCancellation() throws {
        let manyDir = root + "/many"
        try FileManager.default.createDirectory(atPath: manyDir, withIntermediateDirectories: true)
        for idx in 0..<25 {
            try Data().write(to: URL(fileURLWithPath: manyDir + String(format: "/a-file-%02d.txt", idx)))
        }
        try FileManager.default.createDirectory(atPath: manyDir + "/z-subdir", withIntermediateDirectories: true)

        let capped = LocalPathCatalog.entries(query: "", base: manyDir, home: "/unrelated", recents: [], maxResults: 10)
        XCTAssertEqual(capped.count, 10)

        // Directories-only filtering must happen BEFORE the result cap so files sorting before subdirectories
        // never starve `Go to Directory` results.
        let dirsOnly = LocalPathCatalog.entries(
            query: "",
            base: manyDir,
            home: "/unrelated",
            recents: [],
            directoriesOnly: true,
            maxResults: 10
        )
        XCTAssertEqual(dirsOnly.map(\.name), ["z-subdir"])
        XCTAssertTrue(dirsOnly.allSatisfy(\.directory))

        let cancelled = LocalPathCatalog.entries(query: "", base: manyDir, home: "/unrelated", recents: [], isCancelled: { true })
        XCTAssertTrue(cancelled.isEmpty)
    }

    func testGoToDirectoryFindsSubdirectoriesPastDefault500FileCap() throws {
        let crowded = root + "/crowded"
        try FileManager.default.createDirectory(atPath: crowded, withIntermediateDirectories: true)
        for idx in 0..<510 {
            try Data().write(to: URL(fileURLWithPath: crowded + String(format: "/a-file-%04d.txt", idx)))
        }
        try FileManager.default.createDirectory(atPath: crowded + "/z-target-dir", withIntermediateDirectories: true)

        let entries = LocalPathCatalog.entries(
            query: "",
            base: crowded,
            home: "/unrelated",
            recents: [],
            directoriesOnly: true
        )
        XCTAssertEqual(entries.map(\.name), ["z-target-dir"])
        XCTAssertTrue(entries.allSatisfy(\.directory))
    }
}
