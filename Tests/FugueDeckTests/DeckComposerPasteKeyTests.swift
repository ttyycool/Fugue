import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// ⌘V in the real composer, the way a person presses it: the key goes to the menu bar's
/// Edit ▸ Paste (as SwiftUI's own Edit menu has it), which AppKit enables or disables by asking
/// the first responder first. Calling `paste(_:)` directly skips that question.
@MainActor
final class DeckComposerPasteKeyTests: XCTestCase {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private var savedMainMenu: NSMenu?
    private var dir = ""

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        savedMainMenu = NSApp.mainMenu
        dir = NSTemporaryDirectory() + "deck-paste-key-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        NSApp.mainMenu = savedMainMenu
        try? FileManager.default.removeItem(atPath: dir)
    }

    private struct Composer {
        let store: DeckStore
        let window: NSWindow
        let editor: DeckSubmitNSTextView
        let paste: NSMenuItem
    }

    /// The composer in an offscreen key window, its editor focused, and a main menu whose
    /// Edit ▸ Paste has no target (it goes to the first responder), like SwiftUI's.
    private func composer() throws -> Composer {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.clearContextChips()
        let size = NSSize(width: 760, height: 260)
        let hosting = NSHostingView(rootView: DeckComposerView(store: store, palette: .light, focusRequestCount: 0)
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        settle(hosting)
        var found: DeckSubmitNSTextView?
        func walk(_ v: NSView) { if let t = v as? DeckSubmitNSTextView { found = t }; v.subviews.forEach(walk) }
        walk(hosting)
        let editor = try XCTUnwrap(found)
        XCTAssertTrue(window.makeFirstResponder(editor))

        let main = NSMenu(title: "Main")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = .command
        edit.addItem(paste)
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
        return Composer(store: store, window: window, editor: editor, paste: paste)
    }

    private func settle(_ view: NSView, seconds: TimeInterval = 0.5) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            view.layoutSubtreeIfNeeded()
        }
    }

    private func commandV(_ window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                         isARepeat: false, keyCode: 9)!
    }

    /// ⌘V as AppKit routes a key equivalent: the key window first, then the main menu, whose
    /// Paste item (no target of its own) goes to the first responder in the key window that
    /// handles `paste:`, and is validated by it before it is sent. A test process is not the
    /// active app, so it has no key window; the item's target is resolved here the same way.
    private func pressCommandV(_ c: Composer) -> Bool {
        let event = commandV(c.window)
        if c.window.performKeyEquivalent(with: event) { return true }
        var responder = c.window.firstResponder
        while let r = responder, !r.responds(to: #selector(NSText.paste(_:))) { responder = r.nextResponder }
        c.paste.target = responder
        defer { c.paste.target = nil }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    private func pasteboard(_ fill: (NSPasteboard) -> Void) -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("deck-paste-key-\(UUID().uuidString)"))
        pb.clearContents()
        fill(pb)
        return pb
    }

    private func tiffImage() -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
    }

    // MARK: - Images and files become chips

    func testCommandVWithOnlyAPNGOnTheClipboardAttachesIt() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let pb = pasteboard { $0.setData(DeckTestImages.png(width: 16, height: 16), forType: .png) }
        c.editor.pasteboardForPaste = { pb }

        XCTAssertTrue(c.editor.validateUserInterfaceItem(c.paste), "Edit ▸ Paste is enabled for an image")
        XCTAssertTrue(pressCommandV(c), "⌘V is taken by Edit ▸ Paste")
        XCTAssertEqual(c.store.activeContextChips.map(\.kind), [.pastedImage])
        XCTAssertEqual(c.editor.string, "")
    }

    func testCommandVWithATIFFImageAttachesIt() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let pb = pasteboard { $0.writeObjects([self.tiffImage()]) }
        XCTAssertFalse(pb.types?.contains(.png) ?? true, "an NSImage is put on the pasteboard as TIFF")
        c.editor.pasteboardForPaste = { pb }

        XCTAssertTrue(pressCommandV(c))
        XCTAssertEqual(c.store.activeContextChips.map(\.kind), [.pastedImage])
        XCTAssertEqual(c.editor.string, "")
    }

    func testCommandVWithAFileCopiedInFinderAttachesIt() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let path = (dir as NSString).appendingPathComponent("notes.txt")
        try "hello".write(toFile: path, atomically: true, encoding: .utf8)
        let pb = pasteboard { $0.writeObjects([URL(fileURLWithPath: path) as NSURL]) }
        c.editor.pasteboardForPaste = { pb }

        XCTAssertTrue(pressCommandV(c))
        XCTAssertEqual(c.store.activeContextChips.map(\.path), [path])
        XCTAssertEqual(c.store.activeContextChips.map(\.kind), [.file])
        XCTAssertEqual(c.editor.string, "", "the file is a chip, not its path as text")
    }

    // MARK: - Text still pastes as text

    func testCommandVWithTextPastesTheText() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let pb = pasteboard { $0.setString("pasted words", forType: .string) }
        c.editor.pasteboardForPaste = { pb }

        XCTAssertTrue(c.editor.validateUserInterfaceItem(c.paste))
        XCTAssertTrue(pressCommandV(c))
        settle(c.editor, seconds: 0.1)
        XCTAssertEqual(c.editor.string, "pasted words")
        XCTAssertTrue(c.store.activeContextChips.isEmpty)
    }

    func testPasteIsDisabledWhenTheClipboardHoldsNothingToPaste() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let pb = pasteboard { _ in }
        c.editor.pasteboardForPaste = { pb }
        XCTAssertFalse(c.editor.validateUserInterfaceItem(c.paste))
    }

    func testAnImageOnTheClipboardOfAConversationOnAnotherHostIsNotOffered() throws {
        let c = try composer()
        defer { c.window.orderOut(nil) }
        let remote = DeckHostConfig(id: "devbox", name: "Devbox", isLocal: false, url: "http://10.0.0.2:7777", token: "t")
        c.store.hosts.append(DeckHostRuntime(config: remote))
        c.store.activeDraft = DeckDraftThread(hostID: remote.id, cwd: "/home/me")
        settle(c.editor, seconds: 0.2)
        let pb = pasteboard { $0.setData(DeckTestImages.png(width: 16, height: 16), forType: .png) }
        c.editor.pasteboardForPaste = { pb }
        // Edit ▸ Paste stays enabled so that pasting can say (a toast) why nothing was attached.
        XCTAssertTrue(c.editor.validateUserInterfaceItem(c.paste))
        XCTAssertFalse(c.store.attachFromPasteboard(pb))
        XCTAssertTrue(c.store.activeContextChips.isEmpty)
    }
}
