import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Pasting, dropping or picking files and images in the composer, and what each agent gets.
@MainActor
final class DeckAttachmentTests: XCTestCase {
    private var dir = ""

    override func setUp() async throws {
        dir = NSTemporaryDirectory() + "deck-attach-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        DeckPasteTempFiles.directoryOverride = dir + "/tmp-pasted"
        DeckAttachments.legacyDirectoryOverride = dir + "/Application Support/FugueDeck/Attachments"
    }

    override func tearDown() async throws {
        DeckPasteTempFiles.directoryOverride = nil
        DeckAttachments.legacyDirectoryOverride = nil
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func writeImage(_ name: String, width: Int = 40, height: Int = 20, dpi: Double = 72) throws -> String {
        let path = (dir as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try DeckTestImages.png(width: width, height: height, dpi: dpi).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func pasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("deck-test-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    // MARK: - Chips and the prompt

    func testAttachmentsAreNamedByTheirFullPathQuotedWhenItHasSpaces() {
        let plain = DeckContextChip(path: "/tmp/shot.png", kind: .image)
        let spaced = DeckContextChip(path: "/Users/me/Desktop/Screenshot 2026-12-07 at 10.00.00.png", kind: .image)
        let file = DeckContextChip(path: "/Users/me/notes.txt", kind: .file)
        XCTAssertEqual(plain.promptReference, "@/tmp/shot.png")
        XCTAssertEqual(spaced.promptReference, "@\"/Users/me/Desktop/Screenshot 2026-12-07 at 10.00.00.png\"")
        XCTAssertEqual(file.displayLabel, "notes.txt", "the chip shows the name, not an @ reference")
        XCTAssertEqual(DeckContextChip(path: "Sources/x.swift").promptReference, "@Sources/x.swift", "references unchanged")

        let prompt = formatDeckPromptWithChips(text: "这两张图有什么不同？", chips: [plain, spaced])
        XCTAssertEqual(prompt, "@/tmp/shot.png @\"/Users/me/Desktop/Screenshot 2026-12-07 at 10.00.00.png\"\n这两张图有什么不同？")
        XCTAssertEqual(DeckAttachments.mentionTokens(in: prompt),
                       ["/tmp/shot.png", "/Users/me/Desktop/Screenshot 2026-12-07 at 10.00.00.png"])
    }

    // MARK: - The pasteboard

    func testPastingFilesFromFinderAttachesThemByKind() throws {
        let image = try writeImage("a b.png")
        let text = (dir as NSString).appendingPathComponent("notes.txt")
        try "hello".write(toFile: text, atomically: true, encoding: .utf8)
        let folder = (dir as NSString).appendingPathComponent("folder")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        let pb = pasteboard()
        pb.writeObjects([URL(fileURLWithPath: image) as NSURL, URL(fileURLWithPath: text) as NSURL, URL(fileURLWithPath: folder) as NSURL])
        // Finder puts the files' icon on the pasteboard too: the files win.
        pb.setData(NSImage(named: NSImage.folderName)!.tiffRepresentation, forType: .tiff)
        let chips = try XCTUnwrap(DeckAttachments.chips(from: pb))
        XCTAssertEqual(chips.map(\.kind), [.image, .file, .file])
        XCTAssertEqual(chips.map(\.path), [image, text, folder + "/"])
    }

    func testPastingImageDataKeepsItInMemoryOnly() throws {
        let pb = pasteboard()
        pb.setData(DeckTestImages.png(width: 30, height: 10), forType: .png)
        let chip = try XCTUnwrap(DeckAttachments.chips(from: pb)?.first)
        XCTAssertEqual(chip.kind, .pastedImage)
        XCTAssertTrue(chip.path.hasPrefix("pasted-") && chip.path.hasSuffix(".png"), chip.path)
        XCTAssertFalse(chip.path.contains("/"), "a name, not a file")
        XCTAssertEqual(chip.promptReference, "", "not named in the text")
        let png = try XCTUnwrap(DeckPastedImages.shared.png(for: chip.id))
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/tmp-pasted"), "nothing written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: DeckAttachments.legacyDirectory))

        // Most apps copy TIFF: converted.
        let tiffBoard = pasteboard()
        let tiff = NSBitmapImageRep(data: DeckTestImages.png(width: 12, height: 8))!.tiffRepresentation!
        tiffBoard.setData(tiff, forType: .tiff)
        let converted = try XCTUnwrap(DeckAttachments.chips(from: tiffBoard)?.first)
        XCTAssertEqual(Array(try XCTUnwrap(DeckPastedImages.shared.png(for: converted.id)).prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        DeckPastedImages.shared.remove([chip.id, converted.id])
        XCTAssertNil(DeckPastedImages.shared.png(for: chip.id))
    }

    func testTheOldAttachmentsFolderIsDeletedAndNothingBesideIt() throws {
        let legacy = DeckAttachments.legacyDirectory
        let parent = (legacy as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: legacy, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: legacy + "/pasted-old.png"))
        try Data([2]).write(to: URL(fileURLWithPath: parent + "/prefs.json"))
        XCTAssertTrue(DeckAttachments.removeLegacyStore())
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy))
        XCTAssertTrue(FileManager.default.fileExists(atPath: parent + "/prefs.json"), "only the Attachments folder")
        XCTAssertFalse(DeckAttachments.removeLegacyStore(), "nothing to do the next time")
    }

    func testPlainTextIsNotAnAttachment() {
        let pb = pasteboard()
        pb.setString("just text /tmp/a.png", forType: .string)
        XCTAssertNil(DeckAttachments.chips(from: pb))

        // Text from Word or Notes with a picture of itself: pasted as text.
        let office = pasteboard()
        office.declareTypes([.string, .png], owner: nil)
        office.setString("第一段\n第二段", forType: .string)
        office.setData(DeckTestImages.png(width: 20, height: 10), forType: .png)
        XCTAssertNil(DeckAttachments.chips(from: office))

        // A browser's Copy Image: the image and its address.
        let browser = pasteboard()
        browser.declareTypes([.string, .png], owner: nil)
        browser.setString("https://example.com/cat.png", forType: .string)
        browser.setData(DeckTestImages.png(width: 20, height: 10), forType: .png)
        XCTAssertEqual(DeckAttachments.chips(from: browser)?.map(\.kind), [.pastedImage])
    }

    // MARK: - The store

    func testAttachingAddsChipsOnceAndSendingPutsThemInThePrompt() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        store.clearContextChips()
        let image = try writeImage("shot.png")
        XCTAssertTrue(store.composerTakesAttachments)
        XCTAssertTrue(store.attachFiles([DeckContextChip(path: image, kind: .image)]))
        XCTAssertTrue(store.attachFiles([DeckContextChip(path: image, kind: .image)]))
        XCTAssertEqual(store.activeContextChips.count, 1, "the same file once")

        let pb = pasteboard()
        pb.setData(DeckTestImages.png(width: 8, height: 8), forType: .png)
        XCTAssertTrue(store.attachFromPasteboard(pb))
        XCTAssertEqual(store.activeContextChips.map(\.kind), [.image, .pastedImage])
        let pasted = store.activeContextChips[1]

        store.removeContextChip(id: store.activeContextChips[0].id)
        XCTAssertEqual(store.activeContextChips.map(\.id), [pasted.id])
        XCTAssertNotNil(DeckPastedImages.shared.png(for: pasted.id))

        store.setDraftText("看看这张", for: store.activeComposerKey)
        store.sendComposerMessage()
        XCTAssertTrue(store.activeContextChips.isEmpty)
        XCTAssertNil(DeckPastedImages.shared.png(for: pasted.id), "the composer lets go of it")
        let sent = try XCTUnwrap(store.activeTranscript?.turns.last { $0.kind == .user })
        XCTAssertEqual(sent.text, "看看这张", "no path in the prompt")

        // Removing a pasted chip forgets its image.
        XCTAssertTrue(store.attachFromPasteboard(pb))
        let again = try XCTUnwrap(store.activeContextChips.first)
        store.removeContextChip(id: again.id)
        XCTAssertNil(DeckPastedImages.shared.png(for: again.id))
    }

