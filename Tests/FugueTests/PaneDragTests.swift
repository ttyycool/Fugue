import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

private final class PaneDragInfo: NSObject, NSDraggingInfo {
    weak var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .move
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    let draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    init(board: NSPasteboard, source: PaneMoveView, target: TerminalView) {
        draggingPasteboard = board; draggingSource = source; draggingDestinationWindow = target.window
        draggingLocation = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

final class PaneDragTests: XCTestCase {
    private func workspace(_ body: (WorkspaceWindow, TerminalPane, TerminalPane) throws -> Void) throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-pane-drag-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let source = try XCTUnwrap(window.model.focusedPane)
        waitUntil { source.view?.window === window }
        window.model.split(.columns)
        let target = try XCTUnwrap(window.model.focusedPane)
        waitUntil {
            target.view?.window === window &&
                abs((window.model.presentedPaneFrame(target.id)?.minX ?? 0) - 644) < 0.0001
        }
        try body(window, source, target)
    }
    private func feed(_ pane: TerminalPane, _ text: String) {
        let bytes = Array(("\u{1b}[2J\u{1b}[H" + text).utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
    }
    private func handles(_ view: NSView) -> [PaneMoveView] {
        if let handle = view as? PaneMoveView { return [handle] }
        return view.subviews.flatMap(handles)
    }

    func testDraggableSplitPaneTitleKeepsTheArrowCursor() throws {
        // Build 1853 keeps the arrow over a split pane's title; the cursor bridge (which
        // resets chrome cursors on mouse moves) must not turn it into an open hand.
        try workspace { window, source, _ in
            XCTAssertTrue(window.model.canDragPane(source.id), "a split pane can be dragged")
            let handle = try XCTUnwrap(handles(try XCTUnwrap(window.contentView)).first { $0.paneID == source.id })
            XCTAssertTrue(handle.activePointerCursor.map { $0 === NSCursor.arrow } ?? true)
        }
    }

    func testCenterSwapPreservesManualSlotsViewsFocusAndShells() throws {
        try workspace { window, source, target in
            let model = window.model
            model.autobalanceSplits = false
            guard case .split(let divider, _, _, _, _) = model.currentTab?.layout else { return XCTFail("Missing split") }
            model.resizeDivider(divider, ratio: 0.35)
            let sourceView = try XCTUnwrap(source.view), targetView = try XCTUnwrap(target.view)
            feed(source, "DRAG_SOURCE"); feed(target, "DRAG_TARGET")
            let before = model.currentTab?.layout
            let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
            XCTAssertEqual(model.currentTab?.layout, before, "Picking up a pane must not resize its PTY")
            XCTAssertTrue(model.focusedPane === target, "Dragging an inactive header preserves active input")
            XCTAssertTrue(model.dropPane(payload, target: target.id, placement: .swap))
            guard case .split(let movedDivider, .columns, let ratio, let first, let second) = model.currentTab?.layout else {
                return XCTFail("Center drop must retain the split slots")
            }
            XCTAssertEqual(movedDivider, divider); XCTAssertEqual(ratio, 0.35)
            XCTAssertEqual(first.panes, [target.id]); XCTAssertEqual(second.panes, [source.id])
            XCTAssertTrue(source.view === sourceView); XCTAssertTrue(target.view === targetView)
            XCTAssertTrue(window.firstResponder === targetView)
            XCTAssertTrue(source.capture().contains("DRAG_SOURCE")); XCTAssertTrue(target.capture().contains("DRAG_TARGET"))
            XCTAssertTrue(source.acceptsInput && target.acceptsInput)
            XCTAssertNil(model.paneDragging.payload)
        }
    }

    func testNativeDropPreviewMatchesBaselineTargetRegions() throws {
        struct Rect: Decodable { let x, y, width, height: CGFloat; var rect: NSRect { NSRect(x:x,y:y,width:width,height:height) } }
        struct Reference: Decodable { let format: String; let center, up: Rect }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-pane-drag-preview", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(reference.format, "fugue-reference-pane-drag-preview-v1")
        try workspace { window, source, target in
            let model = window.model
            model.animationStyle = .off
            model.colorScheme = .light
            model.fadeInactiveWindows = false
            let sourceHandle = try XCTUnwrap(handles(try XCTUnwrap(window.contentView)).first { $0.paneID == source.id })
            let targetView = try XCTUnwrap(target.view)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            for (placement, expected) in [(PaneDropPlacement.swap, reference.center.rect), (.up, reference.up.rect)] {
                let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
                board.setData(try JSONEncoder().encode(payload), forType: PaneDragPayload.type)
                let info = PaneDragInfo(board: board, source: sourceHandle, target: targetView)
                if placement == .up {
                    info.draggingLocation = targetView.convert(NSPoint(x: targetView.bounds.midX, y: 5), to: nil)
                }
                XCTAssertEqual(targetView.draggingEntered(info), .move)
                XCTAssertEqual(model.paneDragging.preview?.placement, placement)
                // Frames come from converted view geometry; compare to a hundredth of a point.
                let previewRect = try XCTUnwrap(model.paneDragging.preview?.rect)
                for (actual, wanted) in [(previewRect.minX, expected.minX), (previewRect.minY, expected.minY), (previewRect.width, expected.width), (previewRect.height, expected.height)] {
                    XCTAssertEqual(actual, wanted, accuracy: 0.01, "Hover highlights the current target region, independently of the committed layout")
                }
                let root = try XCTUnwrap(window.contentView)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                root.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: bitmap)
                let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: repo.appendingPathComponent(".build/reference-drop-preview-\(placement.rawValue).png"))
                if placement == .swap {
                    XCTAssertTrue(model.dropPane(payload, target: target.id, placement: .swap))
                    waitUntil { model.presentedPaneFrame(target.id)?.minX == 8 }
                } else { model.paneDragging.end(payload.token) }
            }
        }
    }

