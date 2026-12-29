import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The stars in the model picker take clicks: a row's star with or without the row's hover, and
/// the favourites cell of the rail anywhere in it, not only on its glyph.
@MainActor
final class DeckModelPickerStarTests: XCTestCase {
    private var store: DeckStore!
    private var window: NSWindow!
    private var hosting: NSView!
    private var savedFavorites: Set<String> = []

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        store = DeckStore(autoStart: false)
        savedFavorites = store.favoriteModelKeys
        store.favoriteModelKeys = []
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
        let size = NSSize(width: 600, height: 420)
        let view = NSHostingView(rootView: DeckModelPickerPopover(store: store, palette: .light).frame(width: size.width, height: size.height))
        view.frame = NSRect(origin: .zero, size: size)
        hosting = view
        window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        pump(0.6)
    }

    override func tearDown() async throws {
        store.favoriteModelKeys = savedFavorites
        window.orderOut(nil)
        window.contentView = nil
    }

    private func pump(_ t: TimeInterval = 0.2) {
        let deadline = Date().addingTimeInterval(t)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    /// The picker's scroll views in window coordinates, left to right: the model list, then the
    /// reasoning levels (the 46 pt agent rail, which scrolls too, left out).
    private func scrollRects() -> [NSRect] {
        var found: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let sv = v as? NSScrollView { found.append(sv) }
            v.subviews.forEach(collect)
        }
        collect(hosting)
        return found.map { $0.convert($0.bounds, to: nil) }.filter { $0.width > 60 }.sorted { $0.minX < $1.minX }
    }

    /// The model list's rows, in window coordinates: the list column's scroll view (the left of
    /// the two), inside its 6 pt inset. Nil when the column shows no list.
    private func listRect() -> NSRect? {
        let rects = scrollRects()
        guard rects.count == 2 else { return nil }
        return rects[0].insetBy(dx: 6, dy: 6)
    }

    /// The centre of reasoning level `index` in the right-hand column: rows 12 pt text with 6 pt
    /// above and below, 2 pt apart, inside a 7 pt inset.
    private func levelPoint(_ index: Int) -> NSPoint? {
        let rects = scrollRects()
        guard rects.count == 2 else { return nil }
        let column = rects[1].insetBy(dx: 7, dy: 7)
        return NSPoint(x: column.midX, y: column.maxY - CGFloat(index) * 28.5 - 13)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private func click(_ p: NSPoint) {
        window.sendEvent(mouse(.leftMouseDown, p))
        window.sendEvent(mouse(.leftMouseUp, p))
        pump()
    }

    /// The centre of a row's star: its 22 pt target, then 7 pt and the `⌘N` badge's column, then
    /// the row's 8 pt inset.
    private var starFromRight: CGFloat { 8 + DeckModelPickerPopover.shortcutBadgeWidth + 7 + 11 }

    func testARowsStarTakesAClickBeforeTheRowShowsItsHover() throws {
        let list = try XCTUnwrap(listRect())
        // The first row.
        click(NSPoint(x: list.maxX - starFromRight, y: list.maxY - 13.5))
        XCTAssertEqual(store.favoriteModelKeys.count, 1, "the star starred the model")
    }

    func testARowsStarTakesAClickBesideItsGlyph() throws {
        let list = try XCTUnwrap(listRect())
        click(NSPoint(x: list.maxX - starFromRight + 9, y: list.maxY - 13.5))
        XCTAssertEqual(store.favoriteModelKeys.count, 1, "a click 9 pt right of the glyph's centre starred the model")
    }

    func testTheFavouritesCellTakesAClickOffItsGlyph() throws {
        let list = try XCTUnwrap(listRect())
        // The rail (46 pt) is left of the list's 6 pt inset; its first cell is 8 pt under the top,
        // which is the 38 pt search row and the inset above the list.
        let top = list.maxY + 6 + 38
        click(NSPoint(x: list.minX - 6 - 46 + 6, y: top - 8 - 4))
        XCTAssertNil(listRect(), "the favourites tab, empty, shows no list")
    }

    /// A click on a level applies it at once (the chip shows it) and the picker stays open: there
    /// is no Done button to press, and another level is one click away.
    func testALevelClickAppliesAtOnceAndStaysOpen() throws {
        store.modelPickerOpen = true
        XCTAssertEqual(store.effectiveComposerSupportedEfforts.map(\.effort), ["low", "medium", "high", "xhigh", "max"])
        click(try XCTUnwrap(levelPoint(3)))
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh")
        XCTAssertTrue(store.modelPickerOpen, "a pick does not close it")

        click(try XCTUnwrap(levelPoint(0)))
        XCTAssertEqual(store.effectiveComposerEffort, "low")
        XCTAssertTrue(store.modelPickerOpen)
    }

    /// A click on another model applies it; its levels show at once, and a level applies.
    func testAModelClickAppliesAndShowsItsLevels() throws {
        store.modelPickerOpen = true
        let list = try XCTUnwrap(listRect())
        // The second row: rows are 34 pt (the star's 22 pt target, 6 pt above and below), 2 pt apart.
        click(NSPoint(x: list.minX + 60, y: list.maxY - (34 + 2 + 17)))
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        XCTAssertTrue(store.modelPickerOpen)
        click(try XCTUnwrap(levelPoint(4)))
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        XCTAssertEqual(store.effectiveComposerEffort, "max")
        XCTAssertTrue(store.modelPickerOpen)
    }

    /// Starring a model leaves every row where it is: the tab's order was taken when it was shown.
    func testStarringDoesNotMoveRows() throws {
        let list = try XCTUnwrap(listRect())
        let before = store.modelsForPicker(agent: .claude).map(\.modelID)
        XCTAssertGreaterThan(before.count, 2)
        // The third row's star.
        click(NSPoint(x: list.maxX - starFromRight, y: list.maxY - 2 * 36 - 13.5))
        XCTAssertEqual(store.favoriteModelKeys, [DeckStore.favoriteModelKey(agent: .claude, modelID: before[2])])
        // The third row is still that model (starred models used to jump to the top at once).
        click(NSPoint(x: list.minX + 60, y: list.maxY - 2 * 36 - 17))
        XCTAssertEqual(store.effectiveComposerSelectedModelID, before[2])
    }
}
