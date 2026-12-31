import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class AppearanceMenuTests: XCTestCase {
    func testTabStyleMenuAndSidebarVisibilityRespectOwnedWindowAndModalContext() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        let previous = NSApp.mainMenu, previousWindows = NSApp.windowsMenu
        let suite = TestDefaults.name("fugue-tab-style-menu-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let first = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false))
        let second = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false))
        let delegate = AppDelegate(); delegate.windows = [first, second]
        defer {
            first.close(); second.close(); delegate.windows.removeAll(); NSApp.mainMenu = previous; NSApp.windowsMenu = previousWindows
            defaults.removeTestSuite(named: suite)
        }
        delegate.buildMenu(); delegate.windowContext = { AppWindowContext(key: first, main: second, modal: nil) }
        let view = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "View")?.submenu)
        let styles = try XCTUnwrap(view.item(withTitle: "Customize View")?.submenu?.item(withTitle: "Tab Style")?.submenu)
        XCTAssertEqual(styles.items.map(\.title), ["Above", "Left Side", "Right Side"])
        let left = try XCTUnwrap(styles.item(withTitle: "Left Side")), right = try XCTUnwrap(styles.item(withTitle: "Right Side"))
        let sidebar = try XCTUnwrap(view.item(withTitle: "Toggle Sidebar"))
        XCTAssertFalse(delegate.validateMenuItem(sidebar)); XCTAssertTrue(delegate.validateMenuItem(left))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(left.action), to: left.target, from: left))
        XCTAssertEqual(first.model.tabStyle, .left); XCTAssertEqual(second.model.tabStyle, .above)
        XCTAssertTrue(delegate.validateMenuItem(left)); XCTAssertEqual(left.state, .on)
        XCTAssertTrue(delegate.validateMenuItem(sidebar))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(sidebar.action), to: sidebar.target, from: sidebar))
        XCTAssertFalse(first.model.sidebarVisible); XCTAssertEqual(first.model.tabStyle, .left)
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: second) }
        XCTAssertFalse(delegate.validateMenuItem(right))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(right.action), to: right.target, from: right))
        XCTAssertEqual(first.model.tabStyle, .left)
        first.model.closeAll(); delegate.windowContext = { AppWindowContext(key: first, main: first, modal: nil) }
        XCTAssertFalse(delegate.validateMenuItem(left))
        XCTAssertFalse(first.isVisible || second.isVisible)
    }
    func testNativePaneStyleMenuPersistsInOwnedWindowAndRejectsModalOrClosedTargets() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        let oldMenu = NSApp.mainMenu, oldWindowsMenu = NSApp.windowsMenu
        let suite = TestDefaults.name("fugue-pane-style-menu-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let first = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false))
        let second = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: try XCTUnwrap(TestDefaults.suite(suite + "-other")), startShell: false))
        let delegate = AppDelegate(); delegate.windows = [first, second]
        defer {
            first.close(); second.close(); delegate.windows.removeAll()
            NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindowsMenu
            defaults.removeTestSuite(named: suite); defaults.removeTestSuite(named: suite + "-other")
        }
        delegate.buildMenu()
        let view = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "View")?.submenu)
        let menu = try XCTUnwrap(view.item(withTitle: "Customize View")?.submenu?.item(withTitle: "Pane Style")?.submenu)
        XCTAssertEqual(menu.items.map(\.title), ["Comfortable", "Compact"])
        let compact = try XCTUnwrap(menu.item(withTitle: "Compact"))
        delegate.windowContext = { AppWindowContext(key: first, main: second, modal: nil) }
        XCTAssertTrue(delegate.validateMenuItem(compact)); XCTAssertEqual(compact.state, .off)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(compact.action), to: compact.target, from: compact))
        XCTAssertEqual(first.model.paneStyle, .compact); XCTAssertEqual(second.model.paneStyle, .comfortable)
        XCTAssertEqual(defaults.string(forKey: "paneStyle"), "compact")
        XCTAssertTrue(delegate.validateMenuItem(compact)); XCTAssertEqual(compact.state, .on)
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: second) }
        let comfortable = try XCTUnwrap(menu.item(withTitle: "Comfortable"))
        XCTAssertFalse(delegate.validateMenuItem(comfortable))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(comfortable.action), to: comfortable.target, from: comfortable))
        XCTAssertEqual(first.model.paneStyle, .compact)
        first.model.closeAll()
        delegate.windowContext = { AppWindowContext(key: first, main: first, modal: nil) }
        XCTAssertFalse(delegate.validateMenuItem(compact))
        XCTAssertFalse(first.isVisible || second.isVisible)
    }

    func testNativeSchemeMenuFollowsWindowOwnershipAndRejectsModalOrStaleActions() throws {
        _ = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1"
        if background {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else {
                throw NSError(domain: "AppearanceMenuFixture", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Background appearance checks require prohibited activation"])
            }
        }
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        let firstSuite = TestDefaults.name("fugue-appearance-menu-" + UUID().uuidString)
        let secondSuite = TestDefaults.name("fugue-appearance-menu-" + UUID().uuidString)
        let firstDefaults = try XCTUnwrap(TestDefaults.suite(firstSuite))
        let secondDefaults = try XCTUnwrap(TestDefaults.suite(secondSuite))
        let first = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: firstDefaults, startShell: false))
        let second = WorkspaceWindow(model: WorkspaceModel(cwd: "/tmp", defaults: secondDefaults, startShell: false))
        let delegate = AppDelegate()
        delegate.windows = [first, second]
        defer {
            XCTAssertFalse(first.isVisible); XCTAssertFalse(second.isVisible)
            XCTAssertTrue(first.model.panes.isEmpty && second.model.panes.isEmpty, "This fixture must not spawn PTYs")
            if background { XCTAssertFalse(NSApp.isActive) }
            first.close(); second.close(); delegate.windows.removeAll()
            NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu
            firstDefaults.removeTestSuite(named: firstSuite)
            secondDefaults.removeTestSuite(named: secondSuite)
        }
        delegate.buildMenu()
        let view = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "View")?.submenu)
        let customization = try XCTUnwrap(view.item(withTitle: "Customize View")?.submenu)
        let schemes = try XCTUnwrap(customization.item(withTitle: "Color Scheme")?.submenu)
        XCTAssertEqual(schemes.items.filter { !$0.isSeparatorItem }.map(\.title), ["Auto", "Light", "Dark"])
        let auto = try XCTUnwrap(schemes.item(withTitle: "Auto"))
        let light = try XCTUnwrap(schemes.item(withTitle: "Light"))
        let dark = try XCTUnwrap(schemes.item(withTitle: "Dark"))
        func assertSelection(_ selected: NSMenuItem?, enabled: Bool = true) {
            for item in schemes.items {
                XCTAssertEqual(delegate.validateMenuItem(item), enabled)
                XCTAssertEqual(item.state, item === selected ? .on : .off)
            }
        }
        func select(_ item: NSMenuItem) throws {
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        }
        delegate.windowContext = { AppWindowContext(key: first, main: second, modal: nil) }
        assertSelection(auto)
        try select(dark)
        XCTAssertEqual(first.model.colorScheme, .dark)
        XCTAssertEqual(firstDefaults.string(forKey: "colorScheme"), "dark")
        XCTAssertEqual(second.model.colorScheme, .auto)
        XCTAssertFalse(first.model.showSettings)
        assertSelection(dark)

        // A utility window routes through the owned main window, while a key
        // workspace takes precedence even if another was created more recently.
        let utility = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        utility.isReleasedWhenClosed = false
        defer { XCTAssertFalse(utility.isVisible); utility.close() }
        delegate.windowContext = { AppWindowContext(key: utility, main: second, modal: nil) }
        assertSelection(auto)
        try select(light)
        XCTAssertEqual(second.model.colorScheme, .light)
        XCTAssertEqual(first.model.colorScheme, .dark)
        assertSelection(light)

        delegate.windowContext = { AppWindowContext(key: utility, main: first, modal: utility) }
        assertSelection(nil, enabled: false)
        try select(light)
        XCTAssertEqual(first.model.colorScheme, .dark, "A stale enabled menu action cannot change the workspace behind a modal")
        delegate.windowContext = { AppWindowContext(key: nil, main: first, modal: nil) }
        try select(auto)
        XCTAssertEqual(first.model.colorScheme, .auto)
        XCTAssertEqual(firstDefaults.string(forKey: "colorScheme"), "auto")
        assertSelection(auto)

        let invalid = NSMenuItem(title: "Unknown", action: dark.action, keyEquivalent: "")
        invalid.representedObject = "future-scheme"; invalid.target = delegate; invalid.state = .on
        XCTAssertFalse(delegate.validateMenuItem(invalid)); XCTAssertEqual(invalid.state, .off)
        try select(invalid)
        XCTAssertEqual(first.model.colorScheme, .auto)
        first.model.closeAll()
        assertSelection(nil, enabled: false)
        try select(dark)
        XCTAssertEqual(first.model.colorScheme, .auto)
        XCTAssertEqual(second.model.colorScheme, .light)
    }
}
