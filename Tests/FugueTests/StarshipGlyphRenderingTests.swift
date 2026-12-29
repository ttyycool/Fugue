import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class StarshipGlyphRenderingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private func renderRetinaBitmap(view: TerminalView) throws -> NSBitmapImageRep {
        let scale: CGFloat = 2.0
        let widthPx = Int((view.bounds.width * scale).rounded())
        let heightPx = Int((view.bounds.height * scale).rounded())
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: widthPx,
            pixelsHigh: heightPx,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.displayIfNeeded()
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    func testStarshipCapsuleAndSupplementaryNerdFontIconMatchReferenceGeometryAndColors() throws {
        let suite = TestDefaults.name("fugue-starship-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertTrue(model.improveTextContrast)

        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 160, height: 64)
        view.dark = false
        view.selectedTheme = WorkspaceThemes.theme("lavender-postcard")
        view.fontSize = 12
        view.typography = TerminalTypography.standard
        view.improveTextContrast = model.effectiveTextContrast

        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        let prompt = "\u{1b}[?25l\u{1b}[2J\u{1b}[2;2H"
            + "\u{1b}[38;2;22;93;255m\u{e0b6}"
            + "\u{1b}[48;2;22;93;255;38;2;255;255;255m\u{f0035}\u{1b}[1m ~ "
            + "\u{1b}[0m\u{1b}[38;2;22;93;255m\u{e0b4} "
            + "\u{1b}[1;38;2;166;227;161m\u{2714}\u{1b}[0m "
        let bytes = Array(prompt.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let rep = try renderRetinaBitmap(view: view)
        let previewURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".cache/starship-rendered-preview.png")
        if let png = rep.representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? png.write(to: previewURL)
        }

        let sx = CGFloat(rep.pixelsWide) / view.bounds.width
        let sy = CGFloat(rep.pixelsHigh) / view.bounds.height

        func isBlue(_ color: NSColor) -> Bool {
            guard let rgb = color.usingColorSpace(.sRGB) else { return false }
            return rgb.blueComponent > 0.75 && rgb.redComponent < 0.35
        }
        func isWhiteOnBlue(_ color: NSColor) -> Bool {
            guard let rgb = color.usingColorSpace(.sRGB) else { return false }
            return rgb.redComponent > 0.80 && rgb.greenComponent > 0.80 && rgb.blueComponent > 0.90
        }

        // Row 1 (1-based line 2): col 1 = U+E0B6, cols 2..5 = pill body, col 6 = U+E0B4, col 8 = ✔
        let leftCapRect = view.cellRect(1, 1)
        let bodyRect = view.cellRect(3, 1)
        let rightCapRect = view.cellRect(6, 1)
        let appleRect = view.cellRect(2, 1)
        let checkRect = view.cellRect(8, 1)

        func blueVerticalSpan(in cellRect: NSRect, sampleXFraction: CGFloat) throws -> (minY: Int, maxY: Int) {
            let x = Int((cellRect.minX + cellRect.width * sampleXFraction) * sx)
            let searchTop = max(0, Int((cellRect.minY - 6) * sy))
            let searchBottom = min(rep.pixelsHigh - 1, Int((cellRect.maxY + 6) * sy))
            var ys: [Int] = []
            for y in searchTop...searchBottom {
                if let c = rep.colorAt(x: x, y: y), isBlue(c) {
                    ys.append(y)
                }
            }
            let first = try XCTUnwrap(ys.first, "Expected blue pixels at x=\(x)")
            let last = try XCTUnwrap(ys.last)
            return (first, last)
        }

        // Sample right inside the inner seam of left cap (x fraction 0.92) and right cap (x fraction 0.08)
        let bodySpan = try blueVerticalSpan(in: bodyRect, sampleXFraction: 0.5)
        let leftCapSpan = try blueVerticalSpan(in: leftCapRect, sampleXFraction: 0.92)
        let rightCapSpan = try blueVerticalSpan(in: rightCapRect, sampleXFraction: 0.08)

        XCTAssertEqual(leftCapSpan.minY, bodySpan.minY, accuracy: 1, "Left Powerline cap top must align with cell background")
        XCTAssertEqual(leftCapSpan.maxY, bodySpan.maxY, accuracy: 1, "Left Powerline cap bottom must align with cell background")
        XCTAssertEqual(rightCapSpan.minY, bodySpan.minY, accuracy: 1, "Right Powerline cap top must align with cell background")
        XCTAssertEqual(rightCapSpan.maxY, bodySpan.maxY, accuracy: 1, "Right Powerline cap bottom must align with cell background")

        // Verify Supplementary PUA-A U+F0035 Apple icon rendered from bundled SymbolsNF and is vertically centered
        var whiteXs: [Int] = []
        var whiteYs: [Int] = []
        for y in Int(appleRect.minY * sy)..<Int(appleRect.maxY * sy) {
            for x in Int(appleRect.minX * sx)..<Int((appleRect.maxX + appleRect.width * 0.5) * sx) {
                if let c = rep.colorAt(x: x, y: y), isWhiteOnBlue(c) {
                    whiteXs.append(x)
                    whiteYs.append(y)
                }
            }
        }
        XCTAssertGreaterThan(whiteYs.count, 40, "Bundled SymbolsNF must render Supplementary PUA-A U+F0035")
        let iconMidY = Double(try XCTUnwrap(whiteYs.min()) + (try XCTUnwrap(whiteYs.max()))) / 2.0
        let pillMidY = Double(bodySpan.minY + bodySpan.maxY) / 2.0
        XCTAssertEqual(iconMidY, pillMidY, accuracy: 1.5, "PUA icon must be vertically centered in the cell")

        // Starship's #a6e3a1 checkmark is text, not a graphics element: the default contrast
        // correction raises it to 4.5:1 over the light theme's background, as Build 1853 does.
        let check = TerminalColorContrast.adjusted(0xa6e3a1, over: 0xf7f4fb)
        XCTAssertGreaterThanOrEqual(TerminalColorContrast.ratio(check, 0xf7f4fb), 4.5)
        var foundPastelGreen = false
        for y in Int(checkRect.minY * sy)..<Int(checkRect.maxY * sy) {
            for x in Int(checkRect.minX * sx)..<Int(checkRect.maxX * sx) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = Int((c.redComponent * 255).rounded())
                let g = Int((c.greenComponent * 255).rounded())
                let b = Int((c.blueComponent * 255).rounded())
                if abs(r - Int(check >> 16 & 255)) <= 8 && abs(g - Int(check >> 8 & 255)) <= 8 && abs(b - Int(check & 255)) <= 8 {
                    foundPastelGreen = true
                    break
                }
            }
            if foundPastelGreen { break }
        }
        XCTAssertTrue(foundPastelGreen, "Default contrast policy must draw Starship's checkmark at the corrected color")
    }

    func testMinimumContrastExemptionPreservesPowerlineAndBlockColorsWhenContrastEnabled() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 140, height: 48)
        view.dark = false
        view.selectedTheme = WorkspaceThemes.theme("lavender-postcard")
        view.improveTextContrast = true

        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        // Light pastel #a6e3a1 over light background #f7f4fb would darken under 4.5:1 if not exempted
        let seq = "\u{1b}[?25l\u{1b}[2J\u{1b}[1;1H"
            + "\u{1b}[38;2;166;227;161m\u{e0b6}"
            + "\u{1b}[48;2;166;227;161m "
            + "\u{1b}[0m\u{1b}[38;2;166;227;161m\u{e0b4}\u{2588}\u{1b}[0m"
        let bytes = Array(seq.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let rep = try renderRetinaBitmap(view: view)
        let sx = CGFloat(rep.pixelsWide) / view.bounds.width
        let sy = CGFloat(rep.pixelsHigh) / view.bounds.height

        func sampleCenterRGB(col: Int, xFraction: CGFloat = 0.5) throws -> (Int, Int, Int) {
            let r = view.cellRect(col, 0)
            let x = Int((r.minX + r.width * xFraction) * sx)
            let y = Int(r.midY * sy)
            let c = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            return (
                Int((c.redComponent * 255).rounded()),
                Int((c.greenComponent * 255).rounded()),
                Int((c.blueComponent * 255).rounded())
            )
        }

        let bgRGB = try sampleCenterRGB(col: 1)
        let leftCapRGB = try sampleCenterRGB(col: 0, xFraction: 0.85)
        let rightCapRGB = try sampleCenterRGB(col: 2, xFraction: 0.15)
        let fullBlockRGB = try sampleCenterRGB(col: 3, xFraction: 0.5)

        XCTAssertEqual(leftCapRGB.0, bgRGB.0, accuracy: 2)
        XCTAssertEqual(leftCapRGB.1, bgRGB.1, accuracy: 2)
        XCTAssertEqual(leftCapRGB.2, bgRGB.2, accuracy: 2)
        XCTAssertEqual(rightCapRGB.1, bgRGB.1, accuracy: 2)
        XCTAssertEqual(fullBlockRGB.1, bgRGB.1, accuracy: 2)
    }

    func testBundledSymbolsFontResolvesFromPackagedResourcesWithoutBundleModule() throws {
        // Default SwiftPM resolution via FugueResources.bundle finds the compressed font.
        let defaultURL = try XCTUnwrap(TerminalCustomGlyphs.bundledSymbolsFontURL())
        XCTAssertEqual(defaultURL.lastPathComponent, "SymbolsNerdFont-Regular.ttf.lzfse")

        // Decompressed font loads cleanly via CTFontCreateWithFontDescriptor with PostScript name SymbolsNF.
        let font = try XCTUnwrap(TerminalCustomGlyphs.bundledSymbolsFont(size: 14))
        XCTAssertEqual(CTFontCopyPostScriptName(font as CTFont) as String, "SymbolsNF")
        XCTAssertTrue(TerminalFontFallbacks.covers("\u{f0035}", font: font))

        // Packaged .app fallback resolves from mainResourceURL/Fugue_Fugue.bundle even when resourceBundle is nil.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-symbols-bundle-\(UUID().uuidString)", isDirectory: true)
        let fontDir = tempRoot.appendingPathComponent("Fugue_Fugue.bundle/SymbolFonts", isDirectory: true)
        try FileManager.default.createDirectory(at: fontDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let fakeFont = fontDir.appendingPathComponent("SymbolsNerdFont-Regular.ttf.lzfse")
        try Data([0x62, 0x76, 0x78, 0x32]).write(to: fakeFont)

        let packagedURL = try XCTUnwrap(
            TerminalCustomGlyphs.bundledSymbolsFontURL(resourceBundle: nil, mainResourceURL: tempRoot)
        )
        XCTAssertEqual(packagedURL.standardizedFileURL, fakeFont.standardizedFileURL)
    }
}
