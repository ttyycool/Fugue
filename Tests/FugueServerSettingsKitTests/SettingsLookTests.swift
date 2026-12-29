import AppKit
import SwiftUI
import XCTest
@testable import FugueServerSettingsKit

/// The server settings window converges on the Terminal's Settings window: the same chrome,
/// sidebar navigation with search, and text fields that take the keyboard without a focus ring.
@MainActor
final class SettingsLookTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    func testNavigationKeepsHistoryAndSearchesInBothLanguages() {
        let navigation = ServerSettingsNavigation(page: .schedules)
        XCTAssertEqual(navigation.page, .schedules)
        XCTAssertFalse(navigation.canGoBack, "a window opened at a page starts its history there")
        navigation.show(.integrations)
        navigation.select(.server)
        navigation.back()
        XCTAssertEqual(navigation.page, .integrations)
        XCTAssertTrue(navigation.canGoForward)
        navigation.forward()
        XCTAssertEqual(navigation.page, .server)

        navigation.query = "relay"
        XCTAssertTrue(navigation.route.search)
        XCTAssertEqual(navigation.title, "Search")
        XCTAssertTrue(navigation.results.contains { $0.id == "remote-hosts-relay" })
        XCTAssertEqual(navigation.sidebarGroups.first, [nil], "All Settings leads the sidebar while searching")
        XCTAssertTrue(navigation.sidebarGroups.joined().contains(.remoteHosts))
        XCTAssertFalse(navigation.sidebarGroups.joined().contains(.schedules), "pages without results are left out")
        navigation.select(.remoteHosts)
        XCTAssertEqual(navigation.query, "relay", "opening a result keeps the query, as the Terminal's Settings do")
        navigation.back()
        XCTAssertTrue(navigation.route.search, "Back returns to the results")
        navigation.back()
        XCTAssertFalse(navigation.route.search)
        XCTAssertEqual(navigation.query, "")
        XCTAssertEqual(navigation.page, .server)

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertTrue(ServerSettingsSearchEntry.matches("转发服务器").contains { $0.id == "remote-hosts-relay" }, "Chinese words find settings")
        XCTAssertTrue(ServerSettingsSearchEntry.matches("relay").contains { $0.id == "remote-hosts-relay" }, "English words still do")
        XCTAssertEqual(ServerSettingsSearchEntry.matches("定时任务").first?.page, .schedules)
    }

    func testWindowHasTheTerminalSettingsChrome() throws {
        let (store, _) = SettingsFixtures.store()
        let controller = ServerSettingsWindowController(store: store, page: .schedules, windowTitle: "Fugue Server Settings")
        defer { controller.window.close() }
        let window = controller.window
        XCTAssertTrue(window is SettingsWindow)
        XCTAssertEqual(window.frame.size, NSSize(width: 740, height: 572))
        XCTAssertEqual(window.minSize.width, 740)
        XCTAssertGreaterThanOrEqual(window.minSize.height, 480)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.toolbarStyle, .unified)
        XCTAssertEqual(window.title, "Fugue Server Settings - Scheduled Tasks")
        let identifiers = window.toolbar?.items.map(\.itemIdentifier) ?? []
        XCTAssertTrue(identifiers.contains(SettingsWindowChrome.navigationItem))
        XCTAssertTrue(identifiers.contains(SettingsWindowChrome.pageTitleItem))
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        XCTAssertEqual(split.splitViewItems.count, 2)
        XCTAssertEqual(split.splitViewItems[0].behavior, .sidebar)
        XCTAssertEqual(split.splitViewItems[0].viewController.view.frame.width, SettingsWindowChrome.sidebarWidth, accuracy: 9)
        let back = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier == SettingsWindowChrome.navigationItem }?.view as? NSSegmentedControl)
        XCTAssertFalse(back.isEnabled(forSegment: 0))
        controller.navigation.show(.integrations)
        XCTAssertTrue(back.isEnabled(forSegment: 0), "Back follows the history")
        XCTAssertEqual(window.title, "Fugue Server Settings - Integrations")
    }

    /// Every text field of a Settings page takes the keyboard with no focus ring, so none animates
    /// a highlight in; a bordered field outside Settings still has its ring (the check can fail).
    func testTextFieldsTakeTheKeyboardWithoutAFocusRing() async throws {
        let (store, _) = SettingsFixtures.store()
        await store.start()
        defer { store.stop() }
        for page in [ServerSettingsPage.server, .remoteHosts, .integrations, .schedules] {
            let navigation = ServerSettingsNavigation(page: page)
            // Integrations keeps its text fields (Target Chat ID, the card footer script) inside
            // Feishu's Advanced: opened as a search result for one of them opens it.
            if page == .integrations { navigation.select(.integrations, target: FeishuPage.cardFooterScriptRowID) }
            let (window, host) = offscreen(ServerSettingsDetail(store: store, navigation: navigation), window: SettingsWindow.self)
            defer { window.orderOut(nil) }
            let fields = editableFields(in: host)
            XCTAssertFalse(fields.isEmpty, "\(page) has text fields")
            for field in fields {
                XCTAssertTrue(window.makeFirstResponder(field))
                pump()
                XCTAssertEqual(field.focusRingType, .none, "\(page): \(field.placeholderString ?? field.stringValue) shows no focus ring")
                if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
                    XCTAssertTrue(editor.delegate === field)
                }
            }
        }

        // A sheet is a window of its own: the modifier alone (no SettingsWindow) does the same.
        let sheetField = TextField("", text: .constant("x")).textFieldStyle(.roundedBorder).frame(width: 200)
        let (sheet, sheetHost) = offscreen(sheetField.settingsInputsWithoutFocusRing(), window: NSWindow.self)
        defer { sheet.orderOut(nil) }
        let field = try XCTUnwrap(editableFields(in: sheetHost).first)
        XCTAssertTrue(sheet.makeFirstResponder(field))
        pump()
        XCTAssertEqual(field.focusRingType, .none)

        let (plain, plainHost) = offscreen(TextField("", text: .constant("x")).textFieldStyle(.roundedBorder).frame(width: 200), window: NSWindow.self)
        defer { plain.orderOut(nil) }
        let control = try XCTUnwrap(editableFields(in: plainHost).first)
        XCTAssertTrue(plain.makeFirstResponder(control))
        pump()
        XCTAssertEqual(control.focusRingType, .default, "outside Settings the system ring stays")
    }

    private func offscreen<V: View, W: NSWindow>(_ view: V, window type: W.Type) -> (W, NSView) {
        let size = NSSize(width: 525, height: 1400)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = W(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                       styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        pump(0.6)
        return (window, host)
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func editableFields(in view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let field = view as? NSTextField, field.isEditable, !field.isHidden { out.append(field) }
        for subview in view.subviews { out += editableFields(in: subview) }
        return out
    }
}
