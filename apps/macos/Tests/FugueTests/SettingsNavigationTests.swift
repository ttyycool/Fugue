import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class SettingsNavigationTests:XCTestCase {
    func testHistoryBackForwardAndNewBranch() {
        let navigation=SettingsNavigation()
        XCTAssertEqual(navigation.page,.interface);XCTAssertFalse(navigation.canGoBack)
        navigation.select(.themes);navigation.select(.terminal)
        navigation.back();XCTAssertEqual(navigation.page,.themes);XCTAssertTrue(navigation.canGoForward)
        navigation.forward();XCTAssertEqual(navigation.page,.terminal)
        navigation.back();navigation.select(.interface)
        XCTAssertFalse(navigation.canGoForward)
        XCTAssertEqual(navigation.route.history,[.interface,.themes,.interface])
    }
    func testSearchFindsExistingControlsAndRoutesToTheirSection() throws {
        let navigation=SettingsNavigation();navigation.query="font spacing"
        XCTAssertTrue(navigation.route.search);XCTAssertEqual(navigation.route.title,"Search")
        let result=try XCTUnwrap(navigation.results.first)
        XCTAssertEqual(result.page,.terminal);XCTAssertEqual(result.id,"typography");XCTAssertEqual(result.breadcrumb,"Terminal")
        navigation.select(result.page,target:result.target)
        // Build 1853 keeps the query after opening a result; Back returns to the results.
        XCTAssertEqual(navigation.query,"font spacing");XCTAssertEqual(navigation.route.focusTarget,"typography")
        XCTAssertFalse(navigation.route.search);XCTAssertEqual(navigation.page,.terminal)
        let first=navigation.route.revision
        navigation.select(result.page,target:result.target)
        XCTAssertGreaterThan(navigation.route.revision,first,"The same search result must issue a new scroll request")
        navigation.back();XCTAssertTrue(navigation.route.search);XCTAssertEqual(navigation.query,"font spacing")
        navigation.query="iterm";XCTAssertEqual(navigation.results.map(\.id),["import-theme"])
        // The relay and its machines live on Remote Hosts too; the page itself comes first.
        navigation.query="remote server";XCTAssertEqual(navigation.results.first?.id,"remote-hosts")
        XCTAssertEqual(navigation.resultPages,[.remoteHosts])
        navigation.query="automatic software update";XCTAssertTrue(navigation.results.isEmpty)
    }
    func testSearchRanksTitleMatchesFirstAndFiltersSidebarPages() {
        let navigation=SettingsNavigation();navigation.query="font"
        let ids=navigation.results.map(\.id)
        XCTAssertEqual(Array(ids.prefix(3)),["terminal-font","font-size","font-style"])
        XCTAssertTrue(ids.contains("typography"));XCTAssertGreaterThan(ids.firstIndex(of:"typography")!,ids.firstIndex(of:"fallback-fonts")!)
        XCTAssertEqual(navigation.resultPages,[.terminal])
        XCTAssertEqual(navigation.results.first{$0.id=="font-smoothing"}?.breadcrumb,"Terminal › Advanced Font Settings")
    }
    func testBackClearsSearchBeforeLeavingCurrentPage() {
        let navigation=SettingsNavigation();navigation.select(.themes);navigation.query="glass"
        XCTAssertTrue(navigation.route.search)
        navigation.back();XCTAssertEqual(navigation.query,"");XCTAssertEqual(navigation.page,.themes);XCTAssertFalse(navigation.route.search)
        navigation.back();XCTAssertEqual(navigation.page,.interface)
        navigation.query="not-a-real-setting";XCTAssertTrue(navigation.results.isEmpty)
        navigation.query="";XCTAssertFalse(navigation.route.search);XCTAssertEqual(navigation.page,.interface)
    }
    func testOpeningAPageFromOutsideEndsTheSearch() {
        let navigation=SettingsNavigation();navigation.query="cursor"
        navigation.open(.notifications)
        XCTAssertEqual(navigation.query,"");XCTAssertEqual(navigation.page,.notifications);XCTAssertFalse(navigation.route.search)
    }
    func testSearchFindsFeishuOutputVisibilitySettings() {
        let navigation=SettingsNavigation()
        navigation.query="tool calls"
        XCTAssertTrue(navigation.results.contains { $0.id == "feishu-show-tool-calls" && $0.page == .integrations && $0.target == "feishu-bridge" })
        navigation.query="工具调用"
        XCTAssertTrue(navigation.results.contains { $0.id == "feishu-show-tool-calls" && $0.page == .integrations && $0.target == "feishu-bridge" })
        navigation.query="thinking process"
        XCTAssertTrue(navigation.results.contains { $0.id == "feishu-show-thinking" && $0.page == .integrations && $0.target == "feishu-bridge" })
        navigation.query="思考过程"
        XCTAssertTrue(navigation.results.contains { $0.id == "feishu-show-thinking" && $0.page == .integrations && $0.target == "feishu-bridge" })
    }

    @MainActor
    func testRemoteHostsPageRendersTheSharedServerSettingsNotTerminalSettings() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-settings-remote-\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore())
        let navigation = SettingsNavigation()
        navigation.select(.remoteHosts)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: NSSize(width: 720, height: 640)),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: WorkspaceSettingsView(model: model, navigation: navigation))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 720, height: 640))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()

        func editableFields(in view: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = view as? NSTextField, tf.isEditable { out.append(tf) }
            for sub in view.subviews { out.append(contentsOf: editableFields(in: sub)) }
            return out
        }
        func popupButtons(in view: NSView) -> [NSPopUpButton] {
            var out: [NSPopUpButton] = []
            if let pop = view as? NSPopUpButton { out.append(pop) }
            for sub in view.subviews { out.append(contentsOf: popupButtons(in: sub)) }
            return out
        }

        // Without a server (a test launch), the hosted page says so in place of its settings.
        XCTAssertTrue(
            ParityRender.identifiers(in: host).contains(TerminalHostedServerSettingsPage.noServerIdentifier),
            "Remote Hosts must show the shared server settings page (here: its line for a launch without Fugue Server)"
        )
        XCTAssertTrue(editableFields(in: host).isEmpty, "a launch without Fugue Server shows no server settings to edit")
        XCTAssertTrue(
            popupButtons(in: host).isEmpty,
            "Remote Hosts page must not fall through to TerminalSettingsForm (which contains font/shell pop-up menus)"
        )

        // Switching to Terminal must render TerminalSettingsForm instead.
        navigation.select(.terminal)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(
            popupButtons(in: host).isEmpty,
            "Terminal settings page must render TerminalSettingsForm pop-up menus"
        )
        window.close()
    }
}
