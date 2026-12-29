import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Offscreen renders of the Terminal's Settings (the sidebar and every page), in English and
/// Simplified Chinese, light and dark. The PNGs go to `SETTINGS_RENDER_DIR` (else a folder in the
/// temporary directory) so a person can look at them and compare them with an earlier build's pixel
/// for pixel; the test checks that each was drawn. `SETTINGS_RENDER_ONLY` limits the renders to the
/// names that contain it.
///
/// The sidebar and the page are drawn in hosting views of their own at the window's sizes (sidebar
/// 215 pt, page 525 pt wide, drawn 1600 pt tall so long pages show whole): the window's split view
/// does not draw into an offscreen bitmap.
@MainActor
final class SettingsLookRenderTests: XCTestCase {
    static var outputDirectory: URL {
        let path = ProcessInfo.processInfo.environment["SETTINGS_RENDER_DIR"]
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-terminal-settings-renders")
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private enum Stop {
        case page(SettingsPage)
        case search(String)
        case paneBehavior
        case advancedFont
        var name: String {
            switch self {
            case .page(let page): return page.id
            case .search: return "search"
            case .paneBehavior: return "pane-behavior"
            case .advancedFont: return "advanced-font"
            }
        }
    }

    func testEverySettingsPageRendersInBothLanguagesAndAppearances() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let stops: [Stop] = SettingsPage.allCases.map { .page($0) } + [.search("font"), .paneBehavior, .advancedFont]
        let filter = ProcessInfo.processInfo.environment["SETTINGS_RENDER_ONLY"]
        defer { Localization.shared.set(.english) }
        for (language, dark) in [(AppLanguage.english, false), (.english, true), (.simplifiedChinese, false), (.simplifiedChinese, true)] {
            let suite = TestDefaults.name("fugue-settings-look-" + UUID().uuidString)
            let defaults = try XCTUnwrap(TestDefaults.suite(suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore())
            defer { model.closeAll() }
            model.language = language
            Localization.shared.set(language)
            model.dark = dark
            for stop in stops {
                let name = "terminal-\(stop.name)-\(language.rawValue)-\(dark ? "dark" : "light")"
                if let filter, !name.contains(filter) { continue }
                let navigation = SettingsNavigation()
                switch stop {
                case .page(let page): navigation.open(page)
                case .search(let query): navigation.query = query
                case .paneBehavior: navigation.selectPaneBehavior()
                case .advancedFont: navigation.selectAdvancedFont()
                }
                let sidebar = try Self.render(WorkspaceSettingsSidebar(model: model, navigation: navigation),
                                              size: NSSize(width: 215, height: 572), dark: dark)
                let page = try Self.render(WorkspaceSettingsView(model: model, navigation: navigation),
                                           size: NSSize(width: 525, height: 1600), dark: dark)
                XCTAssertGreaterThan(sidebar.count, 10_000, "\(name) sidebar has content")
                XCTAssertGreaterThan(page.count, 20_000, "\(name) page has content")
                try sidebar.write(to: Self.outputDirectory.appendingPathComponent(name + "-sidebar.png"))
                try page.write(to: Self.outputDirectory.appendingPathComponent(name + "-page.png"))
            }
        }
    }

    /// `view` drawn offscreen at `size`, as PNG data.
    static func render<V: View>(_ view: V, size: NSSize, dark: Bool) throws -> Data {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
