import AppKit
import CTerminal
import XCTest
@testable import Fugue

/// Explicit, offscreen real-VT benchmark. Keep machine-load timing out of the
/// ordinary functional suite; the paired Classic run supplies a local baseline.
final class RenderingPerformanceTests: XCTestCase {
    func testGlassFrameCostStaysCloseToClassicOnLargeDefaultViewport() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_RENDER_BENCHMARK"] == "1" else {
            throw XCTSkip("Run explicitly with FUGUE_RENDER_BENCHMARK=1")
        }
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 1440,height: 900),styleMask: [.borderless],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.fontSize = 12
        view.selectedTheme = try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        tc_terminal_resize(pane.engine, 200, 62)
        let text = "\u{1b}[2J\u{1b}[HGlass rendering cost: default cells plus explicit program colors\r\n\u{1b}[48;2;80;20;120mOpaque program background\u{1b}[0m\r\n"
        let bytes = Array(text.utf8); tc_terminal_write(pane.engine,bytes,bytes.count)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
        func frame(glass: Bool) -> Double {
            var value = WorkspaceInterfaceAppearance.standard; value.style = glass ? .glass : .classic
            view.interfaceAppearance = value; view.needsDisplay = true
            let start = ProcessInfo.processInfo.systemUptime
            view.cacheDisplay(in:view.bounds,to:bitmap)
            return ProcessInfo.processInfo.systemUptime - start
        }
        _ = frame(glass:false); _ = frame(glass:true)
        var classic:[Double]=[], glass:[Double]=[]
        for _ in 0..<5 { classic.append(frame(glass:false)); glass.append(frame(glass:true)) }
        let classicMedian=classic.sorted()[2], glassMedian=glass.sorted()[2]
        print("GLASS_RENDER_BENCHMARK classic=\(classicMedian) glass=\(glassMedian) ratio=\(glassMedian/classicMedian)")
        XCTAssertLessThanOrEqual(glassMedian,classicMedian*1.5+0.005,"Glass's material contrast must not reconstruct the theme once per VT cell")
        XCTAssertFalse(window.isVisible)
    }

    func testCursorBlinkDirtyRectDrawIsFasterThanFullViewportRedraw() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_RENDER_BENCHMARK"] == "1" else {
            throw XCTSkip("Run explicitly with FUGUE_RENDER_BENCHMARK=1")
        }
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.fontSize = 12
        tc_terminal_resize(pane.engine, 200, 62)
        let dense = (0..<62).map { row in
            String(format: "%02d ", row) + String(repeating: "abc->def!=ghi ", count: 14)
        }.joined(separator: "\r\n") + "\u{1b}[1;1H\u{1b}[1 q"
        let bytes = Array(dense.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let fullBitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: fullBitmap)

        let blinkRect = view.cellRect(0, 0).insetBy(dx: -1, dy: -1)
        let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: fullBitmap))

        func measureFull() -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return ProcessInfo.processInfo.systemUptime - start
        }
        func measureBlinkPartial() -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(blinkRect)
            NSGraphicsContext.restoreGraphicsState()
            return ProcessInfo.processInfo.systemUptime - start
        }

        _ = measureFull(); _ = measureBlinkPartial()
        var fullTimes: [Double] = [], blinkTimes: [Double] = []
        for _ in 0..<7 {
            fullTimes.append(measureFull())
            blinkTimes.append(measureBlinkPartial())
        }
        let fullMedian = fullTimes.sorted()[3]
        let blinkMedian = blinkTimes.sorted()[3]
        print("CURSOR_BLINK_BENCHMARK full=\(fullMedian) blinkPartial=\(blinkMedian) speedup=\(fullMedian / max(blinkMedian, 1e-9))x")
        XCTAssertLessThan(blinkMedian, fullMedian * 0.25, "Cached partial cursor-blink draw must be dramatically faster than full viewport draw")
    }

    func testMetalGlyphAtlasOffscreenThroughputVsCoreGraphics() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_RENDER_BENCHMARK"] == "1" else {
            throw XCTSkip("Run explicitly with FUGUE_RENDER_BENCHMARK=1")
        }
        guard let renderer = TerminalMetalRenderer() else {
            throw XCTSkip("No Metal device available")
        }
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.fontSize = 12
        tc_terminal_resize(pane.engine, 200, 62)
        let dense = (0..<62).map { row in
            String(format: "\u{1b}[38;2;%d;180;240m%02d ", (row * 4) % 255, row)
                + String(repeating: "func render(x) -> 0x42 ", count: 8)
                + "\u{1b}[0m"
        }.joined(separator: "\r\n")
        let bytes = Array(dense.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let fullBitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: fullBitmap)
        let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: fullBitmap))

        func measureCG() -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return ProcessInfo.processInfo.systemUptime - start
        }
        func measureMetal() throws -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            _ = try view.renderMetalOffscreenForTesting(renderer: renderer, readbackPixels: false)
            return ProcessInfo.processInfo.systemUptime - start
        }

        // Warm glyph atlas & CG caches
        _ = measureCG()
        _ = try measureMetal()

        var cgTimes: [Double] = [], metalTimes: [Double] = []
        for _ in 0..<7 {
            cgTimes.append(measureCG())
            metalTimes.append(try measureMetal())
        }
        let cgMedian = cgTimes.sorted()[3]
        let metalMedian = metalTimes.sorted()[3]
        print("METAL_VS_CG_BENCHMARK cg=\(cgMedian) metalOffscreen=\(metalMedian) ratio=\(cgMedian / max(metalMedian, 1e-9))x atlasGlyphs=\(renderer.atlas.cachedGlyphCount) hits=\(renderer.atlas.cacheHits) misses=\(renderer.atlas.cacheMisses)")
        XCTAssertGreaterThan(renderer.atlas.cacheHits, renderer.atlas.cacheMisses * 5, "Warm Metal glyph atlas must serve frames from cache")
    }
}