    func testEdgeDropsRebuildAxisWithoutDuplicatingOrRecreatingPanes() throws {
        try workspace { window, source, target in
            let model = window.model
            let sourceView = try XCTUnwrap(source.view)
            for placement in [PaneDropPlacement.left, .right, .up, .down] {
                let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
                let projectedCommit = try XCTUnwrap(model.paneDropFrame(payload, target: target.id, placement: placement))
                XCTAssertTrue(model.dropPane(payload, target: target.id, placement: placement))
                guard case .split(_, let axis, _, let first, let second) = model.currentTab?.layout,
                      let direction = placement.direction else { return XCTFail("Missing edge split") }
                XCTAssertEqual(axis, direction.axis)
                XCTAssertEqual(first.panes + second.panes, direction.insertsBefore ? [source.id, target.id] : [target.id, source.id])
                XCTAssertEqual(model.paneFrames().first { $0.id == source.id }?.rect, projectedCommit,
                               "Commit projection must describe the layout after removing the source")
                XCTAssertEqual(model.panes.count, 2)
                XCTAssertTrue(source.view === sourceView)
                XCTAssertTrue(model.focusedPane === target)
            }
        }
    }

    func testDropPreservesActiveFindEditorSelection() throws {
        try workspace { window, source, target in
            let model = window.model
            for temporarilyLost in [false, true] {
                model.find()
                target.updateSearchQuery("existing query")
                waitUntil { target.searchBar?.field.currentEditor() != nil }
                let editor = try XCTUnwrap(target.searchBar?.field.currentEditor() as? NSTextView)
                let selection = NSRange(location: 2, length: 3)
                editor.setSelectedRange(selection)
                let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
                let input = try XCTUnwrap(model.paneDragging.input)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
                XCTAssertEqual(Set(fields.keys), Set(["token", "tab", "pane"]), "Find text/ranges must never enter the drag pasteboard")
                if temporarilyLost { window.makeFirstResponder(target.view) }
                XCTAssertTrue(model.dropPane(payload, target: target.id, placement: .down))
                let restored = try XCTUnwrap(target.searchBar?.field.currentEditor() as? NSTextView)
                XCTAssertTrue(window.firstResponder === restored)
                XCTAssertEqual(restored.selectedRange(), selection, "Rearranging panes must not select the whole active Find query")
                XCTAssertEqual(target.searchQuery, "existing query")
                let editedSelection = NSRange(location: 4, length: 1)
                restored.setSelectedRange(editedSelection)
                model.finishPaneDragSession(payload.token, input: input)
                XCTAssertEqual(restored.selectedRange(), editedSelection, "A late session end must preserve newer editor input")
            }
        }
    }

    func testStaleAndInfeasibleDropsDoNotMutateTheLayout() throws {
        try workspace { window, source, target in
            let model = window.model
            model.split(.rows, pane: source.id)
            window.setContentSize(NSSize(width: 760, height: 440))
            window.contentView?.layoutSubtreeIfNeeded()
            let before = model.currentTab?.layout
            let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
            XCTAssertFalse(model.dropPane(payload, target: target.id, placement: .right), "Three columns cannot fit this window")
            XCTAssertEqual(model.currentTab?.layout, before)
            let replacement = try XCTUnwrap(model.beginPaneDrag(source.id))
            model.paneDragging.end(payload.token)
            XCTAssertEqual(model.paneDragging.payload, replacement, "A late native cancellation cannot clear a new session")
            model.finishPaneDragSession(payload.token, input: nil)
            XCTAssertEqual(model.paneDragging.payload, replacement)
            XCTAssertFalse(model.dropPane(payload, target: target.id, placement: .swap))
            XCTAssertTrue(model.paneDragging.payload == replacement)
            let oldDestination = UUID(), newDestination = UUID()
            let rect = NSRect(x: 0, y: 0, width: 50, height: 50)
            model.paneDragging.hover(PaneDropPreview(pane: source.id, placement: .swap, destination: oldDestination, rect: rect))
            model.paneDragging.hover(PaneDropPreview(pane: target.id, placement: .swap, destination: newDestination, rect: rect))
            model.paneDragging.leave(oldDestination)
            XCTAssertEqual(model.paneDragging.preview?.destination, newDestination)
            model.newTab(cwd: "/tmp")
            XCTAssertNil(model.paneDragging.payload)
            XCTAssertFalse(model.dropPane(replacement, target: target.id, placement: .swap))
            XCTAssertEqual(model.tabs.first?.layout, before)
        }
    }

