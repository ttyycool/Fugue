import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class LinkTests: XCTestCase {
    private var fixturePanes: [TerminalPane] = []
    override func tearDown() {
        fixturePanes.forEach { $0.close() }; fixturePanes.removeAll()
        let done = expectation(description: "Link fixtures release their PTYs")
        PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
        super.tearDown()
    }
    private func fixture(pasteboard: NSPasteboard = .general,
                         revealURL: @escaping (URL) -> Void = { _ in },
                         openURL: @escaping (URL) -> Bool = { _ in false }) throws -> (TerminalPane, TerminalView) {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        fixturePanes.append(pane)
        let view = TerminalView(pane: pane, pasteboard: pasteboard, openURL: openURL, revealInFinder: revealURL)
        // Retain presentation eligibility while preventing asynchronous shell
        // output. A closed pane correctly rejects the interaction under test.
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(pane.exited)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        return (pane, view)
    }

    private func point(_ view: TerminalView, column: Int = 0, row: Int = 0) -> NSPoint {
        let rect = view.cellRect(column, row)
        return NSPoint(x: rect.midX, y: rect.midY)
    }

    private func event(_ type: NSEvent.EventType, _ view: TerminalView, column: Int = 0, row: Int = 0,
                       modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point(view, column: column, row: row), to: nil),
            modifierFlags: modifiers, timestamp: 1, windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    private func hosted(_ body: (TerminalPane, TerminalView, NSWindow, NSPasteboard, () -> [URL]) throws -> Void) throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        var opened: [URL] = []
        let (pane, view) = try fixture(pasteboard: board, openURL: { opened.append($0); return true })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close(); board.releaseGlobally() }
        try body(pane, view, window, board, { opened })
    }

    func testCommandHoverOffersExplicitOSC8Target() throws {
        let (pane, view) = try fixture()
        feed(pane, "\u{1b}]8;;https://example.com/actual\u{1b}\\friendly label\u{1b}]8;;\u{1b}\\")
        XCTAssertTrue(view.pointerCursor(at: point(view), modifiers: .command) === NSCursor.pointingHand)
        XCTAssertTrue(view.pointerCursor(at: point(view), modifiers: []) === NSCursor.iBeam)
    }

    func testCommandHoverOffersPlainHTTPURL() throws {
        let (pane, view) = try fixture()
        feed(pane, "visit https://example.com/path.")
        XCTAssertTrue(view.pointerCursor(at: point(view, column: 8), modifiers: .command) === NSCursor.pointingHand)
        XCTAssertTrue(view.pointerCursor(at: point(view, column: 0), modifiers: .command) === NSCursor.iBeam)
    }

    func testLinkContextMenuIncludesDestinationActions() throws {
        let (pane, view) = try fixture()
        feed(pane, "\u{1b}]8;;https://example.com/actual\u{1b}\\friendly\u{1b}]8;;\u{1b}\\")
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(point(view), to: nil),
            modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.menu(for: event))
        XCTAssertNil(menu.item(withTitle: "Open Link"))
        XCTAssertNotNil(menu.item(withTitle: "Copy Link"))
    }

    func testPlainSoftWrappedLinkIncludesOffscreenStartAndSurvivesResize() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(12, 2))
        defer { tc_terminal_free(terminal) }
        let address = "https://example.com/long/path?query=one"
        let bytes = Array(address.utf8)
        tc_terminal_write(terminal, bytes, bytes.count)
        XCTAssertEqual(TerminalLink.read(terminal, column: 2, row: 0)?.address, address)
        tc_terminal_top(terminal)
        XCTAssertEqual(TerminalLink.read(terminal, column: 2, row: 0)?.address, address)
        tc_terminal_bottom(terminal)
        tc_terminal_resize(terminal, 16, 3)
        XCTAssertEqual(TerminalLink.read(terminal, column: 4, row: 0)?.address, address)
    }

    func testUnicodeAndWideTailUseCorrectTextOffset() throws {
        let (pane, view) = try fixture()
        feed(pane, "\u{4e2d}\u{1f642}e\u{301} https://example.com/\u{4e2d}\u{6587}")
        let url = try XCTUnwrap(TerminalLink.read(pane.engine, column: 8, row: 0))
        XCTAssertEqual(url.url.host, "example.com")
        XCTAssertEqual(url.url.path, "/\u{4e2d}\u{6587}")
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}]8;;https://example.com/wide\u{7}\u{4e2d}\u{1b}]8;;\u{7}")
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 0, row: 0), TerminalLink.read(pane.engine, column: 1, row: 0))
        XCTAssertTrue(view.pointerCursor(at: point(view, column: 1), modifiers: .command) === NSCursor.pointingHand)
    }

    func testUnsafeOSC8CannotFallBackToItsPlausibleLabel() throws {
        let (pane, _) = try fixture()
        for target in ["javascript:alert(1)", "file://remote-host/tmp/test", "ssh://host", "https://user:password@example.com/", "https://example.com/%00"] {
            feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}]8;;\(target)\u{7}https://example.com/\u{1b}]8;;\u{7}")
            XCTAssertNil(TerminalLink.read(pane.engine, column: 2, row: 0), target)
            var context = TCLinkContext(), length = 0
            let raw = try XCTUnwrap(tc_terminal_link_context(pane.engine, 2, 0, &context, &length))
            XCTAssertTrue(context.explicit_uri, "Host admission must not remove VT hyperlink metadata")
            XCTAssertEqual(String(decoding: UnsafeRawBufferPointer(start: raw, count: length), as: UTF8.self), target)
            tc_buffer_free(raw, length)
        }
    }

    func testAddressPolicyRejectsAmbiguousSchemesControlsAndAuthority() {
        for address in ["https:example.com", "www.example.com", "mailto:", "https://", "https://example.com/a b",
                        "https://example.com/%zz", "https://example.com/%0a", "https://example.com/\u{202e}evil",
                        "https://example.com/%FF/%E2%80%AEevil",
                        "https://example.com\\evil", "https://example.com:99999/", "https://example.com%40evil.com/"] {
            XCTAssertNil(TerminalLink.validated(address), address)
        }
        for address in ["https://example.com/a%20b", "https://example.com/%FF", "http://localhost:8080/", "https://[::1]/", "https://\u{4f8b}\u{5b50}.\u{6d4b}\u{8bd5}/\u{8def}\u{5f84}"] {
            XCTAssertNotNil(TerminalLink.validated(address), address)
        }
    }

    func testMailAndLocalFilePoliciesRetainAddressValidation() throws {
        for address in ["mailto:user@example.invalid", "mailto:user@example.invalid?subject=Hello%20world",
                        "mailto:?subject=Draft", "file:///private/tmp/a%20b", "file://localhost/private/tmp/\u{4e2d}\u{6587}"] {
            XCTAssertNotNil(TerminalLink.validated(address), address)
        }
        for address in ["file:relative", "file://remote-host/tmp/a", "file://user@localhost/tmp/a",
                        "file:///tmp/a%00b", "file:///tmp/%E2%80%AEevil", "mailto://host/user",
                        "mailto:user@example.invalid?subject=one%0aBcc:other@example.invalid"] {
            XCTAssertNil(TerminalLink.validated(address), address)
        }
        let (pane, _) = try fixture()
        feed(pane, "email: user@example.invalid")
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 9, row: 0)?.address, "mailto:user@example.invalid")
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}]8;;file:///private/tmp/a%20b\u{7}label\u{1b}]8;;\u{7}")
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 1, row: 0)?.url.path, "/private/tmp/a b")
    }

    func testCommandClickDispatchesMailAndFileToTheSystemOpener() throws {
        try hosted { pane, view, _, _, opened in
            for address in ["mailto:user@example.invalid?subject=Fugue", "file:///private/tmp/a%20b"] {
                feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}]8;;\(address)\u{7}label\u{1b}]8;;\u{7}")
                view.mouseDown(with: try self.event(.leftMouseDown, view))
                view.mouseUp(with: try self.event(.leftMouseUp, view))
                XCTAssertEqual(opened().last?.absoluteString, address)
            }
            XCTAssertEqual(opened().count, 2)
        }
    }

    func testFileMenuRevealsItsRealTargetAndRejectsChangedOutput() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var revealed: [URL] = []
        let (pane, view) = try fixture(pasteboard: board, revealURL: { revealed.append($0) })
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        feed(pane, "\u{1b}]8;;file:///private/tmp/a%20b\u{7}friendly\u{1b}]8;;\u{7}")
        view.selectAll(nil)
        let menu = try XCTUnwrap(view.menu(for: event(.rightMouseDown, view, modifiers: [])))
        let copy = try XCTUnwrap(menu.item(withTitle: "Copy Link"))
        let reveal = try XCTUnwrap(menu.item(withTitle: "Show in Finder"))
        XCTAssertEqual(Array(menu.items.filter { !$0.isSeparatorItem }.prefix(4)).map(\.title),
                       ["Copy", "Copy Link", "Paste", "Show in Finder"])
        XCTAssertTrue(reveal.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertEqual(board.string(forType: .string), "file:///private/tmp/a%20b")
        XCTAssertEqual(view.selectionText(), "friendly")
        view.setMarkedText("draft", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        menu.update()
        XCTAssertFalse(reveal.isEnabled)
        XCTAssertTrue(copy.isEnabled)
        view.unmarkText()
        menu.update()
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(reveal.action), to: reveal.target, from: reveal))
        XCTAssertEqual(revealed.map(\.path), ["/private/tmp/a b"])
        feed(pane, "\u{1b}[2J\u{1b}[Hhttps://example.com/changed")
        menu.update()
        XCTAssertFalse(reveal.isEnabled)
        XCTAssertFalse(copy.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(reveal.action), to: reveal.target, from: reveal))
        XCTAssertEqual(revealed.count, 1)
    }

    func testPlainPunctuationAndMarginsAreNotClickable() throws {
        let (pane, view) = try fixture()
        feed(pane, "(https://example.com/path). plain")
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 4, row: 0)?.address, "https://example.com/path")
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 24, row: 0)?.address, "https://example.com/path")
        XCTAssertNil(TerminalLink.read(pane.engine, column: 25, row: 0))
        XCTAssertTrue(view.pointerCursor(at: NSPoint(x: 1, y: 1), modifiers: .command) === NSCursor.iBeam)
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[8mhttps://example.com/")
        XCTAssertNil(TerminalLink.read(pane.engine, column: 3, row: 0))
    }

    func testBoundedContextRejectsOverlongLinesWithoutOpeningPrefixes() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(300, 3))
        defer { tc_terminal_free(terminal) }
        let bytes = Array(("https://example.com/" + String(repeating: "a", count: 80000)).utf8)
        tc_terminal_write(terminal, bytes, bytes.count)
        XCTAssertNil(TerminalLink.read(terminal, column: 3, row: 0))
        var context = TCLinkContext(explicit_uri: true, byte_offset: 123), length = 123
        XCTAssertNil(tc_terminal_link_context(terminal, -1, 0, &context, &length))
        XCTAssertFalse(context.explicit_uri)
        XCTAssertEqual(context.byte_offset, 0)
        XCTAssertEqual(length, 0)
    }

    func testCommandClickOpensOnlyOnMatchingReleaseAndPreservesSelection() throws {
        try hosted { pane, view, _, _, opened in
            feed(pane, "\u{1b}]8;;https://example.com/actual\u{7}friendly\u{1b}]8;;\u{7}")
            view.selectAll(nil)
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            XCTAssertTrue(opened().isEmpty)
            XCTAssertEqual(view.selectionText(), "friendly")
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertEqual(opened().map(\.absoluteString), ["https://example.com/actual"])
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertEqual(opened().count, 1)
        }
    }

    func testChangedTargetOrReleasedCommandCancelsClick() throws {
        try hosted { pane, view, _, _, opened in
            feed(pane, "https://example.com/one")
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            feed(pane, "\u{1b}[2J\u{1b}[Hhttps://example.com/two")
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertTrue(opened().isEmpty)
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            view.mouseUp(with: try self.event(.leftMouseUp, view, modifiers: []))
            XCTAssertTrue(opened().isEmpty)
        }
    }

    func testCommandDragSelectsRatherThanOpening() throws {
        try hosted { pane, view, _, _, opened in
            feed(pane, "https://example.com/path")
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            view.mouseDragged(with: try self.event(.leftMouseDragged, view, column: 12))
            view.mouseUp(with: try self.event(.leftMouseUp, view, column: 12))
            XCTAssertTrue(opened().isEmpty)
            XCTAssertFalse((view.selectionText() ?? "").isEmpty)
        }
    }

    func testFocusLossRemovalAndInputCancelPendingLinkPress() throws {
        try hosted { pane, view, window, _, opened in
            feed(pane, "https://example.com/path")
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertTrue(opened().isEmpty)
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            view.insertText("input", replacementRange: NSRange(location: NSNotFound, length: 0))
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertTrue(opened().isEmpty)
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            view.removeFromSuperview()
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertTrue(opened().isEmpty)
        }
    }

    func testMenuCopiesRealAddressWithoutChangingSelectionAndRejectsStaleTargets() throws {
        try hosted { pane, view, _, board, opened in
            feed(pane, "\u{1b}]8;;https://example.com/actual\u{7}friendly\u{1b}]8;;\u{7}")
            view.selectAll(nil)
            let menu = try XCTUnwrap(view.menu(for: self.event(.rightMouseDown, view, modifiers: [])))
            let copy = try XCTUnwrap(menu.item(withTitle: "Copy Link"))
            XCTAssertTrue(copy.isEnabled)
            XCTAssertEqual(copy.toolTip, "https://example.com/actual")
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
            XCTAssertEqual(board.string(forType: .string), "https://example.com/actual")
            XCTAssertEqual(view.selectionText(), "friendly")
            XCTAssertTrue(opened().isEmpty)
            feed(pane, "\u{1b}[2J\u{1b}[Hhttps://example.com/changed")
            menu.update()
            XCTAssertFalse(copy.isEnabled)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
            XCTAssertTrue(opened().isEmpty)
            XCTAssertEqual(board.string(forType: .string), "https://example.com/actual")
        }
    }

    func testMouseProgramMenuAndShiftSelectionKeepTheirOriginalRouting() throws {
        try hosted { pane, view, _, _, opened in
            feed(pane, "https://example.com/\u{1b}[?1000h\u{1b}[?1006h")
            XCTAssertNil(view.menu(for: try self.event(.rightMouseDown, view, modifiers: [])))
            XCTAssertNotNil(view.menu(for: try self.event(.rightMouseDown, view, modifiers: .shift)))
            XCTAssertTrue(view.pointerCursor(at: self.point(view), modifiers: []) === NSCursor.arrow)
            view.mouseDown(with: try self.event(.leftMouseDown, view, modifiers: [.command, .shift]))
            view.mouseDragged(with: try self.event(.leftMouseDragged, view, column: 10, modifiers: [.command, .shift]))
            view.mouseUp(with: try self.event(.leftMouseUp, view, column: 10, modifiers: [.command, .shift]))
            XCTAssertTrue(opened().isEmpty)
            XCTAssertFalse((view.selectionText() ?? "").isEmpty)
        }
    }

    func testLinkQueryDoesNotChangeViewportOrSelection() throws {
        let (pane, view) = try fixture()
        feed(pane, "https://example.com/\r\n" + (0..<30).map { "row-\($0)\r\n" }.joined())
        tc_terminal_top(pane.engine)
        view.selectAll(nil)
        let before = view.selectionText()
        var state = TCScrollbar(), after = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &state))
        XCTAssertEqual(TerminalLink.read(pane.engine, column: 2, row: 0)?.address, "https://example.com/")
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &after))
        XCTAssertEqual(after.offset, state.offset)
        XCTAssertEqual(after.total, state.total)
        XCTAssertEqual(view.selectionText(), before)
    }

    func testCommandLinkClickDoesNotLeakMouseBytesIntoRealProgram() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        var opened: [URL] = []
        let view = TerminalView(pane: pane, openURL: { opened.append($0); return true })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { pane.close(); window.close() }
        pane.send(Data("stty raw -echo; printf '\\033[2J\\033[HLINK_READY\\r\\n\\033[?1000h\\033[?1006h\\033]8;;https://example.com/\\007friendly\\033]8;;\\007'; dd bs=1 count=1 2>/dev/null | od -An -tx1; printf '\\r\\nLINK_DONE\\r\\n'; exit\n".utf8))
        let ready = expectation(description: "Mouse-enabled raw link fixture is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("LINK_READY\nfriendly") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        XCTAssertTrue(pane.capture().contains("LINK_READY\nfriendly"), pane.capture())
        view.mouseDown(with: try event(.leftMouseDown, view, row: 1))
        view.mouseUp(with: try event(.leftMouseUp, view, row: 1))
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.com/"])
        view.insertText("z", replacementRange: NSRange(location: NSNotFound, length: 0))
        let exited = expectation(description: "Program receives only the subsequent input byte")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "friendly").last ?? "")
            .components(separatedBy: "LINK_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(), "7a")
    }

    func testHoverHintShowsRealTargetAndClearsWithoutCommand() throws {
        let (pane, view) = try fixture()
        feed(pane, "\u{1b}]8;;https://example.com/actual\u{7}friendly\u{1b}]8;;\u{7}")
        view.mouseMoved(with: try event(.mouseMoved, view))
        XCTAssertEqual(view.toolTip, "https://example.com/actual\nCommand-click to open")
        view.mouseMoved(with: try event(.mouseMoved, view, modifiers: []))
        XCTAssertNil(view.toolTip)
    }

    func testPreeditKeepsCommandOpenDisabledButAllowsReadOnlyAddressCopy() throws {
        try hosted { pane, view, _, board, opened in
            feed(pane, "https://example.com/path")
            view.setMarkedText("composition", selectedRange: NSRange(location: 3, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            let menu = try XCTUnwrap(view.menu(for: self.event(.rightMouseDown, view, modifiers: [])))
            let copy = try XCTUnwrap(menu.item(withTitle: "Copy Link"))
            XCTAssertTrue(copy.isEnabled)
            view.mouseDown(with: try self.event(.leftMouseDown, view))
            view.mouseUp(with: try self.event(.leftMouseUp, view))
            XCTAssertTrue(opened().isEmpty)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
            XCTAssertEqual(board.string(forType: .string), "https://example.com/path")
            XCTAssertTrue(view.hasMarkedText())
        }
    }

    func testPointerEnteringTitlebarOrSplitterResetsIBeamWithoutClobberingCustomCursors() throws {
        let (pane, view) = try fixture()
        let (siblingPane, siblingView) = try fixture()
        _ = (pane, siblingPane)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 360))
        let chromeTitlebar = NSView(frame: NSRect(x: 0, y: 310, width: 600, height: 50))
        let divider = DividerView(axis: .columns, onDrag: { $0 })
        divider.frame = NSRect(x: 300, y: 0, width: 8, height: 310)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 310)
        siblingView.frame = NSRect(x: 308, y: 0, width: 292, height: 310)
        root.addSubview(view)
        root.addSubview(divider)
        root.addSubview(siblingView)
        root.addSubview(chromeTitlebar)

        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(view))

        func moveEvent(at windowPoint: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: windowPoint, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 0, pressure: 0
            ))
        }
        func trackingEvent(_ type: NSEvent.EventType, at windowPoint: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(
                with: type, location: windowPoint, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, trackingNumber: 0, userData: nil
            ))
        }

        // 1. Inside terminal viewport -> sets iBeam
        view.mouseMoved(with: try moveEvent(at: NSPoint(x: 80, y: 120)))
        XCTAssertTrue(NSCursor.current === NSCursor.iBeam)

        // 2. Move into titlebar / window drag strip while TerminalView is still firstResponder -> resets to arrow!
        view.mouseMoved(with: try moveEvent(at: NSPoint(x: 80, y: 335)))
        XCTAssertTrue(NSCursor.current === NSCursor.arrow)

        // 3. cursorUpdate and mouseExited on exit into titlebar also reset iBeam -> arrow
        NSCursor.iBeam.set()
        view.cursorUpdate(with: try trackingEvent(.cursorUpdate, at: NSPoint(x: 120, y: 340)))
        XCTAssertTrue(NSCursor.current === NSCursor.arrow)
        NSCursor.iBeam.set()
        view.mouseExited(with: try trackingEvent(.mouseExited, at: NSPoint(x: 140, y: 340)))
        XCTAssertTrue(NSCursor.current === NSCursor.arrow)

        // 4. Moving from terminal iBeam over a split divider applies resizeLeftRight, hovering unfocused sibling pane sets iBeam, and moving into titlebar resets to arrow
        NSCursor.iBeam.set()
        view.mouseMoved(with: try moveEvent(at: NSPoint(x: 304, y: 150)))
        XCTAssertTrue(NSCursor.current === NSCursor.resizeLeftRight)
        view.mouseMoved(with: try moveEvent(at: NSPoint(x: 420, y: 150)))
        XCTAssertTrue(NSCursor.current === NSCursor.iBeam)
        view.mouseMoved(with: try moveEvent(at: NSPoint(x: 420, y: 335)))
        XCTAssertTrue(NSCursor.current === NSCursor.arrow)
    }

    func testCommandHoverDeduplicatesAndCachesLinkLookupsAcrossGenerationAndScroll() throws {
        let (pane, view) = try fixture()
        feed(pane, "https://example.com/one  plain\r\n" + (0..<30).map { "line-\($0)\r\n" }.joined() + "https://example.com/bottom")
        let initialReads = view.linkReadCountForTesting

        // First Command-hover on bottom row URL: updateLinkHover must call TerminalLink.read once, not twice.
        let bottomRow = Int(pane.size.rows) - 1
        var targetRow = -1
        for row in 0...bottomRow {
            if TerminalLink.read(pane.engine, column: 2, row: row)?.address == "https://example.com/bottom" {
                targetRow = row
                break
            }
        }
        XCTAssertGreaterThanOrEqual(targetRow, 0)

        view.mouseMoved(with: try event(.mouseMoved, view, column: 2, row: targetRow, modifiers: .command))
        XCTAssertEqual(view.toolTip, "https://example.com/bottom\nCommand-click to open")
        XCTAssertTrue(NSCursor.current === NSCursor.pointingHand)
        XCTAssertEqual(view.linkReadCountForTesting, initialReads + 1, "updateLinkHover must not invoke link(at:) twice")

        // Repeated hover / pointerCursor queries on the same cell hit cache.
        for _ in 0..<5 {
            view.mouseMoved(with: try event(.mouseMoved, view, column: 2, row: targetRow, modifiers: .command))
            XCTAssertTrue(view.pointerCursor(at: point(view, column: 2, row: targetRow), modifiers: .command) === NSCursor.pointingHand)
        }
        XCTAssertEqual(view.linkReadCountForTesting, initialReads + 1)

        // Different column misses cache.
        view.mouseMoved(with: try event(.mouseMoved, view, column: 3, row: targetRow, modifiers: .command))
        XCTAssertEqual(view.linkReadCountForTesting, initialReads + 2)

        // Scrolling changes viewport content without bumping terminal generation -> must invalidate cache.
        tc_terminal_top(pane.engine)
        view.mouseMoved(with: try event(.mouseMoved, view, column: 2, row: 0, modifiers: .command))
        XCTAssertEqual(view.toolTip, "https://example.com/one\nCommand-click to open")
        let readsAtTop = view.linkReadCountForTesting
        tc_terminal_bottom(pane.engine)
        view.mouseMoved(with: try event(.mouseMoved, view, column: 2, row: 0, modifiers: .command))
        XCTAssertNotEqual(view.toolTip, "https://example.com/one\nCommand-click to open")
        XCTAssertEqual(view.linkReadCountForTesting, readsAtTop + 1)

        // New output bumps generation -> must invalidate cache even on the same cell.
        feed(pane, "\u{1b}[2J\u{1b}[Hhttps://example.com/updated")
        view.mouseMoved(with: try event(.mouseMoved, view, column: 2, row: 0, modifiers: .command))
        XCTAssertEqual(view.toolTip, "https://example.com/updated\nCommand-click to open")
        XCTAssertEqual(view.linkReadCountForTesting, readsAtTop + 2)

        // Long (>4 KiB) soft-wrapped plain line exercises heap growth + ghostty_alloc/tc_buffer_free contract.
        let longPath = String(repeating: "x", count: 4500)
        feed(pane, "\u{1b}[2J\u{1b}[H" + longPath + " https://example.com/after-long")
        var ctx = TCLinkContext(), len = 0
        let raw = try XCTUnwrap(tc_terminal_link_context(pane.engine, 2, 0, &ctx, &len))
        defer { tc_buffer_free(raw, len) }
        XCTAssertFalse(ctx.explicit_uri)
        XCTAssertGreaterThan(len, 4500)
    }
}
