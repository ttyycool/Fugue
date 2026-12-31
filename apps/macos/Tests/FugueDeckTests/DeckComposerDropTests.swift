import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Files and images dropped anywhere on the composer's box (its padding, the empty space under the
/// text, the bottom row of controls, the editor itself) go to the composer, exactly as a drop on
/// the composer's editor does (`DeckComposerDropView`); the rest of the chat column takes none.
/// Deck's whole window is hosted offscreen; which view a drag goes to is asked of AppKit's own drag
/// hit test (`_hitTest:dragTypes:`, what a real drag uses: the topmost view registered for one of
/// the drag's types), and the drag is then delivered to that view the way AppKit delivers it:
/// entered, updated, prepare, perform.
@MainActor
final class DeckComposerDropTests: XCTestCase {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    /// A drag in progress, as AppKit hands it to a destination.
    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        weak var draggingDestinationWindow: NSWindow?
        init(_ pasteboard: NSPasteboard, at location: NSPoint, in window: NSWindow) {
            draggingPasteboard = pasteboard
            draggingLocation = location
            draggingDestinationWindow = window
        }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .link] }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                    classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private var dir = ""
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        dir = NSTemporaryDirectory() + "deck-composer-drop-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for window in windows { window.orderOut(nil); window.contentView = nil }
        windows = []
        try? FileManager.default.removeItem(atPath: dir)
    }

    private let size = NSSize(width: 1280, height: 780)

    /// Deck's window, offscreen: sidebar, the demo conversation and the inspector.
    private func deck(_ configure: (DeckStore) -> Void = { _ in }, palette: DeckPalette = .light) -> (DeckStore, NSWindow) {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.clearContextChips()
        configure(store)
        let hosting = NSHostingView(rootView: DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        windows.append(window)
        settle(hosting, seconds: 0.8)
        return (store, window)
    }

    private func settle(_ view: NSView, seconds: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            view.layoutSubtreeIfNeeded()
        }
    }

    private func views<T: NSView>(_ type: T.Type, in window: NSWindow) -> [T] {
        var found: [T] = []
        func walk(_ v: NSView) { if let t = v as? T { found.append(t) }; v.subviews.forEach(walk) }
        if let root = window.contentView { walk(root) }
        return found
    }

    private func frame(of view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }

    /// The view a drag carrying `types` goes to at `point` (window coordinates), as AppKit
    /// picks it for a real drag.
    private func destination(at point: NSPoint, types: [NSPasteboard.PasteboardType], in window: NSWindow) throws -> NSView? {
        let root = try XCTUnwrap(window.contentView)
        let sel = NSSelectorFromString("_hitTest:dragTypes:")
        guard root.responds(to: sel) else { throw XCTSkip("AppKit has no _hitTest:dragTypes: here") }
        typealias HitTest = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSPoint>, NSSet) -> AnyObject?
        let hit = unsafeBitCast(root.method(for: sel), to: HitTest.self)
        var p = point
        return hit(root, sel, &p, NSSet(array: types.map(\.rawValue))) as? NSView
    }

    private func pasteboard(_ fill: (NSPasteboard) -> Void) -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("deck-composer-drop-\(UUID().uuidString)"))
        pb.clearContents()
        fill(pb)
        return pb
    }

    private func file(_ name: String) throws -> String {
        let path = (dir as NSString).appendingPathComponent(name)
        try "hello".write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// A drag of `pasteboard` over `point`, delivered to the view AppKit picks there, then
    /// released unless `release` is false. Returns that view and whether it took the drop.
    @discardableResult
    private func drop(_ pasteboard: NSPasteboard, at point: NSPoint, in window: NSWindow, release: Bool = true,
                      file: StaticString = #filePath, line: UInt = #line) throws -> (view: NSView?, took: Bool) {
        let types = pasteboard.types ?? []
        guard let target = try destination(at: point, types: types, in: window) else { return (nil, false) }
        let info = Drag(pasteboard, at: point, in: window)
        let entered = target.draggingEntered(info)
        guard !entered.isEmpty else { return (target, false) }
        for _ in 0..<3 { _ = target.draggingUpdated(info); settle(target, seconds: 0.02) }
        guard release else { return (target, false) }
        guard target.prepareForDragOperation(info) else {
            target.draggingExited(info)
            return (target, false)
        }
        let took = target.performDragOperation(info)
        target.concludeDragOperation(info)
        target.draggingEnded(info)
        settle(target, seconds: 0.1)
        return (target, took)
    }

    /// The composer's box and points of the window (AppKit coordinates) on and off it.
    private struct Spots {
        var box: NSRect
        /// The box's top-left padding, outside the editor.
        var padding: NSPoint
        /// The editor, under its first line (empty while the draft is short).
        var underText: NSPoint
        /// The bottom row: beside the + button, and on the model picker side.
        var bottomLeft: NSPoint
        var bottomRight: NSPoint
        var editor: NSPoint
        var conversation: NSPoint?
        var header: NSPoint
        var sidebar: NSPoint
        var inspector: NSPoint?
    }

    private func spots(_ window: NSWindow) throws -> Spots {
        let zones = views(DeckComposerDropView.self, in: window)
        XCTAssertEqual(zones.count, 1, "one drop zone: the composer's box")
        let zone = try XCTUnwrap(zones.first, "the composer's drop zone")
        let box = frame(of: zone)
        let editorView = try XCTUnwrap(views(DeckSubmitNSTextView.self, in: window).first, "the composer")
        let editorFrame = frame(of: editorView)
        XCTAssertTrue(box.contains(editorFrame.insetBy(dx: 1, dy: 1)), "the zone covers the editor")
        XCTAssertGreaterThan(box.minY + 2, 0)
        XCTAssertGreaterThan(editorFrame.minY - box.minY, 24, "the bottom row is in the box, under the editor")
        let list = views(DeckConversationListView.self, in: window).first.map(frame(of:))
        if let list { XCTAssertFalse(box.intersects(list.insetBy(dx: 1, dy: 1)), "the zone is the box, not the conversation") }
        XCTAssertLessThan(box.height, 320, "the zone is the box, not the column")
        let sidebarEdge = box.minX - 40
        let inspectorX = box.maxX + 80
        return Spots(
            box: box,
            padding: NSPoint(x: box.minX + 6, y: box.maxY - 4),
            underText: NSPoint(x: editorFrame.midX, y: editorFrame.minY + 6),
            bottomLeft: NSPoint(x: box.minX + 40, y: box.minY + 16),
            bottomRight: NSPoint(x: box.maxX - 90, y: box.minY + 16),
            editor: NSPoint(x: editorFrame.midX, y: editorFrame.midY),
            conversation: list.map { NSPoint(x: $0.midX, y: $0.midY) },
            header: NSPoint(x: box.midX, y: size.height - 22),
            sidebar: NSPoint(x: max(20, min(120, sidebarEdge - 100)), y: size.height / 2),
            inspector: inspectorX < size.width ? NSPoint(x: inspectorX, y: size.height / 2) : nil
        )
    }

    private func fileDrag(_ path: String) -> NSPasteboard {
        pasteboard { $0.writeObjects([URL(fileURLWithPath: path) as NSURL]) }
    }

    // MARK: - Anywhere on the box: what a drop on the editor does

    func testAFileDroppedOnTheBoxEndsUpAsWhenDroppedOnTheEditor() throws {
        let (store, window) = deck()
        let s = try spots(window)
        let path = try file("notes.txt")
        XCTAssertTrue(s.box.contains(s.padding) && s.box.contains(s.bottomLeft) && s.box.contains(s.bottomRight))

        // On the editor's own drag handling (called directly), as before.
        let editor = try XCTUnwrap(views(DeckSubmitNSTextView.self, in: window).first)
        let editorDrag = Drag(fileDrag(path), at: s.editor, in: window)
        XCTAssertEqual(editor.draggingEntered(editorDrag), .copy)
        XCTAssertTrue(editor.performDragOperation(editorDrag))
        settle(editor, seconds: 0.1)
        let byEditor = store.activeContextChips
        XCTAssertEqual(byEditor.map(\.kind), [.file])
        XCTAssertEqual(byEditor.map(\.path), [path])
        let textByEditor = editor.string

        let places: [(String, (Spots) -> NSPoint)] = [
            ("padding", { $0.padding }), ("under the text", { $0.underText }), ("editor", { $0.editor }),
            ("bottom row, + side", { $0.bottomLeft }), ("bottom row, model side", { $0.bottomRight }),
        ]
        for (name, place) in places {
            store.clearContextChips()
            window.makeFirstResponder(nil)
            settle(editor, seconds: 0.1)
            // The chips row comes and goes with the chips: the box is measured again each time.
            let result = try drop(fileDrag(path), at: place(try spots(window)), in: window)
            XCTAssertTrue(result.view is DeckComposerDropView, "\(name): the drag goes to the box's zone, not \(String(describing: result.view))")
            XCTAssertTrue(result.took, name)
            XCTAssertEqual(store.activeContextChips, byEditor, "\(name): the same chip as a drop on the editor")
            XCTAssertEqual(editor.string, textByEditor, "\(name): no path typed as text")
            XCTAssertTrue(window.firstResponder === editor, "\(name): the caret goes to the composer")
        }
    }

    func testAnImageDroppedOnTheBottomRowIsAttached() throws {
        let (store, window) = deck()
        let s = try spots(window)
        let result = try drop(pasteboard { $0.setData(DeckTestImages.png(width: 16, height: 16), forType: .png) },
                              at: s.bottomRight, in: window)
        XCTAssertTrue(result.view is DeckComposerDropView)
        XCTAssertTrue(result.took)
        XCTAssertEqual(store.activeContextChips.map(\.kind), [.pastedImage])
    }

    func testANewConversationsBoxTakesADropButNotTheSpaceAroundIt() throws {
        let (store, window) = deck { store in
            store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: NSTemporaryDirectory(), agent: .claude)
        }
        XCTAssertNotNil(store.draftHero, "the composer is in the middle of the new conversation")
        let s = try spots(window)
        let path = try file("plan.md")

        // Above the headline: the empty part of the new conversation takes nothing.
        let above = try drop(fileDrag(path), at: NSPoint(x: s.box.midX, y: size.height - 90), in: window)
        XCTAssertFalse(above.view is DeckComposerDropView)
        XCTAssertFalse(above.took)
        XCTAssertTrue(store.activeContextChips.isEmpty)

        // The box's bottom row does.
        let result = try drop(fileDrag(path), at: s.bottomLeft, in: window)
        XCTAssertTrue(result.view is DeckComposerDropView)
        XCTAssertTrue(result.took)
        XCTAssertEqual(store.activeContextChips.map(\.path), [path])
    }

    func testAConversationOnAnotherHostGetsThePathAsTextAsTheEditorDoes() throws {
        let (store, window) = deck { store in
            let remote = DeckHostConfig(id: "devbox", name: "Devbox", isLocal: false, url: "http://10.0.0.2:7777", token: "t")
            store.hosts.append(DeckHostRuntime(config: remote))
            store.activeDraft = DeckDraftThread(hostID: remote.id, cwd: "/home/me")
        }
        let s = try spots(window)
        let path = try file("remote.txt")
        let result = try drop(fileDrag(path), at: s.padding, in: window)
        XCTAssertTrue(result.view is DeckComposerDropView)
        XCTAssertTrue(result.took)
        XCTAssertTrue(store.activeContextChips.isEmpty, "a conversation on another host takes no attachments")
        XCTAssertEqual(store.toastMessage, "远端主机上的对话暂不支持附件")
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), path, "the path goes in as text, as the editor's own drop does")
    }

    // MARK: - The rest of the window

    func testTheConversationAndTheHeaderTakeNoDrops() throws {
        let (store, window) = deck()
        let s = try spots(window)
        let conversation = try XCTUnwrap(s.conversation, "the conversation shows")
        let editor = try XCTUnwrap(views(DeckSubmitNSTextView.self, in: window).first)
        let path = try file("elsewhere.txt")
        for (name, point) in [("conversation", conversation), ("header", s.header)] {
            let result = try drop(fileDrag(path), at: point, in: window)
            XCTAssertFalse(result.view is DeckComposerDropView, "\(name): not the composer's zone")
            XCTAssertFalse(result.took, "\(name): not taken")
            XCTAssertTrue(store.activeContextChips.isEmpty, name)
            XCTAssertEqual(editor.string, "", name)
        }
        XCTAssertFalse(try XCTUnwrap(views(DeckComposerDropView.self, in: window).first).isTargeted)
    }

    func testTextDragsAreNotTakenAndStillReachTheEditor() throws {
        let (store, window) = deck()
        let s = try spots(window)
        let zone = try XCTUnwrap(views(DeckComposerDropView.self, in: window).first)
        let editor = try XCTUnwrap(views(DeckSubmitNSTextView.self, in: window).first)

        // AppKit does not send text drags to the zone: over the editor they reach the editor.
        let text = pasteboard { $0.setString("some words", forType: .string) }
        let textTypes = text.types ?? []
        let overEditor = try destination(at: s.editor, types: textTypes, in: window)
        XCTAssertTrue(overEditor === editor, "a text drag over the editor goes to it, not \(String(describing: overEditor)); types \(textTypes), editor takes \(editor.registeredDraggedTypes)")
        XCTAssertFalse(try destination(at: s.padding, types: textTypes, in: window) is DeckComposerDropView)

        // And were one delivered to it, the zone refuses it and shows nothing.
        let info = Drag(text, at: s.padding, in: window)
        XCTAssertEqual(zone.draggingEntered(info), [])
        XCTAssertFalse(zone.isTargeted)
        XCTAssertFalse(zone.prepareForDragOperation(info))
        XCTAssertFalse(zone.performDragOperation(info))
        XCTAssertTrue(store.activeContextChips.isEmpty)
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), "")
    }

    func testClicksPassThroughTheZone() throws {
        let (_, window) = deck()
        let s = try spots(window)
        // `hitTest(_:)` takes a point in the superview's coordinates: the window's, for the frame view.
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let editor = try XCTUnwrap(views(DeckSubmitNSTextView.self, in: window).first)
        let scroll = editor.enclosingScrollView ?? editor
        for (name, point) in [("editor", s.editor), ("under the text", s.underText), ("padding", s.padding),
                              ("bottom row, + side", s.bottomLeft), ("bottom row, model side", s.bottomRight)] {
            let hit = frameView.hitTest(point)
            XCTAssertNotNil(hit, name)
            XCTAssertFalse(hit is DeckComposerDropView, "\(name): a click reaches the composer, not the zone")
            if name == "editor" || name == "under the text" {
                XCTAssertTrue(hit === editor || hit?.isDescendant(of: scroll) == true,
                              "\(name): a click reaches the editor, not \(String(describing: hit))")
            }
        }
    }

    func testTheSidebarAndTheInspectorKeepTheirOwnDrops() throws {
        let (store, window) = deck { $0.inspectorVisible = true }
        let s = try spots(window)
        XCTAssertFalse(try destination(at: s.sidebar, types: [.fileURL], in: window) is DeckComposerDropView, "the sidebar")
        let inspector = try XCTUnwrap(s.inspector, "the inspector shows")
        XCTAssertTrue(store.inspectorVisible && store.hasActiveThread)
        XCTAssertFalse(try destination(at: inspector, types: [.fileURL], in: window) is DeckComposerDropView, "the inspector")
        XCTAssertTrue(try destination(at: s.padding, types: [.fileURL], in: window) is DeckComposerDropView)
    }

    // MARK: - The drop target

    func testTheTargetShowsWhileAFileIsOverTheBoxAndGoesOnExitWithoutRefreshingTheRows() throws {
        let (store, window) = deck()
        let s = try spots(window)
        let zone = try XCTUnwrap(views(DeckComposerDropView.self, in: window).first)
        let list = try XCTUnwrap(views(DeckConversationListView.self, in: window).first)
        settle(list, seconds: 0.3)
        let updatesBefore = list.itemUpdates
        XCTAssertFalse(zone.isTargeted)

        let path = try file("a.txt")
        let pb = fileDrag(path)
        _ = try drop(pb, at: s.bottomLeft, in: window, release: false)
        XCTAssertTrue(zone.isTargeted, "the target shows while the file is over the box")
        settle(list, seconds: 0.2)
        zone.draggingExited(Drag(pb, at: try XCTUnwrap(s.conversation), in: window))
        XCTAssertFalse(zone.isTargeted, "and goes when it leaves")
        settle(list, seconds: 0.2)
        XCTAssertEqual(list.itemUpdates, updatesBefore, "the drag did not refresh the conversation")
        XCTAssertTrue(store.activeContextChips.isEmpty)
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the window with a file over the composer's box, light
    /// and dark, in a conversation and in a new one (`deck-composer-drop-{light,dark}.png`, a crop
    /// around the box `deck-composer-drop-box-{light,dark}.png`, `deck-composer-drop-draft-{light,dark}.png`).
    func testRenderTheDropTarget() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"], !out.isEmpty else {
            throw XCTSkip("FUGUE_DECK_RENDER_DIR not set")
        }
        func save(_ root: NSView, _ rect: NSRect, _ name: String) throws {
            let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: rect))
            root.cacheDisplay(in: rect, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
        }
        for palette in [DeckPalette.light, .dark] {
            let scheme = palette.isDark ? "dark" : "light"
            for draft in [false, true] {
                let (_, window) = deck({ store in
                    store.inspectorVisible = true
                    if draft { store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: NSTemporaryDirectory(), agent: .claude) }
                }, palette: palette)
                let s = try spots(window)
                let path = try file("render.txt")
                _ = try drop(fileDrag(path), at: s.bottomLeft, in: window, release: false)
                let root = try XCTUnwrap(window.contentView)
                settle(root, seconds: 0.4)
                try save(root, root.bounds, draft ? "deck-composer-drop-draft-\(scheme).png" : "deck-composer-drop-\(scheme).png")
                if !draft {
                    let box = root.convert(s.box, from: nil).insetBy(dx: -30, dy: -30).intersection(root.bounds)
                    try save(root, box, "deck-composer-drop-box-\(scheme).png")
                }
            }
        }
    }
}
