import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Build 1853, with Claude Code started in a tab and probed at 60 fps.
final class AgentRowParityTests: XCTestCase {
    func testProgramTitlesStandAloneWhileGeneratedOnesCarryTheDirectory() {
        // The reference app shows "Claude Code ~" until Claude reports its own title, then "Claude Code".
        var state = TerminalTitleState()
        XCTAssertFalse(state.showsReported(foregroundGroup: 7, preferGenerated: true))
        state.receive("Claude Code", interactiveShell: false, foregroundGroup: 7)
        XCTAssertTrue(state.showsReported(foregroundGroup: 7, preferGenerated: true))
        XCTAssertFalse(state.showsReported(foregroundGroup: 8, preferGenerated: true), "a later job gets a generated title")
        state.receive("user@host: ~", interactiveShell: true, foregroundGroup: 7)
        XCTAssertFalse(state.showsReported(foregroundGroup: 7, preferGenerated: true), "a shell's own title stays generated")
        XCTAssertTrue(state.showsReported(foregroundGroup: 7, preferGenerated: false))
    }

    func testActivityButtonMarksOnlyReportsNotYetSeen() throws {
        // The reference app lists seen Done reports without a dot on the Activity button; a report that
        // arrives in a tab out of view puts one there (and on that tab's tile).
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-agent-row-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let model = window.model
        let first = try XCTUnwrap(model.focusedPane), firstTab = try XCTUnwrap(model.selectedTab)
        waitUntil { first.view?.window === window }
        let list = WorkspaceActivityList()
        func report(_ state: String) {
            let bytes = Array("\u{1b}]7501;state=\(state):id=row-test:app=probe\u{7}".utf8)
            tc_terminal_write(first.engine, bytes, bytes.count)
        }
        report("done")
        waitUntil { first.statuses.values.contains { $0.state == 2 } }
        list.bind([first], includeIdle: true)
        XCTAssertFalse(list.panes.isEmpty, "the report is listed")
        XCTAssertFalse(list.hasUnseen, "but it arrived on screen")
        model.newTab(cwd: "/tmp")
        report("blocked")
        waitUntil { first.statuses.values.contains { $0.state == 3 } }
        waitUntil { list.hasUnseen }
        model.selectTab(firstTab)
        waitUntil { !list.hasUnseen }
    }

    func testStripRowsRunTheirRemovalTransition() {
        // The strip used to replace its hosting view's root, which drops transitions.
        _ = NSApplication.shared
        let strip = NativeTabStripView()
        strip.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let window = NSWindow(contentRect: strip.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = strip; window.orderBack(nil)
        defer { window.close() }
        var removed: Date?
        func rows(_ show: Bool) -> AnyView {
            AnyView(VStack { if show { Text("row").transition(.opacity).onDisappear { removed = Date() } } }
                .animation(.linear(duration: 0.4), value: show).frame(width: 200, height: 40))
        }
        strip.content.view = rows(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let start = Date()
        strip.content.view = rows(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        XCTAssertGreaterThan(removed.map { $0.timeIntervalSince(start) } ?? 0, 0.3, "the row fades out before it leaves")
    }
}
