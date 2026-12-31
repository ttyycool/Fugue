import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Behaviour that changed between reference app 1758 and 1853 (auto-updated
/// 2026-11-07): the Sidebar text size setting (Snappy as the default animation
/// is covered in AppearanceTests).
final class Baseline1853ParityTests: XCTestCase {
    private var suites: [String] = []
    override func tearDown() {
        for suite in suites { UserDefaults.standard.removeTestSuite(named: suite) }
        super.tearDown()
    }
    private func preferences() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-1853-test-" + UUID().uuidString)
        suites.append(suite)
        return try XCTUnwrap(TestDefaults.suite(suite))
    }

    func testSidebarTextSizeFollowsTheSystemSidebarIconSizeUntilSet() throws {
        // Build 1853's slider runs 13–15 and reads "System" at Medium (13 pt measured).
        XCTAssertEqual(SidebarTextSize.system([:]), 13)
        XCTAssertEqual(SidebarTextSize.system(["NSTableViewDefaultSizeMode": 1]), 13)
        XCTAssertEqual(SidebarTextSize.system(["NSTableViewDefaultSizeMode": 2]), 13)
        XCTAssertEqual(SidebarTextSize.system(["NSTableViewDefaultSizeMode": 3]), 15)
        XCTAssertEqual(SidebarTextSize.clamped(12), 13)
        XCTAssertEqual(SidebarTextSize.clamped(14.4), 14)
        XCTAssertEqual(SidebarTextSize.clamped(19), 15)

        let defaults = try preferences()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertNil(model.sidebarTextPointSize)
        XCTAssertEqual(model.sidebarTextSize, CGFloat(SidebarTextSize.system()))
        model.sidebarTextPointSize = 14
        XCTAssertEqual(model.sidebarTextSize, 14)
        let reopened = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { reopened.closeAll() }
        XCTAssertEqual(reopened.sidebarTextPointSize, 14)
        model.sidebarTextPointSize = nil
        XCTAssertNil(defaults.object(forKey: "sidebarTextPointSize"), "returning to System forgets the size")
    }

    func testPaddingWindowSurfaceAndFooterFollowBaseline1853() throws {
        // Workspace.terminalPaddingY is unset in reference app 1853, whose field reads 6.
        XCTAssertEqual(TerminalPaddingPreferences().vertical, 6)
        let saved = try JSONSerialization.data(withJSONObject: ["format": "fugue-terminal-padding-v1", "color": "extend", "horizontal": 10])
        XCTAssertEqual(try JSONDecoder().decode(TerminalPaddingPreferences.self, from: saved).vertical, 6)
        // the reference app's sidebar shows #F1EEF5 as (240,238,244): the colour's Display P3 components read as sRGB.
        let surface = TerminalTheme.chromeInk(0xF1EEF5)
        XCTAssertEqual(surface.redComponent * 255, 240.5, accuracy: 0.6)
        XCTAssertEqual(surface.greenComponent * 255, 238.1, accuracy: 0.6)
        XCTAssertEqual(surface.blueComponent * 255, 244.4, accuracy: 0.6)
    }
}
