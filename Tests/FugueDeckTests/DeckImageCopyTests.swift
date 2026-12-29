import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import FugueDeck

/// 复制图片: a right-click on an image in the conversation or enlarged, or ⌘C over the enlarged
/// one, puts the original on the clipboard as an image and a file.
@MainActor
final class DeckImageCopyTests: XCTestCase {
    private var dir = ""
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        dir = NSTemporaryDirectory() + "deck-copy-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        DeckImageCopy.directoryOverride = dir + "/copied"
        pasteboard = NSPasteboard(name: NSPasteboard.Name("deck-copy-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
    }

    override func tearDown() async throws {
        DeckImageCopy.directoryOverride = nil
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func store() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.linkPasteboard = { [pasteboard] in pasteboard! }
        return store
    }

    private func write(_ data: Data, _ name: String) throws -> String {
        let path = dir + "/" + name
        try data.write(to: URL(fileURLWithPath: path))
        return path
    }

    /// `frames` images of `width` x `height` as `type`.
    private func encoded(_ type: UTType, width: Int, height: Int, frames: Int = 1, properties: [CFString: Any] = [:]) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(data: DeckTestImages.png(width: width, height: height))?.cgImage)
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(out, type.identifier as CFString, frames, nil))
        for _ in 0..<frames { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func copy(_ source: DeckImageSource, in store: DeckStore) async {
        store.copyImage(source)
        await store.imageCopy?.value
    }

    private func pixels(_ data: Data?) throws -> CGSize {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(data)))
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    private var copiedFile: URL? {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first
    }

    /// The original's bytes, not the 6144 px the enlarged image is decoded at, with the file and
    /// a TIFF of the same size, and no text a paste could show instead.
    func testALargePNGIsCopiedAsItIs() async throws {
        let data = DeckTestImages.png(width: 7000, height: 40, dpi: 144)
        let path = try write(data, "wide shot.png")
        let store = store()
        await copy(.file(path), in: store)
        XCTAssertEqual(pasteboard.data(forType: .png), data)
        XCTAssertEqual(copiedFile?.path, URL(fileURLWithPath: path).path)
        let tiff = pasteboard.data(forType: .tiff)
        XCTAssertEqual(try pixels(tiff), CGSize(width: 7000, height: 40))
        XCTAssertEqual(NSBitmapImageRep(data: try XCTUnwrap(tiff))?.size.width, 3500, "its resolution goes along")
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1, "one image, pasted once")
        XCTAssertEqual(store.toastMessage, "已复制图片")
        XCTAssertFalse(store.toastIsWarning)
    }

    /// A photo taken upright: its bytes as they are, its TIFF turned the way it shows.
    func testAJPEGKeepsItsBytesAndItsTIFFStandsUpright() async throws {
        let data = try encoded(.jpeg, width: 80, height: 40, properties: [kCGImagePropertyOrientation: 6])
        // The type is read from the bytes, whatever the file is called.
        await copy(.file(try write(data, "photo.png")), in: store())
        XCTAssertEqual(pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)), data)
        XCTAssertNil(pasteboard.pasteboardItems?.first?.data(forType: .png))
        XCTAssertEqual(try pixels(pasteboard.data(forType: .tiff)), CGSize(width: 40, height: 80))
    }

    func testAGIFKeepsItsFrames() async throws {
        let data = try encoded(.gif, width: 30, height: 20, frames: 3)
        let path = try write(data, "anim.gif")
        await copy(.file(path), in: store())
        let copied = try XCTUnwrap(pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.gif.identifier)))
        XCTAssertEqual(CGImageSourceCreateWithData(copied as CFData, nil).map(CGImageSourceGetCount), 3)
        XCTAssertEqual(copiedFile?.path, URL(fileURLWithPath: path).path)
    }

    /// Images a prompt carried and pasted ones have no file: the clipboard names one written for it.
    func testImagesThatAreNotFilesGetOne() async throws {
        let store = store()
        let sent = DeckTestImages.png(width: 33, height: 21)
        let turn = try XCTUnwrap(DeckTurnImages.shared.image(data: sent))
        await copy(.turn(turn.hash), in: store)
        XCTAssertEqual(pasteboard.data(forType: .png), sent)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(copiedFile)), sent)
        XCTAssertEqual(copiedFile?.pathExtension, "png")

        let pasted = DeckTestImages.png(width: 34, height: 22)
        let chip = DeckPastedImages.shared.add(pasted)
        defer { DeckPastedImages.shared.remove([chip.id]) }
        await copy(.pasted(chip.id), in: store)
        XCTAssertEqual(pasteboard.data(forType: .png), pasted)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(copiedFile)), pasted)

        DeckImageCopy.purgeOldFiles()
        XCTAssertNotNil(try copiedFile?.checkResourceIsReachable(), "still named by the clipboard")
        DeckImageCopy.purgeOldFiles(now: Date().addingTimeInterval(25 * 3600))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: DeckImageCopy.directory), [])
    }

    func testAnImageThatIsGoneLeavesTheClipboardAlone() async throws {
        let store = store()
        let path = try write(DeckTestImages.png(width: 20, height: 10), "gone.png")
        XCTAssertTrue(DeckImageCopy.isAvailable(.file(path)))
        // Decoded and on screen when it is deleted.
        let shown = await DeckImageLoader.shared.image(.file(path), maxPixel: 256)
        XCTAssertNotNil(shown)
        try FileManager.default.removeItem(atPath: path)
        XCTAssertFalse(DeckImageCopy.isAvailable(.file(path)), "greyed")

        let fake = try write(Data("not an image".utf8), "fake.png")
        XCTAssertFalse(DeckImageCopy.isAvailable(.file(fake)))
        for source: DeckImageSource in [.file(path), .file(fake), .turn("0000000000000000"), .pasted("none")] {
            store.toastMessage = nil
            await copy(source, in: store)
            XCTAssertEqual(pasteboard.string(forType: .string), "before", "\(source)")
            XCTAssertEqual(store.toastMessage, "无法复制：原图已删除或读不出来", "\(source)")
            XCTAssertTrue(store.toastIsWarning)
        }
        XCTAssertFalse(DeckImageCopy.isAvailable(.turn("0000000000000000")))
    }

    /// The last copy wins: of two images, and of something copied while the image was read.
    func testTheLatestCopyWins() async throws {
        let store = store()
        let first = try write(DeckTestImages.png(width: 20, height: 10), "1.png")
        let second = try write(DeckTestImages.png(width: 24, height: 12), "2.png")
        store.copyImage(.file(first))
        let replaced = store.imageCopy
        await copy(.file(second), in: store)
        await replaced?.value
        XCTAssertEqual(copiedFile?.lastPathComponent, "2.png")

        store.copyImage(.file(first))
        pasteboard.clearContents()
        pasteboard.setString("newer", forType: .string)
        await store.imageCopy?.value
        XCTAssertEqual(pasteboard.string(forType: .string), "newer")
    }

    /// What the menu's item does: through the window's `openURL`, as a click that enlarges does.
    func testTheMenusLinkCopies() async throws {
        let store = store()
        let path = try write(DeckTestImages.png(width: 20, height: 10), "a b.png")
        let web = DeckImageSource.web(URL(string: "https://example.com/a.png?x=1&y=2")!)
        XCTAssertEqual(DeckImageSource(copyURL: try XCTUnwrap(web.copyURL)), web)
        let url = try XCTUnwrap(DeckImageSource.file(path).copyURL)
        XCTAssertNil(DeckImageSource(lightboxURL: url))
        XCTAssertTrue(store.openClickedLink(url, modifiers: []))
        await store.imageCopy?.value
        XCTAssertEqual(copiedFile?.lastPathComponent, "a b.png")
        XCTAssertNil(store.lightboxImage, "copied, not enlarged")
    }

    /// ⌘C over the enlarged image, unless text is selected in the input that has the focus.
    func testCommandCOverTheEnlargedImage() throws {
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        input.string = "draft"
        let key = DeckCopyKeyView()
        content.addSubview(input)
        content.addSubview(key)
        window.contentView = content
        defer { window.contentView = nil }
        func press(_ character: String, _ flags: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: character,
                                           charactersIgnoringModifiers: character, isARepeat: false, keyCode: 8))
        }
        window.makeFirstResponder(input)
        input.setSelectedRange(NSRange(location: 5, length: 0))
        XCTAssertTrue(key.takes(try press("c", .command, in: window)), "only a caret in the input")
        input.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertFalse(key.takes(try press("c", .command, in: window)), "the selected text is copied")
        window.makeFirstResponder(nil)
        XCTAssertTrue(key.takes(try press("c", .command, in: window)))
        XCTAssertFalse(key.takes(try press("c", [.command, .shift], in: window)))
        XCTAssertFalse(key.takes(try press("c", [], in: window)))
        XCTAssertFalse(key.takes(try press("v", .command, in: window)))
        let other = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 50, height: 50),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        XCTAssertFalse(key.takes(try press("c", .command, in: other)), "another window's ⌘C is its own")
    }
}
