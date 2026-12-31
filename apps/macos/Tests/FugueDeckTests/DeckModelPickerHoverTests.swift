import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Every row of the model picker's list takes the hover, the rows another tab brought in
/// included (user report 2026-12-18: on the favourites tab, opened from Claude's, the two Codex
/// rows showed no hover while the two Claude rows did). The list used to find the hovered row
/// among frames its rows reported; the rows a tab switch took away were still among them, at
/// the places of the rows that replaced them, and the hover went to a row no longer shown. It
/// now goes by the row's place in the list shown (`modelRowIndex`).
///
/// A pointer cannot be moved over the list of a window off the screen (SwiftUI's hover inside a
/// scroll view takes no made-up event), so the tests hold the two halves: the row a point
/// belongs to, and that the rows are laid out where that reckoning expects them.
@MainActor
final class DeckModelPickerHoverTests: XCTestCase {
    private var window: NSWindow!
    private var hosting: NSView!
    private var savedFavorites: Set<String> = []
    private var store: DeckStore!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        store = DeckStore(autoStart: false)
        savedFavorites = store.favoriteModelKeys
        // Two agents with models of their own, two of each starred.
        let json = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"opus","label":"Opus","efforts":["high"],"is_default":true},{"id":"sonnet","label":"Sonnet","efforts":["high"]},{"id":"haiku","label":"Haiku","efforts":["high"]}]},
          {"id":"cursor","display_name":"Cursor","installed":true,
           "models":[{"id":"auto","label":"Auto","efforts":[],"is_default":true},{"id":"gemini-4-neon","label":"Gemini 4 Neon","efforts":[]},{"id":"gpt-6.2-sol","label":"GPT 6.2 Sol","efforts":[]}]}
        ]}
        """#
        store.agentCatalogByHost[DeckHostConfig.localMac.id] = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        store.favoriteModelKeys = Set([(DeckAgentPreset.claude, "opus"), (.claude, "sonnet"), (.cursor, "gemini-4-neon"), (.cursor, "gpt-6.2-sol")]
            .map { DeckStore.favoriteModelKey(agent: $0.0, modelID: $0.1) })
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/me/repos/Fugue", agent: .claude)

        let size = NSSize(width: 600, height: 420)
        let view = NSHostingView(rootView: DeckModelPickerPopover(store: store, palette: .light).frame(width: size.width, height: size.height))
        view.frame = NSRect(origin: .zero, size: size)
        hosting = view
        window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.orderFrontRegardless()
        pump(0.6)
    }

    override func tearDown() async throws {
        store.favoriteModelKeys = savedFavorites
        window.orderOut(nil)
        window.contentView = nil
    }

    private func pump(_ t: TimeInterval = 0.25) {
        let deadline = Date().addingTimeInterval(t)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    /// The model list's rows, in window coordinates: the wider of the picker's scroll views at
    /// the left, inside its 6 pt inset.
    private func listRect() throws -> NSRect {
        var found: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let sv = v as? NSScrollView { found.append(sv) }
            v.subviews.forEach(collect)
        }
        collect(hosting)
        let wide = found.map { $0.convert($0.bounds, to: nil) }.filter { $0.width > 60 }.sorted { $0.minX < $1.minX }
        return try XCTUnwrap(wide.first).insetBy(dx: 6, dy: 6)
    }

    /// The middle of row `index`, at `x` points from the list's left.
    private func rowPoint(_ index: Int, x: CGFloat, in list: NSRect) -> NSPoint {
        let pitch = DeckModelPickerPopover.modelRowHeight + DeckModelPickerPopover.modelRowSpacing
        return NSPoint(x: list.minX + x, y: list.maxY - CGFloat(index) * pitch - DeckModelPickerPopover.modelRowHeight / 2)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                           pressure: type == .leftMouseDown ? 1 : 0)!
    }

    private func click(_ p: NSPoint) {
        window.sendEvent(mouse(.leftMouseDown, p))
        window.sendEvent(mouse(.leftMouseUp, p))
        pump()
    }

    func testTheRowUnderAPointIsToldByItsPlace() {
        func row(_ y: CGFloat, of count: Int = 4) -> Int? { DeckModelPickerPopover.modelRowIndex(atY: y, count: count) }
        XCTAssertEqual(row(0), 0)
        XCTAssertEqual(row(17), 0)
        XCTAssertEqual(row(34.5), 0, "half the gap under a row is still its hover")
        XCTAssertEqual(row(35), 1, "then the next row's: no point between two rows is without one")
        XCTAssertEqual(row(36), 1)
        XCTAssertEqual(row(3 * 36 + 20), 3)
        XCTAssertEqual(row(-1), 0)
        XCTAssertNil(row(-2), "above the list")
        XCTAssertNil(row(4 * 36 + 5), "under the last row")
        XCTAssertNil(row(10, of: 0))
    }

    /// The picker opens on Claude's tab; the favourites tab then lists Claude's two starred
    /// models, which the list already showed, and Cursor's two in the places of the Claude rows
    /// it took away. A click in the middle of where the reckoning puts each new row picks that
    /// row's model: the rows are 34 pt, 36 pt apart, from the top of the list.
    func testRowsAnotherTabBroughtInAreWhereTheHoverLooksForThem() throws {
        var list = try listRect()
        // The rail (46 pt) is left of the list's 6 pt inset; its first cell, the favourites', is
        // 8 pt under the top, which is the 38 pt search row and the inset above the list.
        click(NSPoint(x: list.minX - 6 - 46 + 23, y: list.maxY + 6 + 38 - 8 - 12))
        pump(0.5)
        list = try listRect()

        for (index, model) in [(3, "gpt-6.2-sol"), (2, "gemini-4-neon")] {
            let point = rowPoint(index, x: 60, in: list)
            XCTAssertEqual(DeckModelPickerPopover.modelRowIndex(atY: list.maxY - point.y, count: 4), index)
            click(point)
            XCTAssertEqual(store.effectiveComposerAgent, .cursor, "row \(index) is Cursor's")
            XCTAssertEqual(store.effectiveComposerSelectedModelID, model, "row \(index)")
        }
        click(rowPoint(1, x: 60, in: list))
        XCTAssertEqual(store.effectiveComposerAgent, .claude)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "sonnet")
    }
}
