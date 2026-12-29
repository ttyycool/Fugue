import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TrafficLightTests: XCTestCase {
    func testStandardButtonsKeepTheirVisualCentresWithNonzeroBoundsOrigins() throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        _ = NSApp.setActivationPolicy(.prohibited)
        defer { _ = NSApp.setActivationPolicy(previousPolicy) }
        let suite = TestDefaults.name("fugue-traffic-lights-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        defer { window.close(); defaults.removeTestSuite(named: suite) }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        // Native theme widgets can normalize their size while the host is
        // positioning them. Reproduce that nested frame notification.
        let normalization = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: zoom, queue: .main) { _ in
            if zoom.frame.width == 28, zoom.frame.minX == 55 { zoom.setFrameSize(NSSize(width: 14, height: 14)) }
        }
        defer { NotificationCenter.default.removeObserver(normalization) }
        zoom.setFrameSize(NSSize(width: 28, height: 28))
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(root.convert(zoom.bounds, from: zoom).midX, 69, accuracy: 0.01)
        XCTAssertEqual(root.convert(zoom.bounds, from: zoom).midY, 23, accuracy: 0.01)
        // AppKit can change a standard button's local bounds origin while its
        // visible frame is unchanged. Positioning must use the outer frame.
        zoom.setBoundsOrigin(NSPoint(x: 7, y: 7))
        for (density, orientation, centre) in [
            (WorkspacePaneStyle.comfortable, WorkspaceTabStyle.above, CGFloat(23)),
            (.comfortable, .left, 25), (.comfortable, .right, 25),
            (.compact, .above, 19), (.compact, .left, 19), (.compact, .right, 19)
        ] {
            model.paneStyle = density; model.tabStyle = orientation
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            root.layoutSubtreeIfNeeded()
            for (index, type) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                let button = try XCTUnwrap(window.standardWindowButton(type))
                let rect = root.convert(button.bounds, from: button)
                XCTAssertEqual(rect.midX, centre + CGFloat(index) * 23, accuracy: 0.01, "\(density) \(orientation) \(type)")
                XCTAssertEqual(rect.midY, centre, accuracy: 0.01, "\(density) \(orientation) \(type)")
                let titlebarView = try XCTUnwrap(button.superview)
                XCTAssertFalse(titlebarView.isDescendant(of: root), "Standard buttons must remain in native titlebar view for group rollover hover")
                let groupTracked = titlebarView.trackingAreas.contains { area in
                    let areaInRoot = root.convert(area.rect, from: titlebarView)
                    return areaInRoot.insetBy(dx: -0.5, dy: -0.5).contains(rect)
                }
                XCTAssertTrue(groupTracked, "Native titlebar rollover NSTrackingArea must cover \(type) at (\(density), \(orientation))")
            }
        }
        XCTAssertFalse(window.isVisible)
    }
}
