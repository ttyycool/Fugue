import AppKit
import Combine
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TabReorderingTests: XCTestCase {
    private var suite: String!, defaults: UserDefaults!, originalShell: String?
    override func setUp() {
        super.setUp(); _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        originalShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("fugue-tab-reordering-" + UUID().uuidString); defaults = TestDefaults.suite(suite)!
        defaults.set("off", forKey: "animationStyle")
    }
    override func tearDown() {
        let drained = expectation(description: "Tab reorder fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        defaults.removeTestSuite(named: suite); defaults = nil; suite = nil
        if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    func testPreviewOrderMatchesBaselineNeighbourThresholds() throws {
        struct Reference: Decodable {
            struct Case: Decodable {
                struct Sample: Decodable { let fraction: CGFloat; let order: [Int] }
                let style: String; let length, stride: CGFloat; let samples: [Sample]
            }
            let cases: [Case]
            let lastInactiveIntegerDistance, firstDraggingIntegerDistance: CGFloat
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-tab-reorder", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        for sample in fixture.cases {
            let style = try XCTUnwrap(WorkspaceTabStyle(rawValue: sample.style)), ids = (0..<3).map { _ in UUID() }
            let frames = Dictionary(uniqueKeysWithValues: ids.enumerated().map { i, id in
                (id, style.isSidebar ? NSRect(x: 0, y: CGFloat(i) * sample.stride, width: 240, height: sample.length) :
                    NSRect(x: CGFloat(i) * sample.stride, y: 0, width: sample.length, height: 32))
            })
            let source = frames[ids[0]]!, origin = NSPoint(x: source.midX, y: source.midY), controller = TabReorderController()
            XCTAssertTrue(controller.press(tab: ids[0], order: ids, frames: frames, point: origin, style: style, revision: 0))
            controller.move(to: NSPoint(x: origin.x + fixture.lastInactiveIntegerDistance, y: origin.y))
            XCTAssertFalse(controller.moving)
            controller.move(to: NSPoint(x: origin.x + fixture.firstDraggingIntegerDistance, y: origin.y))
            XCTAssertTrue(controller.moving)
            for step in sample.samples {
                let delta = sample.stride * 2 * step.fraction
                controller.move(to: NSPoint(x: origin.x + (style.isSidebar ? 0 : delta), y: origin.y + (style.isSidebar ? delta : 0)))
                XCTAssertEqual(controller.state?.order, step.order.map { ids[$0] }, sample.style + " " + String(Double(step.fraction)))
            }
            controller.settle(cancelled: true, duration: 0)
            XCTAssertNil(controller.state)
        }
    }
    /// The window's views observe the controller. A pointer move announces a change to them only
    /// when what they draw changes (the order, the lifted row, or the ghost while no native
    /// preview shows the tab): every move used to, and the whole window was rendered again on
    /// each one, which made dragging a tab lag.
    func testAPointerMoveAnnouncesAChangeOnlyWhenWhatTheViewsDrawChanges() {
        let ids = (0..<3).map { _ in UUID() }
        let frames = Dictionary(uniqueKeysWithValues: ids.enumerated().map { i, id in (id, NSRect(x: 0, y: CGFloat(i) * 32, width: 240, height: 32)) })
        let origin = NSPoint(x: 120, y: 48), controller = TabReorderController()
        var changes = 0
        let watch = controller.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        XCTAssertTrue(controller.press(tab: ids[1], order: ids, frames: frames, point: origin, style: .left, revision: 0))
        controller.move(to: NSPoint(x: origin.x, y: origin.y + 2))
        XCTAssertEqual(changes, 1, "a press still under the threshold draws nothing new")
        controller.move(to: NSPoint(x: origin.x, y: origin.y + 8))
        XCTAssertTrue(controller.moving)
        controller.nativePreview(true)
        XCTAssertNil(controller.presentation?.ghostFrame, "the native preview shows the lifted tab")
        let lifted = changes
        for dy in [9, 12, 15, 11, 6, 10] as [CGFloat] { controller.move(to: NSPoint(x: origin.x + 1, y: origin.y + dy)) }
        XCTAssertEqual(changes, lifted, "moves inside the slot draw nothing new")
        XCTAssertEqual(controller.state?.point, NSPoint(x: origin.x + 1, y: origin.y + 10), "the drag itself follows the pointer")

        controller.move(to: NSPoint(x: origin.x, y: origin.y + 20))
        XCTAssertEqual(changes, lifted + 1, "past the next slot's midpoint the order changes")
        XCTAssertEqual(controller.presentation?.order, [ids[0], ids[2], ids[1]])
        XCTAssertEqual(controller.displayOrder(ids), [ids[0], ids[2], ids[1]])
        controller.move(to: NSPoint(x: origin.x, y: origin.y + 22))
        XCTAssertEqual(changes, lifted + 1)

        // Without a native preview the views draw the ghost themselves: it follows every move.
        controller.nativePreview(false)
        let ghost = changes
        XCTAssertNotNil(controller.presentation?.ghostFrame)
        controller.move(to: NSPoint(x: origin.x, y: origin.y + 23))
        XCTAssertEqual(changes, ghost + 1)
        XCTAssertEqual(controller.presentation?.ghostFrame, controller.state?.previewFrame)

        controller.settle(cancelled: true, duration: 0)
        XCTAssertNil(controller.presentation)
    }
    /// The slot a dragged tab would take is announced on its own object, which only the views
    /// that mark it observe: the store, observed by the window's whole content, says nothing, so
    /// the mark moving from row to row does not render the window again.
    func testTheDropSlotIsAnnouncedOnItsOwnObjectAndNotOnTheStore() {
        let store = WorkspaceSessionStore(), session = UUID()
        var storeChanges = 0, markChanges = 0
        let watchStore = store.objectWillChange.sink { storeChanges += 1 }
        let watchMark = store.tabDrop.objectWillChange.sink { markChanges += 1 }
        defer { watchStore.cancel(); watchMark.cancel() }
        store.tabDropTarget = TabDropTarget(session: session, index: 1)
        XCTAssertEqual(store.tabDrop.target, TabDropTarget(session: session, index: 1))
        store.tabDropTarget = TabDropTarget(session: session, index: 1)
        XCTAssertEqual(markChanges, 1, "the same slot again announces nothing")
        store.tabDropTarget = TabDropTarget(session: session, index: 2)
        store.tabDropTarget = .newSession
        store.tabDropTarget = nil
        XCTAssertNil(store.tabDropTarget)
        XCTAssertEqual(markChanges, 4)
        XCTAssertEqual(storeChanges, 0)
    }
    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { find(type, in: $0) }
    }
    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.04)); window.contentView?.layoutSubtreeIfNeeded()
    }
    private func event(_ type: NSEvent.EventType, point: NSPoint, in strip: NativeTabStripView, window: NSWindow,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let local = NSPoint(x: point.x, y: strip.host.isFlipped ? point.y : strip.host.bounds.height - point.y)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: strip.host.convert(local, to: nil), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
    }
    func testHostedPressPreviewEscapeAndCommitKeepTerminalIdentityAcrossAllSides() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.newTab(); model.newTab(); let order = model.tabs.map(\.id)
        for style in [WorkspaceTabStyle.above, .left, .right] {
            XCTAssertTrue(model.applyTabOrder(order)); model.selectTab(order[2]); model.tabStyle = style; settle(window)
            let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
            for cancel in [true, false] {
                XCTAssertTrue(model.applyTabOrder(order)); model.selectTab(order[2]); settle(window)
                let first = try XCTUnwrap(strip.tabFrames[order[0]]), last = try XCTUnwrap(strip.tabFrames[order[2]])
                let from = NSPoint(x: first.midX, y: first.midY), to = NSPoint(x: last.midX, y: last.midY)
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: window)))
                XCTAssertEqual(model.selectedTab, order[0]); settle(window)
                let pane = try XCTUnwrap(model.focusedPane), view = try XCTUnwrap(pane.view)
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: to, in: strip, window: window))); settle(window)
                XCTAssertEqual(model.tabs.map(\.id), order, "Hover is a presentation preview")
                XCTAssertEqual(model.tabDragging.state?.order, [order[1], order[2], order[0]])
                if cancel {
                    let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                    XCTAssertTrue(strip.tabInput.handle(escape))
                } else { XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: to, in: strip, window: window))) }
                settle(window)
                XCTAssertEqual(model.tabs.map(\.id), cancel ? order : [order[1], order[2], order[0]])
                XCTAssertEqual(model.selectedTab, order[0]); XCTAssertTrue(pane.view === view)
                XCTAssertNil(model.tabDragging.state)
            }
        }
    }
    func testCloseContextAndStaleModalDoNotBecomeTabDrags() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.newTab(); model.tabStyle = .left; settle(window)
        let root = window.contentView!, strip = try XCTUnwrap(find(NativeTabStripView.self, in: root).first)
        let id = model.tabs[0].id, close = try XCTUnwrap(strip.tabCloseFrames[id])
        XCTAssertFalse(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: close.midX, y: close.midY), in: strip, window: window)))
        let rect = try XCTUnwrap(strip.tabFrames[id]), point = NSPoint(x: rect.midX, y: rect.midY)
        XCTAssertFalse(strip.tabInput.handle(try event(.leftMouseDown, point: point, in: strip, window: window, flags: .control)))
        XCTAssertNil(model.tabDragging.state)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: point, in: strip, window: window)))
        model.showPalette = true; settle(window)
        XCTAssertNil(model.tabDragging.state)
        model.showPalette = false; settle(window)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: point, in: strip, window: window)))
        model.newTab(); settle(window)
        XCTAssertNil(model.tabDragging.state); XCTAssertEqual(model.tabs.count, 3)
    }
    func testEdgeScrollingKeepsPreviewPrivateAndStopsOnEscape() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        for _ in 0..<19 { model.newTab() }
        let ids = model.tabs.map(\.id); model.selectTab(ids[0]); settle(window)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
        XCTAssertGreaterThan(strip.host.frame.width, strip.contentView.bounds.width + 5, "Edge scrolling requires overflow after compression reaches its minimum width")
        let first = try XCTUnwrap(strip.tabFrames[ids[0]])
        let from = NSPoint(x: first.midX, y: first.midY)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: window)))
        let edgeWindow = strip.contentView.convert(NSPoint(x: strip.contentView.bounds.maxX - 3, y: strip.contentView.bounds.midY), to: nil)
        let edge = strip.documentPoint(edgeWindow)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: edge, in: strip, window: window)))
        let start = strip.contentView.bounds.minX, deadline = Date().addingTimeInterval(1)
        repeat { settle(window) } while strip.contentView.bounds.minX <= start + 5 && Date() < deadline
        XCTAssertGreaterThan(strip.contentView.bounds.minX, start + 5)
        let beforeWheel = try XCTUnwrap(model.tabDragging.state).previewFrame.minX - strip.contentView.bounds.minX
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 20, wheel3: 0))
        strip.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        XCTAssertEqual(try XCTUnwrap(model.tabDragging.state).previewFrame.minX - strip.contentView.bounds.minX, beforeWheel, accuracy: 0.5,
            "Scrolling under a held pointer must preserve its visual grip")
        XCTAssertEqual(model.tabs.map(\.id), ids)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(strip.tabInput.handle(escape)); settle(window)
        XCTAssertNil(model.tabDragging.state); XCTAssertEqual(model.tabs.map(\.id), ids)
        let offset = strip.contentView.bounds.origin
        settle(window); XCTAssertEqual(strip.contentView.bounds.origin, offset)
    }

    func testNativeTitlebarTabHostCannotMoveWindowDuringCapturedPress() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.newTab(); settle(window)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
        let row = try XCTUnwrap(strip.tabFrames[model.tabs[0].id]), point = NSPoint(x: row.midX, y: row.midY)
        strip.tabInput.hover(at: strip.host.convert(point, to: nil))
        XCTAssertFalse(window.isMovable, "The titlebar reservation must precede the native press")
        let blankBefore = strip.host.convert(NSPoint(x: strip.host.bounds.maxX - 4, y: strip.host.bounds.midY), to: nil)
        strip.tabInput.hover(at: blankBefore)
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: point, in: strip, window: window)))
        XCTAssertFalse(window.isMovable, "The captured press must also reserve WindowServer's titlebar drag route")
        XCTAssertFalse(strip.host.mouseDownCanMoveWindow, "The titlebar host must reserve the captured tab press before WindowServer background dragging")
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: NSPoint(x: point.x + 10, y: point.y), in: strip, window: window)))
        XCTAssertFalse(strip.host.mouseDownCanMoveWindow)
        strip.tabInput.abort()
        XCTAssertTrue(window.isMovable, "Cancelling the tab gesture must release its temporary window movement lock")
        XCTAssertFalse(strip.startsWindowDrag(at: strip.host.convert(point, to: nil)))
        let blank = strip.host.convert(NSPoint(x: strip.host.bounds.maxX - 4, y: strip.host.bounds.midY), to: nil)
        XCTAssertTrue(strip.startsWindowDrag(at: blank), "Empty horizontal titlebar space must still support window dragging")
    }

    func testModelOrderCommitRejectsMissingDuplicateAndUnknownIDs() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        model.newTab(); model.newTab(); let ids = model.tabs.map(\.id), selected = model.selectedTab
        XCTAssertFalse(model.applyTabOrder([ids[0], ids[0], ids[2]]))
        XCTAssertFalse(model.applyTabOrder([ids[0], ids[1]]))
        XCTAssertFalse(model.applyTabOrder([ids[0], ids[1], UUID()]))
        XCTAssertEqual(model.tabs.map(\.id), ids)
        XCTAssertTrue(model.applyTabOrder(Array(ids.reversed())))
        XCTAssertEqual(model.selectedTab, selected)
        model.closeAll(); XCTAssertFalse(model.applyTabOrder([]))
    }

    func testPointerTearoffKeepsShellLayoutAndSearch() throws {
        for style in [WorkspaceTabStyle.above, .left, .right] {
            for count in [2, 3] {
                let source = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = source.model
                var destinations: [WorkspaceWindow] = []
                defer { destinations.forEach { $0.close() }; source.close() }
                for _ in 1..<count { model.newTab() }
                model.tabStyle = style
                model.selectTab(model.tabs[0].id)
                model.split(.columns)
                let pane = try XCTUnwrap(model.focusedPane), engine = pane.engine
                pane.openSearch(); pane.updateSearchQuery("tearoff sentinel")
                model.zoomed = pane.id
                let ids = model.tabs.map(\.id), tab = try XCTUnwrap(model.currentTab)
                model.onPresentTab = { [weak model] tab, placement in
                    let window = WorkspaceWindow(directory: "/tmp", startShell: false, sessionStore: WorkspaceSessionStore())
                    guard let model, model.moveTab(tab, to: window.model) else { XCTFail("Move rejected"); window.close(); return nil }
                    if let placement { window.placeTabPresentation(placement) }
                    destinations.append(window)
                    return window
                }
                settle(source)
                let strip = try XCTUnwrap(find(NativeTabStripView.self, in: source.contentView!).first)
                let row = try XCTUnwrap(strip.tabFrames[tab.id]), from = NSPoint(x: row.midX, y: row.midY)
                let to = style.isSidebar ? NSPoint(x: row.midX + (style == .left ? 260 : -260), y: row.midY + 20) :
                    NSPoint(x: row.midX + 20, y: row.midY + 120)
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: source)))
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: to, in: strip, window: source)))
                XCTAssertTrue(try XCTUnwrap(model.tabDragging.state).detaching)
                let preview = try XCTUnwrap(strip.tabInput.tearoffPreviewFrame)
                let expectedCard = TabLiftGeometry.cardSize(canvas: model.layoutBounds(source.contentView!.bounds.size).intersection(source.contentView!.bounds).size)
                XCTAssertEqual(preview.size, expectedCard)
                let nativePreview = try XCTUnwrap(NSApp.window(withWindowNumber: try XCTUnwrap(strip.tabInput.tearoffPreviewWindowNumber)))
                let aboveMenuBar = preview.offsetBy(dx: 0, dy: try XCTUnwrap(source.screen).visibleFrame.maxY - preview.maxY + 10)
                XCTAssertEqual(nativePreview.constrainFrameRect(aboveMenuBar, to: source.screen), aboveMenuBar,
                    "A passive drag preview must follow the pointer through the screen's menu-bar boundary")
                XCTAssertEqual(model.tabs.map(\.id), ids)
                XCTAssertTrue(destinations.isEmpty, "A hover must not move ownership or create a terminal window")
                let pointer = source.convertPoint(toScreen: try event(.leftMouseDragged, point: to, in: strip, window: source).locationInWindow)
                let nativePixel = 1 / source.backingScaleFactor
                XCTAssertEqual(preview.midX, pointer.x, accuracy: nativePixel)
                XCTAssertEqual(preview.midY, pointer.y, accuracy: nativePixel)
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: to, in: strip, window: source)))
                XCTAssertNil(model.tabDragging.state); XCTAssertNil(strip.tabInput.tearoffPreviewFrame)
                let child = try XCTUnwrap(destinations.first)
                settle(child)
                XCTAssertEqual(destinations.count, 1); XCTAssertEqual(model.tabs.map(\.id), ids.filter { $0 != tab.id })
                XCTAssertNil(model.panes[pane.id], "The tab leaves its old session; nothing stays behind")
                XCTAssertEqual(child.model.currentTab?.id, tab.id)
                XCTAssertEqual(child.model.currentTab?.layout, tab.layout)
                XCTAssertEqual(child.model.currentTab?.paneIDs, tab.paneIDs)
                XCTAssertTrue(child.model.focusedPane === pane); XCTAssertEqual(pane.engine, engine)
                XCTAssertTrue(pane.acceptsInput); XCTAssertTrue(pane.searchOpen)
                XCTAssertEqual(pane.searchQuery, "tearoff sentinel"); XCTAssertEqual(child.model.zoomed, pane.id)
                XCTAssertEqual(child.frame.size, source.frame.size)
                XCTAssertEqual(child.constrainFrameRect(child.frame, to: child.screen), child.frame,
                    "First ordering must retain the pointer frame after AppKit rounds a fractional coordinate")
                XCTAssertEqual(child.frame.midX, pointer.x, accuracy: nativePixel)
                XCTAssertEqual(child.frame.maxY, preview.maxY, accuracy: nativePixel)
                child.close(); settle(source)
                XCTAssertFalse(pane.acceptsInput, "Closing the new window ends its terminals")
                XCTAssertEqual(model.tabs.map(\.id), ids.filter { $0 != tab.id })
            }
        }
    }

    func testTearoffPreviewReentryEscapeAndInterruptionNeverCommitOwnership() throws {
        let source = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = source.model
        defer { source.close() }
        model.newTab(); model.onPresentTab = { _, _ in XCTFail("A cancelled drag must not present"); return nil }
        settle(source)
        let ids = model.tabs.map(\.id), strip = try XCTUnwrap(find(NativeTabStripView.self, in: source.contentView!).first)
        let row = try XCTUnwrap(strip.tabFrames[ids[0]]), from = NSPoint(x: row.midX, y: row.midY)
        let outside = NSPoint(x: from.x + 20, y: from.y + 120)
        for mode in ["reentry", "escape", "resize", "modal", "close"] {
            XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: source)))
            XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: outside, in: strip, window: source)))
            XCTAssertNotNil(strip.tabInput.tearoffPreviewFrame)
            switch mode {
            case "reentry":
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: from, in: strip, window: source)))
                XCTAssertFalse(try XCTUnwrap(model.tabDragging.state).detaching)
                XCTAssertNotNil(strip.tabInput.tearoffPreviewFrame)
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: from, in: strip, window: source)))
            case "escape":
                let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: source.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                XCTAssertTrue(strip.tabInput.handle(escape))
                XCTAssertFalse(strip.tabInput.handle(try event(.leftMouseUp, point: outside, in: strip, window: source)))
            case "resize": NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: source)
            case "modal": model.showPalette = true; settle(source); model.showPalette = false
            default: source.close()
            }
            settle(source)
            XCTAssertNil(strip.tabInput.tearoffPreviewFrame); XCTAssertNil(model.tabDragging.state)
            if !model.isClosed { XCTAssertEqual(model.tabs.map(\.id), ids); XCTAssertEqual(model.selectedTab, ids[0]) }
        }
    }
    func testLiftGeometryMatchesInstalledIntegerThresholdResistanceAndViewportSizes() throws {
        struct Reference: Decodable {
            struct Cross: Decodable { let distance, offset: CGFloat }
            struct Card: Decodable { let canvasWidth, canvasHeight, cardWidth, cardHeight: CGFloat }
            let lastCapsuleIntegerDistance, firstCardIntegerDistance: CGFloat
            let crossAxisSamples: [Cross]
            let cardCases: [Card]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-tab-lift", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertLessThan(reference.lastCapsuleIntegerDistance, TabLiftGeometry.detachDistance)
        XCTAssertEqual(reference.firstCardIntegerDistance, TabLiftGeometry.detachDistance)
        for sample in reference.crossAxisSamples {
            XCTAssertEqual(TabLiftGeometry.crossAxisOffset(sample.distance), sample.offset, accuracy: 0.5)
            XCTAssertEqual(TabLiftGeometry.crossAxisOffset(-sample.distance), -sample.offset, accuracy: 0.5)
        }
        for sample in reference.cardCases {
            XCTAssertEqual(TabLiftGeometry.cardSize(canvas: NSSize(width: sample.canvasWidth, height: sample.canvasHeight)),
                           NSSize(width: sample.cardWidth, height: sample.cardHeight))
        }
    }

    func testNativeCapsuleMorphAndReversalRetainTheLiveTerminal() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.animationStyle = .natural
        model.onPresentTab = { _, _ in XCTFail("Cancelled morph must not present"); return nil }
        // A window's only tab cannot be pulled out; a second session keeps this strip at one tab.
        _ = model.createSession(name: "Other", startShell: false, select: false)
        settle(window)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
        let pane = try XCTUnwrap(model.focusedPane), view = try XCTUnwrap(pane.view)
        let frame = try XCTUnwrap(strip.tabFrames[model.tabs[0].id]), from = NSPoint(x: frame.midX, y: frame.midY)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: window)))
        for dy: CGFloat in [38, 39] {
            XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: NSPoint(x: from.x, y: from.y + dy), in: strip, window: window)))
            XCTAssertEqual(model.tabDragging.state?.detaching, dy == 39)
        }
        var sizes: [CGFloat] = []
        let end = Date().addingTimeInterval(0.2)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            sizes.append(try XCTUnwrap(strip.tabInput.tearoffPreviewFrame).height)
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(sizes.allSatisfy { $0 > 200 })
        } else {
            XCTAssertTrue(sizes.contains { $0 > frame.height + 2 && $0 < 220 }, "The morph needs native intermediate frames")
        }
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: from, in: strip, window: window)))
        XCTAssertFalse(try XCTUnwrap(model.tabDragging.state).detaching)
        let reverseEnd = Date().addingTimeInterval(0.65)
        while Date() < reverseEnd { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(try XCTUnwrap(strip.tabInput.tearoffPreviewFrame).height, frame.height, accuracy: 1)
        XCTAssertTrue(pane.view === view); XCTAssertTrue(pane.acceptsInput)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: from, in: strip, window: window)))
        let settled = Date().addingTimeInterval(0.8)
        while model.tabDragging.state != nil, Date() < settled { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNil(model.tabDragging.state)
    }

    func testWindowOpacityMatchesReferenceAndStopsWhenCancelled() throws {
        struct Reference: Decodable {
            struct Sample: Decodable { let fraction, alpha: Double }
            let nominalWindowRevealDuration: Double
            let windowOpacitySamples: [Sample]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-tab-lift", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(TabLiftGeometry.revealDuration, reference.nominalWindowRevealDuration)
        for sample in reference.windowOpacitySamples { XCTAssertEqual(TabLiftGeometry.easeOut(sample.fraction), sample.alpha, accuracy: 0.000001) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var completed = false
        let fade = WindowOpacityTransition(window: window, from: 0, to: 1, duration: TabLiftGeometry.revealDuration) { completed = true }
        // Real window/input-document setup delayed the first animation callback.
        // A blocked UI thread must not consume the entire reveal before a frame.
        Thread.sleep(forTimeInterval: 0.35)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertLessThan(window.alphaValue, 1)
        let sampleEnd = Date().addingTimeInterval(0.1)
        while Date() < sampleEnd { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertGreaterThan(window.alphaValue, 0); XCTAssertLessThan(window.alphaValue, 1)
        fade.cancel(); let cancelledAlpha = window.alphaValue
        let end = Date().addingTimeInterval(0.35)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(window.alphaValue, cancelledAlpha); XCTAssertFalse(completed)
        XCTAssertFalse(window.isVisible, "The opacity fixture must stay hidden")
    }

    func testSidebarNativeLiftUsesItsOwnThresholdResistanceAndPaintedBounds() throws {
        struct Reference: Decodable {
            struct Sample: Decodable { let side: String; let distance, crossAxisOffset: CGFloat; let card: Bool }
            let lastCapsuleIntegerDistance, firstCardIntegerDistance, rowInset: CGFloat
            let samples: [Sample]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-sidebar-tab-lift", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        for sample in reference.samples where !sample.card {
            XCTAssertEqual(TabLiftGeometry.crossAxisOffset(sample.distance, sidebar: true), sample.crossAxisOffset, accuracy: 1, sample.side)
        }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.onPresentTab = { _, _ in XCTFail("A returned sidebar drag must not detach"); return nil }
        // A window's only tab cannot be pulled out; a second session keeps this strip at one tab.
        _ = model.createSession(name: "Other", startShell: false, select: false)
        for style in [WorkspaceTabStyle.left, .right] {
            XCTAssertEqual(TabLiftGeometry.detachDistance(for: style), reference.firstCardIntegerDistance)
            for width: CGFloat in [167, 240, 480] {
                model.tabStyle = style; model.resizeSidebar(to: width); settle(window)
                let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
                let row = try XCTUnwrap(strip.tabFrames[model.tabs[0].id]), from = NSPoint(x: row.midX, y: row.midY)
                XCTAssertEqual(row.width, width - 2 * reference.rowInset)
                XCTAssertNil(strip.tab(at: NSPoint(x: reference.rowInset - 1, y: row.midY)), "The sidebar margin is not a tab target")
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: window)))
                for distance in [reference.lastCapsuleIntegerDistance, reference.firstCardIntegerDistance] {
                    let point = NSPoint(x: from.x + (style == .left ? distance : -distance), y: from.y)
                    XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: point, in: strip, window: window)))
                    XCTAssertEqual(model.tabDragging.state?.detaching, distance == reference.firstCardIntegerDistance)
                    if distance == reference.lastCapsuleIntegerDistance {
                        XCTAssertEqual(try XCTUnwrap(strip.tabInput.tearoffPreviewFrame).width, row.width, accuracy: 1,
                            "AppKit can expand the passive popup's pixel-aligned bounds by one point")
                    }
                }
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: from, in: strip, window: window)))
                XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: from, in: strip, window: window)))
                XCTAssertNil(model.tabDragging.state)
            }
        }
    }

    func testFractionalDirectionBoundariesAndCompactCardMatchInstalledReference() throws {
        struct Reference: Decodable {
            struct Sample: Decodable { let paneStyle, tabStyle, direction: String; let distance: CGFloat; let card: Bool }
            let compactCardHeaderHeight, comfortableCardHeaderHeight: CGFloat
            let samples: [Sample]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-fractional-tab-lift", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        for sample in reference.samples {
            let style = try XCTUnwrap(WorkspaceTabStyle(rawValue: sample.tabStyle))
            XCTAssertEqual(TabLiftGeometry.detaches(at: sample.distance, style: style), sample.card)
            XCTAssertEqual(TabLiftGeometry.detaches(at: -sample.distance, style: style), sample.card)
        }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        // A window's only tab cannot be pulled out; a second session keeps this strip at one tab.
        _ = model.createSession(name: "Other", startShell: false, select: false)
        model.onPresentTab = { _, _ in XCTFail("Returned calibration drag must not present"); return nil }
        for density in [WorkspacePaneStyle.comfortable, .compact] {
            model.paneStyle = density
            for style in [WorkspaceTabStyle.above, .left, .right] {
                model.tabStyle = style; settle(window)
                let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first)
                let row = try XCTUnwrap(strip.tabFrames[model.tabs[0].id]), from = NSPoint(x: row.midX, y: row.midY)
                let boundary = TabLiftGeometry.detachDistance(for: style) - 1
                for direction: CGFloat in [-1, 1] {
                    XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: from, in: strip, window: window)))
                    for distance in [boundary, boundary + 0.125] {
                        let to = NSPoint(x: from.x + (style.isSidebar ? direction * distance : 0), y: from.y + (style.isSidebar ? 0 : direction * distance))
                        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: to, in: strip, window: window)))
                        XCTAssertEqual(model.tabDragging.state?.detaching, distance > boundary)
                        if distance > boundary {
                            let canvas = model.layoutBounds(window.contentView!.bounds.size).intersection(window.contentView!.bounds).size
                            let expected = TabLiftGeometry.cardSize(canvas: canvas, paneStyle: density)
                            let actual = try XCTUnwrap(strip.tabInput.tearoffPreviewFrame)
                            XCTAssertEqual(actual.width, expected.width, accuracy: 1)
                            XCTAssertEqual(actual.height, expected.height, accuracy: 1)
                        }
                    }
                    XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: from, in: strip, window: window)))
                    XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: from, in: strip, window: window)))
                }
            }
        }
        for density in [WorkspacePaneStyle.comfortable, .compact] {
            let render = TabLiftRenderState(size: NSSize(width: 242, height: 30), paneStyle: density)
            XCTAssertEqual(render.cardHeaderHeight, density == .compact ? reference.compactCardHeaderHeight : reference.comfortableCardHeaderHeight)
        }
    }

    private func windowPoint(_ docPoint: NSPoint, in strip: NativeTabStripView) -> NSPoint {
        let local = NSPoint(x: docPoint.x, y: strip.host.isFlipped ? docPoint.y : strip.host.bounds.height - docPoint.y)
        return strip.host.convert(local, to: nil)
    }

    func testExitingSidebarShowActivityAndClickingTabNeverMistriggersDragFromScrollOrExitMorph() throws {
        defaults.set("snappy", forKey: "animationStyle")
        let store = WorkspaceSessionStore()
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        store.register(model)
        model.onPresentTab = { _, _ in XCTFail("Clicking a tab while exiting Show Activity must never tear off a window"); return nil }

        let secondSession = model.createSession()
        secondSession.onPresentTab = { _, _ in XCTFail("Clicking a cross-session tab must never tear off a window"); return nil }
        secondSession.newTab(cwd: "/tmp")
        window.setActiveSession(model)

        model.tabStyle = .left
        for _ in 0..<24 { model.newTab(cwd: "/tmp") }
        let originalOrder = model.tabs.map(\.id)
        model.selectTab(originalOrder[23])
        // Let spawned shell startup notifications settle before seeding explicit activity states.
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.contentView?.layoutSubtreeIfNeeded()

        var prefs = model.notifications
        prefs.includeIdleProcesses = false
        model.notifications = prefs
        secondSession.notifications = prefs
        model.panes[model.tabs[1].focused]?.statuses = [
            "agent": ProgramStatus(id: "agent", state: 1, kind: 0, progress: 0, app: "claude", message: "Working")
        ]
        model.panes[model.tabs[23].focused]?.statuses = [
            "agent": ProgramStatus(id: "agent", state: 3, kind: 0, progress: 0, app: "claude", message: "Blocked")
        ]
        window.contentView?.layoutSubtreeIfNeeded()

        // Enter Show Activity, let the Activity list settle, then exit Show Activity.
        model.toggleActivity()
        XCTAssertTrue(model.sidebarShowsActivity)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.contentView?.layoutSubtreeIfNeeded()

        model.toggleActivity()
        XCTAssertFalse(model.sidebarShowsActivity)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first(where: \.vertical))
        // Advance past the 1-turn swap handoff into the live 0.32s exit transition once incoming session geometry lands.
        let swapDeadline = Date().addingTimeInterval(0.18)
        while (model.sidebarActivitySwapFrom != nil || strip.tabFrames[originalOrder[1]] == nil) && Date() < swapDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
            strip.host.layoutSubtreeIfNeeded()
        }

        let secondRow = try XCTUnwrap(strip.tabFrames[originalOrder[1]])
        XCTAssertEqual(secondRow.height, TabSidebarGeometry.rowHeight, accuracy: 0.5,
                       "Outgoing priority Activity rows must not overwrite live session row frames")

        // 1. Mid-transition click with cursor deceleration wobble (> 5 pt) selects cleanly without dragging.
        if model.motionEnabled {
            XCTAssertTrue(model.isSidebarActivityTransitioning)
            strip.scrollForTabDrag(-10_000)
            let midClickWin = windowPoint(NSPoint(x: secondRow.midX, y: secondRow.midY), in: strip)
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: midClickWin, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 10, clickCount: 1, pressure: 1))
            XCTAssertTrue(strip.tabInput.handle(down))
            XCTAssertEqual(model.selectedTab, originalOrder[1])
            XCTAssertFalse(window.isMovable)

            let wobbleWin = NSPoint(x: midClickWin.x + 24, y: midClickWin.y - 18)
            let dragged = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged, location: wobbleWin, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
                context: nil, eventNumber: 10, clickCount: 1, pressure: 1))
            XCTAssertTrue(strip.tabInput.handle(dragged))
            XCTAssertNil(model.tabDragging.state)
            XCTAssertNil(strip.tabInput.tearoffPreviewFrame)

            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: wobbleWin, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.04, windowNumber: window.windowNumber,
                context: nil, eventNumber: 10, clickCount: 1, pressure: 0))
            XCTAssertTrue(strip.tabInput.handle(up))
            XCTAssertEqual(model.tabs.map(\.id), originalOrder)
        }

        // Wait for the exit transition to finish completely.
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(model.isSidebarActivityTransitioning)

        // 2. Scroll shift (>= 60 pt) between mouseDown and mouseUp + sub-threshold jitter (< 5 pt) never starts a drag.
        strip.scrollForTabDrag(-10_000)
        let targetRow = try XCTUnwrap(strip.tabFrames[originalOrder[0]])
        let pressWin = windowPoint(NSPoint(x: targetRow.midX, y: targetRow.midY), in: strip)
        let pressDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: pressWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 11, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(pressDown))
        XCTAssertEqual(model.selectedTab, originalOrder[0])

        // Simulate asynchronous scroll/layout shift under a stationary or barely moving pointer.
        strip.scrollForTabDrag(80)
        let microWin = NSPoint(x: pressWin.x + 2, y: pressWin.y - 2)
        let microDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: microWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
            context: nil, eventNumber: 11, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(microDrag))
        XCTAssertEqual(model.tabDragging.state?.dragging, false,
                       "Document scrolling under a sub-threshold pointer must never promote a click into a drag")
        XCTAssertNil(strip.tabInput.tearoffPreviewFrame)

        let pressUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: microWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.04, windowNumber: window.windowNumber,
            context: nil, eventNumber: 11, clickCount: 1, pressure: 0))
        XCTAssertTrue(strip.tabInput.handle(pressUp))
        XCTAssertNil(model.tabDragging.state)
        XCTAssertNil(strip.tabInput.tearoffPreviewFrame)
        XCTAssertEqual(model.tabs.map(\.id), originalOrder)

        // 3. Cross-session tab click with < 5 pt micro-movement never lifts the destination session's tab.
        let otherTabID = secondSession.tabs[0].id
        let otherRow = try XCTUnwrap(strip.tabFrames[otherTabID])
        strip.scrollForTabDrag(10_000)
        let otherWin = windowPoint(NSPoint(x: otherRow.midX, y: otherRow.midY), in: strip)
        let otherDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: otherWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 12, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(otherDown))
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.model === secondSession)

        let otherJitter = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: otherWin.x + 1, y: otherWin.y - 2), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.04, windowNumber: window.windowNumber,
            context: nil, eventNumber: 12, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(otherJitter))
        XCTAssertNil(secondSession.tabDragging.state)

        let otherUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: otherWin.x + 1, y: otherWin.y - 2), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.06, windowNumber: window.windowNumber,
            context: nil, eventNumber: 12, clickCount: 1, pressure: 0))
        XCTAssertTrue(strip.tabInput.handle(otherUp))
        XCTAssertNil(secondSession.tabDragging.state)
    }

    func testHorizontalShowActivityPopoverReservesTitlebarAndSelectsClickedTabWithoutDragging() throws {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        defer { window.close() }
        model.newTab(cwd: "/tmp")
        model.newTab(cwd: "/tmp")
        let ids = model.tabs.map(\.id)
        model.selectTab(ids[2])
        model.tabStyle = .above
        settle(window)

        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first { !$0.vertical })
        let firstTabRect = try XCTUnwrap(strip.tabFrames[ids[0]])
        let firstTabWin = windowPoint(NSPoint(x: firstTabRect.midX, y: firstTabRect.midY), in: strip)
        let blankWin = strip.host.convert(NSPoint(x: strip.host.bounds.maxX - 4, y: strip.host.bounds.midY), to: nil)

        model.showActivity = true
        settle(window)

        strip.tabInput.hover(at: firstTabWin)
        XCTAssertFalse(window.isMovable,
                       "Hovering a horizontal tab while Show Activity is open must reserve the titlebar against window drags")
        strip.tabInput.hover(at: blankWin)
        XCTAssertTrue(window.isMovable,
                      "Empty horizontal titlebar space must remain movable")

        strip.tabInput.hover(at: firstTabWin)
        XCTAssertFalse(window.isMovable)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: firstTabWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 20, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(down))
        XCTAssertFalse(model.showActivity, "Clicking a horizontal tab must dismiss the Show Activity popover")
        XCTAssertEqual(model.selectedTab, ids[0], "Clicking a horizontal tab while exiting Show Activity must select that tab")
        XCTAssertFalse(window.isMovable)

        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: firstTabWin.x + 25, y: firstTabWin.y - 30), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
            context: nil, eventNumber: 20, clickCount: 1, pressure: 1))
        XCTAssertTrue(strip.tabInput.handle(drag))
        XCTAssertNil(model.tabDragging.state)
        XCTAssertNil(strip.tabInput.tearoffPreviewFrame)

        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: firstTabWin, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.04, windowNumber: window.windowNumber,
            context: nil, eventNumber: 20, clickCount: 1, pressure: 0))
        XCTAssertTrue(strip.tabInput.handle(up))
        XCTAssertEqual(model.tabs.map(\.id), ids)
    }

    /// A window on screen with a sidebar and two sessions of two tabs each; the first session is shown.
    private func sidebarWindow(origin: NSPoint, style: WorkspaceTabStyle = .left) throws -> (WorkspaceWindow, WorkspaceModel, WorkspaceModel) {
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults, sessionStore: WorkspaceSessionStore())
        window.setFrame(NSRect(origin: origin, size: NSSize(width: 820, height: 460)), display: false)
        window.alphaValue = 0; window.orderBack(nil)
        let first = window.model
        first.onPresentTab = { _, _ in XCTFail("A tab released on another session must not open a window"); return nil }
        first.tabStyle = style
        XCTAssertNotNil(first.newTab(cwd: "/tmp"))
        let second = first.createSession(name: "Second", cwd: "/tmp", startShell: true, select: false)
        XCTAssertNotNil(second.newTab(cwd: "/tmp"))
        window.setActiveSession(first)
        settle(window); settle(window)
        return (window, first, second)
    }
    private func dragEvent(_ type: NSEvent.EventType, screen: NSPoint, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: screen), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
    }
    private func screenPoint(_ point: NSPoint, in strip: NativeTabStripView) throws -> NSPoint {
        let local = NSPoint(x: point.x, y: strip.host.isFlipped ? point.y : strip.host.bounds.height - point.y)
        return try XCTUnwrap(strip.window).convertPoint(toScreen: strip.host.convert(local, to: nil))
    }

    func testATabReleasedOnAnotherSessionOfTheSidebarMovesIntoItAtTheInsertionPoint() throws {
        let (window, first, second) = try sidebarWindow(origin: NSPoint(x: 60, y: 420))
        defer { window.close() }
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first(where: \.vertical))
        let moving = first.tabs[1], pane = try XCTUnwrap(first.panes[moving.focused])
        let from = try XCTUnwrap(strip.tabFrames[moving.id]), rows = try second.tabs.map { try XCTUnwrap(strip.tabFrames[$0.id]) }
        XCTAssertEqual(strip.tabSessionIDs[second.tabs[0].id], second.controlID)
        // Between the second session's two rows.
        let between = NSPoint(x: from.midX, y: (rows[0].midY + rows[1].midY) / 2)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: between, in: strip, window: window)))
        let state = try XCTUnwrap(first.tabDragging.state)
        XCTAssertTrue(state.dragging && state.floating)
        XCTAssertFalse(state.detaching, "Over a session the tab stays a capsule, although it left its own rows")
        XCTAssertEqual(first.sessionStore.tabDropTarget, TabDropTarget(session: second.controlID, index: 1))
        XCTAssertEqual(first.tabs.map(\.id).count, 2, "Nothing moves before the release")

        // Back over its own session there is no target, and Escape leaves everything where it was.
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: NSPoint(x: from.midX, y: from.midY + 2), in: strip, window: window)))
        XCTAssertNil(first.sessionStore.tabDropTarget)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: between, in: strip, window: window)))

        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: between, in: strip, window: window)))
        XCTAssertNil(first.sessionStore.tabDropTarget)
        XCTAssertNil(first.tabDragging.state)
        XCTAssertEqual(first.tabs.count, 1)
        XCTAssertEqual(second.tabs.map(\.id)[1], moving.id)
        XCTAssertEqual(second.tabs.count, 3)
        XCTAssertTrue(second.panes[pane.id] === pane)
        XCTAssertTrue(pane.acceptsInput)
        XCTAssertTrue(window.model === second, "The window follows the tab it was dragging")
        XCTAssertEqual(second.selectedTab, moving.id)
    }

    func testATabReleasedOnACollapsedSessionIsAppendedAndEscapeCancels() throws {
        let (window, first, second) = try sidebarWindow(origin: NSPoint(x: 60, y: 420))
        defer { window.close() }
        first.toggleSessionCollapsed(second.controlID)
        settle(window); settle(window)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first(where: \.vertical))
        let moving = first.tabs[0]
        let from = try XCTUnwrap(strip.tabFrames[moving.id]), header = try XCTUnwrap(strip.sessionHeaderFrames[second.controlID])
        let over = NSPoint(x: from.midX, y: header.midY)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: over, in: strip, window: window)))
        XCTAssertEqual(first.sessionStore.tabDropTarget, TabDropTarget(session: second.controlID, index: 2))
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(strip.tabInput.handle(escape))
        XCTAssertNil(first.sessionStore.tabDropTarget)
        XCTAssertEqual(first.tabs.count, 2); XCTAssertEqual(second.tabs.count, 2)

        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: over, in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: over, in: strip, window: window)))
        XCTAssertEqual(second.tabs.map(\.id).last, moving.id)
        XCTAssertEqual(first.tabs.count, 1)
    }

    func testATabReleasedOnAnotherWindowMovesIntoThatWindowsSession() throws {
        // The tab style is one preference for every window: sidebars on both, or tabs above on both.
        for targetStyle in [WorkspaceTabStyle.left, .above] {
            let (source, first, _) = try sidebarWindow(origin: NSPoint(x: 60, y: 500), style: targetStyle)
            let (target, there, _) = try sidebarWindow(origin: NSPoint(x: 60, y: 20), style: targetStyle)
            defer { source.close(); target.close() }
            // The screen may not fit both side by side: where they overlap, the window in front takes the tab.
            target.orderFront(nil)
            XCTAssertFalse(first.sessionStore === there.sessionStore)
            let strip = try XCTUnwrap(find(NativeTabStripView.self, in: source.contentView!).first { $0.vertical == targetStyle.isSidebar && !$0.isHiddenOrHasHiddenAncestor })
            let other = try XCTUnwrap(find(NativeTabStripView.self, in: target.contentView!).first { $0.vertical == targetStyle.isSidebar && !$0.isHiddenOrHasHiddenAncestor })
            let moving = first.tabs[1], pane = try XCTUnwrap(first.panes[moving.focused])
            let from = try XCTUnwrap(strip.tabFrames[moving.id]), row = try XCTUnwrap(other.tabFrames[there.tabs[0].id])
            // Before the other window's first tab.
            let before = targetStyle.isSidebar ? NSPoint(x: row.midX, y: row.minY + 2) : NSPoint(x: row.minX + 4, y: row.midY)
            let release = try screenPoint(before, in: other)
            XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: source)))
            XCTAssertTrue(strip.tabInput.handle(try dragEvent(.leftMouseDragged, screen: release, window: source)))
            XCTAssertEqual(there.sessionStore.tabDropTarget, TabDropTarget(session: there.controlID, index: 0), "\(targetStyle)")
            XCTAssertNil(first.sessionStore.tabDropTarget, "The slot is shown in the window that owns it")
            XCTAssertEqual(first.tabDragging.state?.detaching, false)
            XCTAssertTrue(strip.tabInput.handle(try dragEvent(.leftMouseUp, screen: release, window: source)))
            XCTAssertNil(there.sessionStore.tabDropTarget)
            XCTAssertEqual(there.tabs.first?.id, moving.id, "\(targetStyle)")
            XCTAssertEqual(there.tabs.count, 3)
            XCTAssertEqual(first.tabs.count, 1)
            XCTAssertTrue(there.panes[pane.id] === pane)
            settle(target)
            XCTAssertTrue(pane.acceptsInput)
        }
    }

    func testATabReleasedUnderTheSidebarListStartsASessionOfItsOwn() throws {
        let (window, first, second) = try sidebarWindow(origin: NSPoint(x: 60, y: 420))
        defer { window.close() }
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first(where: \.vertical))
        let moving = first.tabs[1]
        let from = try XCTUnwrap(strip.tabFrames[moving.id])
        let bottom = try XCTUnwrap(strip.sessionGroupFrames.values.map(\.maxY).max())
        let under = NSPoint(x: from.midX, y: bottom + 40)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: under, in: strip, window: window)))
        XCTAssertEqual(first.sessionStore.tabDropTarget, .newSession)
        XCTAssertEqual(first.tabDragging.state?.detaching, false)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: under, in: strip, window: window)))
        let sessions = first.sessionStore.sessions.filter { !$0.isClosed }
        XCTAssertEqual(sessions.count, 3)
        let created = try XCTUnwrap(sessions.first { $0 !== first && $0 !== second })
        XCTAssertEqual(created.tabs.map(\.id), [moving.id])
        XCTAssertTrue(window.model === created)
        XCTAssertEqual(first.tabs.count, 1)

        // A session's only tab has nowhere to go under the list of its own window.
        window.setActiveSession(first); settle(window); settle(window)
        let only = try XCTUnwrap(strip.tabFrames[first.tabs[0].id])
        let lower = try XCTUnwrap(strip.sessionGroupFrames.values.map(\.maxY).max()) + 40
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: only.midX, y: only.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: NSPoint(x: only.midX, y: lower), in: strip, window: window)))
        XCTAssertNil(first.sessionStore.tabDropTarget)
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseUp, point: NSPoint(x: only.midX, y: only.midY), in: strip, window: window)))
    }

    func testRestingOnACollapsedSessionOpensIt() throws {
        let (window, first, second) = try sidebarWindow(origin: NSPoint(x: 60, y: 420))
        defer { window.close() }
        first.toggleSessionCollapsed(second.controlID)
        settle(window); settle(window)
        let strip = try XCTUnwrap(find(NativeTabStripView.self, in: window.contentView!).first(where: \.vertical))
        let from = try XCTUnwrap(strip.tabFrames[first.tabs[0].id]), header = try XCTUnwrap(strip.sessionHeaderFrames[second.controlID])
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDown, point: NSPoint(x: from.midX, y: from.midY), in: strip, window: window)))
        XCTAssertTrue(strip.tabInput.handle(try event(.leftMouseDragged, point: NSPoint(x: from.midX, y: header.midY), in: strip, window: window)))
        XCTAssertTrue(first.isSessionCollapsed(second.controlID))
        RunLoop.main.run(until: Date().addingTimeInterval(TabDropTarget.springLoadDelay + 0.2))
        XCTAssertFalse(first.isSessionCollapsed(second.controlID))
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(strip.tabInput.handle(escape))
        XCTAssertEqual(second.tabs.count, 2)
    }
}
