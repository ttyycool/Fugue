import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// the reference app's unseen-report dot, which Deck draws as Fugue's terminal does: on a tab's tile and on the eye.
@MainActor
final class DeckUnseenDotTests: XCTestCase {
    /// The same capture of the reference app as Fugue's `UnseenDotRenderProbeTests`: a 14 px disc at 2x,
    /// (75,113,195) in the middle, a 2 px white rim, a faint ring beside it.
    func testTheDotMatchesBaselineCapture() throws {
        let bg = Color(.sRGB, red: 241 / 255, green: 238 / 255, blue: 245 / 255)
        let renderer = ImageRenderer(content: DeckUnseenReportDot(dark: false).frame(width: 15, height: 15).background(bg))
        renderer.scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return Array(p.prefix(3))
        }
        func near(_ x: Int, _ y: Int, _ expected: [Int], _ tolerance: Int, _ what: String) {
            let got = rgb(x, y)
            XCTAssertTrue(zip(got, expected).allSatisfy { abs($0 - $1) <= tolerance }, "\(what): \(got) vs the reference app \(expected)")
        }
        XCTAssertEqual((0..<30).filter { let p = rgb($0, 15); return p[2] - p[0] > 45 }.count, 14, "a 7 pt disc")
        near(15, 15, [75, 113, 195], 6, "middle")
        near(15, 10, [103, 134, 205], 8, "upper")
        near(15, 19, [69, 106, 186], 6, "lower")
        near(15 + 8, 15, [255, 255, 255], 3, "rim")
        near(15 + 9, 15, [219, 216, 223], 6, "faint ring")
    }

    /// The reference app in dark appearance (the capture Fugue's `UnseenDotRenderProbeTests` uses): a brighter
    /// disc, (88,170,255) in the middle, and an opaque (31,31,31) rim.
    func testTheDarkDotMatchesBaselineCapture() throws {
        let bg = Color(.sRGB, red: 9 / 255, green: 13 / 255, blue: 19 / 255)
        let renderer = ImageRenderer(content: DeckUnseenReportDot(dark: true).frame(width: 15, height: 15).background(bg))
        renderer.scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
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
        near(15 + 8, 15, [31, 31, 31], 3, "rim")
        near(15 + 10, 15, [9, 13, 19], 3, "background beside")
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the demo window's sidebar (an unseen tab, and the
    /// eye's dot), light and dark, for comparison with the reference app. Skipped otherwise.
    func testRenderSidebarWithUnseenTab() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let store = DeckStore(autoStart: false)
            store.loadDemoShowcase()
            store.isDarkMode = dark
            XCTAssertTrue(store.hasUnseenReports, "the demo has an unseen tab")
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 1300, height: 800)
            let root = DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "deck-sidebar-dark.png" : "deck-sidebar-light.png"))
        }
    }
}
