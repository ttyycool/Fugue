import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class CursorTests: XCTestCase {
    private final class CursorWindow: NSWindow {
        var key = true
        var pane: TerminalPane?
        override var isKeyWindow: Bool { key }
        override func close() { pane?.close(); pane = nil; super.close() }
    }

    private func fixture(running: Bool = false, pasteboard: NSPasteboard = .general) throws -> (TerminalPane, TerminalView, NSWindow) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let pane = try TerminalPane(cwd: "/tmp", shell: running ? "/bin/sh" : "/usr/bin/true")
        let view = TerminalView(pane: pane, pasteboard: pasteboard)
        // An exited program still has a presented terminal. Closing the pane
        // retires its input/focus eligibility and cannot stand in for this state.
        if !running {
            let end = Date().addingTimeInterval(3)
            while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertNotNil(pane.exited)
        }
        let window = CursorWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.pane = pane
        window.contentView = view
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertTrue(view.terminalFocused)
        if running {
            pane.send(Data("stty raw -echo; printf '\\033[2J\\033[2;1HCURSOR_READY\\033[H\\033[1 q'; cat >/dev/null\n".utf8))
            let ready = expectation(description: "Cursor input fixture is ready")
            let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
                if pane.capture().hasSuffix("CURSOR_READY") { timer.invalidate(); ready.fulfill() }
            }
            defer { poll.invalidate() }
            wait(for: [ready], timeout: 15)
            XCTAssertTrue(pane.capture().hasSuffix("CURSOR_READY"), pane.capture())
            XCTAssertTrue(pane.acceptsInput)
            // Startup can span a blink tick; begin pixel comparisons from known focus.
            XCTAssertTrue(window.makeFirstResponder(nil))
            XCTAssertTrue(window.makeFirstResponder(view))
        }
        return (pane, view, window)
    }

    private func bitmap(_ view: TerminalView) throws -> NSBitmapImageRep {
        view.window?.displayIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    private func sample(_ image: NSBitmapImageRep, _ view: TerminalView, at point: NSPoint) throws -> [CGFloat] {
        let x = Int(point.x * CGFloat(image.pixelsWide) / view.bounds.width)
        let y = Int(point.y * CGFloat(image.pixelsHigh) / view.bounds.height)
        let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent]
    }

    private func assertInputRestartsBlink(_ input: (TerminalView, NSWindow, NSPasteboard) throws -> Void) throws {
        let board = NSPasteboard.withUniqueName()
        let (pane, view, window) = try fixture(running: true, pasteboard: board)
        defer {
            pane.close()
            window.close()
            board.releaseGlobally()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        let point = NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY)
        let lit = try sample(bitmap(view), view, at: point)
        let background = try sample(bitmap(view), view, at: NSPoint(x: 2, y: 2))
        func difference(_ pixel: [CGFloat], _ reference: [CGFloat]) -> CGFloat {
            zip(pixel, reference).map { abs($0 - $1) }.reduce(0, +)
        }
        XCTAssertGreaterThan(difference(lit, background), 0.5)
        // Synchronize with the real 0.5 s timer, then input shortly before its next tick.
        // A restarted timer keeps the cursor lit for 0.5 s after input, then dark until
        // 1.0 s; an old deadline would darken it 0.08 s after input and relight it at
        // 0.58 s. Samples are judged by when they were really taken, inside windows where
        // the two differ, so a delayed run loop cannot read the wrong phase; a disturbed
        // round is repeated rather than judged.
        func timedSample() throws -> (pixel: [CGFloat], start: Date, end: Date) {
            let start = Date(); let pixel = try sample(bitmap(view), view, at: point); return (pixel, start, Date())
        }
        var judged = false
        for _ in 0..<3 where !judged {
            let hidden = expectation(description: "The native blink timer reaches its dark phase")
            let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
                if let pixel = try? self.sample(self.bitmap(view), view, at: point), difference(pixel, background) < 0.01 {
                    timer.invalidate(); hidden.fulfill()
                }
            }
            wait(for: [hidden], timeout: 2)
            poll.invalidate()
            RunLoop.main.run(until: Date().addingTimeInterval(0.42))
            let inputAt = Date()
            try input(view, window, board)
            XCTAssertLessThan(difference(try sample(bitmap(view), view, at: point), lit), 0.01,
                              "Input must immediately restore the visible cursor")
            RunLoop.main.run(until: inputAt.addingTimeInterval(0.28))
            let early = try timedSample()
            RunLoop.main.run(until: inputAt.addingTimeInterval(0.72))
            let late = try timedSample()
            let earlyWindow = early.start.timeIntervalSince(inputAt) >= 0.12 && early.end.timeIntervalSince(inputAt) <= 0.46
            let lateWindow = late.start.timeIntervalSince(inputAt) >= 0.62 && late.end.timeIntervalSince(inputAt) <= 0.92
            guard earlyWindow, lateWindow else { continue }
            judged = true
            XCTAssertLessThan(difference(early.pixel, lit), 0.01,
                              "An old timer deadline must not hide the cursor just after input")
            XCTAssertLessThan(difference(late.pixel, background), 0.01,
                              "The idle cursor must resume blinking after a complete fresh interval")
        }
        XCTAssertTrue(judged, "Main-loop scheduling was too irregular in three rounds to judge the blink phase")
    }

    func testNativeKeyRestartsCursorBlinkInterval() throws {
        try assertInputRestartsBlink { view, window, _ in
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{f702}",
                charactersIgnoringModifiers: "\u{f702}", isARepeat: false, keyCode: 123))
            view.keyDown(with: key)
        }
    }

    func testAcceptedPasteRestartsCursorBlinkInterval() throws {
        try assertInputRestartsBlink { view, _, board in
            board.setString("pasted", forType: .string)
            view.paste(nil)
        }
    }

    func testReturningWindowFocusRestartsCursorBlinkInterval() throws {
        try assertInputRestartsBlink { _, window, _ in
            let owned = try XCTUnwrap(window as? CursorWindow)
            owned.key = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            owned.key = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    func testCancellingPreeditRestartsCursorBlinkInterval() throws {
        try assertInputRestartsBlink { view, _, _ in
            view.setMarkedText("composition", selectedRange: NSRange(location: 3, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            view.doCommand(by: NSSelectorFromString("cancelOperation:"))
            XCTAssertFalse(view.hasMarkedText())
        }
    }

    func testCommittedPreeditRestartsCursorBlinkInterval() throws {
        try assertInputRestartsBlink { view, _, _ in
            view.setMarkedText("\u{4e2d}\u{6587}", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            view.insertText("\u{4e2d}\u{6587}", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(view.hasMarkedText())
        }
    }

    func testRejectedPasteDoesNotRestartHiddenCursor() throws {
        let board = NSPasteboard.withUniqueName()
        let (pane, view, window) = try fixture(pasteboard: board)
        defer {
            window.close()
            board.releaseGlobally()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[1 q")
        view.updateCursorBlink()
        let point = NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY)
        let hidden = try sample(bitmap(view), view, at: point)
        board.setString("rejected", forType: .string)
        XCTAssertFalse(pane.acceptsInput)
        view.paste(nil)
        let retained = try sample(bitmap(view), view, at: point)
        for channel in 0..<3 { XCTAssertEqual(retained[channel], hidden[channel], accuracy: 0.01) }
    }

    func testSteadyCursorRemainsPaintedAcrossNativeTimerTick() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[2 q")
        let point = NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY)
        let before = try sample(bitmap(view), view, at: point)
        let background = try sample(bitmap(view), view, at: NSPoint(x: 2, y: 2))
        XCTAssertGreaterThan(zip(before, background).map { abs($0 - $1) }.reduce(0, +), 0.5,
            "The fixture must initially paint a visible steady block cursor")
        RunLoop.main.run(until: Date().addingTimeInterval(0.66))
        let after = try sample(bitmap(view), view, at: point)
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], before[channel], accuracy: 0.01,
                "DECSCUSR 2 requests a steady cursor; a native timer tick must not hide it")
        }
    }

    func testWideCharacterLeadAndTailHaveTheSamePaintedCursor() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        for dark in [false, true] {
            view.dark = dark
            for shape in [2, 4, 6] {
                feed(pane, "\u{1b}[2J\u{1b}[H\u{4e2d}X\u{1b}[1;1H\u{1b}[\(shape) q")
                let lead = try bitmap(view)
                feed(pane, "\u{1b}[1;2H")
                let tail = try bitmap(view)
                let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let name = ".build/cursor-wide-\(dark ? "dusk" : "pearl")-\(shape).png"
                try XCTUnwrap(tail.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(name))
                for column in 0...1 {
                    let rect = view.cellRect(column, 0)
                    let point = NSPoint(x: shape == 6 ? rect.minX + 0.5 : rect.midX, y: rect.maxY - 1)
                    let a = try sample(lead, view, at: point), b = try sample(tail, view, at: point)
                    for channel in 0..<3 {
                        XCTAssertEqual(a[channel], b[channel], accuracy: 0.01,
                            "Moving within a wide character must not jump the rendered cursor to only its tail")
                    }
                }
            }
        }
    }

    func testProgramCursorColorReachesNativeBitmap() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        for dark in [false, true] {
            view.dark = dark
            feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[2 q\u{1b}]12;#00ff00\u{7}")
            let pixel = try sample(bitmap(view), view, at: NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY))
            XCTAssertGreaterThan(pixel[1], pixel[0] + 0.25, "OSC 12 must change the displayed cursor, not only VT metadata")
            XCTAssertGreaterThan(pixel[1], pixel[2] + 0.25)
        }
    }

    func testForceStyleChangesNativePaintAndRestoresTheLatestProgramShape() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[4 q")
        let rect = view.cellRect(0, 0), point = NSPoint(x: rect.minX + 0.5, y: rect.midY)
        let underline = try sample(bitmap(view), view, at: point)
        view.cursorPreferences.style = .bar; view.cursorPreferences.forceStyle = true
        let bar = try sample(bitmap(view), view, at: point)
        XCTAssertGreaterThan(zip(underline, bar).map { abs($0 - $1) }.reduce(0, +), 0.5)
        var requested = TCCursor(); XCTAssertTrue(tc_terminal_cursor(pane.engine, &requested))
        XCTAssertEqual(requested.style, 2, "Force is a display preference; the latest program appearance remains available")
        view.cursorPreferences.forceStyle = false
        let restored = try sample(bitmap(view), view, at: point)
        for channel in 0..<3 { XCTAssertEqual(restored[channel], underline[channel], accuracy: 0.01) }
    }

    func testVTModeColorAndLogicalWideTailContract() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(10, 3))
        defer { tc_terminal_free(terminal) }
        func write(_ text: String) { let bytes = Array(text.utf8); tc_terminal_write(terminal, bytes, bytes.count) }
        func cursor() -> TCCursor {
            var value = TCCursor()
            XCTAssertTrue(tc_terminal_cursor(terminal, &value))
            return value
        }
        for shape in 1...6 {
            write("\u{1b}[\(shape) q")
            let value = cursor()
            XCTAssertTrue(value.visible)
            XCTAssertEqual(value.style, [1, 1, 2, 2, 0, 0][shape - 1])
            XCTAssertEqual(value.blinking, shape % 2 == 1)
        }
        write("\u{1b}[?12h")
        XCTAssertTrue(cursor().blinking)
        write("\u{1b}[?12l")
        XCTAssertFalse(cursor().blinking)
        write("\u{1b}[?25l")
        XCTAssertFalse(cursor().visible)
        write("\u{1b}[?25h\u{1b}]12;#12abef\u{7}")
        XCTAssertTrue(cursor().has_color)
        XCTAssertEqual(cursor().color, 0x12abef)
        write("\u{1b}]112\u{7}")
        XCTAssertTrue(cursor().has_color)
        XCTAssertEqual(cursor().color, 0x7a5bbf)
        write("\u{1b}[2J\u{1b}[H\u{4e2d}\u{1b}[1;2H")
        XCTAssertTrue(cursor().wide_tail)
        XCTAssertEqual(cursor().column, 1, "IME and terminal operations retain raw logical cursor coordinates")
        write((0..<20).map { "line-\($0)\r\n" }.joined())
        tc_terminal_top(terminal)
        var outside = TCCursor(column: 99, row: 99, style: 99, visible: true, blinking: true,
                               wide_tail: true, has_color: true, color: 0xffffff)
        XCTAssertFalse(tc_terminal_cursor(terminal, &outside))
        XCTAssertEqual(outside.column, 0)
        XCTAssertEqual(outside.row, 0)
        XCTAssertEqual(outside.style, 0)
        XCTAssertFalse(outside.visible || outside.blinking || outside.wide_tail || outside.has_color)
        XCTAssertEqual(outside.color, 0)
    }

    func testCursorBlinkPhaseHonorsModesHiddenCursorAndPreedit() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        for shape in 1...6 {
            feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[\(shape) q")
            let rect = view.cellRect(0, 0)
            let point = NSPoint(x: shape >= 5 ? rect.minX + 0.5 : rect.midX,
                               y: shape == 3 || shape == 4 ? rect.maxY - 1 : rect.midY)
            let before = try sample(bitmap(view), view, at: point)
            view.updateCursorBlink()
            let after = try sample(bitmap(view), view, at: point)
            let difference = zip(before, after).map { abs($0 - $1) }.reduce(0, +)
            if shape % 2 == 1 {
                XCTAssertGreaterThan(difference, 0.5)
                view.updateCursorBlink()
                let returned = try sample(bitmap(view), view, at: point)
                for channel in 0..<3 { XCTAssertEqual(returned[channel], before[channel], accuracy: 0.01) }
            } else { XCTAssertLessThan(difference, 0.01) }
        }
        feed(pane, "\u{1b}[1 q\u{1b}[?25l")
        let point = NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY)
        let hidden = try sample(bitmap(view), view, at: point)
        view.updateCursorBlink()
        let stillHidden = try sample(bitmap(view), view, at: point)
        for channel in 0..<3 { XCTAssertEqual(stillHidden[channel], hidden[channel], accuracy: 0.01) }
        feed(pane, "\u{1b}[?25h")
        view.setMarkedText("preedit", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        let caret = NSPoint(x: view.cellRect(3, 0).minX + 0.5, y: view.cellRect(3, 0).midY)
        let composing = try sample(bitmap(view), view, at: caret)
        view.updateCursorBlink()
        let continued = try sample(bitmap(view), view, at: caret)
        for channel in 0..<3 {
            XCTAssertEqual(continued[channel], composing[channel], accuracy: 0.01,
                "IME owns the composition caret; the hidden VT cursor must not tick it")
        }
        view.unmarkText()
    }

    func testInactiveCursorKeepsHollowGeometryWithoutBlinking() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[1 q")
        let owned = try XCTUnwrap(window as? CursorWindow)
        owned.key = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(view.terminalFocused)
        let image = try bitmap(view)
        let center = try sample(image, view, at: NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY))
        let background = try sample(image, view, at: NSPoint(x: 2, y: 2))
        for channel in 0..<3 { XCTAssertEqual(center[channel], background[channel], accuracy: 0.01) }
        let border = try sample(image, view, at: NSPoint(x: view.cellRect(0, 0).minX + 0.5, y: view.cellRect(0, 0).midY))
        XCTAssertGreaterThan(zip(border, background).map { abs($0 - $1) }.reduce(0, +), 0.2)
        view.updateCursorBlink()
        let retained = try sample(bitmap(view), view, at: NSPoint(x: view.cellRect(0, 0).minX + 0.5, y: view.cellRect(0, 0).midY))
        for channel in 0..<3 { XCTAssertEqual(retained[channel], border[channel], accuracy: 0.01) }
    }

    func testCursorColorResetRestoresPearlAndDuskBitmapDefaults() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        let point = NSPoint(x: view.cellRect(0, 0).midX, y: view.cellRect(0, 0).midY)
        for dark in [false, true] {
            view.dark = dark
            feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[2 q")
            let original = try sample(bitmap(view), view, at: point)
            feed(pane, "\u{1b}]12;#00ff00\u{7}\u{1b}]112\u{7}")
            let reset = try sample(bitmap(view), view, at: point)
            for channel in 0..<3 { XCTAssertEqual(reset[channel], original[channel], accuracy: 0.01) }
        }
    }

    func testCursorBlinkInvalidatesOnlyCursorRectAndParksTimerWhenIdleOrIneligible() throws {
        let (pane, view, window) = try fixture()
        defer {
            window.close()
            NotificationCenter.default.post(name: NSApp.isActive ? NSApplication.didBecomeActiveNotification :
                NSApplication.didResignActiveNotification, object: NSApp)
        }
        window.setContentSize(NSSize(width: 640, height: 420))
        view.layoutSubtreeIfNeeded()
        feed(pane, "\u{1b}[2J\u{1b}[H\u{1b}[1 qHello")
        _ = try bitmap(view)

        #if DEBUG
        XCTAssertFalse(view.debugRedrawTimerParked, "Focused visible blinking cursor must keep blink timer armed")
        let cacheHitsBeforeBlink = view.debugCacheHitDrawCount
        let extractedBeforeBlink = view.debugExtractedRowTotal
        view.updateCursorBlink()
        let invalidated = try XCTUnwrap(view.debugLastInvalidatedRect)
        XCTAssertLessThan(invalidated.width, view.bounds.width * 0.25,
                          "Cursor blink must invalidate only the cursor rect, not full width")
        XCTAssertLessThan(invalidated.height, view.bounds.height * 0.25,
                          "Cursor blink must invalidate only the cursor rect, not full height")
        _ = try bitmap(view)
        XCTAssertGreaterThan(view.debugCacheHitDrawCount, cacheHitsBeforeBlink,
                             "Cursor blink redraw must hit the DIRTY_NONE row cache")
        XCTAssertEqual(view.debugExtractedRowTotal, extractedBeforeBlink,
                       "Cursor blink must extract 0 rows from libghostty")

        // Steady cursor (DECSCUSR 2) parks timer on draw.
        feed(pane, "\u{1b}[2 q")
        _ = try bitmap(view)
        XCTAssertTrue(view.debugRedrawTimerParked, "Steady cursor must park redrawTimer at .distantFuture")

        // Switching back to blinking via raw tc_terminal_write re-arms timer in draw(_:).
        feed(pane, "\u{1b}[1 q")
        _ = try bitmap(view)
        XCTAssertFalse(view.debugRedrawTimerParked, "draw(_:) must re-arm redrawTimer when cursor becomes blinking again")

        // Hidden cursor parks timer on updateCursorBlink().
        feed(pane, "\u{1b}[?25l")
        view.updateCursorBlink()
        XCTAssertTrue(view.debugRedrawTimerParked, "Hidden cursor must park redrawTimer")

        // Showing cursor + terminalOutputArrived() re-arms timer without waiting for draw.
        feed(pane, "\u{1b}[?25h")
        view.terminalOutputArrived()
        XCTAssertFalse(view.debugRedrawTimerParked, "terminalOutputArrived() must re-arm parked timer when cursor becomes visible+blinking")

        // IME preedit parks timer; unmarkText() re-arms it.
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.debugRedrawTimerParked, "Active IME composition must park redrawTimer")
        view.unmarkText()
        XCTAssertFalse(view.debugRedrawTimerParked, "unmarkText() must re-arm redrawTimer")

        // Scrolling cursor out of viewport parks timer; returning to bottom re-arms it.
        feed(pane, (0..<80).map { "line-\($0)\r\n" }.joined())
        view.scrollToBeginningOfDocument(nil)
        XCTAssertTrue(view.debugRedrawTimerParked, "Offscreen cursor in history must park redrawTimer")
        view.scrollToEndOfDocument(nil)
        XCTAssertFalse(view.debugRedrawTimerParked, "Scrolling back to active prompt must re-arm redrawTimer")

        // Losing window focus parks timer; regaining focus re-arms it.
        let owned = try XCTUnwrap(window as? CursorWindow)
        owned.key = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertTrue(view.debugRedrawTimerParked, "Unfocused terminal must park redrawTimer")
        owned.key = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertFalse(view.debugRedrawTimerParked, "Regaining focus must re-arm redrawTimer")
        #endif
    }
}
