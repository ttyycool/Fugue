import AppKit
import FugueServerSettingsKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Deck's Settings window is the Terminal's Settings window (FugueSettingsUI) for this Mac's
/// server only: under the sidebar's search field sits nothing of Deck's own, no server picker
/// and no link to the menu bar helper's window (it showed the same pages; removed 2026-12-13).
@MainActor
final class DeckSettingsLookTests: XCTestCase {
    private var outputDirectory: URL {
        let path = ProcessInfo.processInfo.environment["SS_RENDER_DIR"]
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-server-settings-renders")
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    func testSidebarHasNoServerPickerAndNoLinkToTheMenuBarHelper() throws {
        ServerSettingsLocalization.language = .simplifiedChinese
        for dark in [false, true] {
            let navigation = ServerSettingsNavigation(page: .server)
            let sidebar = ServerSettingsSidebar(navigation: navigation) { EmptyView() }
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: sidebar.frame(width: 215, height: 572))
            host.frame = NSRect(x: 0, y: 0, width: 215, height: 572)
            let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 215, height: 572),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
            XCTAssertTrue(views(NSPopUpButton.self, in: host).isEmpty, "Deck's Settings pick no server: they are this Mac's")
            XCTAssertTrue(views(NSButton.self, in: host).filter { $0.title.contains("菜单栏") }.isEmpty, "no link to the helper's window")
            XCTAssertTrue(views(NSTextField.self, in: host).contains { $0.isEditable }, "the Terminal's search field is there")
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 10_000)
            try png.write(to: outputDirectory.appendingPathComponent("deck-sidebar-zh-Hans-\(dark ? "dark" : "light").png"))
        }
    }

    /// Fugue Agents › 设置… carries the gear on macOS 26, as Fugue › Settings… does.
    func testTheSettingsMenuItemHasTheGearOnMacOS26() {
        XCTAssertEqual(DeckSettingsMenuLabel.symbolName, "gearshape")
        XCTAssertNotNil(NSImage(systemSymbolName: DeckSettingsMenuLabel.symbolName, accessibilityDescription: nil))
        if #available(macOS 26.0, *) {
            XCTAssertTrue(DeckSettingsMenuLabel.showsIcon)
        } else {
            XCTAssertFalse(DeckSettingsMenuLabel.showsIcon)
        }
    }

    /// The settings store is this Mac's server's, over its local socket.
    func testTheSettingsStoreIsThisMacsServer() {
        let store = DeckServerSettings.makeStore()
        XCTAssertTrue(store.transport.isLocal)
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
}
