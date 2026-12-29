import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class HorizontalTabAppearanceTests: XCTestCase {
    struct Reference: Decodable {
        struct Sample: Decodable {
            let name, paneStyle, track, divider, surface, strokeOuter, strokeInner: String
            let dark: Bool
            let tabHeight, captionOrigin, trackOutset: CGFloat
        }
        let tabWidth, tabStride, selectionInset, strokeBand, dividerWidth, dividerHeight: CGFloat
        let cases: [Sample]
    }
    private func reference() throws -> Reference {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "reference-horizontal-tabs", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: file))
    }
    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { find(type, in: $0) }
    }
    func testNativeTabGeometryAndPaintMatchIndependentInstalledSamples() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        let suite = TestDefaults.name("fugue-horizontal-reference-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        let oldShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // A tab's caption includes its directory. In a checkout with a long path that text reaches the
        // points sampled for the track and surface colours, so the fixture uses a fixed short directory.
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer {
            window.close()
            let done = expectation(description: "Appearance fixture PTYs reaped")
            PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: suite)
            if let oldShell { setenv("SHELL", oldShell, 1) } else { unsetenv("SHELL") }
        }
        model.newTab(); model.newTab()
        for i in model.tabs.indices { model.tabs[i].label = "Python" }
        let ids = model.tabs.map(\.id), root = try XCTUnwrap(window.contentView), reference = try reference()
        func settle() {
            root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.06)); root.layoutSubtreeIfNeeded()
            // The reference is an active-window sample. Keep this fixture hidden
            // while selecting that model paint state explicitly, including after
            // appearance callbacks observe the intentionally non-key NSWindow.
            model.updateWindowActivity(active:true)
            root.layoutSubtreeIfNeeded();RunLoop.main.run(until:Date().addingTimeInterval(0.03));root.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible)
        }
        for sample in reference.cases {
            model.colorScheme = sample.dark ? .dark : .light
            model.paneStyle = try XCTUnwrap(WorkspacePaneStyle(rawValue: sample.paneStyle)); settle()
            let strip = try XCTUnwrap(find(NativeTabStripView.self, in: root).first)
            let rows = try ids.map { try XCTUnwrap(strip.tabFrames[$0]) }
            XCTAssertEqual(rows[0].width, reference.tabWidth)
            XCTAssertEqual(rows[0].height, sample.tabHeight)
            XCTAssertEqual(rows[1].minX - rows[0].minX, reference.tabStride)
            XCTAssertEqual(rows[0].maxX - rows[1].minX, 1)
            let colors = WorkspaceThemeRoles.defaults(dark: sample.dark)
            func hex(_ s: String) -> UInt32 { UInt32(s.dropFirst(), radix: 16)! }
            XCTAssertEqual(colors.horizontalTabTrack, hex(sample.track))
            XCTAssertEqual(colors.horizontalTabDivider, hex(sample.divider))
            XCTAssertEqual(colors.horizontalTabStrokeOuter, hex(sample.strokeOuter))
            XCTAssertEqual(colors.horizontalTabStrokeInner, hex(sample.strokeInner))
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            func sampleColor(_ documentPoint: NSPoint, _ expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
                var point = strip.host.convert(documentPoint, to: root)
                if !root.isFlipped { point.y = root.bounds.height - point.y }
                // cacheDisplay writes declared sRGB PNG bytes; colorAt wraps
                // them as genericRGB. An extra ICC conversion changes the bytes.
                let color = try XCTUnwrap(bitmap.colorAt(x: Int(point.x * CGFloat(bitmap.pixelsWide) / root.bounds.width),
                    y: Int(point.y * CGFloat(bitmap.pixelsHigh) / root.bounds.height)))
                let value = hex(expected)
                XCTAssertEqual(color.redComponent, CGFloat(value >> 16) / 255, accuracy: 2.0 / 255, sample.name, file: file, line: line)
                XCTAssertEqual(color.greenComponent, CGFloat(value >> 8 & 255) / 255, accuracy: 2.0 / 255, sample.name, file: file, line: line)
                XCTAssertEqual(color.blueComponent, CGFloat(value & 255) / 255, accuracy: 2.0 / 255, sample.name, file: file, line: line)
            }
            try sampleColor(NSPoint(x: rows[0].minX + 210, y: rows[0].midY), sample.track)
            try sampleColor(NSPoint(x: rows[0].minX + 210, y: rows[0].minY - sample.trackOutset + 0.5), sample.track)
            try sampleColor(NSPoint(x: rows[1].minX + 0.25, y: rows[1].midY), sample.divider)
            try sampleColor(NSPoint(x: rows[2].minX + 210, y: rows[2].midY), sample.surface)
            try sampleColor(NSPoint(x: rows[2].minX + 210, y: rows[2].minY + 1.25), sample.strokeOuter)
            try sampleColor(NSPoint(x: rows[2].minX + 210, y: rows[2].minY + 1.75), sample.strokeInner)
            if sample.dark {
                model.selectTab(ids[1]); settle(); root.cacheDisplay(in: root.bounds, to: bitmap)
                try sampleColor(NSPoint(x: rows[1].minX + 0.25, y: rows[1].midY), sample.track)
                try sampleColor(NSPoint(x: rows[2].minX + 0.25, y: rows[2].midY), sample.track)
                model.selectTab(ids[2]); settle(); root.cacheDisplay(in: root.bounds, to: bitmap)
            }
            let output = repo.appendingPathComponent(".cache/tab-appearance-offscreen")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(sample.name + ".png"))
        }
        // The selected tab paints above a one-point overlap. Other shared edges
        // resolve in visual order rather than Dictionary iteration order.
        model.paneStyle = .comfortable; settle()
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: root).first)
        let a = try XCTUnwrap(strip.tabFrames[ids[0]]), b = try XCTUnwrap(strip.tabFrames[ids[1]])
        let shared = NSPoint(x: (a.maxX + b.minX) / 2, y: a.midY)
        XCTAssertEqual(strip.tab(at: shared), ids[1])
        model.selectTab(ids[0]); settle(); XCTAssertEqual(strip.tab(at: shared), ids[0])
        model.colorScheme = .dark; model.closeTab(ids[1]); model.closeTab(ids[2]); settle()
        let only = try XCTUnwrap(strip.tabFrames[ids[0]])
        let single = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: single)
        let band = strip.host.convert(NSPoint(x: only.midX, y: only.minY - 0.5), to: root)
        let pixel = try XCTUnwrap(single.colorAt(x: Int(band.x * CGFloat(single.pixelsWide) / root.bounds.width),
            y: Int(band.y * CGFloat(single.pixelsHigh) / root.bounds.height)))
        XCTAssertEqual(pixel.redComponent, 9.0 / 255, accuracy: 2.0 / 255, "The single-tab reference has no shared track")
        XCTAssertEqual(pixel.greenComponent, 13.0 / 255, accuracy: 2.0 / 255)
        XCTAssertEqual(pixel.blueComponent, 19.0 / 255, accuracy: 2.0 / 255)
    }
}
