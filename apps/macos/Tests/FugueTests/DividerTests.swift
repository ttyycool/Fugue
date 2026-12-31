import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue

final class DividerTests: XCTestCase {
    // Panes here start a real shell. The user's own shell can redraw or clear the screen while it
    // starts (prompt frameworks do) and print more lines, which races what these tests feed and measure.
    private var userShell: String?
    override func setUp() {
        super.setUp()
        userShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let userShell { setenv("SHELL", userShell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y),
            modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
    }

    func testColumnDragStaysStableWhenDividerMoves() throws {
        var movement: CGFloat = 0
        let divider = DividerView(axis: .columns) { movement += $0; return $0 }
        divider.frame = NSRect(x: 300, y: 0, width: 10, height: 400)
        divider.mouseDown(with: try event(.leftMouseDown, x: 305, y: 200))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 335, y: 200))
        divider.frame.origin.x += 30
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 355, y: 200))
        XCTAssertEqual(movement, 50, "Repositioning the handle must not change drag translation")
        divider.mouseUp(with: try event(.leftMouseUp, x: 355, y: 200))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 400, y: 200))
        XCTAssertEqual(movement, 50, "A completed gesture must not keep resizing panes")
    }

    func testRowDragUsesDownwardLayoutCoordinatesAndResetsBetweenGestures() throws {
        var movement: CGFloat = 0
        let divider = DividerView(axis: .rows) { movement += $0; return $0 }
        divider.mouseDown(with: try event(.leftMouseDown, x: 10, y: 200))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 10, y: 170))
        divider.mouseUp(with: try event(.leftMouseUp, x: 10, y: 170))
        XCTAssertEqual(movement, 30)
        divider.mouseDown(with: try event(.leftMouseDown, x: 10, y: 150))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 10, y: 160))
        XCTAssertEqual(movement, 20, "The second gesture must start from a new anchor")
    }

    func testMouseUpAppliesFinalPointerPosition() throws {
        for axis in [SplitAxis.columns, .rows] {
            var movement: CGFloat = 0
            let divider = DividerView(axis: axis) { movement += $0; return $0 }
            divider.mouseDown(with: try event(.leftMouseDown, x: 100, y: 200))
            divider.mouseDragged(with: try event(.leftMouseDragged, x: 110, y: 190))
            divider.mouseUp(with: try event(.leftMouseUp, x: 117, y: 183))
            XCTAssertEqual(movement, 17, "Release must not leave the divider behind the pointer")
            divider.mouseUp(with: try event(.leftMouseUp, x: 140, y: 160))
            XCTAssertEqual(movement, 17, "A second release must not restart the completed drag")
        }
    }

    func testModelAccumulatesFastDragEventsAndPreservesOtherSplits() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let id, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        model.split(.rows)
        model.moveDivider(id, movement: 30, available: 600)
        model.moveDivider(id, movement: 20, available: 600)
        guard case .split(_, _, let ratio, _, let right) = model.currentTab?.layout else { return XCTFail("Missing split") }
        XCTAssertEqual(ratio, 0.5 + 50.0 / 600, accuracy: 0.00001)
        guard case .split(_, .rows, let nestedRatio, _, _) = right else { return XCTFail("Lost nested split") }
        XCTAssertEqual(nestedRatio, 0.5)
        model.moveDivider(id, movement: 10000, available: 600)
        guard case .split(_, _, let clamped, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        XCTAssertEqual(clamped, 0.85)
    }

    func testHostedDividerFollowsEachPointerSampleThroughLayoutUpdates() throws {
        try assertHostedDividerFollowsPointer(axis: .columns)
        try assertHostedDividerFollowsPointer(axis: .rows)
    }

    func testHostedDividerTracksPointerBeforeNextRunLoopTurn() throws {
        try assertHostedDividerFollowsPointer(axis: .columns, synchronous: true)
        try assertHostedDividerFollowsPointer(axis: .rows, synchronous: true)
    }

    func testPopulatedDividerTracksEverySampleWhileReflowingHistory() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true, dispatched: true,
                                                  samples: [0, 8, 24, 48, 80, 120, 80, 48, 24, 8, 0], populated: true)
        }
    }

    func testNestedDividerTracksPointerBeforeNextRunLoopTurn() throws {
        try assertHostedDividerFollowsPointer(axis: .columns, synchronous: true, nested: true)
        try assertHostedDividerFollowsPointer(axis: .rows, synchronous: true, nested: true)
    }

    func testWindowDispatchedDividerTracksEveryPointerSample() throws {
        try assertHostedDividerFollowsPointer(axis: .columns, synchronous: true, dispatched: true)
        try assertHostedDividerFollowsPointer(axis: .rows, synchronous: true, dispatched: true)
    }

    func testWindowDispatchedMixedAxisDividersAtMinimumWindowSize() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true, nested: true,
                dispatched: true, crossAxis: true, size: NSSize(width: 760, height: 440))
        }
    }

    func testWindowDispatchedDividerTracksSubpixelReversals() throws {
        let samples = (0...120).map { CGFloat($0) / 2 } + (0...120).reversed().map { CGFloat($0) / 2 }
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                dispatched: true, samples: samples)
        }
    }

    func testDividerTracksEverySampleWhileFindBarIsOpen() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                nested: true, dispatched: true, searching: true)
        }
    }

    func testWindowFocusLossCancelsDividerGestureBeforeLateEvents() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                dispatched: true, samples: [20]) { window, _, _ in
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            }
        }
    }

    func testApplicationFocusLossCancelsDividerGestureBeforeLateEvents() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                dispatched: true, samples: [20]) { _, _, _ in
                NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            }
        }
    }

    func testHiddenDividerAndAncestorCancelGestureBeforeLateEvents() throws {
        for axis in [SplitAxis.columns, .rows] {
            for ancestor in [false, true] {
                try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                    dispatched: true, samples: [20]) { _, host, handle in
                    let hidden: NSView = ancestor ? host : handle
                    hidden.isHidden = true
                    hidden.isHidden = false
                }
            }
        }
    }

    func testRemountingDividerCancelsGestureBeforeLateEvents() throws {
        for axis in [SplitAxis.columns, .rows] {
            try assertHostedDividerFollowsPointer(axis: axis, synchronous: true,
                samples: [20]) { _, _, handle in
                let parent = handle.superview
                handle.removeFromSuperview()
                parent?.addSubview(handle)
            }
        }
    }

    func testDividerWindowObserverFollowsOwnershipAfterReparenting() throws {
        _ = NSApplication.shared
        for axis in [SplitAxis.columns, .rows] {
            let first = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            let second = NSWindow(contentRect: first.frame, styleMask: [.titled], backing: .buffered, defer: false)
            first.isReleasedWhenClosed = false
            second.isReleasedWhenClosed = false
            defer { first.contentView = nil; second.contentView = nil; first.close(); second.close() }
            var movement: CGFloat = 0
            let divider = DividerView(axis: axis) { movement += $0; return $0 }
            first.contentView = divider
            divider.mouseDown(with: try event(.leftMouseDown, x: 100, y: 200))
            divider.mouseDragged(with: try event(.leftMouseDragged, x: 110, y: 190))
            XCTAssertEqual(movement, 10)
            second.contentView = divider
            divider.mouseDragged(with: try event(.leftMouseDragged, x: 130, y: 170))
            XCTAssertEqual(movement, 10, "Moving to another window must cancel the old gesture")
            divider.mouseDown(with: try event(.leftMouseDown, x: 200, y: 100))
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: first)
            divider.mouseDragged(with: try event(.leftMouseDragged, x: 210, y: 90))
            XCTAssertEqual(movement, 20, "An unrelated or former window must not cancel the new gesture")
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: second)
            divider.mouseDragged(with: try event(.leftMouseDragged, x: 240, y: 60))
            divider.mouseUp(with: try event(.leftMouseUp, x: 260, y: 40))
            XCTAssertEqual(movement, 20, "The current owning window must cancel the gesture")
        }
    }

    func testDividerNotificationObserversDoNotRetainDetachedView() {
        _ = NSApplication.shared
        weak var removed: DividerView?
        autoreleasepool {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let divider = DividerView(axis: .columns) { $0 }
            removed = divider
            window.contentView = divider
            window.contentView = nil
            window.close()
        }
        XCTAssertNil(removed, "Application and window observers must not keep a removed divider alive")
    }

    private func assertHostedDividerFollowsPointer(axis: SplitAxis, synchronous: Bool = false,
                                                  nested: Bool = false, dispatched: Bool = false,
                                                  crossAxis: Bool = false,
                                                  size: NSSize = NSSize(width: 900, height: 700),
                                                  samples: [CGFloat]? = nil, searching: Bool = false, populated: Bool = false,
                                                  interrupt: ((NSWindow, NSView, DividerView) -> Void)? = nil) throws {
        _ = NSApplication.shared
        let originalFont = UserDefaults.app.object(forKey: "fontSize")
        defer { UserDefaults.app.set(originalFont, forKey: "fontSize") }
        let model = WorkspaceModel(cwd: "/tmp")
        model.fontSize = 14
        model.split(crossAxis ? (axis == .columns ? .rows : .columns) : axis)
        if nested { model.split(axis) }
        let windowSize = NSSize(width: nested && !crossAxis && axis == .columns ? max(1400, size.width) : size.width,
                                height: size.height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: windowSize),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        model.window = window
        defer { model.closeAll(); window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
        }
        window.makeKeyAndOrderFront(nil)
        settle()
        settle()
        if populated {
            for pane in model.panes.values {
                pane.close()
                let output = Array((String(repeating: "\u{1b}[1;32mhistory \u{1b}[0m\u{4e2d}\u{6587} e\u{301} " +
                                          String(repeating: "abcdefghijklmnop", count: 8) + "\r\n", count: 6000)).utf8)
                tc_terminal_write(pane.engine, output, output.count)
            }
        }
        if searching {
            let pane = try XCTUnwrap(model.focusedPane)
            let output = Array("drag-search-needle".utf8)
            tc_terminal_write(pane.engine, output, output.count)
            model.find()
            pane.updateSearchQuery("needle")
        }
        func dividers(in view: NSView) -> [DividerView] {
            if let divider = view as? DividerView { return [divider] }
            return view.subviews.flatMap { dividers(in: $0) }
        }
        func position(_ view: DividerView) -> CGFloat {
            let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            return axis == .columns ? center.x : -center.y
        }
        let handle = try XCTUnwrap(dividers(in: host).filter { $0.axis == axis }.max { position($0) < position($1) })
        let start = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let windowOrigin = window.frame.origin
        func deliver(_ type: NSEvent.EventType, delta: CGFloat) throws {
            let point = NSPoint(x: axis == .columns ? start.x + delta : start.x,
                                y: axis == .rows ? start.y - delta : start.y)
            let input = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            if dispatched { window.sendEvent(input) }
            else {
                switch type {
                case .leftMouseDown: handle.mouseDown(with: input)
                case .leftMouseUp: handle.mouseUp(with: input)
                default: handle.mouseDragged(with: input)
                }
            }
        }
        try deliver(.leftMouseDown, delta: 0)
        let rootAvailable = axis == .columns ? host.bounds.width - PaneGeometry.outerInset * 2 - PaneGeometry.gutter :
            host.bounds.height - PaneGeometry.toolbarHeight - PaneGeometry.outerInset - PaneGeometry.gutter
        let cell = TerminalMetrics(fontSize: 14).cell
        let minimum = axis == .columns ? CGFloat(260) : PaneGeometry.headerHeight + TerminalMetrics.verticalInset * 2 + cell.height * 3
        guard case .split(_, _, let parentRatio, _, _) = model.currentTab?.layout else { return XCTFail("Missing root divider") }
        let parentFirst = min(rootAvailable - (minimum * 2 + PaneGeometry.gutter), max(minimum, rootAvailable * parentRatio))
        let available = nested && !crossAxis ? rootAvailable - parentFirst - PaneGeometry.gutter : rootAvailable
        let travel = max(0, available * 0.5 - minimum)
        var eventTimes: [TimeInterval] = [], paintTimes: [TimeInterval] = []
        for delta in samples ?? [2, 10, 25, 50, 130, 500, 490, 430, 280, 160, 0, -40, -100, -500, -490, -280, 0] {
            let beforeEvent = ProcessInfo.processInfo.systemUptime
            try deliver(.leftMouseDragged, delta: delta)
            eventTimes.append(ProcessInfo.processInfo.systemUptime - beforeEvent)
            if !synchronous { settle() }
            XCTAssertTrue(dividers(in: host).contains { $0 === handle }, "Layout must not replace the view that owns the drag")
            let center = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
            let applied = min(travel, max(-travel, delta))
            XCTAssertEqual(axis == .columns ? center.x : -center.y,
                           (axis == .columns ? start.x : -start.y) + applied, accuracy: 1,
                           "Rendered divider must follow the pointer at every sample, including reversals")
            XCTAssertEqual(window.frame.origin, windowOrigin, "Divider input must not move the window")
            if populated {
                let beforePaint = ProcessInfo.processInfo.systemUptime
                for pane in model.panes.values {
                    let view = try XCTUnwrap(pane.view)
                    let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                }
                paintTimes.append(ProcessInfo.processInfo.systemUptime - beforePaint)
            }
        }
        if populated {
            if ProcessInfo.processInfo.environment["FUGUE_DIVIDER_TIMINGS"] == "1" {
                print("Divider \(axis): event median=\(eventTimes.sorted()[eventTimes.count / 2] * 1000)ms bitmap median=\(paintTimes.sorted()[paintTimes.count / 2] * 1000)ms")
            }
            for pane in model.panes.values {
                XCTAssertTrue(pane.capture().contains("history \u{4e2d}\u{6587} e\u{301}"),
                              "Reflow must retain the output while the divider moves")
            }
        }
        if let interrupt {
            let before = model.currentTab?.layout
            let centerBefore = position(handle)
            interrupt(window, host, handle)
            try deliver(.leftMouseDragged, delta: 45)
            XCTAssertEqual(model.currentTab?.layout, before, "A late drag must not resize after interruption")
            try deliver(.leftMouseUp, delta: 70)
            XCTAssertEqual(model.currentTab?.layout, before, "A late release must not apply the abandoned pointer position")
            XCTAssertEqual(position(handle), centerBefore, accuracy: 1,
                           "An interrupted divider must stay at its last committed position")
            let resumedDelta = position(handle) - (axis == .columns ? start.x : -start.y)
            try deliver(.leftMouseDown, delta: resumedDelta)
            try deliver(.leftMouseDragged, delta: resumedDelta + 10)
            XCTAssertEqual(position(handle), centerBefore + 10, accuracy: 1,
                           "A new press must immediately start a fresh pointer anchor")
            try deliver(.leftMouseUp, delta: resumedDelta + 10)
            return
        }
        try deliver(.leftMouseUp, delta: 0)
    }

    func testDividerReturnsFromClampedEdgeWithoutLosingPointerAnchor() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let id, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        let available: CGFloat = 600
        let divider = DividerView(axis: .columns) { model.moveDivider(id, movement: $0, available: available) }
        divider.mouseDown(with: try event(.leftMouseDown, x: 305, y: 200))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 605, y: 200))
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 585, y: 200))
        guard case .split(_, _, let edge, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        XCTAssertEqual(edge, 0.85, accuracy: 0.00001,
                       "The handle must remain clamped until the pointer actually returns inside the boundary")
        divider.mouseDragged(with: try event(.leftMouseDragged, x: 485, y: 200))
        guard case .split(_, _, let returned, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        XCTAssertEqual(returned, 0.8, accuracy: 0.00001,
                       "Overshoot must not leave the handle permanently offset from the pointer")
    }

    func testModelReportsAppliedMovementAndDoesNotPublishClampedNoOps() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        model.split(.columns)
        guard case .split(let id, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
        var changes = 0
        let observation = model.$tabs.dropFirst().sink { _ in changes += 1 }
        defer { observation.cancel() }
        XCTAssertEqual(model.moveDivider(id, movement: 10000, available: 600), 210, accuracy: 0.00001)
        XCTAssertEqual(model.moveDivider(id, movement: 20, available: 600), 0)
        XCTAssertEqual(model.moveDivider(id, movement: -300, available: 600), -300, accuracy: 0.00001)
        XCTAssertEqual(model.moveDivider(id, movement: -10000, available: 600), -120, accuracy: 0.00001)
        XCTAssertEqual(model.moveDivider(id, movement: -20, available: 600), 0)
        XCTAssertEqual(model.moveDivider(id, movement: .nan, available: 600), 0)
        XCTAssertEqual(model.moveDivider(id, movement: 20, available: .infinity), 0)
        XCTAssertEqual(model.moveDivider(UUID(), movement: 20, available: 600), 0)
        XCTAssertEqual(changes, 3, "Only the three visible ratio changes should invalidate layout")
    }
}
