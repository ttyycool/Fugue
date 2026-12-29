import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Dock icon must not flash at launch: Default — Dynamic keeps the bundle icon, whose
/// Assets.car (from Resources/AppIcon.icon) carries light and dark artwork, and Bright or
/// Twilight is written onto the bundle as its Finder icon.
final class AppIconLaunchTests: XCTestCase {
    func testDynamicKeepsBundleIconAndFixedChoicesReplaceIt() {
        XCTAssertNil(AppIconController.runtimeIcon(for: .dynamic))
        XCTAssertNotNil(AppIconController.runtimeIcon(for: .bright))
        XCTAssertNotNil(AppIconController.runtimeIcon(for: .twilight))
    }

    /// The Dock shows the bundle icon before the app runs, so a fixed choice is written onto the
    /// bundle and Default removes it; nothing is written when the bundle already matches.
    func testFixedChoicesAreWrittenOntoTheBundleOnlyWhenItDiffers() {
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .twilight, recorded: nil, present: false), .some(.twilight))
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .twilight, recorded: .twilight, present: true), .none)
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .twilight, recorded: .twilight, present: false), .some(.twilight), "a rebuild stripped it")
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .bright, recorded: .twilight, present: true), .some(.bright))
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .dynamic, recorded: .twilight, present: true), .some(nil))
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .dynamic, recorded: nil, present: false), .none)
        XCTAssertEqual(AppIconController.bundleIconUpdate(for: .dynamic, recorded: nil, present: true), .some(nil))
    }

    func testIconDocumentShowsTwilightInDarkAppearance() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let icon = root.appendingPathComponent("Resources/AppIcon.icon")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: icon.appendingPathComponent("icon.json"))) as? [String: Any])
        let layer = try XCTUnwrap(((json["groups"] as? [[String: Any]])?.first?["layers"] as? [[String: Any]])?.first)
        // `image-name` and `image-name-specializations` are mutually exclusive in Icon Composer:
        // keeping `image-name` causes `actool` to silently ignore the dark specialization.
        XCTAssertNil(layer["image-name"], "image-name must be omitted so actool honors image-name-specializations")
        let specs = try XCTUnwrap(layer["image-name-specializations"] as? [[String: String]])
        let light = try XCTUnwrap(specs.first { $0["appearance"] == nil })
        let dark = try XCTUnwrap(specs.first { $0["appearance"] == "dark" })
        XCTAssertEqual(light["value"], "Bright.jpg")
        XCTAssertEqual(dark["value"], "Twilight.jpg")
        let position = try XCTUnwrap(layer["position"] as? [String: Any])
        XCTAssertEqual((position["scale"] as? NSNumber)?.doubleValue ?? 0, 2.0, accuracy: 0.001)
        for name in ["Bright.jpg", "Twilight.jpg"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: icon.appendingPathComponent("Assets/" + name).path), name)
        }
    }

    /// The server's menu bar icon is the "Fugue Server" helper's alone: this app puts none in the
    /// menu bar, and "Menu bar only" only hides the Dock icon while no window is open.
    func testAppVisibilityNoLongerPutsAServerIconInTheMenuBar() throws {
        XCTAssertTrue(AppIconVisibility.menuBar.hidesDockIconWithoutWindows)
        XCTAssertFalse(AppIconVisibility.dock.hidesDockIconWithoutWindows)
        XCTAssertFalse(AppIconVisibility.dockAndMenuBar.hidesDockIconWithoutWindows)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Sources/Fugue"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        for file in sources {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("NSStatusBar.system"), "\(file.lastPathComponent) adds a menu bar item")
        }
    }

    /// What the status menu offered stays reachable from the app's menus: the helper's Server
    /// Settings window and this Mac's pairing QR code (Settings › Remote Hosts).
    @MainActor
    func testWindowMenuOpensServerSettingsAndPairing() throws {
        let suite = TestDefaults.name("fugue-server-menu-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        _ = NSApplication.shared
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        defer { defaults.removeTestSuite(named: suite); NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu }
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.buildMenu()
        let items = (NSApp.mainMenu?.items ?? []).flatMap { $0.submenu?.items ?? [] }
        let settings = try XCTUnwrap(items.first { $0.action == #selector(AppDelegate.openServerSettings(_:)) })
        XCTAssertTrue(settings.target === delegate)
        let pairing = try XCTUnwrap(items.first { $0.action == #selector(AppDelegate.pairMobileDevice(_:)) })
        XCTAssertTrue(pairing.target === delegate)
        XCTAssertNil(items.first { $0.identifier?.rawValue == "copyEndpoint:" })
    }

    func testCanMutateBundleIconRejectsReadOnlyAndTeamSignedBundles() {
        XCTAssertTrue(AppIconController.canMutateBundleIcon(
            at: "/tmp/DevBuild.app",
            isWritable: { _ in true },
            teamIdentifier: { _ in nil }
        ))
        XCTAssertTrue(AppIconController.canMutateBundleIcon(
            at: "/tmp/AdHocBuild.app",
            isWritable: { _ in true },
            teamIdentifier: { _ in "" }
        ))
        XCTAssertFalse(AppIconController.canMutateBundleIcon(
            at: "/Applications/Fugue.app",
            isWritable: { _ in false },
            teamIdentifier: { _ in nil }
        ))
        XCTAssertFalse(AppIconController.canMutateBundleIcon(
            at: "/Applications/Fugue.app",
            isWritable: { _ in true },
            teamIdentifier: { _ in "TEAM123456" }
        ))
    }

    func testAppIconChoiceCachesLoadedImages() throws {
        XCTAssertNil(AppIconChoice.dynamic.image)
        let brightFirst = try XCTUnwrap(AppIconChoice.bright.image)
        let brightSecond = try XCTUnwrap(AppIconChoice.bright.image)
        XCTAssertTrue(brightFirst === brightSecond)
        let twilightFirst = try XCTUnwrap(AppIconChoice.twilight.image)
        let twilightSecond = try XCTUnwrap(AppIconChoice.twilight.image)
        XCTAssertTrue(twilightFirst === twilightSecond)
        // Verify HEIC AppIcons preserve dimensions and transparent outer margin.
        for icon in [brightFirst, twilightFirst] {
            let cg = try XCTUnwrap(icon.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(cg.width, 256)
            XCTAssertEqual(cg.height, 256)
            let rep = NSBitmapImageRep(cgImage: cg)
            XCTAssertLessThan(try XCTUnwrap(rep.colorAt(x: 0, y: 0)).alphaComponent, 0.05)
            XCTAssertGreaterThan(try XCTUnwrap(rep.colorAt(x: 128, y: 128)).alphaComponent, 0.95)
        }
    }

    func testSettingsArtHEICAndPNGAssetsLoadCleanlyWithAlpha() throws {
        let names = [
            "InterfaceChoice", "InterfaceTrafficLights", "SettingsIconInterface",
            "SettingsIconThemes", "SettingsIconTerminal", "SettingsIconShortcuts",
            "SettingsIconNotifications", "SettingsIconNotiProgress", "SettingsIconNotiBlocked",
            "SettingsIconNotiError", "SettingsIconNotiDone", "SettingsIconIntegrations",
            "SettingsIconDeveloper"
        ]
        for name in names {
            for dark in [false, true] {
                let image = try XCTUnwrap(SettingsArt.image(name, dark: dark), "\(name) dark=\(dark)")
                XCTAssertGreaterThan(image.size.width, 0, name)
                XCTAssertGreaterThan(image.size.height, 0, name)
                if name.hasPrefix("SettingsIcon") {
                    let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                    let rep = NSBitmapImageRep(cgImage: cg)
                    XCTAssertLessThan(try XCTUnwrap(rep.colorAt(x: 0, y: 0)).alphaComponent, 0.05, "\(name) dark=\(dark)")
                }
            }
        }
    }
}
