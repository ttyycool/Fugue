import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TabCompressionTests: XCTestCase {
    private var suite: String!, defaults: UserDefaults!, shell: String?
    override func setUp() {
        super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited)
        shell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("fugue-tab-compression-" + UUID().uuidString); defaults = TestDefaults.suite(suite)!
        defaults.set("off", forKey: "animationStyle")
    }
    override func tearDown() {
        let done = expectation(description: "Compression fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
        defaults.removeTestSuite(named: suite)
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func find(_ root: NSView) -> NativeTabStripView? {
        (root as? NativeTabStripView) ?? root.subviews.lazy.compactMap(find).first
    }
    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.06)); window.contentView?.layoutSubtreeIfNeeded()
    }
    func testWidthAndStrideMatchIndependentInstalledCountsAndBoundaries() throws {
        struct Reference: Decodable {
            struct Sample: Decodable { let name: String; let count: Int; let viewportWidth, width, stride: CGFloat }
            let cases: [Sample]
            let maximumWidth, minimumWidth, overlap, documentInset, edgeFadeWidth: CGFloat
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-tab-compression", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(reference.cases.count, 56)
        XCTAssertEqual(PaneGeometry.tabWidth, reference.maximumWidth)
        XCTAssertEqual(HorizontalTabGeometry.minimumWidth, reference.minimumWidth)
        XCTAssertEqual(-PaneGeometry.tabSpacing, reference.overlap)
        XCTAssertEqual(HorizontalTabGeometry.documentInset, reference.documentInset)
        XCTAssertEqual(HorizontalTabGeometry.edgeFadeWidth, reference.edgeFadeWidth)
        for sample in reference.cases {
            let width = HorizontalTabGeometry.width(viewport: sample.viewportWidth, count: sample.count)
            XCTAssertEqual(width, sample.width, accuracy: 0.0001, sample.name)
            if sample.count > 1 { XCTAssertEqual(width + PaneGeometry.tabSpacing, sample.stride, accuracy: 0.0001, sample.name) }
        }
    }
    func testSevenHostedTabsCompressBeforeScrolling() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        for _ in 1..<7 { model.newTab() }; settle(window)
        let strip = try XCTUnwrap(find(XCTUnwrap(window.contentView)))
        let frames = try model.tabs.map { try XCTUnwrap(strip.tabFrames[$0.id]) }
        XCTAssertEqual(frames.count, 7)
        XCTAssertLessThan(frames[0].width, 170, "Reference app compresses seven tabs instead of retaining 242-point rows")
        XCTAssertEqual(strip.host.frame.width, strip.contentView.bounds.width, accuracy: 0.5, "Compression must remove the premature scroll range")
        XCTAssertEqual(frames.last!.maxX, strip.contentView.bounds.width - 3, accuracy: 0.5)
    }
    func testOverflowSelectionResizeAndCloseUseCurrentCompressedFrames() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        for _ in 1..<20 { model.newTab() }; settle(window)
        let ids = model.tabs.map(\.id), panes = Set(model.panes.keys)
        for density in [WorkspacePaneStyle.comfortable, .compact] {
            model.paneStyle = density
            for width: CGFloat in [760, 1000, 1600, 1280] {
                window.setContentSize(NSSize(width: width, height: 800)); model.selectTab(ids.last!); settle(window)
                let strip = try XCTUnwrap(find(XCTUnwrap(window.contentView)))
                let first = try XCTUnwrap(strip.tabFrames[ids[0]]), last = try XCTUnwrap(strip.tabFrames[ids.last!])
                let expected = min(242, max(66, (strip.contentView.bounds.width - 6 + 19) / 20))
                XCTAssertEqual(strip.edgeFadeWidth, 20)
                XCTAssertEqual(strip.layer?.mask != nil, strip.host.frame.width > strip.contentView.bounds.width + 0.5)
                XCTAssertEqual(first.width, expected, accuracy: 0.01)
                XCTAssertEqual(last.width, first.width, accuracy: 0.01)
                XCTAssertEqual(last.maxX, strip.contentView.bounds.maxX - 3, accuracy: 0.5, "The selected last tab stays visible on shrink and growth")
                for id in ids {
                    let row = try XCTUnwrap(strip.tabFrames[id]), close = try XCTUnwrap(strip.tabCloseFrames[id])
                    XCTAssertTrue(row.contains(close), "Compressed close controls must remain inside their own row")
                }
                model.selectTab(ids[0]); settle(window)
                XCTAssertEqual(strip.contentView.bounds.minX, 0, accuracy: 0.5)
                XCTAssertEqual(strip.tabFrames[ids[0]]?.minX, 3)
                XCTAssertEqual(Set(model.panes.keys), panes)
            }
        }
        model.selectTab(ids.last!)
        for id in ids.suffix(13) { model.closeTab(id) }; settle(window)
        let strip = try XCTUnwrap(find(XCTUnwrap(window.contentView)))
        XCTAssertEqual(strip.host.frame.width, strip.contentView.bounds.width, accuracy: 0.5, "Closing overflow tabs releases the stale scroll range")
        XCTAssertEqual(strip.contentView.bounds.minX, 0, accuracy: 0.5)
        XCTAssertNil(strip.layer?.mask, "Fitting tabs must not retain a stale overflow fade")
        model.tabStyle = .left; settle(window)
        let sidebar = try XCTUnwrap(find(XCTUnwrap(window.contentView)))
        XCTAssertTrue(sidebar.vertical)
        XCTAssertEqual(sidebar.tabFrames[ids[0]]?.width, 222)
    }
}
