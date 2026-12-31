import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Test images: a filled rectangle at a given size and resolution.
enum DeckTestImages {
    static func png(width: Int, height: Int, dpi: Double = 72) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: Double(width) * 72 / dpi, height: Double(height) * 72 / dpi)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: rep.size.width, height: rep.size.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}

/// Images a message names, shown in the conversation and enlarged on a click.
@MainActor
final class DeckInlineImageTests: XCTestCase {
    private var dir = ""

    override func setUp() async throws {
        dir = NSTemporaryDirectory() + "deck-inline-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/docs", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func write(_ rel: String, width: Int = 64, height: Int = 32, dpi: Double = 72) throws -> String {
        let path = (dir as NSString).appendingPathComponent(rel)
        try DeckTestImages.png(width: width, height: height, dpi: dpi).write(to: URL(fileURLWithPath: path))
        return path
    }

    func testTheWaysAMessageNamesAnImage() {
        let text = """
        截图在 `docs/shot.png`，也见 ![预览](/tmp/a.png "t") 与 [链接](</tmp/b c.png>)。
        原图：/Users/me/Desktop/full.jpeg，网页 https://example.com/img/cat.webp?x=1 和 @~/pics/d.gif
        命令里的路径 `open /tmp/e.png`；不算：`store.activeTranscript`、foo.png.bak、https://example.com/page
        """
        let found = DeckInlineImages.parseCandidates(text)
        let home = NSHomeDirectory()
        XCTAssertEqual(found, [
            .path("docs/shot.png"),
            .path("/tmp/a.png"),
            .path("/tmp/b c.png"),
            .path("/Users/me/Desktop/full.jpeg"),
            .web(URL(string: "https://example.com/img/cat.webp?x=1")!),
            .path(home + "/pics/d.gif"),
        ], "in the order written, at most \(DeckInlineImages.maxPerBlock)")
        XCTAssertEqual(DeckInlineImages.parseCandidates("`open /tmp/e.png`"), [.path("/tmp/e.png")], "a command's path")
        XCTAssertEqual(DeckInlineImages.parseCandidates("`/Users/me/Desktop/Screenshot 2026-12-07 at 10.15.00.png`"),
                       [.path("/Users/me/Desktop/Screenshot 2026-12-07 at 10.15.00.png")], "a path with spaces in code")
        XCTAssertTrue(DeckInlineImages.candidates(in: "no images here, just text.").isEmpty)
        XCTAssertEqual(DeckInlineImages.parseCandidates("看 /Users/me/Desktop/full.jpeg。"), [.path("/Users/me/Desktop/full.jpeg")])
        XCTAssertEqual(DeckInlineImages.parseCandidates("![x](https://example.com/render?id=3)"),
                       [.web(URL(string: "https://example.com/render?id=3")!)], "Markdown image syntax: any address")
        XCTAssertTrue(DeckInlineImages.parseCandidates("a file foo.png.bak and https://example.com/page").isEmpty)
    }

    func testOnlyExistingLocalFilesShowAndRelativePathsUseTheFolder() throws {
        let shot = try write("docs/shot.png")
        let abs = try write("abs.png")
        let text = "`docs/shot.png` \(abs) `docs/missing.png` https://example.com/x.png"
        XCTAssertEqual(DeckInlineImages.sources(in: text, cwd: dir, isLocal: true),
                       [.file(shot), .file(abs), .web(URL(string: "https://example.com/x.png")!)])
        XCTAssertEqual(DeckInlineImages.sources(in: text, cwd: "", isLocal: true),
                       [.file(abs), .web(URL(string: "https://example.com/x.png")!)], "no folder: relative paths are not looked up")
        XCTAssertEqual(DeckInlineImages.sources(in: text, cwd: dir, isLocal: false),
                       [.web(URL(string: "https://example.com/x.png")!)], "another host's files are not on this Mac")
        // Not an image file, a folder with an image name, an empty file.
        try "x".write(toFile: dir + "/fake.png", atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: dir + "/empty.png", contents: Data())
        try FileManager.default.createDirectory(atPath: dir + "/dir.png", withIntermediateDirectories: true)
        XCTAssertEqual(DeckInlineImages.sources(in: "\(dir)/empty.png \(dir)/dir.png", cwd: dir, isLocal: true), [])
        XCTAssertNil(DeckImageInfo.read(path: dir + "/fake.png"), "not decodable: shown as a failed image")
    }

    func testImagesShowAtTheirSizeInPointsWithinTheirBox() throws {
        let retina = try write("retina.png", width: 1600, height: 1000, dpi: 144)
        let info = try XCTUnwrap(DeckImageInfo.read(path: retina))
        XCTAssertEqual(info.pixelWidth, 1600)
        XCTAssertEqual(info.pointSize, CGSize(width: 800, height: 500), "144 dpi: half the pixels, as the terminal sizes them")
        XCTAssertEqual(DeckImageInfo.fitted(info.pointSize, in: CGSize(width: 440, height: 260)), CGSize(width: 416, height: 260))
        XCTAssertEqual(DeckImageInfo.fitted(CGSize(width: 40, height: 20), in: CGSize(width: 440, height: 260)),
                       CGSize(width: 40, height: 20), "never enlarged")
    }

    func testDecodingIsBoundedAndOffTheMainThread() async throws {
        let big = try write("big.png", width: 2000, height: 1000)
        let image = await DeckImageLoader.shared.image(.file(big), maxPixel: 500)
        let cg = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, 500)
        XCTAssertEqual(cg.height, 250)
        let missing = await DeckImageLoader.shared.image(.file(dir + "/nope.png"), maxPixel: 500)
        XCTAssertNil(missing)
    }

