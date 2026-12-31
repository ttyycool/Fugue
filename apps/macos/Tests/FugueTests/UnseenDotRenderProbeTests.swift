import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// the reference app's unseen-report dot, on a tab's tile and on the Activity eye.
@MainActor
final class UnseenDotRenderProbeTests: XCTestCase {
    /// The reference app, 2x capture of its eye's dot over the light chrome (241,238,245), centre at (15,15) of a
    /// 30 px square: a 14 px disc, (75,113,195) at the middle pixel, (103,134,205) two pixels below
    /// its top, (69,106,186) two above its bottom; a 2 px white rim; (219,216,223) to (227,224,231)
    /// in the faint ring beside it.
    func testTheDotMatchesBaselineCapture() throws {
        let bg = Color(.sRGB, red: 241 / 255, green: 238 / 255, blue: 245 / 255)
        let renderer = ImageRenderer(content: UnseenReportDot(dark: false).frame(width: 15, height: 15).background(bg))
        renderer.scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
        XCTAssertEqual(rep.pixelsWide, 30)
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return Array(p.prefix(3))
        }
        func near(_ x: Int, _ y: Int, _ expected: [Int], _ tolerance: Int, _ what: String) {
            let got = rgb(x, y)
            XCTAssertTrue(zip(got, expected).allSatisfy { abs($0 - $1) <= tolerance }, "\(what): \(got) vs the reference app \(expected)")
        }
        let blue = (0..<30).filter { let p = rgb($0, 15); return p[2] - p[0] > 45 }
        XCTAssertEqual(blue.count, 14, "a 7 pt disc")
        near(15, 15, [75, 113, 195], 6, "middle")
        near(15, 10, [103, 134, 205], 8, "upper")
        near(15, 19, [69, 106, 186], 6, "lower")
        near(15 - 9, 15, [255, 255, 255], 3, "rim, left")
        near(15 + 8, 15, [255, 255, 255], 3, "rim, right")
        near(15 + 9, 15, [219, 216, 223], 6, "faint ring, right")
        near(15, 2, [241, 238, 245], 3, "background above")
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The reference app in dark appearance, 2x capture of its eye's dot over the dark chrome (9,13,19): the same
    /// 14 px disc, brighter, (88,170,255) at the middle pixel, (172,214,255) along its top edge,
    /// (76,158,244) near its bottom, and an opaque (31,31,31) rim; no visible ring.
    func testTheDarkDotMatchesBaselineCapture() throws {
        let bg = Color(.sRGB, red: 9 / 255, green: 13 / 255, blue: 19 / 255)
        let renderer = ImageRenderer(content: UnseenReportDot(dark: true).frame(width: 15, height: 15).background(bg))
        renderer.scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
        if let dir = ProcessInfo.processInfo.environment["FUGUE_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("dot-dark.png"))
        }
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return Array(p.prefix(3))
        }
        func near(_ x: Int, _ y: Int, _ expected: [Int], _ tolerance: Int, _ what: String) {
            let got = rgb(x, y)
            XCTAssertTrue(zip(got, expected).allSatisfy { abs($0 - $1) <= tolerance }, "\(what): \(got) vs the reference app \(expected)")
        }
        XCTAssertEqual((0..<30).filter { let p = rgb($0, 15); return p[2] - p[0] > 60 }.count, 14, "a 7 pt disc")
        near(15, 15, [88, 170, 255], 8, "middle")
        near(15, 9, [170, 212, 255], 14, "top edge")
        near(15, 19, [76, 158, 244], 8, "lower")
        near(15 - 8, 15, [31, 31, 31], 3, "rim, left")
        near(15 + 8, 15, [31, 31, 31], 3, "rim, right")
        near(15 + 10, 15, [9, 13, 19], 3, "background beside")
    }

    /// With `FUGUE_RENDER_DIR` set, saves the sidebar of a hidden window whose other tab got a Done
    /// report out of view: the tile dot on that tab and the Activity eye's dot, light and dark, with
    /// the window painted active and inactive. A visual check against the reference app captures, skipped otherwise.
    func testRenderUnseenDots() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_RENDER_DIR"] else { throw XCTSkip("FUGUE_RENDER_DIR not set") }
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-unseen-probe-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        let oldShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer {
            window.close()
            let done = expectation(description: "probe PTYs reaped")
            PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: suite)
            if let oldShell { setenv("SHELL", oldShell, 1) } else { unsetenv("SHELL") }
        }
        model.tabStyle = .left
        let first = try XCTUnwrap(model.focusedPane)
        let firstTab = try XCTUnwrap(model.selectedTab)
        model.newTab(cwd: "/tmp")
        XCTAssertNotEqual(model.selectedTab, firstTab)
        let bytes = Array("\u{1b}]7501;state=done:id=probe:app=probe\u{7}".utf8)
        tc_terminal_write(first.engine, bytes, bytes.count)
        waitUntil { first.unseenStatus != nil }
        XCTAssertNotNil(first.unseenStatus, "a Done report made out of view is unseen")
        let root = try XCTUnwrap(window.contentView)
        for dark in [false, true] {
            for active in [true, false] {
                model.colorScheme = dark ? .dark : .light
                root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                model.updateWindowActivity(active: active)
                root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.1)); root.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: bitmap)
                let name = "fugue-sidebar-\(dark ? "dark" : "light")-\(active ? "active" : "inactive").png"
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}
