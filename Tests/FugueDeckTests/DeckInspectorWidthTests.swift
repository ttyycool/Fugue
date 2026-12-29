import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Takes a press as in the window in front: one off every screen is never key, and there a press
/// beside a text field would only bring the window forward.
private final class FrontHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The side panel's width in Fugue Agents' whole window, offscreen, dragged by its divider with
/// mouse events as AppKit delivers them.
@MainActor
final class DeckInspectorWidthTests: XCTestCase {
    private var window: NSWindow!
    private var store: DeckStore!
    private var savedDefaults: [String: Any?] = [:]
    private let height: CGFloat = 760

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        for key in ["fugue.deck.sidebarWidth.v1", "fugue.deck.inspectorWidth.v1", "fugue.deck.terminalHeight.v1"] {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        closeWindow()
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = [:]
    }

    // MARK: - The window

    private func openWindow(width: CGFloat) {
        store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let root = DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(minWidth: 960, minHeight: 620)
        window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: width, height: height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = FrontHostingView(rootView: root)
        window.orderFrontRegardless()
        resize(to: width)
    }

    private func closeWindow() {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
    }

    private func resize(to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: height))
        spin(0.4)
    }

    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            // A window off every screen gets no layout pass of its own from the display.
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    /// The conversation's column and the side panel, left to right, by the drag area each has
    /// across its top row.
    private func columns() throws -> (main: NSRect, panel: NSRect) {
        var found: [NSRect] = []
        func walk(_ view: NSView) {
            if String(describing: type(of: view)).contains("DraggableHeaderNSView") { found.append(view.convert(view.bounds, to: nil)) }
            view.subviews.forEach(walk)
        }
        walk(try XCTUnwrap(window.contentView))
        let tops = found.filter { $0.maxY > height - 60 && $0.minX >= 200 }.sorted { $0.minX < $1.minX }
        XCTAssertEqual(tops.count, 2, "the conversation's top row and the side panel's: \(found)")
        return (try XCTUnwrap(tops.first), try XCTUnwrap(tops.last))
    }

    private func send(_ type: NSEvent.EventType, x: CGFloat) {
        let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: height / 2), modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        window.sendEvent(event)
        spin(0.02)
    }

    /// Presses the divider and moves the pointer by `delta`; the panel's width after each step.
    @discardableResult
    private func dragDivider(by delta: CGFloat, steps: Int = 8) throws -> [CGFloat] {
        let start = try columns().panel.minX - DeckResizableDivider.thickness / 2
        send(.leftMouseDown, x: start)
        var widths: [CGFloat] = []
        for step in 1...steps {
            send(.leftMouseDragged, x: start + delta * CGFloat(step) / CGFloat(steps))
            widths.append(try columns().panel.width)
        }
        send(.leftMouseUp, x: start + delta)
        spin(0.1)
        return widths
    }

    // MARK: - How wide it goes

    func testTheSidePanelDragsAsWideAsTheWindowLeavesIt() throws {
        var widest: [CGFloat] = []
        for width: CGFloat in [1200, 1440, 1920] {
            openWindow(width: width)
            try dragDivider(by: -width)
            let (main, panel) = try columns()
            XCTAssertEqual(panel.maxX, width, accuracy: 1, "the panel ends at the window's edge at \(width)")
            XCTAssertEqual(main.minX, store.sidebarWidth, accuracy: 1, "the sidebar keeps its width at \(width)")
            XCTAssertGreaterThanOrEqual(main.width, 280, "the conversation keeps room at \(width)")
            widest.append(panel.width)
            closeWindow()
        }
        XCTAssertGreaterThanOrEqual(widest[1], 1440 * 0.6, "most of a common window")
        XCTAssertEqual(widest[1] - widest[0], 240, accuracy: 1, "every point the window gains is the panel's to take")
        XCTAssertEqual(widest[2] - widest[1], 480, accuracy: 1)
    }

    func testTheSidePanelFollowsThePointer() throws {
        openWindow(width: 1440)
        XCTAssertEqual(try columns().panel.width, 436, accuracy: 0.5, "its width until it is dragged")
        let widths = try dragDivider(by: -400)
        for (step, width) in widths.enumerated() {
            XCTAssertEqual(width, 436 + 400 * CGFloat(step + 1) / 8, accuracy: 1, "step \(step)")
        }
        // Past the narrowest it stops, as before.
        try dragDivider(by: 900)
        XCTAssertEqual(try columns().panel.width, 310, accuracy: 0.5)
    }

    // MARK: - The width dragged to

    func testTheWidthIsKeptAcrossClosingThePanelAndRelaunching() throws {
        openWindow(width: 1440)
        try dragDivider(by: -380)
        let dragged = try columns().panel.width
        XCTAssertEqual(dragged, 816, accuracy: 1)

        store.inspectorVisible = false
        spin(0.3)
        store.inspectorVisible = true
        spin(0.3)
        XCTAssertEqual(try columns().panel.width, dragged, accuracy: 0.5)

        closeWindow()
        openWindow(width: 1440)
        XCTAssertEqual(try columns().panel.width, dragged, accuracy: 0.5, "after a relaunch")
    }

    func testTheSidePanelGivesWayInANarrowerWindowAndComesBack() throws {
        openWindow(width: 1440)
        try dragDivider(by: -380)
        let dragged = try columns().panel.width
        for width: CGFloat in [1200, 1000, 960] {
            resize(to: width)
            let (main, panel) = try columns()
            XCTAssertEqual(main.minX, store.sidebarWidth, accuracy: 1, "nothing is pushed out of the window at \(width)")
            XCTAssertEqual(panel.maxX, width, accuracy: 1, "nothing is pushed out of the window at \(width)")
            XCTAssertLessThan(panel.width, dragged)
            XCTAssertGreaterThanOrEqual(panel.width, 310)
            XCTAssertGreaterThanOrEqual(main.width, 280)
        }
        resize(to: 1440)
        XCTAssertEqual(try columns().panel.width, dragged, accuracy: 0.5, "the width dragged to, once it fits again")

        // Opened in a narrow window, it still has the width it was dragged to for a wide one.
        closeWindow()
        openWindow(width: 1100)
        XCTAssertLessThan(try columns().panel.width, dragged)
        resize(to: 1440)
        XCTAssertEqual(try columns().panel.width, dragged, accuracy: 0.5)
    }

    /// Drawn narrower than it was dragged to, the panel moves from where it is, with no dead
    /// stretch before it follows the pointer.
    func testDraggingAPanelThatGaveWayStartsFromTheWidthShown() throws {
        openWindow(width: 1440)
        try dragDivider(by: -380)
        resize(to: 1100)
        let shown = try columns().panel.width
        let widths = try dragDivider(by: 80)
        XCTAssertEqual(try XCTUnwrap(widths.first), shown - 10, accuracy: 1)
        XCTAssertEqual(try columns().panel.width, shown - 80, accuracy: 1)
        resize(to: 1440)
        XCTAssertEqual(try columns().panel.width, shown - 80, accuracy: 1, "the width it was last dragged to")
    }

    /// Pulled wider where it cannot go wider, a panel that gave way does not forget its width.
    func testPullingAgainstTheLimitOfANarrowWindowKeepsTheWiderWidth() throws {
        openWindow(width: 1440)
        try dragDivider(by: -380)
        let dragged = try columns().panel.width
        resize(to: 1100)
        let shown = try columns().panel.width
        try dragDivider(by: -60)
        XCTAssertEqual(try columns().panel.width, shown, accuracy: 0.5)
        resize(to: 1440)
        XCTAssertEqual(try columns().panel.width, dragged, accuracy: 0.5)
    }

    func testTheWidestComesFromTheWindowAndTheSidebar() {
        let used = DeckInspectorWidth.conversationMinimum + DeckResizableDivider.thickness
        XCTAssertEqual(DeckInspectorWidth.widest(inColumns: 1440, sidebar: 264), 1440 - 264 - used)
        XCTAssertEqual(DeckInspectorWidth.widest(inColumns: 1440, sidebar: 0), 1440 - used, "the sidebar hidden")
        XCTAssertEqual(DeckInspectorWidth.widest(inColumns: 2560, sidebar: 264), 2560 - 264 - used)
        XCTAssertEqual(DeckInspectorWidth.widest(inColumns: 700, sidebar: 264), DeckInspectorWidth.minimum, "never under its narrowest")
    }

    func testASavedWidthIsNotCut() {
        XCTAssertEqual(DeckStore.clampedInspectorWidth(1500), 1500)
        XCTAssertEqual(DeckStore.clampedInspectorWidth(120), 310)
    }

    // MARK: - The conversation beside it

    /// Beside the widest panel the composer's controls stay in the conversation's column, and the
    /// model picker they open in the window.
    func testTheComposerFitsBesideTheWidestPanel() throws {
        openWindow(width: 1440)
        XCTAssertGreaterThan(store.modelPickerTriggerFrame.width, 100, "the model with its effort, in full")
        try dragDivider(by: -1440)
        let (main, _) = try columns()
        for (index, thread) in store.allUnifiedThreads.enumerated() {
            store.selectThreadByIndex(index + 1)
            spin(0.3)
            let trigger = store.modelPickerTriggerFrame
            XCTAssertGreaterThanOrEqual(trigger.minX, main.minX + 20 + 8 + 28, "\(thread.title): right of the + button")
            XCTAssertLessThanOrEqual(trigger.maxX, main.maxX - 20 - 8 - 32, "\(thread.title): left of the send button")
            XCTAssertGreaterThanOrEqual(trigger.width, 60, "\(thread.title): its model still reads")
            let place = DeckRootView.modelPickerPlacement(trigger: trigger, in: CGSize(width: 1440, height: height))
            XCTAssertGreaterThanOrEqual(1440 - place.trailing - DeckModelPickerPopover.width, 8, "the picker is inside the window")
        }
        try dragDivider(by: 1440)
        spin(0.2)
        XCTAssertGreaterThanOrEqual(store.modelPickerTriggerFrame.width, 100)
    }

    // MARK: - The sidebar

    func testTheSidebarKeepsItsOwnLimits() throws {
        openWindow(width: 1440)
        func dragSidebar(by delta: CGFloat) {
            let start = store.sidebarWidth - 3
            send(.leftMouseDown, x: start)
            for step in 1...6 { send(.leftMouseDragged, x: start + delta * CGFloat(step) / 6) }
            send(.leftMouseUp, x: start + delta)
            spin(0.1)
        }
        dragSidebar(by: 500)
        XCTAssertEqual(store.sidebarWidth, 360, accuracy: 0.5)
        XCTAssertEqual(try columns().panel.width, 436, accuracy: 0.5)
        dragSidebar(by: -500)
        XCTAssertEqual(store.sidebarWidth, 220, accuracy: 0.5)
    }
}