    func testChangedUnicodeQueryDoesNotReuseOldUTF16Selection() throws {
        try workspace { window, source, target in
            let model = window.model
            model.find()
            target.updateSearchQuery("e\u{301}yx")
            let editor = try XCTUnwrap(target.searchBar?.field.currentEditor() as? NSTextView)
            editor.setSelectedRange(NSRange(location: 3, length: 0))
            let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
            XCTAssertNotNil(model.paneDragging.input)
            editor.selectAll(nil)
            editor.insertText("\u{e9}yx", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(target.searchQuery.utf16.count, 3)
            window.makeFirstResponder(target.view)
            XCTAssertTrue(model.dropPane(payload, target: target.id, placement: .down))
            let restored = try XCTUnwrap(target.searchBar?.field.currentEditor() as? NSTextView)
            XCTAssertEqual(restored.selectedRange(), NSRange(location: 0, length: 3),
                           "Canonically equivalent text can have different native indices; keep normal refocus behavior instead of an old range")
        }
    }

    func testNativeDestinationRequiresTrustedSourceAndNeverPastesPaneData() throws {
        try workspace { window, source, target in
            let model = window.model
            let root = try XCTUnwrap(window.contentView)
            let handle = try XCTUnwrap(handles(root).first { $0.paneID == source.id })
            let targetView = try XCTUnwrap(target.view)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let payload = try XCTUnwrap(model.beginPaneDrag(source.id))
            board.setData(try JSONEncoder().encode(payload), forType: PaneDragPayload.type)
            let info = PaneDragInfo(board: board, source: handle, target: targetView)
            XCTAssertEqual(targetView.draggingEntered(info), .move)
            XCTAssertEqual(model.paneDragging.preview?.placement, .swap)
            XCTAssertTrue(targetView.prepareForDragOperation(info))
            XCTAssertTrue(targetView.performDragOperation(info))
            XCTAssertEqual(model.currentTab?.layout.panes, [target.id, source.id])
            XCTAssertTrue(model.focusedPane === target)
            let second = try XCTUnwrap(model.beginPaneDrag(source.id))
            board.clearContents()
            board.setData(try JSONEncoder().encode(second), forType: PaneDragPayload.type)
            board.setString("NEVER_PASTE_PANE_DATA", forType: .string)
            info.draggingSequenceNumber = 2
            info.draggingLocation = targetView.convert(NSPoint(x: targetView.bounds.midX, y: targetView.bounds.midY), to: nil)
            XCTAssertEqual(targetView.draggingEntered(info), .move)
            let oldInfo = PaneDragInfo(board: board, source: handle, target: targetView)
            targetView.draggingExited(oldInfo)
            XCTAssertNotNil(model.paneDragging.preview, "An old exit must not clear the new native session's preview")
            info.draggingSource = nil
            let before = model.currentTab?.layout
            XCTAssertEqual(targetView.draggingEntered(info), [])
            XCTAssertFalse(targetView.prepareForDragOperation(info))
            XCTAssertFalse(targetView.performDragOperation(info))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(model.currentTab?.layout, before)
            XCTAssertFalse(target.capture().contains("NEVER_PASTE_PANE_DATA"))
        }
    }

    func testDropZonesAndHeaderClickCannotReactivateAnOldTab() throws {
        let rect = NSRect(x: 100, y: 200, width: 400, height: 240)
        for (point, expected) in [(NSPoint(x: 300, y: 320), PaneDropPlacement.swap),
                                  (NSPoint(x: 101, y: 320), .left), (NSPoint(x: 499, y: 320), .right),
                                  (NSPoint(x: 300, y: 201), .up), (NSPoint(x: 300, y: 439), .down)] {
            XCTAssertEqual(PaneDropPlacement.at(point, in: rect), expected)
        }
        XCTAssertNil(PaneDropPlacement.at(.zero, in: rect))
        try workspace { window, source, target in
            let handle = try XCTUnwrap(handles(try XCTUnwrap(window.contentView)).first { $0.paneID == source.id })
            let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            handle.mouseDown(with: down)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            handle.mouseUp(with: down)
            XCTAssertTrue(window.model.focusedPane === target)
            handle.mouseDown(with: down)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            handle.mouseUp(with: down)
            XCTAssertTrue(window.model.focusedPane === target)
            handle.mouseDown(with: down)
            window.model.newTab(cwd: "/tmp")
            let selected = window.model.selectedTab
            handle.mouseUp(with: down)
            XCTAssertEqual(window.model.selectedTab, selected)
            XCTAssertFalse(handle.accessibilityPerformPress())
        }
    }
}