    func testAFileCopiedInFinderIsNamedByItsOwnPathNeverCopied() throws {
        let image = try writeImage("Screen Shot.png")
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        store.clearContextChips()
        let pb = pasteboard()
        pb.writeObjects([URL(fileURLWithPath: image) as NSURL])
        XCTAssertTrue(store.attachFromPasteboard(pb))
        store.setDraftText("这张", for: store.activeComposerKey)
        store.sendComposerMessage()
        let sent = try XCTUnwrap(store.activeTranscript?.turns.last { $0.kind == .user })
        XCTAssertEqual(sent.text, "@\"\(image)\"\n这张")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/tmp-pasted"))
    }

    func testAConversationOnAnotherHostTakesNoAttachments() throws {
        let store = DeckStore(autoStart: false)
        let remote = DeckHostConfig(id: "devbox", name: "Devbox", isLocal: false, url: "http://10.0.0.2:7777", token: "t")
        store.hosts.append(DeckHostRuntime(config: remote))
        store.activeDraft = DeckDraftThread(hostID: remote.id, cwd: "/home/me")
        XCTAssertFalse(store.composerTakesAttachments)
        let image = try writeImage("shot.png")
        XCTAssertFalse(store.attachFiles([DeckContextChip(path: image, kind: .image)]))
        XCTAssertTrue(store.activeContextChips.isEmpty)
    }

