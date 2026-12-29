import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class SynchronizedOutputTests: XCTestCase {
    private final class Frame {
        var text = ""
        var highlights: [Bool] = []
    }

    private func renderedFrame(_ engine: OpaquePointer) -> Frame {
        let frame = Frame()
        var cursor = TCCursor()
        tc_terminal_render(engine, Unmanaged.passUnretained(frame).toOpaque(), { context, cell in
            guard let context, let cell else { return }
            let frame = Unmanaged<Frame>.fromOpaque(context).takeUnretainedValue()
            frame.highlights.append(cell.pointee.search_match || cell.pointee.search_active)
            if let points = cell.pointee.codepoints {
                for point in UnsafeBufferPointer(start: points, count: cell.pointee.length) {
                    if let scalar = Unicode.Scalar(point) { frame.text.unicodeScalars.append(scalar) }
                }
            }
        }, &cursor)
        return frame
    }

    private func renderedText(_ engine: OpaquePointer) -> String { renderedFrame(engine).text }

    private func viewportText(_ engine: OpaquePointer) -> String {
        var length = 0
        guard let bytes = tc_terminal_viewport_text(engine, &length) else { return "" }
        defer { tc_buffer_free(bytes, length) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                                                   count: length), as: UTF8.self)
    }

    func testHoldCapturesPrecedingBytesEvenWithoutAnEarlierDraw() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        XCTAssertTrue(renderedText(engine).contains("BEFORE"),
                      "A synchronized frame must not expose the program's partially redrawn screen")
        XCTAssertFalse(renderedText(engine).contains("AFTER"))
        feed(engine, "\u{1b}[?2026l")
        XCTAssertTrue(renderedText(engine).contains("AFTER"))
    }

    func testCursorProbeCannotRefreshTheHeldFrame() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "BEFORE\u{1b}[2;4H")
        let before = renderedText(engine)
        var cursor = TCCursor()
        XCTAssertTrue(tc_terminal_cursor(engine, &cursor))
        let position = (cursor.column, cursor.row)
        feed(engine, "\u{1b}[?2026h\u{1b}[2J\u{1b}[3;8HAFTER")
        XCTAssertTrue(tc_terminal_cursor(engine, &cursor))
        XCTAssertEqual(cursor.column, position.0)
        XCTAssertEqual(cursor.row, position.1)
        XCTAssertEqual(renderedText(engine), before,
                       "Cursor/IME/blink inspection must not accidentally publish a held frame")
        feed(engine, "\u{1b}[?2026l")
        XCTAssertTrue(renderedText(engine).contains("AFTER"))
    }

    func testFragmentedMarkersAndBackToBackFramesKeepTheLatestCompletedFrame() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "FRAME0\u{1b}[?2026h\u{1b}[2J\u{1b}[HFRAME1\u{1b}[?2026l" +
                     "\u{1b}[?2026h\u{1b}[2J\u{1b}[HFRAME2")
        XCTAssertEqual(renderedText(engine), "FRAME1",
                       "A new begin marker must capture the completed frame between draws")
        for byte in "\u{1b}[?2026l".utf8 { tc_terminal_write(engine, [byte], 1) }
        XCTAssertEqual(renderedText(engine), "FRAME2")
        for byte in "\u{1b}[?2026h\u{1b}[2J\u{1b}[HFRAME3".utf8 { tc_terminal_write(engine, [byte], 1) }
        XCTAssertEqual(renderedText(engine), "FRAME2")
        feed(engine, "\u{1b}[?2026l")
        XCTAssertEqual(renderedText(engine), "FRAME3")
    }

    func testUnterminatedHoldExpiresAndRepeatedBeginDoesNotRenewTheDeadline() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        XCTAssertTrue(tc_terminal_render_held(engine))
        Thread.sleep(forTimeInterval: 0.55)
        feed(engine, "\u{1b}[?2026h")
        Thread.sleep(forTimeInterval: 0.55)
        XCTAssertFalse(tc_terminal_render_held(engine), "Repeated begins cannot keep a broken program frozen forever")
        XCTAssertEqual(renderedText(engine), "AFTER")
        feed(engine, "\u{1b}[?2026h\u{1b}[2J\u{1b}[HNEXT")
        XCTAssertTrue(tc_terminal_render_held(engine), "Timeout must reset mode 2026, not just a host flag")
        XCTAssertEqual(renderedText(engine), "AFTER")
        feed(engine, "\u{1b}[?2026l")
        XCTAssertEqual(renderedText(engine), "NEXT")
    }

    func testResetResizeThemeAndUserBrowsingReleaseHolds() throws {
        let actions: [(OpaquePointer) -> Void] = [
            { feed($0, "\u{1b}c") },
            { tc_terminal_resize($0, 20, 5) },
            { tc_terminal_theme($0, true) },
            { tc_terminal_scroll($0, -1) },
            { tc_terminal_top($0) },
            { tc_terminal_bottom($0) },
            { tc_terminal_scroll_to_row($0, 0) },
            { tc_terminal_selection_all($0) },
            { tc_terminal_selection_clear($0) },
            { tc_terminal_search_end($0) }
        ]
        for action in actions {
            let engine = try XCTUnwrap(tc_terminal_new(30, 4))
            defer { tc_terminal_free(engine) }
            feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
            XCTAssertTrue(tc_terminal_render_held(engine))
            action(engine)
            XCTAssertFalse(tc_terminal_render_held(engine))
        }
    }

    func testVisibleTextScrollbarAndLinkAdmissionAgreeWithTheHeldFrame() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[Hhttps://example.com/new" +
                     String(repeating: "\r\nAFTER", count: 10))
        XCTAssertEqual(viewportText(engine), "BEFORE")
        var state = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(engine, &state))
        XCTAssertEqual(state.total, state.visible, "A held viewport must not expose the partial frame's new scroll range")
        var context = TCLinkContext(), length = 0
        XCTAssertNil(tc_terminal_link_context(engine, 0, 0, &context, &length),
                     "Visible old cells must never open links from the hidden new frame")
        XCTAssertTrue(tc_terminal_render_held(engine), "A read-only link query must not end the hold")
        feed(engine, "\u{1b}[?2026l")
        XCTAssertTrue(viewportText(engine).contains("AFTER"))
    }

    func testSearchOverlayIsCapturedBeforeTheProgramRedraws() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "needle")
        let query = Array("needle".utf8)
        XCTAssertTrue(tc_terminal_search_set(engine, query, query.count))
        var state = TCSearchState()
        for _ in 0..<100 {
            XCTAssertTrue(tc_terminal_search_step(engine, &state))
            if !state.busy { break }
        }
        XCTAssertFalse(state.busy)
        XCTAssertEqual(state.total, 1)
        let before = renderedFrame(engine)
        XCTAssertTrue(before.highlights.contains(true))
        feed(engine, "\u{1b}[?2026h\u{1b}[2J\u{1b}[Hother")
        XCTAssertTrue(tc_terminal_search_step(engine, &state))
        let held = renderedFrame(engine)
        XCTAssertEqual(held.text, before.text)
        XCTAssertEqual(held.highlights, before.highlights,
                       "Live search scans must not draw new-frame highlights over old-frame text")
        feed(engine, "\u{1b}[?2026l")
        XCTAssertEqual(renderedText(engine), "other")
    }

    func testNativeBitmapRetainsTextColorsAndCursorUntilRelease() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        func bitmap() throws -> Data {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        for dark in [false, true] {
            view.dark = dark
            feed(pane.engine, "\u{1b}[?25l\u{1b}[2J\u{1b}[HBEFORE \u{4e2d} e\u{301}\r\n\u{1b}[1;3;4mStyled\u{1b}[0m")
            let before = try bitmap()
            feed(pane.engine, "\u{1b}[?2026h\u{1b}]11;#102030\u{7}\u{1b}[2J\u{1b}[HAFTER\u{1b}[?25h")
            view.updateCursorBlink()
            XCTAssertEqual(try bitmap(), before)
            feed(pane.engine, "\u{1b}[?2026l")
            XCTAssertNotEqual(try bitmap(), before)
        }
    }

    func testHostTimeoutRunsDuringNativeEventTrackingWithoutFurtherOutput() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        feed(pane.engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        XCTAssertTrue(pane.isRenderHoldScheduled)
        view.needsDisplay = false
        let deadline = Date().addingTimeInterval(1.5)
        while pane.isRenderHoldScheduled, Date() < deadline {
            _ = RunLoop.main.run(mode: .eventTracking, before: deadline)
        }
        XCTAssertFalse(pane.isRenderHoldScheduled, "The host timeout must be in common modes, not only the default mode")
        XCTAssertFalse(tc_terminal_render_held(pane.engine))
        XCTAssertTrue(renderedText(pane.engine).contains("AFTER"))
    }

    func testClosingPaneCancelsHoldTimerWithoutRetainingThePane() throws {
        _ = NSApplication.shared
        weak var released: TerminalPane?
        try autoreleasepool {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            released = pane
            feed(pane.engine, "\u{1b}[?2026h")
            XCTAssertTrue(pane.isRenderHoldScheduled)
            pane.close()
            XCTAssertFalse(pane.isRenderHoldScheduled)
        }
        XCTAssertNil(released)
    }

    func testInvalidReadAndNoOpActionsDoNotInterruptTheProgramFrame() throws {
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        tc_terminal_scroll(engine, 0)
        XCTAssertFalse(tc_terminal_search_set(engine, nil, 1))
        var state = TCSearchState()
        XCTAssertEqual(tc_terminal_search_move(engine, true, &state), 0)
        var input = TCSelectionEvent()
        input.kind = 99
        tc_terminal_selection_mouse(engine, &input)
        XCTAssertTrue(tc_terminal_render_held(engine))
        XCTAssertEqual(renderedText(engine), "BEFORE")
    }

    func testFontChangeReleasesHoldEvenWhenNoGridResizeOccurs() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        feed(pane.engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        XCTAssertTrue(tc_terminal_render_held(pane.engine))
        view.fontSize = 28
        XCTAssertFalse(tc_terminal_render_held(pane.engine),
                       "A local font change must not keep old program content because an unattached grid stayed unchanged")
    }

    func testUnchangedAppearanceDoesNotInterruptAProgramFrame() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        feed(pane.engine, "BEFORE\u{1b}[?2026h\u{1b}[2J\u{1b}[HAFTER")
        view.fontSize = 14
        view.dark = false
        XCTAssertTrue(tc_terminal_render_held(pane.engine))
        XCTAssertEqual(renderedText(pane.engine), "BEFORE")
    }

    func testHoldEventsArePairedAndPTYRepliesRemainLive() throws {
        final class Events {
            var holds: [UInt8] = []
            var replies: [String] = []
        }
        let engine = try XCTUnwrap(tc_terminal_new(30, 4))
        defer { tc_terminal_callbacks(engine, nil, nil, nil); tc_terminal_free(engine) }
        let events = Events()
        tc_terminal_callbacks(engine, Unmanaged.passUnretained(events).toOpaque(), { context, kind, bytes, length in
            guard let context, let bytes else { return }
            let events = Unmanaged<Events>.fromOpaque(context).takeUnretainedValue()
            if kind == 5 { events.holds.append(bytes.pointee) }
            if kind == 1 { events.replies.append(String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)) }
        }, nil)
        feed(engine, "BEFORE\u{1b}[?2026h\u{1b}[?2026h\u{1b}[2J\u{1b}[3;8HAFTER\u{1b}[6n\u{1b}[?2026$p")
        XCTAssertEqual(events.holds, [1], "Duplicate begin markers cannot create extra timers")
        XCTAssertTrue(events.replies.contains("\u{1b}[3;13R"),
                      "Program cursor replies must use live state, not the held display cursor")
        XCTAssertTrue(events.replies.contains("\u{1b}[?2026;1$y"))
        XCTAssertEqual(renderedText(engine), "BEFORE")
        tc_terminal_release_render_hold(engine)
        tc_terminal_release_render_hold(engine)
        feed(engine, "\u{1b}[?2026l\u{1b}[?2026$p")
        XCTAssertEqual(events.holds, [1, 0], "Explicit override must emit exactly one matching end")
        XCTAssertTrue(events.replies.contains("\u{1b}[?2026;2$y"), "Release must reset the program's queried mode")
    }

    func testRealPTYReadsInputAndPublishesTheCompletedFrame() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        pane.send(Data(("stty -echo; printf '\\033[?25l\\033[2J\\033[HPTY_BEFORE\\033[?2026h" +
                        "\\033[2J\\033[HPTY_AFTER'; IFS= read -r value; " +
                        "printf '\\033[?2026l_DONE\\n'; stty echo\n").utf8))
        let held = expectation(description: "The real PTY program begins its frame")
        let beginPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.isRenderHoldScheduled { timer.invalidate(); held.fulfill() }
        }
        defer { beginPoll.invalidate() }
        wait(for: [held], timeout: 5)
        XCTAssertTrue(pane.isRenderHoldScheduled)
        XCTAssertEqual(viewportText(pane.engine), "PTY_BEFORE")
        XCTAssertEqual(renderedText(pane.engine), "PTY_BEFORE")
        XCTAssertTrue(pane.acceptsInput)
        pane.send(Data("release\n".utf8))
        let completed = expectation(description: "Input lets the real program finish its frame")
        let endPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if !pane.isRenderHoldScheduled, self.viewportText(pane.engine).contains("PTY_AFTER_DONE") {
                timer.invalidate(); completed.fulfill()
            }
        }
        defer { endPoll.invalidate() }
        wait(for: [completed], timeout: 5)
        XCTAssertFalse(pane.isRenderHoldScheduled)
        XCTAssertTrue(renderedText(pane.engine).contains("PTY_AFTER_DONE"))
    }

    @MainActor
    func testNormalESUReleasePreservesPartialDirtyRowsAndLazyHeldViewport() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        view.fontSize = 12
        tc_terminal_resize(pane.engine, 80, 24)
        let initial = (0..<24).map { String(format: "row %02d steady content", $0) }.joined(separator: "\r\n") + "\u{1b}[11;1H"
        feed(pane.engine, initial)
        let initialImg = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: initialImg)

        #if DEBUG
        let fullExtractsBefore = view.debugFullRowExtractCount
        let partialExtractsBefore = view.debugPartialRowExtractCount
        #endif

        // Complete BSU -> single-row mutation -> ESU in one burst without painting while held.
        feed(pane.engine, "\u{1b}[?2026hSYNC_ROW_10\u{1b}[?2026l")

        var minRow: UInt16 = 0
        var maxRow: UInt16 = 0
        let dirtyKind = tc_terminal_peek_dirty_rows(pane.engine, &minRow, &maxRow)
        XCTAssertEqual(dirtyKind, UInt8(TC_RENDER_DIRTY_PARTIAL.rawValue),
                       "Normal ESU release must preserve libghostty per-row dirty bits instead of forcing full dirty")
        XCTAssertEqual(minRow, 10)
        XCTAssertEqual(maxRow, 10)

        view.terminalOutputArrived()
        let updatedImg = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: updatedImg)
        #if DEBUG
        XCTAssertEqual(view.debugFullRowExtractCount, fullExtractsBefore,
                       "Single-row Mode 2026 update must NOT trigger a full viewport re-extract")
        XCTAssertGreaterThan(view.debugPartialRowExtractCount, partialExtractsBefore,
                             "Single-row Mode 2026 update must use the incremental partial-row extract path")
        #endif
        XCTAssertTrue(viewportText(pane.engine).contains("SYNC_ROW_10"))

        // Lazy held_viewport: while held, querying viewportText formats from the frozen render state
        // without clobbering subsequent frames, and repeated BSU/ESU cycles reuse the hold timer cleanly.
        for cycle in 1...4 {
            feed(pane.engine, "\u{1b}[?2026h\u{1b}[11;1HCYCLE_\(cycle)_NEW")
            XCTAssertTrue(pane.isRenderHoldScheduled)
            let heldText = viewportText(pane.engine)
            XCTAssertFalse(heldText.contains("CYCLE_\(cycle)_NEW"), "Lazy held viewport must stay frozen until ESU")
            feed(pane.engine, "\u{1b}[?2026l")
            XCTAssertFalse(pane.isRenderHoldScheduled)
            XCTAssertTrue(viewportText(pane.engine).contains("CYCLE_\(cycle)_NEW"))
        }
    }
}