    func testAClickOnAnImageEnlargesItAndClosingShrinksItBack() throws {
        let path = try write("docs/shot one.png")
        let store = DeckStore(autoStart: false)
        let url = try XCTUnwrap(DeckImageSource.file(path).lightboxURL)
        XCTAssertEqual(DeckImageSource(lightboxURL: url), .file(path))
        let web = URL(string: "https://example.com/a b/c.png?x=1&y=2")!
        XCTAssertEqual(DeckImageSource(lightboxURL: try XCTUnwrap(DeckImageSource.web(web).lightboxURL)), .web(web))

        XCTAssertTrue(store.openLinkInPreview(url))
        XCTAssertEqual(store.lightboxImage?.source, .file(path))
        XCTAssertFalse(store.inspectorVisible && store.previewItem != nil, "enlarged over the window, not in the side panel")
        store.closeLightbox()
        XCTAssertNil(store.lightboxImage)
    }

    // MARK: - In a window: click to enlarge, Esc or a click outside to shrink back

    private func host<V: View>(_ view: V, size: NSSize) -> (NSWindow, NSHostingView<V>) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        pump(hosting, 0.6)
        return (window, hosting)
    }

    private func pump(_ view: NSView, _ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); view.layoutSubtreeIfNeeded() }
    }

    private func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
    }

    func testClickingAnImageInAMessageEnlargesIt() throws {
        let path = try write("shot.png", width: 400, height: 200)
        let store = DeckStore(autoStart: false)
        // Selectable text, as in the row under the pointer: its selection overlay must not take
        // the click.
        let view = DeckMarkdownView(markdown: "截图：![shot](\(path))", palette: .dark)
            .environment(\.deckTextSelectable, true)
            .frame(width: 500, height: 300, alignment: .topLeading)
            .environment(\.openURL, OpenURLAction { url in store.openLinkInPreview(url) ? .handled : .systemAction })
        let (window, hosting) = host(view, size: NSSize(width: 500, height: 300))
        defer { window.orderOut(nil); window.contentView = nil }
        XCTAssertNil(store.lightboxImage)
        // The first click into a new window only brings it forward, as for a real one: on
        // empty space.
        click(window, at: NSPoint(x: 490, y: 10))
        pump(hosting, 0.2)
        XCTAssertNil(store.lightboxImage)
        // The image (400 x 200 pt) sits under the one line of text, at the left.
        click(window, at: NSPoint(x: 150, y: 300 - 130))
        pump(hosting, 0.3)
        XCTAssertEqual(store.lightboxImage?.source, .file(path))
    }

    func testEscAndAClickOutsideCloseTheEnlargedImage() throws {
        let path = try write("shot.png", width: 200, height: 100)
        var closed = 0
        // Over a conversation whose row under the pointer has selectable text, as in the window.
        let view = ZStack {
            VStack(alignment: .leading) {
                ForEach(0..<12, id: \.self) { i in
                    Text("第 \(i) 行：the quick brown fox jumps over the lazy dog").textSelection(.enabled)
                }
            }
            DeckImageLightbox(item: DeckLightboxItem(source: .file(path)), palette: .dark, onClose: { closed += 1 }, onPreview: { _ in })
        }
        .frame(width: 600, height: 400)
        let (window, hosting) = host(view, size: NSSize(width: 600, height: 400))
        defer { window.orderOut(nil); window.contentView = nil }

        // The first click into a new window only brings it forward: on the image, twice.
        for _ in 0..<2 {
            click(window, at: NSPoint(x: 300, y: 200))
            pump(hosting, 0.2)
        }
        XCTAssertEqual(closed, 0, "a click on the image itself keeps it open")
        click(window, at: NSPoint(x: 40, y: 200))
        pump(hosting, 0.2)
        XCTAssertEqual(closed, 1, "a click outside the image closes it")

        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                                   charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)!
        NSApp.postEvent(esc, atStart: false)
        let end = Date().addingTimeInterval(0.5)
        while Date() < end, closed < 2 {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        XCTAssertEqual(closed, 2, "Esc closes it")
    }
}


