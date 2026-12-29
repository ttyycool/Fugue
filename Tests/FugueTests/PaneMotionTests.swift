import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PaneMotionTests: XCTestCase {
    func testAnimationOffAppliesSplitAndCloseWithoutIntermediateNativeSizes() throws {
        _ = NSApplication.shared
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }
        let suite = TestDefaults.name("fugue-motion-off-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        model.animationStyle = .off
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let original = try XCTUnwrap(model.focusedPane)
        let view = try XCTUnwrap(original.view)
        func assertSettledWidth() throws {
            let expected = try XCTUnwrap(model.paneFrames().first { $0.id == original.id }).rect.width
            // Allow the host to deliver layout, then inspect every rendered sample.
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.bounds.width, expected, accuracy: 1)
                XCTAssertTrue(original.view === view)
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        model.split(.columns)
        let added = try XCTUnwrap(model.focusedPane)
        try assertSettledWidth()
        model.closePane(added.id)
        try assertSettledWidth()
        XCTAssertTrue(window.firstResponder === view)
    }

    func testSplitZoomBalanceAndCloseAnimateWithoutReplacingSurvivingTerminalView() throws {
        _ = NSApplication.shared
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            throw XCTSkip("Visible motion sampling requires system motion to be enabled")
        }
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }
        let suite = TestDefaults.name("fugue-motion-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        let host = try XCTUnwrap(window.workspaceHostingView)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let original = try XCTUnwrap(model.focusedPane)
        let view = try XCTUnwrap(original.view)
        let fullWidth = view.bounds.width
        XCTAssertGreaterThan(fullWidth, 700)
        model.split(.columns)
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(original.view === view)
        let target = try XCTUnwrap(model.paneFrames().first { $0.id == original.id }).rect.width
        func sampleWidths() -> [CGFloat] {
            var widths: [CGFloat] = []
            // Leave time for hosted layout to schedule its first animated frame
            // when this test follows populated-terminal drag/reflow checks.
            let end = Date().addingTimeInterval(1.2)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                host.layoutSubtreeIfNeeded()
                widths.append(view.bounds.width)
            }
            return widths
        }
        let splitting = sampleWidths()
        XCTAssertTrue(splitting.contains { $0 > target + 2 && $0 < fullWidth - 2 }, "Split needs visible intermediate sizes: \(splitting)")
        XCTAssertEqual(try XCTUnwrap(splitting.last), target, accuracy: 1)
        model.zoom(original.id)
        XCTAssertTrue(model.focusedPane === original)
        XCTAssertTrue(window.firstResponder === view, "Zoom must transfer input before the next key event")
        let zooming = sampleWidths()
        XCTAssertTrue(zooming.contains { $0 > target + 2 && $0 < fullWidth - 2 }, "Zoom needs visible intermediate sizes: \(zooming)")
        XCTAssertEqual(try XCTUnwrap(zooming.last), fullWidth, accuracy: 1)
        XCTAssertTrue(original.view === view)
        model.zoom(original.id)
        XCTAssertTrue(window.firstResponder === view, "Restore must retain immediate keyboard ownership")
        let restoring = sampleWidths()
        XCTAssertTrue(restoring.contains { $0 > target + 2 && $0 < fullWidth - 2 }, "Restore needs visible intermediate sizes: \(restoring)")
        XCTAssertEqual(try XCTUnwrap(restoring.last), target, accuracy: 1)
        let divider = try XCTUnwrap(model.currentTab?.layout.dividerFrames(
            in: PaneGeometry.layoutBounds(contentSize: window.contentLayoutRect.size),
            leafMinimum: PaneGeometry.minimum(fontSize: model.fontSize)).first)
        model.resizeDivider(divider.id, ratio: 0.65)
        let resized = try XCTUnwrap(sampleWidths().last)
        model.balanceSplits()
        let balancing = sampleWidths()
        XCTAssertTrue(balancing.contains { $0 > target + 2 && $0 < resized - 2 })
        XCTAssertEqual(try XCTUnwrap(balancing.last), target, accuracy: 1)
        model.closePane(added.id)
        XCTAssertTrue(original.view === view)
        let closing = sampleWidths()
        XCTAssertTrue(closing.contains { $0 > target + 2 && $0 < fullWidth - 2 }, "Close needs visible intermediate sizes: \(closing)")
        XCTAssertEqual(try XCTUnwrap(closing.last), fullWidth, accuracy: 1)
        XCTAssertTrue(window.firstResponder === view)
    }
}
