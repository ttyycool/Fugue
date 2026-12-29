import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// A tab's Close button shows while the pointer is on its row. Clicking the row
/// selects the tab without moving the pointer, so Close must stay: AppKit can end
/// every tracking area's hover around that click (each area in the window gets an
/// exit although the pointer never left), and SwiftUI's `.onHover` then stays false
/// until the pointer leaves the strip and comes back.
final class TabCloseHoverSelectionTests: XCTestCase {
    private var savedPointer: ((NSWindow) -> NSPoint?)!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        savedPointer = TabReorderInput.pointerInWindow
        PaneHeaderButton.appIsActive = { true }
    }

    override func tearDown() {
        TabReorderInput.pointerInWindow = savedPointer
        PaneHeaderButton.appIsActive = { NSApp.isActive }
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func views<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var found: [T] = [], stack = [root]
        while let view = stack.popLast() {
            if let match = view as? T { found.append(match) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

    private struct Fixture {
        let window: WorkspaceWindow
        let strip: NativeTabStripView
        let first: UUID
        let second: UUID
        /// The pointer's spot on the second tab's row, clear of its Close button.
        let point: NSPoint
    }

    private func makeFixture(style: String, defaults: UserDefaults) throws -> Fixture {
        defaults.set("off", forKey: "animationStyle")
        defaults.set(style, forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        let model = window.model
        let first = try XCTUnwrap(model.selectedTab)
        model.newTab()
        let second = try XCTUnwrap(model.selectedTab)
        model.selectTab(first)
        model.updateWindowActivity(active: true)
        spin(0.4)
        let root = try XCTUnwrap(window.contentView?.superview)
        let strip = try XCTUnwrap(views(NativeTabStripView.self, in: root).first { $0.vertical == (style != "above") })
        let frame = try XCTUnwrap(strip.tabFrames[second])
        let point = try XCTUnwrap(strip.documentView).convert(NSPoint(x: frame.midX - 30, y: frame.midY), to: nil)
        return Fixture(window: window, strip: strip, first: first, second: second, point: point)
    }

    private func event(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                           clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    /// Whether a tab's Close control shows (its "Close Tab" tip tracks only while it does).
    private func closeShown(_ tab: UUID, in fixture: Fixture) -> Bool {
        let document = fixture.strip.documentView!
        return views(ShortcutTipTrackingView.self, in: fixture.strip.host).contains { view in
            guard view.tip?.title == "Close Tab" else { return false }
            let frame = view.convert(view.bounds, to: document)
            return fixture.strip.tabFrames[tab]?.contains(NSPoint(x: frame.midX, y: frame.midY)) == true && view.trackingEnabled
        }
    }

    /// The pointer rests on the second tab: both the strip's own tracking and SwiftUI's see it.
    private func hover(_ fixture: Fixture) {
        let moved = event(.mouseMoved, at: fixture.point, in: fixture.window)
        fixture.strip.mouseEntered(with: moved)
        fixture.strip.host.mouseEntered(with: moved)
        fixture.strip.host.mouseMoved(with: moved)
        spin()
    }

    /// AppKit's exit to the window's tracking areas, with the pointer where it was.
    private func spuriousExit(_ fixture: Fixture) {
        let exited = event(.mouseMoved, at: fixture.point, in: fixture.window)
        fixture.strip.host.mouseExited(with: exited)
        fixture.strip.mouseExited(with: exited)
        spin()
    }

    private func click(_ fixture: Fixture, exitDuringPress: Bool = false) {
        let input = fixture.strip.tabInput
        XCTAssertTrue(input.handle(event(.leftMouseDown, at: fixture.point, in: fixture.window)), "the strip takes the press")
        spin()
        if exitDuringPress { spuriousExit(fixture) }
        XCTAssertTrue(input.handle(event(.leftMouseUp, at: fixture.point, in: fixture.window)))
        spin()
    }

    private func checkCloseStaysAfterSelectingHoveredTab(style: String) throws {
        let suite = TestDefaults.name("fugue-tab-close-hover-\(style)-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try makeFixture(style: style, defaults: defaults)
        defer { fixture.window.close() }
        TabReorderInput.pointerInWindow = { [point = fixture.point] _ in point }
        XCTAssertFalse(closeShown(fixture.second, in: fixture))

        hover(fixture)
        XCTAssertTrue(closeShown(fixture.second, in: fixture), "hovering the row shows its Close")

        // Exits that arrive while the press is held, and right after the release.
        click(fixture, exitDuringPress: true)
        spuriousExit(fixture)
        XCTAssertEqual(fixture.window.model.selectedTab, fixture.second, "the click selects the hovered tab")
        XCTAssertTrue(closeShown(fixture.second, in: fixture), "Close stays while the pointer is still on the selected row")
        XCTAssertFalse(closeShown(fixture.first, in: fixture))

        // The pointer really leaves: Close goes.
        TabReorderInput.pointerInWindow = { _ in nil }
        spuriousExit(fixture)
        XCTAssertFalse(closeShown(fixture.second, in: fixture), "a real exit still hides Close")
    }

    func testSidebarCloseStaysVisibleWhenTheHoveredTabIsSelected() throws {
        try checkCloseStaysAfterSelectingHoveredTab(style: "left")
    }

    func testHorizontalCloseStaysVisibleWhenTheHoveredTabIsSelected() throws {
        try checkCloseStaysAfterSelectingHoveredTab(style: "above")
    }

    func testCloseFollowsThePointerToAnotherRowAfterSpuriousExit() throws {
        let suite = TestDefaults.name("fugue-tab-close-hover-move-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try makeFixture(style: "left", defaults: defaults)
        defer { fixture.window.close() }
        TabReorderInput.pointerInWindow = { [point = fixture.point] _ in point }
        hover(fixture)
        click(fixture)
        spuriousExit(fixture)
        XCTAssertTrue(closeShown(fixture.second, in: fixture))
        // The pointer moves on to the first row: only that row shows Close.
        let frame = try XCTUnwrap(fixture.strip.tabFrames[fixture.first])
        let onFirst = try XCTUnwrap(fixture.strip.documentView).convert(NSPoint(x: frame.midX - 30, y: frame.midY), to: nil)
        TabReorderInput.pointerInWindow = { _ in onFirst }
        fixture.strip.mouseMoved(with: event(.mouseMoved, at: onFirst, in: fixture.window))
        spin()
        XCTAssertTrue(closeShown(fixture.first, in: fixture))
        XCTAssertFalse(closeShown(fixture.second, in: fixture), "only the row under the pointer shows Close")
    }

    /// Menus and focus changes reset SwiftUI hover flags; Close then follows the pointer.
    func testInterruptionKeepsCloseOnlyWhileThePointerIsOnTheRow() throws {
        let suite = TestDefaults.name("fugue-tab-close-hover-interruption-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try makeFixture(style: "left", defaults: defaults)
        defer { fixture.window.close() }
        TabReorderInput.pointerInWindow = { [point = fixture.point] _ in point }
        hover(fixture)
        XCTAssertTrue(closeShown(fixture.second, in: fixture))
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        spin()
        XCTAssertTrue(closeShown(fixture.second, in: fixture), "the pointer is still on the row")
        // A menu that closes with the pointer elsewhere leaves no Close behind.
        TabReorderInput.pointerInWindow = { _ in nil }
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        spin()
        XCTAssertFalse(closeShown(fixture.second, in: fixture))
    }
}