    func testCommandVInTheComposerAttachesAnImageInsteadOfPastingText() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.clearContextChips()
        let size = NSSize(width: 760, height: 260)
        let hosting = NSHostingView(rootView: DeckComposerView(store: store, palette: .light, focusRequestCount: 0).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let end = Date().addingTimeInterval(0.6)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        var found: DeckSubmitNSTextView?
        func walk(_ v: NSView) { if let t = v as? DeckSubmitNSTextView { found = t }; v.subviews.forEach(walk) }
        walk(hosting)
        let editor = try XCTUnwrap(found)

        let pb = pasteboard()
        pb.setData(DeckTestImages.png(width: 16, height: 16), forType: .png)
        editor.pasteboardForPaste = { pb }
        editor.paste(nil)
        XCTAssertEqual(store.activeContextChips.map(\.kind), [.pastedImage])
        XCTAssertEqual(editor.string, "", "nothing pasted as text")
        XCTAssertTrue(DeckSubmitNSTextView.carriesAttachments(pb))
    }

    // MARK: - App-server input

    func testAppServerTurnsCarryTheImagesThePromptNames() throws {
        let image = try writeImage("with space/shot one.png")
        let other = try writeImage("b.jpg")
        let text = "@\"\(image)\" @\(other) @/no/such/file.png @Sources/x.swift 比较一下"
        let inputs = DeckAttachments.appServerInputs(for: text)
        XCTAssertEqual(inputs.count, 3)
        XCTAssertEqual(inputs[0]["type"] as? String, "text")
        XCTAssertEqual(inputs[0]["text"] as? String, text, "the text keeps the paths")
        XCTAssertEqual(inputs[1]["type"] as? String, "localImage")
        XCTAssertEqual(inputs[1]["path"] as? String, image)
        XCTAssertEqual(inputs[2]["path"] as? String, other)
        XCTAssertEqual(DeckAttachments.appServerInputs(for: "no images").count, 1)

        // Pasted images: temporary files after the ones the text names; no text item without text.
        let pasted = DeckAttachments.appServerInputs(for: "看", images: ["/tmp/x/pasted-1.png"])
        XCTAssertEqual(pasted.map { $0["type"] as? String }, ["text", "localImage"])
        XCTAssertEqual(pasted[1]["path"] as? String, "/tmp/x/pasted-1.png")
        let onlyImage = DeckAttachments.appServerInputs(for: "", images: ["/tmp/x/pasted-1.png"])
        XCTAssertEqual(onlyImage.map { $0["type"] as? String }, ["localImage"])
    }
}
