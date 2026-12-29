import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Fugue's right-click menus in Chinese: the sidebar's tab, session header and background menus
/// (with Customize View and New Session on Host), the tab bar's, and the terminal's. Every title
/// is translated when Fugue runs in Chinese. Before, these menus were built from bare English
/// titles and only "New Session on Host" went through `L()`, so a Chinese Fugue showed English
/// menus with one Chinese item.
final class ContextMenuLocalizationTests: XCTestCase {
    /// Every title in the menu and its submenus, with the item's path for failure messages.
    private func titles(_ menu: NSMenu, path: String = "") -> [(path: String, title: String)] {
        menu.items.filter { !$0.isSeparatorItem }.flatMap { item -> [(path: String, title: String)] in
            let here = path.isEmpty ? item.title : path + " ▸ " + item.title
            return [(here, item.title)] + (item.submenu.map { titles($0, path: here) } ?? [])
        }
    }

    @MainActor
    func testSidebarAndTerminalMenusAreChineseInAChineseFugue() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-menu-zh-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        _ = try? model.setWorkspaceName("alpha")
        model.newTab()
        model.split(.columns)
        let tab = try XCTUnwrap(model.currentTab)
        XCTAssertEqual(tab.paneIDs.count, 2, "Close Pane is offered from two panes on")
        // A second session here, and one on a remote host: Move Tab to and the host items.
        let beta = model.createSession(name: "beta", startShell: false, select: false)
        let remote = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: model.sessionStore)
        remote.remoteHostID = UUID()
        remote.remoteHostName = "devbox-218"
        _ = try? remote.setWorkspaceName("linux-work")
        defer { beta.closeAll(); remote.closeAll() }

        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let terminal = TerminalView(pane: pane)
        terminal.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        func rightClick(_ view: TerminalView) throws -> NSEvent {
            let cell = view.cellRect(0, 0)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: view.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: view.window?.windowNumber ?? 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }

        let previous = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(previous) }
        let chinese = Localization.shared.chinese
        let translations = Set(chinese.values)
        // Names the user gave, which stay as written.
        let names: Set<String> = ["alpha", "beta", "linux-work", "devbox-218"]

        let menus: [(String, NSMenu)] = [
            ("sidebar tab", WorkspaceContextMenuBuilder.makeTabMenu(model: model, tabID: tab.id, style: .left)),
            ("tab bar tab", WorkspaceContextMenuBuilder.makeTabMenu(model: model, tabID: tab.id, style: .above)),
            ("session header", WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: model)),
            ("remote session header", WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: model, sessionID: remote.controlID)),
            ("sidebar background", WorkspaceContextMenuBuilder.makeSidebarBackgroundMenu(model: model)),
            ("tab bar background", WorkspaceContextMenuBuilder.makeHorizontalTabBarBackgroundMenu(model: model)),
            ("new tab hold", WorkspaceContextMenuBuilder.makeNewTabHoldMenu(model: model)),
            ("chrome button", WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .commandPalette)),
            ("terminal", try XCTUnwrap(terminal.menu(for: rightClick(terminal)))),
        ]
        var seen = 0
        for (name, menu) in menus {
            for (path, title) in titles(menu) {
                seen += 1
                if names.contains(title) { continue }
                // "New Session on <host>": Fugue's translated words before the host's name.
                if let host = title.components(separatedBy: "新建会话于 ").dropFirst().first, names.contains(host) { continue }
                XCTAssertTrue(translations.contains(title), "\(name): “\(path)” is not Chinese")
                XCTAssertNil(chinese[title], "\(name): “\(path)” is an English source string")
            }
        }
        XCTAssertGreaterThan(seen, 60)

        // Spot checks, as a user sees them.
        let tabMenu = menus[0].1
        XCTAssertEqual(tabMenu.items.filter { !$0.isSeparatorItem }.map(\.title).prefix(2), ["重命名标签页…", "静音标签页"])
        XCTAssertNotNil(tabMenu.item(withTitle: "将标签页移到")?.submenu?.item(withTitle: "beta"))
        XCTAssertNotNil(tabMenu.item(withTitle: "关闭窗格"))
        XCTAssertEqual(menus[4].1.items.first?.title, "新建标签页")
        XCTAssertNotNil(menus[3].1.item(withTitle: "新建会话于 devbox-218"))
        // Copy Web Shell Link (shown while Web Shell is on, not here) has its translation too.
        XCTAssertEqual(chinese["Copy Web Shell Link"], "复制 Web Shell 链接")

        // Back in English, the same menus read as before.
        Localization.shared.set(.english)
        XCTAssertEqual(WorkspaceContextMenuBuilder.makeSidebarBackgroundMenu(model: model).items.first?.title, "New Tab")
    }
}
