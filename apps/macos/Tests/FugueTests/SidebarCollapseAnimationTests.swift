import AppKit
import SwiftUI
import XCTest
@testable import Fugue

/// Build 1853 (60 fps recordings of a two-tab session): collapsing fades the rows out as
/// they rise, expanding fades them in as they drop into place. Fugue's sidebar hosts its
/// content in a replaced NSHostingView where removal transitions do not run, so the
/// rows must outlive the collapse until its animation finishes.
final class SidebarCollapseAnimationTests: XCTestCase {
    private final class Probe: ObservableObject {
        @Published var collapsed = false
        var appeared = 0, disappeared = 0
    }
    private struct Harness: View {
        @ObservedObject var probe: Probe
        let motion: Animation?
        var body: some View {
            VStack(spacing: 0) {
                SidebarCollapsibleRows(collapsed: probe.collapsed, motion: motion) {
                    Text("row").frame(height: 32)
                        .onAppear { probe.appeared += 1 }
                        .onDisappear { probe.disappeared += 1 }
                }
            }.frame(width: 200, height: 100, alignment: .top)
        }
    }
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func host(_ probe: Probe, motion: Animation?) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Harness(probe: probe, motion: motion))
        window.orderBack(nil); spin(0.1)
        return window
    }

    func testCollapsingRowsStayUntilTheirAnimationEnds() {
        let probe = Probe()
        let window = host(probe, motion: WorkspaceAnimationStyle.snappy.animation(reduceMotion: false))
        defer { window.close() }
        XCTAssertEqual(probe.appeared, 1)
        probe.collapsed = true; spin(0.03)
        XCTAssertEqual(probe.disappeared, 0, "the rows animate out rather than vanish")
        spin(0.8)
        XCTAssertEqual(probe.disappeared, 1, "and leave once collapsed")
        probe.collapsed = false; spin(0.5)
        XCTAssertEqual(probe.appeared, 2, "expanding brings them back")
    }

    func testWithoutMotionRowsLeaveAtOnce() {
        let probe = Probe()
        let window = host(probe, motion: nil)
        defer { window.close() }
        probe.collapsed = true; spin(0.05)
        XCTAssertEqual(probe.disappeared, 1)
        XCTAssertEqual(SidebarCollapsibleRows<EmptyView>.collapseRise, 6)
        XCTAssertEqual(SidebarCollapsibleRows<EmptyView>.expandDrop, 14)
    }
}
