import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FloatingPaneTests: XCTestCase {
    private var shell: String?
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        let drained = expectation(description: "Floating fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { XCTAssertFalse(NSApp.isActive) }
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func present(_ window: NSWindow) {
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { window.contentView?.layoutSubtreeIfNeeded() }
        else { window.makeKeyAndOrderFront(nil) }
    }

    func testFloatDockRestoresSlotRatiosAndPTYIdentity() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let left = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let right = try XCTUnwrap(model.focusedPane)
        guard case .split(let divider, _, _, _, _) = model.currentTab?.layout else { return XCTFail() }
        model.resizeDivider(divider, ratio: 0.31)
        let original = model.currentTab?.layout
        model.toggleFloating()
        XCTAssertEqual(model.currentTab?.layout, .terminal(left.id))
        XCTAssertEqual(model.currentTab?.floating.first?.layout, .terminal(right.id))
        XCTAssertTrue(model.focusedPane === right)
        XCTAssertFalse(model.canToggleFloating(left.id))
        XCTAssertTrue(model.canToggleFloating(right.id))
        model.toggleFloating()
        XCTAssertEqual(model.currentTab?.layout, original)
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
        XCTAssertTrue(model.panes[left.id] === left)
        XCTAssertTrue(model.panes[right.id] === right)
        XCTAssertTrue(left.acceptsInput && right.acceptsInput)
    }
    func testMovingPreservesUnroundedExtentThroughDensityChanges() throws {
        let suite = TestDefaults.name("FugueFloatingFractions-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll(); defaults.removeTestSuite(named: suite) }
        model.split(.columns); model.toggleFloating()
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        for _ in 0..<10 {
            model.adjustFloating(group.id, movement: NSSize(width: -30.5, height: 10.5), resizing: false)
            model.adjustFloating(group.id, movement: NSSize(width: 30.5, height: -10.5), resizing: false)
        }
        let moved = try XCTUnwrap(model.currentTab?.floating.first)
        XCTAssertEqual(moved.unitFrame.width, group.unitFrame.width, accuracy: 0.000000001)
        XCTAssertEqual(moved.unitFrame.height, group.unitFrame.height, accuracy: 0.000000001)
        model.paneStyle = .compact
        let compact = model.floatingFrame(moved)
        XCTAssertEqual(compact.width, 632); XCTAssertEqual(compact.height, 451)
        model.paneStyle = .comfortable
        XCTAssertEqual(model.floatingFrame(moved), model.floatingFrame(group))
    }

    func testFloatingSplitAndIndependentDockKeepRemainingFloatingPane() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        model.split(.columns)
        let original = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        model.split(.down)
        let child = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(model.currentTab?.floating.first?.layout.panes, [original.id, child.id])
        XCTAssertEqual(model.currentTab?.layout.panes.count, 1)
        model.toggleFloating()
        XCTAssertEqual(model.currentTab?.floating.first?.layout, .terminal(original.id))
        XCTAssertTrue(model.currentTab?.layout.panes.contains(child.id) == true)
        XCTAssertTrue(model.focusedPane === child)
        model.toggleFloating(original.id)
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
        XCTAssertEqual(Set(model.currentTab?.paneIDs ?? []), Set(model.panes.keys))
        XCTAssertEqual(model.currentTab?.paneIDs.count, 3)
    }

    func testClosingFloatingPaneAndLastDockedPaneDoesNotOrphanShells() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let left = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let right = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        model.split(.rows)
        let child = try XCTUnwrap(model.focusedPane)
        model.closePane(child.id)
        XCTAssertFalse(child.acceptsInput)
        XCTAssertTrue(model.focusedPane === right)
        model.closePane(left.id)
        XCTAssertFalse(left.acceptsInput)
        XCTAssertEqual(model.currentTab?.layout, .terminal(right.id))
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
        XCTAssertTrue(right.acceptsInput)
        model.closeAll()
        XCTAssertFalse(right.acceptsInput)
        XCTAssertTrue(model.panes.isEmpty)
    }

    func testInactiveTabFloatControlsAndGroupDragsAreIgnoredAndCloseEndsEveryPTY() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let tab = try XCTUnwrap(model.selectedTab)
        model.split(.columns)
        let floating = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        let old = Array(model.panes.values)
        model.newTab(cwd: "/tmp")
        let selected = model.selectedTab
        let current = model.currentTab?.layout
        model.toggleFloating(floating.id)
        model.split(.down, pane: floating.id)
        XCTAssertEqual(model.adjustFloating(group.id, movement: NSSize(width: 10, height: 10), resizing: false), .zero)
        XCTAssertEqual(model.currentTab?.layout, current)
        model.closeTab(tab)
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertTrue(old.allSatisfy { !$0.acceptsInput })
        XCTAssertEqual(model.panes.count, 1)
    }

    func testFloatingGeometryClampsMoveResizeFontGrowthAndInvalidInput() throws {
        let suite = TestDefaults.name("FugueFloatingGeometry-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll(); defaults.removeTestSuite(named: suite) }
        model.split(.columns); model.toggleFloating()
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        XCTAssertEqual(model.adjustFloating(group.id, movement: NSSize(width: CGFloat.infinity, height: 0), resizing: false), .zero)
        model.adjustFloating(group.id, movement: NSSize(width: -10000, height: -10000), resizing: false)
        var frame = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))
        XCTAssertEqual(frame.minX, PaneGeometry.outerInset)
        XCTAssertEqual(frame.minY, PaneGeometry.toolbarHeight)
        model.adjustFloating(group.id, movement: NSSize(width: -10000, height: -10000), resizing: true)
        frame = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))
        XCTAssertEqual(frame.size, PaneGeometry.minimum(fontSize: model.fontSize))
        model.fontSize = 28
        frame = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first), size: NSSize(width: 760, height: 440))
        XCTAssertEqual(frame.height, PaneGeometry.minimum(fontSize: 28).height)
        XCTAssertTrue(PaneGeometry.layoutBounds(contentSize: NSSize(width: 760, height: 440)).contains(frame))
    }

    func testMountedFloatingTerminalAndFindFieldFollowOriginalPane() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        present(window)
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        settle(window)
        XCTAssertTrue(pane.view?.window === window)
        XCTAssertEqual((window.firstResponder as? TerminalView)?.pane.id, pane.id)
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        let frame = model.floatingFrame(group)
        let view = try XCTUnwrap(pane.view)
        let actual = view.convert(view.bounds, to: window.contentView)
        XCTAssertEqual(actual.width, frame.width, accuracy: 1)
        XCTAssertEqual(actual.height, frame.height - PaneGeometry.headerHeight, accuracy: 1)
        model.find(); pane.updateSearchQuery("floating query")
        model.toggleFloating()
        settle(window)
        XCTAssertTrue(pane.searchOpen)
        XCTAssertEqual(pane.searchQuery, "floating query")
        XCTAssertTrue(window.firstResponder === pane.searchBar?.field.currentEditor())
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
    }

    func testReservedNativeFloatChordDoesNotLeakAtSinglePaneAndTogglesZoomedPane() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        func press() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .option], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
        }
        try press()
        XCTAssertTrue(window.model.currentTab?.floating.isEmpty == true)
        window.model.split(.columns)
        let pane = window.model.focusedPane?.id
        window.model.zoom()
        try press()
        XCTAssertEqual(window.model.currentTab?.floating.first?.layout.panes, pane.map { [$0] })
        XCTAssertNil(window.model.zoomed)
        try press()
        XCTAssertTrue(window.model.currentTab?.floating.isEmpty == true)
        XCTAssertEqual(window.model.focusedPane?.id, pane)
    }

    func testPointerUsesWindowCoordinatesRetainsOvershootAndCancelsLateEvents() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var position = NSPoint(x: 100, y: 100)
        let view = FloatingPointerView(resizing: false, focus: {}, drag: { movement in
            let before = position
            position.x = min(300, max(0, position.x + movement.width))
            position.y += movement.height
            return NSSize(width: position.x - before.x, height: position.y - before.y)
        })
        window.contentView?.addSubview(view)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 100, 100))
        view.mouseDragged(with: try event(.leftMouseDragged, 500, 90))
        XCTAssertEqual(position, NSPoint(x: 300, y: 110))
        view.mouseDragged(with: try event(.leftMouseDragged, 450, 80))
        XCTAssertEqual(position, NSPoint(x: 300, y: 120))
        view.mouseUp(with: try event(.leftMouseUp, 250, 80))
        XCTAssertEqual(position, NSPoint(x: 250, y: 120))
        view.mouseDown(with: try event(.leftMouseDown, 250, 80))
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        view.mouseDragged(with: try event(.leftMouseDragged, 275, 80))
        XCTAssertEqual(position.x, 250)
    }

    func testHostedMoveAndResizeFollowEveryPointerSampleBeforeNextRunLoop() throws {
        for resizing in [false, true] {
            let window = WorkspaceWindow(directory: "/tmp")
            defer { window.close() }
            let model = window.model
            present(window)
            model.split(.columns); model.toggleFloating()
            let group = try XCTUnwrap(model.currentTab?.floating.first)
            model.adjustFloating(group.id, movement: NSSize(width: -200, height: -80), resizing: false)
            settle(window)
            let host = try XCTUnwrap(window.contentView)
            let handle = try XCTUnwrap(handles(in: host).first { $0.resizing == resizing })
            let start = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
            let initial = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))
            let origin = window.frame.origin
            func deliver(_ type: NSEvent.EventType, _ delta: CGFloat) throws {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: NSPoint(x: start.x + delta, y: start.y - delta), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
                    // Hidden NSWindows do not dispatch mouse input. Exercise
                    // the mounted native handler/model/layout seam here; the
                    // foreground debug scenario covers NSApplication dispatch.
                    if type == .leftMouseDown {
                        let point = host.convert(event.locationInWindow, from: nil)
                        XCTAssertTrue(host.hitTest(host.superview?.convert(point, from: host) ?? point) === handle)
                        handle.mouseDown(with: event)
                    } else if type == .leftMouseUp { handle.mouseUp(with: event) }
                    else { handle.mouseDragged(with: event) }
                } else { window.sendEvent(event) }
            }
            try deliver(.leftMouseDown, 0)
            for delta: CGFloat in [2, 10, 30, 60, 30, 10, -20, 0] {
                try deliver(.leftMouseDragged, delta)
                XCTAssertTrue(handles(in: host).contains { $0 === handle })
                let center = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
                XCTAssertEqual(center.x, start.x + delta, accuracy: 1)
                XCTAssertEqual(center.y, start.y - delta, accuracy: 1)
                let frame = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))
                if resizing {
                    XCTAssertEqual(frame.origin, initial.origin)
                    XCTAssertEqual(frame.width, initial.width + delta, accuracy: 1)
                    XCTAssertEqual(frame.height, initial.height + delta, accuracy: 1)
                } else {
                    XCTAssertEqual(frame.size, initial.size)
                    XCTAssertEqual(frame.minX, initial.minX + delta, accuracy: 1)
                    XCTAssertEqual(frame.minY, initial.minY + delta, accuracy: 1)
                }
                XCTAssertEqual(window.frame.origin, origin)
            }
            try deliver(.leftMouseUp, 17)
            let center = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
            XCTAssertEqual(center.x, start.x + 17, accuracy: 1)
            XCTAssertEqual(center.y, start.y - 17, accuracy: 1)
        }
    }

    func testMultipleGroupsRaiseFocusedTerminalAndCloseAllOwnership() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        present(window)
        model.split(.columns)
        let first = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane)
        model.toggleFloating(first.id); model.toggleFloating(second.id)
        XCTAssertEqual(model.currentTab?.floating.count, 2)
        for group in try XCTUnwrap(model.currentTab?.floating) {
            model.adjustFloating(group.id, movement: NSSize(width: -10000, height: -10000), resizing: false)
        }
        let host = try XCTUnwrap(window.contentView)
        for pane in [second, first, second] {
            model.focus(pane.id); settle(window)
            let view = try XCTUnwrap(pane.view)
            let point = view.convert(NSPoint(x: 40, y: view.bounds.midY), to: host)
            let hit = try XCTUnwrap(host.hitTest(host.superview?.convert(point, from: host) ?? point))
            XCTAssertTrue(hit === view || hit.isDescendant(of: view),
                "Focused floating terminal must be above overlapping groups")
            let group = try XCTUnwrap(model.floatingGroup(for: pane.id))
            for handle in handles(in: host).filter({ $0.groupID == group.id }) {
                let center = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: host)
                XCTAssertTrue(host.hitTest(host.superview?.convert(center, from: host) ?? center) === handle,
                    "The visible group's move and resize handles must own their input")
            }
        }
        model.find(); settle(window)
        let bar = try XCTUnwrap(second.searchBar)
        let fieldPoint = bar.field.convert(NSPoint(x: 4, y: 4), to: host)
        let fieldHit = try XCTUnwrap(host.hitTest(host.superview?.convert(fieldPoint, from: host) ?? fieldPoint))
        XCTAssertTrue(fieldHit === bar.field || fieldHit.isDescendant(of: bar.field))
        let owned = Array(model.panes.values)
        XCTAssertEqual(model.currentTab?.paneIDs.count, owned.count)
        XCTAssertEqual(Set(model.currentTab?.paneIDs ?? []), Set(model.panes.keys))
        window.close()
        XCTAssertTrue(owned.allSatisfy { !$0.acceptsInput })
        XCTAssertTrue(model.panes.isEmpty)
    }

    func testDockAfterOriginalSiblingClosesKeepsEveryRemainingPane() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let left = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let middle = try XCTUnwrap(model.focusedPane)
        model.split(.down)
        let floating = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        model.closePane(middle.id)
        model.toggleFloating(floating.id)
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
        XCTAssertEqual(Set(model.currentTab?.layout.panes ?? []), [left.id, floating.id])
        XCTAssertTrue(model.focusedPane === floating)
        XCTAssertTrue(left.acceptsInput && floating.acceptsInput)
        XCTAssertFalse(middle.acceptsInput)
    }

    func testPaletteFloatDockAvailabilityAndNativeFieldFocus() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        present(window); settle(window)
        func submit(_ query: String, available: Bool) throws {
            model.showPalette = true; settle(window)
            let field = try XCTUnwrap(model.paletteSearchField)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            field.stringValue = query
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            settle(window)
            XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: NSSelectorFromString("insertNewline:")), true)
            settle(window)
            XCTAssertEqual(model.showPalette, !available)
            if !available { model.showPalette = false }
        }
        // With one pane Float Pane is hidden; Build 1853 matches each query word on its own, so
        // "Float pane" then runs New Floating Pane.
        let original = try XCTUnwrap(model.focusedPane)
        try submit("Float pane", available: true)
        XCTAssertNil(model.floatingGroup(for: original.id), "Float Pane is not offered for the only pane")
        for id in Array(model.panes.keys) where id != original.id { model.closePane(id) }
        settle(window)
        model.focus(original.id)
        model.split(.columns)
        let pane = try XCTUnwrap(model.focusedPane)
        try submit("Float pane", available: true)
        XCTAssertEqual(model.currentTab?.floating.first?.layout, .terminal(pane.id))
        XCTAssertTrue(window.firstResponder === pane.view)
        try submit("Dock pane", available: true)
        XCTAssertTrue(model.currentTab?.floating.isEmpty == true)
        XCTAssertTrue(window.firstResponder === pane.view)
    }

    func testAllEightFloatingResizeEdgesAnchorOppositeBordersAndClampCleanly() throws {
        let suite = TestDefaults.name("FugueFloatingEightEdges-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll(); defaults.removeTestSuite(named: suite) }
        model.split(.columns)
        model.toggleFloating()
        let groupID = try XCTUnwrap(model.currentTab?.floating.first?.id)
        model.adjustFloating(groupID, movement: NSSize(width: -160, height: 0), resizeEdge: nil)
        let baselineGroup = try XCTUnwrap(model.currentTab?.floating.first)
        let baselineUnit = baselineGroup.unitFrame
        let baseline = model.floatingFrame(baselineGroup)

        for edge in FloatingResizeEdge.allCases {
            // Restore baseline geometry before each edge test
            if let tabIndex = model.tabs.firstIndex(where: { $0.id == model.selectedTab }),
               let gIndex = model.tabs[tabIndex].floating.firstIndex(where: { $0.id == groupID }) {
                model.tabs[tabIndex].floating[gIndex].unitFrame = baselineUnit
            }

            let dx: CGFloat = edge.resizesLeading ? -24 : (edge.resizesTrailing ? 24 : 18)
            let dy: CGFloat = edge.resizesTop ? -20 : (edge.resizesBottom ? 20 : 14)
            let applied = model.adjustFloating(groupID, movement: NSSize(width: dx, height: dy), resizeEdge: edge)
            let expanded = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))

            if edge.resizesLeading {
                XCTAssertEqual(expanded.minX, baseline.minX - 24, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxX, baseline.maxX, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.width, -24, accuracy: 1, "edge=\(edge)")
            } else if edge.resizesTrailing {
                XCTAssertEqual(expanded.minX, baseline.minX, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxX, baseline.maxX + 24, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.width, 24, accuracy: 1, "edge=\(edge)")
            } else {
                XCTAssertEqual(expanded.minX, baseline.minX, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxX, baseline.maxX, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.width, 0, accuracy: 0.001, "edge=\(edge)")
            }

            if edge.resizesTop {
                XCTAssertEqual(expanded.minY, baseline.minY - 20, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxY, baseline.maxY, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.height, -20, accuracy: 1, "edge=\(edge)")
            } else if edge.resizesBottom {
                XCTAssertEqual(expanded.minY, baseline.minY, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxY, baseline.maxY + 20, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.height, 20, accuracy: 1, "edge=\(edge)")
            } else {
                XCTAssertEqual(expanded.minY, baseline.minY, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(expanded.maxY, baseline.maxY, accuracy: 1, "edge=\(edge)")
                XCTAssertEqual(applied.height, 0, accuracy: 0.001, "edge=\(edge)")
            }

            // Shrinking far past minimum must keep opposite border(s) anchored!
            let shrinkX: CGFloat = edge.resizesLeading ? 10_000 : (edge.resizesTrailing ? -10_000 : 0)
            let shrinkY: CGFloat = edge.resizesTop ? 10_000 : (edge.resizesBottom ? -10_000 : 0)
            model.adjustFloating(groupID, movement: NSSize(width: shrinkX, height: shrinkY), resizeEdge: edge)
            let clamped = model.floatingFrame(try XCTUnwrap(model.currentTab?.floating.first))
            if edge.resizesLeading {
                XCTAssertEqual(clamped.maxX, expanded.maxX, accuracy: 1, "leading clamp must anchor maxX for \(edge)")
            } else if edge.resizesTrailing {
                XCTAssertEqual(clamped.minX, expanded.minX, accuracy: 1, "trailing clamp must anchor minX for \(edge)")
            }
            if edge.resizesTop {
                XCTAssertEqual(clamped.maxY, expanded.maxY, accuracy: 1, "top clamp must anchor maxY for \(edge)")
            } else if edge.resizesBottom {
                XCTAssertEqual(clamped.minY, expanded.minY, accuracy: 1, "bottom clamp must anchor minY for \(edge)")
            }
        }
    }

    func testMountedFloatingGroupExposesAllEightFrameResizeHandlesAndNativeCursors() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        present(window)
        model.split(.columns)
        model.toggleFloating()
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        model.adjustFloating(group.id, movement: NSSize(width: -150, height: 0), resizeEdge: nil)
        settle(window)

        let host = try XCTUnwrap(window.contentView)
        let groupHandles = handles(in: host).filter { $0.groupID == group.id }
        let resizeHandles = groupHandles.filter(\.resizing)
        let moveHandles = groupHandles.filter { !$0.resizing }
        XCTAssertEqual(resizeHandles.count, 8)
        XCTAssertEqual(Set(resizeHandles.compactMap(\.resizeEdge)), Set(FloatingResizeEdge.allCases))
        XCTAssertEqual(moveHandles.count, 1)
        XCTAssertTrue(moveHandles[0].pointerCursor === NSCursor.arrow)

        if #available(macOS 15.0, *) {
            let expectedPositions: [(FloatingResizeEdge, NSCursor.FrameResizePosition)] = [
                (.top, .top),
                (.bottom, .bottom),
                (.leading, .left),
                (.trailing, .right),
                (.topLeading, .topLeft),
                (.topTrailing, .topRight),
                (.bottomLeading, .bottomLeft),
                (.bottomTrailing, .bottomRight)
            ]
            for (edge, position) in expectedPositions {
                let expected = NSCursor.frameResize(position: position, directions: .all)
                XCTAssertEqual(edge.cursor, expected, "Cursor mismatch for \(edge)")
            }
        }

        for handle in groupHandles {
            let windowCenter = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
            let superPoint = host.superview?.convert(windowCenter, from: nil) ?? windowCenter
            XCTAssertTrue(host.hitTest(superPoint) === handle, "Hit test failed for \(String(describing: handle.resizeEdge))")
            TerminalView.resetChromeCursorIfNeeded(in: window, at: windowCenter)
            XCTAssertEqual(NSCursor.current, handle.pointerCursor, "Active cursor mismatch for \(String(describing: handle.resizeEdge))")
        }

        // Moving pointer back over chrome resets managed frameResize cursor to arrow
        FloatingResizeEdge.topLeading.cursor.set()
        TerminalView.resetChromeCursorIfNeeded(in: nil, at: .zero)
        XCTAssertEqual(NSCursor.current, NSCursor.arrow)
    }

    private func handles(in view: NSView) -> [FloatingPointerView] {
        if let handle = view as? FloatingPointerView { return [handle] }
        return view.subviews.flatMap { handles(in: $0) }
    }

    private func settle(_ window: NSWindow) {
        // Structural transitions must finish before measuring stationary hit targets.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        window.contentView?.layoutSubtreeIfNeeded()
    }
}
