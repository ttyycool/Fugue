import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how attachments and images look: the composer with
/// an attached image, a file and a reference; a conversation whose prompt and reply name
/// images; an image enlarged over the window. A visual check, skipped otherwise.
@MainActor
final class DeckImageRenderProbeTests: XCTestCase {
    private func sampleImage(_ path: String, width: Int, height: Int, hue: CGFloat, label: String) throws {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        // 144 dpi, as a Retina screenshot.
        rep.size = NSSize(width: width / 2, height: height / 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let w = rep.size.width, h = rep.size.height
        NSGradient(starting: NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1),
                   ending: NSColor(hue: hue + 0.12, saturation: 0.7, brightness: 0.55, alpha: 1))!
            .draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: -35)
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: NSRect(x: w * 0.08, y: h * 0.12, width: w * 0.5, height: h * 0.62), xRadius: 14, yRadius: 14).fill()
        NSColor.black.withAlphaComponent(0.25).setFill()
        for i in 0..<5 {
            NSBezierPath(roundedRect: NSRect(x: w * 0.12, y: h * 0.62 - CGFloat(i) * h * 0.1, width: w * 0.42 - CGFloat(i % 3) * 30, height: h * 0.04),
                         xRadius: 4, yRadius: 4).fill()
        }
        (label as NSString).draw(at: NSPoint(x: w * 0.64, y: h * 0.45), withAttributes: [
            .font: NSFont.systemFont(ofSize: h * 0.09, weight: .bold), .foregroundColor: NSColor.white,
        ])
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }

    private func shoot<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL, settle: TimeInterval = 1.2) throws {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let end = Date().addingTimeInterval(settle)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    private struct Samples {
        let dir: String
        let pasted: String
        let before: String
        let after: String
    }

    private func makeSamples() throws -> Samples {
        let dir = NSTemporaryDirectory() + "deck-image-probe-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let samples = Samples(dir: dir, pasted: dir + "/pasted-20261207-101500-a1b2c3.png", before: dir + "/before.png",
                              after: dir + "/Screenshot 2026-12-07 at 10.15.00.png")
        try sampleImage(samples.pasted, width: 1600, height: 1000, hue: 0.55, label: "Pasted")
        try sampleImage(samples.before, width: 1200, height: 700, hue: 0.02, label: "Before")
        try sampleImage(samples.after, width: 1800, height: 900, hue: 0.33, label: "After")
        return samples
    }

    /// A conversation whose prompt and reply name images, and an image enlarged.
    func testRenderInlineImagesAndLightbox() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let samples = try makeSamples()
        defer { try? FileManager.default.removeItem(atPath: samples.dir) }
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let suffix = dark ? "dark" : "light"
            let store = DeckStore(autoStart: false)
            store.loadDemoShowcase()
            let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "codex-demo-1")
            let transcript = DeckStructuredTranscript(
                agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil, approval: nil,
                turns: [
                    DeckTranscriptTurn(id: "u1", kind: .user, text: "@\(samples.pasted)\n这个界面的间距对吗？"),
                    DeckTranscriptTurn(id: "a1", kind: .assistant, text: """
                    左侧卡片的内边距不一致。修改前是这样 ![before](\(samples.before))，我已把修改后的截图保存在 `\(samples.after)`：

                    - 卡片内边距统一为 16 pt
                    - 标题与正文间距改为 8 pt
                    """),
                ],
                viewport_tail: ""
            )
            store.appServerTranscripts[key] = transcript
            store.activeTranscript = transcript
            try shoot(
                DeckConversationView(store: store, palette: palette).background(palette.canvasBg),
                size: NSSize(width: 900, height: 900), dark: dark,
                to: URL(fileURLWithPath: out).appendingPathComponent("conversation-images-\(suffix).png"),
                settle: 2.0
            )
            try shoot(
                ZStack {
                    palette.canvasBg
                    DeckImageLightbox(item: DeckLightboxItem(source: .file(samples.after)), palette: palette, onClose: {}, onPreview: { _ in })
                },
                size: NSSize(width: 1000, height: 700), dark: dark,
                to: URL(fileURLWithPath: out).appendingPathComponent("lightbox-\(suffix).png")
            )
        }
    }

    /// The composer with a pasted image, an attached image, an attached file and a reference.
    func testRenderComposerAttachments() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let samples = try makeSamples()
        defer { try? FileManager.default.removeItem(atPath: samples.dir) }
        let notes = samples.dir + "/release notes.txt"
        try "notes".write(toFile: notes, atomically: true, encoding: .utf8)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let store = DeckStore(autoStart: false)
            store.loadDemoShowcase()
            store.clearContextChips()
            // A pasted screenshot is kept in memory; the others are files on disk.
            store.attachFiles([
                DeckPastedImages.shared.add(try Data(contentsOf: URL(fileURLWithPath: samples.pasted))),
                DeckContextChip(path: samples.after, kind: .image),
                DeckContextChip(path: notes, kind: .file),
            ])
            store.attachContextChip(path: "Sources/FugueDeck/Core/DeckStore.swift")
            store.setDraftText("这两张截图哪里不一样？", for: store.activeComposerKey)
            try shoot(
                VStack { Spacer(); DeckComposerView(store: store, palette: palette, focusRequestCount: 0).frame(maxWidth: 760) }
                    .padding(20).background(palette.canvasBg),
                size: NSSize(width: 820, height: 320), dark: dark,
                to: URL(fileURLWithPath: out).appendingPathComponent("composer-attachments-\(dark ? "dark" : "light").png")
            )
        }
    }
}
