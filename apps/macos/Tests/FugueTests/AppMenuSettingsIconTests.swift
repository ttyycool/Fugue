import AppKit
import XCTest
@testable import Fugue

/// Fugue › Settings… carries the gear icon on macOS 26, where the menu's other items show icons,
/// and no icon on earlier macOS, where none of them do.
final class AppMenuSettingsIconTests: XCTestCase {
    func testSettingsItemHasTheGearIconOnMacOS26() throws {
        _ = NSApplication.shared
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        defer { NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu }
        let delegate = AppDelegate()
        delegate.buildMenu()
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let settings = try XCTUnwrap(appMenu.items.first { $0.action == #selector(AppDelegate.settings(_:)) })
        XCTAssertEqual(settings.keyEquivalent, ",")
        if #available(macOS 26.0, *) {
            let image = try XCTUnwrap(settings.image, "Settings… needs an icon beside About and Check for Updates")
            let gear = try XCTUnwrap(NSImage(systemSymbolName: AppMenuController.settingsSymbolName, accessibilityDescription: nil))
            XCTAssertEqual(image.tiffRepresentation, gear.tiffRepresentation, "the icon is the gearshape symbol")
            XCTAssertTrue(image.isTemplate, "a symbol image, tinted like the menu's other icons")
        } else {
            XCTAssertNil(settings.image)
        }
        // The neighbours keep whatever the system gives them: no image of our own.
        for selector in [#selector(AppDelegate.aboutFugue(_:)), #selector(AppDelegate.checkForUpdates(_:))] {
            let item = try XCTUnwrap(appMenu.items.first { $0.action == selector })
            XCTAssertNil(item.image, "\(item.title) is drawn by the system")
        }
    }
}
