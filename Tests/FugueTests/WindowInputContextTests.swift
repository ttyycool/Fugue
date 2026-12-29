import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class WindowInputContextTests: XCTestCase {
    private func workspace(_ body: (WorkspaceWindow, URL) throws -> Void) throws {
        _ = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1"
        if background {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else {
                throw NSError(domain: "WindowInputContextFixture", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Background routing checks require prohibited activation before creating a window"])
            }
        }
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueInputContext-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let shell = directory.appendingPathComponent("clean-shell")
        try "#!/bin/sh\nHISTFILE=/dev/null; export HISTFILE\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        setenv("SHELL", shell.path, 1)
        let suite = TestDefaults.name("fugue-input-context-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: directory.path, defaults: defaults)
        window.model.animationStyle = .off
        defer {
            if background {
                XCTAssertFalse(window.isVisible)
                XCTAssertFalse(NSApp.isActive)
            }
            window.close(); defaults.removeTestSuite(named: suite)
            let drained = expectation(description: "Fixture PTYs are reaped before removing their shell")
            PTYShutdown.shared.whenFinished { drained.fulfill() }
            wait(for: [drained], timeout: 5)
            try? FileManager.default.removeItem(at: directory)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        if background { window.contentView?.layoutSubtreeIfNeeded() }
        else { window.makeKeyAndOrderFront(nil) }
        try wait("Original terminal mounted") { window.model.focusedPane?.view?.window === window }
        try body(window, directory)
    }
    private func wait(_ name: String, _ condition: () -> Bool) throws {
        let end = Date().addingTimeInterval(5)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard condition() else { throw NSError(domain: "WindowInputContextFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: name]) }
    }
    private func split(_ window: WorkspaceWindow) throws -> (TerminalPane, TerminalView, TerminalPane, TerminalView) {
        let original = try XCTUnwrap(window.model.focusedPane)
        window.model.split(.columns)
        let added = try XCTUnwrap(window.model.focusedPane)
        try wait("Both terminal views mounted") { original.view?.window === window && added.view?.window === window }
        return (original, try XCTUnwrap(original.view), added, try XCTUnwrap(added.view))
    }
    private func receivers(_ window: WorkspaceWindow, _ directory: URL) throws -> (TerminalPane, TerminalView, TerminalPane, TerminalView) {
        let script = """
        import os, sys, tty
        tag = sys.argv[1].encode()
        tty.setraw(0)
        os.write(1, b'\\r\\nREADY:' + tag + b'\\r\\n')
        while True:
            byte = os.read(0, 1)
            if not byte: break
            os.write(1, b'RX:' + tag + b':' + byte.hex().encode() + b'\\r\\n')
        """
        try script.write(to: directory.appendingPathComponent("receiver.py"), atomically: true, encoding: .utf8)
        let panes = try split(window)
        panes.0.send(Data("exec /usr/bin/python3 -u ./receiver.py left\n".utf8))
        panes.2.send(Data("exec /usr/bin/python3 -u ./receiver.py right\n".utf8))
        try wait("Both raw PTY receivers ready") { panes.0.capture().contains("READY:left") && panes.2.capture().contains("READY:right") }
        return panes
    }
    private func bytes(_ pane: TerminalPane, _ tag: String) -> [String] {
        pane.capture().components(separatedBy: "RX:\(tag):").dropFirst().map { String($0.prefix(2)) }
    }
    private func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
    func testSidebarOrientationVisibilityAndCollapsePreserveNativeViewDocumentAndCommitTarget() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            let model = window.model
            model.focus(first.id)
            let document = try XCTUnwrap(left.inputContext)
            left.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            for density in WorkspacePaneStyle.allCases {
                model.paneStyle = density
                for style in [WorkspaceTabStyle.left, .right, .above] {
                    model.tabStyle = style
                    try wait("Sidebar orientation native bodies settled") {
                        guard let frame = model.paneFrames().first(where: { $0.id == first.id })?.rect else { return false }
                        return first.view === left && abs(left.bounds.width-frame.width)<0.5 && abs(left.bounds.height-frame.height+36)<0.5
                    }
                    XCTAssertTrue(second.view === right)
                    XCTAssertTrue(left.inputContext === document && left.hasMarkedText())
                    XCTAssertTrue(window.firstResponder === left)
                    if style.isSidebar {
                        model.sidebarGroupCollapsed = true; model.sidebarVisible = false
                        try wait("Hidden sidebar releases native canvas width") { abs(left.bounds.width-(model.paneFrames().first { $0.id == first.id }?.rect.width ?? 0))<0.5 }
                        XCTAssertTrue(first.view === left && window.firstResponder === left && left.hasMarkedText())
                        model.sidebarVisible = true; model.sidebarGroupCollapsed = false
                    }
                }
            }
            left.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
            try wait("Sidebar restyle commit reached only original PTY") { self.bytes(first,"left")==["e4","bd","a0"] }
            XCTAssertTrue(bytes(second,"right").isEmpty)
        }
    }
    func testHeaderVisibilityRetainsNativeTerminalCompositionAndRejectsOldHeaderActions() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            let model = window.model
            for style in WorkspacePaneStyle.allCases {
                model.paneStyle = style; model.focus(first.id)
                try wait("Header layout settled") {
                    guard let rect = model.paneFrames().first(where: { $0.id == first.id })?.rect else { return false }
                    return abs(left.bounds.height - (rect.height - 36)) < 0.5
                }
                let header = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? PaneHeaderView }.first { $0.paneID == first.id })
                let oldClose = try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Close Pane" && !$0.isHidden })
                let document = try XCTUnwrap(left.inputContext)
                let oldByteCount = bytes(first, "left").count
                left.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                model.showsPaneHeaders = false
                try wait("Hidden header body fills the card") {
                    guard let rect = model.paneFrames().first(where: { $0.id == first.id })?.rect else { return false }
                    return abs(left.bounds.height - rect.height) < 0.5 && header.isHidden
                }
                XCTAssertTrue(first.view === left && second.view === right)
                XCTAssertTrue(window.firstResponder === left)
                XCTAssertTrue(left.inputContext === document)
                XCTAssertTrue(left.hasMarkedText())
                XCTAssertFalse(model.canUseDockedPaneHeader(first.id))
                XCTAssertNil(model.beginPaneDrag(first.id))
                XCTAssertNil(header.hitTest(.zero))
                XCTAssertTrue(header.isAccessibilityHidden())
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(oldClose.action), to: oldClose.target, from: oldClose))
                XCTAssertEqual(model.panes.count, 2)
                left.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
                try wait("Marked text commits to its original real PTY") { self.bytes(first, "left").count == oldByteCount + 3 }
                XCTAssertEqual(Array(bytes(first, "left").suffix(3)), ["e4", "bd", "a0"])
                XCTAssertTrue(bytes(second, "right").isEmpty)
                model.showsPaneHeaders = true
                try wait("Header restored without replacing the terminal") { !header.isHidden && abs(left.bounds.height - ((model.paneFrames().first { $0.id == first.id }?.rect.height ?? 0) - 36)) < 0.5 }
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(oldClose.action), to: oldClose.target, from: oldClose))
                XCTAssertEqual(model.panes.count, 2, "A queued old button cannot become live after a hide/show cycle")
                XCTAssertTrue(first.view === left && left.inputContext === document)
                XCTAssertFalse(left.hasMarkedText())
            }
        }
    }
    func testHiddenDockedHeaderReturnsWhileFloatingWithoutReplacingPendingInput() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            let model = window.model
            model.paneStyle = .compact; model.showsPaneHeaders = false
            model.focus(second.id)
            let document = try XCTUnwrap(right.inputContext)
            right.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            model.toggleFloating(second.id)
            try wait("Floating header is visible despite hidden docked headers") {
                let headers = self.descendants(window.contentView!).compactMap { $0 as? PaneHeaderView }
                return headers.first { $0.paneID == second.id }?.isHidden == false &&
                    headers.first { $0.paneID == first.id }?.isHidden == true
            }
            XCTAssertEqual(model.headerHeight(for: first.id), 0)
            XCTAssertEqual(model.headerHeight(for: second.id), 36)
            // The header appears a layout pass before the terminal below it is resized (seen on the CI
            // runner), so wait for the size as the docking step below does instead of reading it at once.
            try wait("Floating terminal fits under its header") {
                guard let frame = model.paneFrames().first(where: { $0.id == second.id }) else { return false }
                return abs(right.bounds.height - (frame.rect.height - 36)) < 0.5
            }
            let frame = try XCTUnwrap(model.paneFrames().first { $0.id == second.id })
            XCTAssertEqual(right.bounds.height, frame.rect.height - 36, accuracy: 0.5)
            XCTAssertTrue(right.inputContext === document && right.hasMarkedText())
            XCTAssertTrue(window.firstResponder === right)
            let header = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? PaneHeaderView }.first { $0.paneID == second.id })
            let oldDock = try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Dock Pane" })
            XCTAssertFalse(oldDock.isAccessibilityHidden())
            model.toggleFloating(second.id)
            try wait("Docked header hides again") { header.isHidden && abs(right.bounds.height - (model.paneFrames().first { $0.id == second.id }?.rect.height ?? 0)) < 0.5 }
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(oldDock.action), to: oldDock.target, from: oldDock))
            XCTAssertNil(model.floatingGroup(for: second.id))
            XCTAssertTrue(first.view === left && second.view === right && right.inputContext === document)
            right.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
            try wait("Float/Dock composition commits only to its original PTY") { self.bytes(second, "right") == ["e4", "bd", "a0"] }
            XCTAssertTrue(bytes(first, "left").isEmpty)
        }
    }
    func testIdlePaneFocusReusesTheWindowInputDocument() throws {
        try workspace { window, _ in
            let (first, left, second, right) = try split(window)
            window.model.focus(first.id)
            let context = try XCTUnwrap(left.inputContext)
            window.model.focus(second.id)
            XCTAssertTrue(window.firstResponder === right)
            XCTAssertTrue(right.inputContext === context, "Idle focus changes should not activate a different TSM document")
            window.model.focus(first.id)
            XCTAssertTrue(left.inputContext === context)
            XCTAssertTrue(window.firstResponder === left)
        }
    }

    func testZoomRetainsSiblingViewButWithdrawsNativeInteractionUntilRestore() throws {
        try workspace { window, _ in
            let (first, left, second, right) = try split(window)
            second.openSearch()
            let search = try XCTUnwrap(second.searchBar)
            let handle = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? PaneMoveView }.first { $0.paneID == second.id })
            let header = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? PaneHeaderView }.first { $0.paneID == second.id })
            let zoom = try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Zoom Pane" })
            window.model.zoom(first.id)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(second.view === right, "Zoom must retain the sibling's rendering lifetime")
            XCTAssertTrue(right.window === window)
            XCTAssertFalse(right.acceptsFirstResponder)
            XCTAssertFalse(right.canBecomeKeyView)
            XCTAssertTrue(right.isAccessibilityHidden())
            XCTAssertNil(right.hitTest(NSPoint(x: 20, y: 20)))
            XCTAssertTrue(handle.isAccessibilityHidden())
            XCTAssertNil(handle.hitTest(NSPoint(x: 20, y: 10)))
            XCTAssertTrue(header.isAccessibilityHidden())
            XCTAssertFalse(zoom.acceptsFirstResponder)
            XCTAssertFalse(window.makeFirstResponder(zoom))
            zoom.performClick(nil)
            XCTAssertEqual(window.model.zoomed, first.id)
            XCTAssertFalse(search.field.acceptsFirstResponder)
            XCTAssertFalse(window.makeFirstResponder(right))
            XCTAssertTrue(window.firstResponder === left)
            XCTAssertFalse(right.sendPastedText("hidden paste"))
            // Obsolete native Find callbacks must not edit a hidden pane or restore it.
            search.field.stringValue = "late query"
            search.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            XCTAssertEqual(second.searchQuery, "")
            XCTAssertEqual(window.model.zoomed, first.id)
            window.model.zoom(first.id)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(second.view === right)
            XCTAssertTrue(right.acceptsFirstResponder)
            XCTAssertFalse(right.isAccessibilityHidden())
            XCTAssertTrue(search.field.acceptsFirstResponder)
            window.model.focus(second.id)
            XCTAssertTrue(window.firstResponder === search.field.currentEditor())
        }
    }

    func testHiddenFloatingHeaderCannotRestoreZoomFromLatePointerInput() throws {
        try workspace { window, _ in
            let (first, _, second, _) = try split(window)
            window.model.toggleFloating(second.id)
            window.contentView?.layoutSubtreeIfNeeded()
            let handle = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? FloatingPointerView }.first { !$0.resizing })
            window.model.zoom(first.id)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(handle.window === window)
            XCTAssertTrue(handle.isAccessibilityHidden())
            XCTAssertNil(handle.hitTest(NSPoint(x: 20, y: 10)))
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            handle.mouseDown(with: event); handle.mouseUp(with: event)
            XCTAssertEqual(window.model.zoomed, first.id)
            XCTAssertTrue(window.model.focusedPane === first)
            window.model.zoom(first.id)
            XCTAssertFalse(handle.isAccessibilityHidden())
        }
    }

    func testZoomedSiblingCompositionStaysWithOriginalClientAndRejectsFreshInput() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            let context = try XCTUnwrap(right.inputContext)
            context.client.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.zoom(first.id)
            XCTAssertTrue(window.firstResponder === left)
            context.client.insertText("中", replacementRange: NSRange(location: NSNotFound, length: 0))
            try wait("Hidden sibling receives only its pending composition") { self.bytes(second, "right").count == 3 }
            XCTAssertEqual(bytes(first, "left"), [])
            XCTAssertEqual(bytes(second, "right"), ["e4", "b8", "ad"])
            context.client.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            right.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(right.sendPastedText("z"))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(bytes(second, "right"), ["e4", "b8", "ad"])
        }
    }

    func testPaneStyleChangePreservesViewsCompositionAndUsableCompactDivider() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            window.model.focus(first.id)
            let context = try XCTUnwrap(left.inputContext)
            context.client.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.paneStyle = .compact
            try wait("Compact native geometry reached both surviving views") {
                window.contentView?.layoutSubtreeIfNeeded()
                return abs(left.bounds.width - 641) < 1 && abs(right.bounds.height - 726) < 1
            }
            XCTAssertTrue(first.view === left && second.view === right)
            XCTAssertTrue(window.firstResponder === left)
            XCTAssertTrue(left.inputContext === context)
            XCTAssertTrue(left.hasMarkedText())
            let divider = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? DividerView }.first)
            XCTAssertEqual(divider.bounds.width, 8, accuracy: 1, "A zero-gap seam still needs a physical pointer target")
            context.client.insertText("中", replacementRange: NSRange(location: NSNotFound, length: 0))
            try wait("Composition reached its original PTY after density change") { self.bytes(first, "left").count == 3 }
            XCTAssertEqual(bytes(first, "left"), ["e4", "b8", "ad"])
            XCTAssertEqual(bytes(second, "right"), [])
            window.model.paneStyle = .comfortable
            try wait("Comfortable geometry restored without replacing views") {
                window.contentView?.layoutSubtreeIfNeeded()
                return abs(left.bounds.width - 628) < 1 && abs(right.bounds.height - 710) < 1
            }
            XCTAssertTrue(first.view === left && second.view === right)
            XCTAssertTrue(window.firstResponder === left)
        }
    }

    func testQueuedHeaderFloatAndRestoreKeepTheirOriginalIntent() throws {
        try workspace { window, _ in
            let (_, _, second, _) = try split(window)
            func control(_ label: String) throws -> NSButton {
                let header = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? PaneHeaderView }.first { $0.paneID == second.id })
                return try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden && $0.accessibilityLabel() == label })
            }
            func queued(_ button: NSButton) throws {
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: try XCTUnwrap(button.target), from: button))
            }
            let oldFloat = try control("Float Pane")
            window.model.toggleFloating(second.id)
            try queued(oldFloat)
            XCTAssertNotNil(window.model.floatingGroup(for: second.id), "A queued Float action must not become Dock")
            window.model.zoom(second.id)
            let oldRestore = try control("Restore Pane")
            window.model.zoom(second.id)
            try queued(oldRestore)
            XCTAssertEqual(window.model.panes.count, 2, "A queued Restore action must not become Split Right")
            XCTAssertNil(window.model.zoomed)
            XCTAssertTrue(window.model.focusedPane === second)
        }
    }

    func testQueuedHeaderCloseDoesNotActBehindPaletteOrAfterFocusMoves() throws {
        try workspace { window, _ in
            let (first, _, second, _) = try split(window)
            let header = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? PaneHeaderView }.first { $0.paneID == second.id })
            let close = try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Close Pane" })
            let action = try XCTUnwrap(close.action), target = try XCTUnwrap(close.target)
            window.model.showPalette = true
            XCTAssertTrue(NSApp.sendAction(action, to: target, from: close))
            XCTAssertEqual(window.model.panes.count, 2)
            window.model.showPalette = false
            window.model.focus(first.id)
            XCTAssertTrue(NSApp.sendAction(action, to: target, from: close))
            XCTAssertEqual(window.model.panes.count, 2)
            XCTAssertTrue(window.model.focusedPane === first)
            XCTAssertFalse(close.acceptsFirstResponder)
        }
    }

    func testLogicalCloseRetiresCompositionBeforeRenderingViewIsDismantled() throws {
        try workspace { window, _ in
            let (_, _, second, right) = try split(window)
            let context = try XCTUnwrap(right.inputContext as? TerminalRoutingContext)
            right.setMarkedText("pending", selectedRange: NSRange(location: 7, length: 0),
                                replacementRange: NSRange(location: NSNotFound, length: 0))
            second.close()
            XCTAssertTrue(context.isRetired, "Logical close cannot wait for a render transition to retire input")
            XCTAssertFalse(right.hasMarkedText())
            XCTAssertFalse(right.acceptsFirstResponder)
            context.client.setMarkedText("late", selectedRange: NSRange(location: 4, length: 0),
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(right.hasMarkedText())
        }
    }
    func testPendingCompositionKeepsItsClientAndCommitsOnlyToItsOriginalPTY() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            window.model.focus(first.id)
            let oldContext = try XCTUnwrap(left.inputContext)
            oldContext.client.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            let expectedRect = left.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil)
            window.model.focus(second.id)
            let newContext = try XCTUnwrap(right.inputContext)
            XCTAssertFalse(newContext === oldContext, "A live composition must keep its original client during handoff")
            XCTAssertEqual(oldContext.client.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil), expectedRect)
            let committed = "中文🙂"
            oldContext.client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0))
            newContext.client.insertText("R", replacementRange: NSRange(location: NSNotFound, length: 0))
            let expected = committed.utf8.map { String(format: "%02x", $0) }
            try wait("Composition and right-pane byte received") { bytes(first, "left").count >= expected.count && bytes(second, "right").count >= 1 }
            XCTAssertEqual(bytes(first, "left"), expected)
            XCTAssertEqual(bytes(second, "right"), ["52"])
            XCTAssertFalse(left.hasMarkedText())
            window.model.focus(first.id)
            window.model.focus(second.id)
            XCTAssertTrue(right.inputContext === oldContext, "Idle reuse resumes after the pinned composition ends")
        }
    }
    func testReentrantFocusDuringNativeTextHandlingKeepsTheUnmarkedCommitWithItsPTY() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            window.model.focus(first.id)
            let original = try XCTUnwrap(left.inputContext)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
            left.withTextInputEvent(event) {
                left.withTextInputEvent(event) { }
                XCTAssertFalse(left.hasMarkedText())
                window.model.focus(second.id)
                XCTAssertFalse(right.inputContext === original, "An input-method callback may reenter focus before any marked text exists")
                original.client.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            try wait("Reentrant commit reached one receiver") { !bytes(first, "left").isEmpty || !bytes(second, "right").isEmpty }
            XCTAssertEqual(bytes(first, "left"), ["61"])
            XCTAssertEqual(bytes(second, "right"), [])
            XCTAssertFalse(left.hasPendingTextInput)
        }
    }
    func testPrivateCompositionKeepsItsNativeDocumentWhenReturningToItsPane() throws {
        try workspace { window, directory in
            let (first, left, second, right) = try receivers(window, directory)
            window.model.focus(first.id)
            let shared = try XCTUnwrap(left.inputContext)
            shared.client.setMarkedText("left", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.focus(second.id)
            let privateContext = try XCTUnwrap(right.inputContext)
            XCTAssertFalse(privateContext === shared)
            privateContext.client.setMarkedText("right", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            // The original document becomes idle while the fallback document
            // still owns preedit. Returning focus must not change that document.
            shared.client.insertText("L", replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.focus(first.id)
            window.model.focus(second.id)
            XCTAssertTrue(right.hasMarkedText())
            XCTAssertTrue(right.inputContext === privateContext, "A live fallback composition must keep its native document across refocus")
            privateContext.client.insertText("右", replacementRange: NSRange(location: NSNotFound, length: 0))
            let expected = "右".utf8.map { String(format: "%02x", $0) }
            try wait("Both original documents committed to their own PTYs") { bytes(first, "left").count >= 1 && bytes(second, "right").count >= expected.count }
            XCTAssertEqual(bytes(first, "left"), ["4c"])
            XCTAssertEqual(bytes(second, "right"), expected)
            window.model.focus(first.id)
            window.model.focus(second.id)
            XCTAssertTrue(right.inputContext === shared, "Window-document reuse resumes after both compositions are idle")

            window.model.focus(first.id)
            shared.client.setMarkedText("pending", selectedRange: NSRange(location: 7, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.focus(second.id)
            let fallback = try XCTUnwrap(right.inputContext)
            XCTAssertFalse(fallback === shared)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
            right.withTextInputEvent(event) {
                shared.client.unmarkText()
                window.model.focus(first.id)
                window.model.focus(second.id)
                XCTAssertFalse(right.hasMarkedText())
                XCTAssertTrue(right.inputContext === fallback, "An unmarked native callback also pins the fallback document during refocus")
                fallback.client.insertText("r", replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            try wait("Unmarked fallback commit reached its original PTY") { bytes(second, "right").count > expected.count }
            XCTAssertEqual(bytes(first, "left"), ["4c"])
            XCTAssertEqual(bytes(second, "right"), expected + ["72"])
            window.model.focus(first.id)
            window.model.focus(second.id)
            XCTAssertTrue(right.inputContext === shared)
        }
    }
    func testRetiredCompositionContextCannotReachTheSurvivingPaneOrAnotherWindow() throws {
        try workspace { window, _ in
            let (first, left, second, right) = try split(window)
            let old = try XCTUnwrap(right.inputContext)
            old.client.setMarkedText("pending", selectedRange: NSRange(location: 7, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            window.model.closePane(second.id)
            try wait("Original survivor focused") { window.firstResponder === left && window.model.focusedPane === first }
            let survivor = try XCTUnwrap(left.inputContext)
            XCTAssertFalse(old === survivor)
            old.client.setMarkedText("late", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            old.client.insertText("late", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(left.hasMarkedText())
            window.close()
            try workspace { other, _ in
                let current = try XCTUnwrap(other.model.focusedPane?.view)
                XCTAssertFalse(current.inputContext === survivor, "Input documents are local to a native window")
                old.client.setMarkedText("late again", selectedRange: NSRange(location: 10, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                XCTAssertFalse(current.hasMarkedText())
                XCTAssertFalse(old.client.hasMarkedText())
                XCTAssertEqual(old.client.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil), .zero)
            }
        }
    }
}
