import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves the composer's image chips drawn at 2x (a Retina
/// screen): a pasted wide screenshot with small text, a tall one and a small square image, so
/// the chip's sharpness can be looked at. A visual check, skipped otherwise.
@MainActor
final class DeckAttachmentChipRenderProbeTests: XCTestCase {
    /// A Retina screenshot of a window with small text, as PNG at 144 dpi.
    static func screenshotPNG(width: Int, height: Int, title: String) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: width / 2, height: height / 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let w = rep.size.width, h = rep.size.height
        NSColor(white: 0.97, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: w, height: h).fill()
        // Title bar and a sidebar.
        NSColor(white: 0.9, alpha: 1).setFill()
        NSRect(x: 0, y: h - 38, width: w, height: 38).fill()
        NSColor(calibratedRed: 0.93, green: 0.95, blue: 0.99, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: min(260, w * 0.28), height: h - 38).fill()
        for (i, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 14 + CGFloat(i) * 20, y: h - 26, width: 12, height: 12)).fill()
        }
        (title as NSString).draw(at: NSPoint(x: w / 2 - 80, y: h - 27), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.black,
        ])
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 0.15, alpha: 1)]
        let side: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(white: 0.35, alpha: 1)]
        var y = h - 70
        for i in 0..<40 where y > 20 {
            ("Session \(i + 1) · feature/deck" as NSString).draw(at: NSPoint(x: 18, y: y), withAttributes: side)
            y -= 24
        }
        y = h - 76
        let lines = [
            "error: Value of type 'DeckStore' has no member 'pastedThumbnail'",
            "  --> Sources/FugueDeck/UI/DeckAttachmentChips.swift:61:41",
            "Build failed after 12.4 seconds (3 errors, 1 warning)",
            "Executed 14 tests, with 0 failures (0 unexpected) in 0.208 seconds",
        ]
        for i in 0..<60 where y > 20 {
            (lines[i % lines.count] as NSString).draw(at: NSPoint(x: min(260, w * 0.28) + 24, y: y), withAttributes: body)
            y -= 20
        }
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: NSRect(x: w - 140, y: 24, width: 110, height: 30), xRadius: 7, yRadius: 7).fill()
        ("Run Tests" as NSString).draw(at: NSPoint(x: w - 118, y: 31), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white,
        ])
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    /// Draws `view` at 2x into a PNG, whatever this Mac's screens are.
    private func shoot2x<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL, settle: TimeInterval = 1.0) throws {
        let hosting = NSHostingView(rootView: view.environment(\.displayScale, 2).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let end = Date().addingTimeInterval(settle)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    func testRenderImageChipsAt2x() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: out)
        let wide = Self.screenshotPNG(width: 2880, height: 1800, title: "Fugue Agents — Build")
        try wide.write(to: outDir.appendingPathComponent("chip-source-wide.png"))
        let chips = [
            DeckPastedImages.shared.add(wide),
            DeckPastedImages.shared.add(Self.screenshotPNG(width: 900, height: 1600, title: "Phone")),
            DeckPastedImages.shared.add(Self.screenshotPNG(width: 300, height: 300, title: "Icon")),
        ]
        defer { DeckPastedImages.shared.remove(chips.map(\.id)) }
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let row = HStack(alignment: .center, spacing: 6) {
                ForEach(chips) { chip in
                    DeckAttachmentImageChip(chip: chip, palette: palette, onOpen: {}, onRemove: {})
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(palette.raisedBg)
            try shoot2x(row, size: NSSize(width: 300, height: 90), dark: dark,
                        to: outDir.appendingPathComponent("chips-2x-\(dark ? "dark" : "light").png"))
        }
    }
}
