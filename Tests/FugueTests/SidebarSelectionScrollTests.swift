import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Selecting a tab in the sidebar leaves the list where it is when the tab is on screen, and
/// brings it just into view when it is not (user report: "点击左侧Tab后，左侧整体会有一个非预期的
/// 滚动"). Every new selection used to be scrolled to the bottom edge of the list.
final class SidebarSelectionScrollTests: XCTestCase {
    override func setUp() {
        super.setUp(); _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
    }
    override func tearDown() {
        let drained = expectation(description: "Sidebar selection fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        super.tearDown()
    }

    /// The strip's own scroll offset from the top of its document.
    private func offset(_ view: NativeTabStripView) -> CGFloat {
        view.host.isFlipped ? view.contentView.bounds.minY : view.host.frame.height - view.contentView.bounds.maxY
    }

    private func scroll(_ view: NativeTabStripView, to top: CGFloat) {
        let y = view.host.isFlipped ? top : view.host.frame.height - view.contentView.bounds.height - top
        view.contentView.scroll(to: NSPoint(x: 0, y: y)); view.reflectScrolledClipView(view.contentView)
    }

    func testSelectingAVisibleRowKeepsTheListAndAHiddenOneIsRevealedMinimally() {
        let view = NativeTabStripView(), first = UUID()
        view.setVertical(true); view.frame = NSRect(x: 0, y: 0, width: 240, height: 200); view.select(first)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: first, selectedFrame: NSRect(x: 9, y: 0, width: 222, height: 32)))
        scroll(view, to: 300)
        XCTAssertEqual(offset(view), 300, accuracy: 0.01)

        // Fully on screen (300...500): nothing moves.
        let visible = UUID()
        view.select(visible)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: visible, selectedFrame: NSRect(x: 9, y: 352, width: 222, height: 32)))
        XCTAssertEqual(offset(view), 300, accuracy: 0.01, "a visible row was scrolled to the list's bottom edge")
        // The next geometry pass (metadata, a row's status) leaves it too.
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: visible, selectedFrame: NSRect(x: 9, y: 352, width: 222, height: 32)))
        XCTAssertEqual(offset(view), 300, accuracy: 0.01)

        // Above the viewport: brought in at the top edge.
        let above = UUID()
        view.select(above)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: above, selectedFrame: NSRect(x: 9, y: 100, width: 222, height: 32)))
        XCTAssertEqual(offset(view), 100, accuracy: 0.01)

        // Below it: brought in at the bottom edge.
        let below = UUID()
        view.select(below)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: below, selectedFrame: NSRect(x: 9, y: 600, width: 222, height: 32)))
        XCTAssertEqual(offset(view) + view.contentView.bounds.height, 632, accuracy: 0.01)

        // Partly hidden at the bottom: just enough to show it whole.
        scroll(view, to: 420)
        let partly = UUID()
        view.select(partly)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: partly, selectedFrame: NSRect(x: 9, y: 600, width: 222, height: 32)))
        XCTAssertEqual(offset(view) + view.contentView.bounds.height, 632, accuracy: 0.01)
    }

    /// The real sidebar, clicked: a visible tab is selected and the list stays put; a tab chosen
    /// from elsewhere (the keyboard) that is off screen is scrolled just into view.
    func testClickingAVisibleSidebarTabLeavesTheSidebarWhereItIs() throws {
        let suite = TestDefaults.name("fugue-sidebar-selection-scroll-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.setContentSize(NSSize(width: 900, height: 420))
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.tabStyle = .left
        for index in 1..<18 {
            model.newTab(cwd: "/tmp")
            model.tabs[model.tabs.count - 1].label = String(format: "Tab %02d", index)
        }
        let root = try XCTUnwrap(window.contentView)
        func settle(_ seconds: TimeInterval = 0.05) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                root.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                root.layoutSubtreeIfNeeded()
            } while Date() < end
        }
        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }
        settle(0.4)
        let strip = try XCTUnwrap(views(NativeTabStripView.self, root).first(where: \.vertical))
        let viewport = strip.contentView.bounds.height
        XCTAssertGreaterThan(strip.host.frame.height, viewport + 200, "the list must overflow the sidebar")
        let middle = ((strip.host.frame.height - viewport) / 2).rounded()
        scroll(strip, to: middle)
        settle(0.2)
        XCTAssertEqual(offset(strip), middle, accuracy: 0.5)

        func click(_ tab: UUID) throws {
            let frame = try XCTUnwrap(strip.tabFrames[tab])
            let location = strip.host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: pressure))
                window.sendEvent(event)
            }
        }
        /// The tabs wholly inside the sidebar's viewport, top to bottom.
        func visibleTabs() -> [UUID] {
            let top = offset(strip), bottom = top + viewport
            return model.tabs.map(\.id).filter { id in
                guard let frame = strip.tabFrames[id] else { return false }
                let minY = strip.host.isFlipped ? frame.minY : strip.host.frame.height - frame.maxY
                let maxY = strip.host.isFlipped ? frame.maxY : strip.host.frame.height - frame.minY
                return minY >= top + 4 && maxY <= bottom - 4 && id != model.selectedTab
            }
        }

        var trace: [String] = []
        for pick in [0, 2, 1] {
            let candidates = visibleTabs()
            XCTAssertGreaterThan(candidates.count, 2, "tabs on screen")
            let target = candidates[min(pick, candidates.count - 1)]
            let before = offset(strip)
            try click(target)
            var seen: [CGFloat] = []
            for _ in 0..<15 { settle(); seen.append(offset(strip)) }
            trace.append("clicked \(model.tabs.firstIndex { $0.id == target } ?? -1): \(before) -> \(seen)")
            XCTAssertEqual(model.selectedTab, target, "the click selected the tab")
            XCTAssertTrue(seen.allSatisfy { abs($0 - before) < 0.5 }, trace.joined(separator: "\n"))
        }

        // A tab off screen, chosen from the keyboard, comes just into view at the nearer edge.
        model.selectTab(index: 0)
        settle(0.3)
        XCTAssertEqual(offset(strip), 0, accuracy: 1, "the first tab shows at the top")
        model.selectTab(index: model.tabs.count - 1)
        settle(0.3)
        XCTAssertEqual(offset(strip) + viewport, strip.host.frame.height, accuracy: 30, "the last tab shows at the bottom")
    }
}
