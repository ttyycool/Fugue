import XCTest
import CTerminal
import Darwin
@testable import Fugue

final class TerminalTests: XCTestCase {
    func capture(_ terminal: OpaquePointer) -> String {
        var count = 0
        guard let buffer = tc_terminal_capture(terminal, &count) else {
            // Ghostty's trimmed formatter returns a nil allocation for an empty screen.
            if count == 0 { return "" }
            XCTFail("capture failed"); return ""
        }
        defer { tc_buffer_free(buffer, count) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(buffer).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
    }
    func testRawByteFragmentsUnicodeAndAlternateScreen() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(60, 10)); defer { tc_terminal_free(terminal) }
        let bytes = Array("before\r\n\u{1b}[31m中文🙂e\u{301}\u{1b}[0m".utf8)
        for byte in bytes { var value = byte; tc_terminal_write(terminal, &value, 1) }
        XCTAssertTrue(capture(terminal).contains("中文🙂e\u{301}"))
        feed(terminal, "\u{1b}[?1049h\u{1b}[2J\u{1b}[Halternate")
        XCTAssertTrue(capture(terminal).contains("alternate")); XCTAssertFalse(capture(terminal).contains("before"))
        feed(terminal, "\u{1b}[?1049l")
        XCTAssertTrue(capture(terminal).contains("before"))
        tc_terminal_resize(terminal, 20, 8)
        XCTAssertTrue(capture(terminal).contains("中文🙂e\u{301}"))
    }
    func testKeyboardModesAndBracketedPaste() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24)); defer { tc_terminal_free(terminal) }
        var buffer = [CChar](repeating: 0, count: 1024)
        let count = tc_terminal_key(terminal, 8, 2, "c", 1, &buffer, buffer.count)
        XCTAssertEqual(Array(buffer.prefix(count)), [3])
        let arrow = tc_terminal_key(terminal, 126, 0, nil, 0, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(arrow).map { UInt8(bitPattern: $0) }, as: UTF8.self), "\u{1b}[A")
        feed(terminal, "\u{1b}[?1h")
        let applicationArrow = tc_terminal_key(terminal, 126, 0, nil, 0, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(applicationArrow).map { UInt8(bitPattern: $0) }, as: UTF8.self), "\u{1b}OA")
        feed(terminal, "\u{1b}[?2004h")
        let paste = tc_terminal_paste(terminal, "echo hello\n", 11, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(paste).map { UInt8(bitPattern: $0) }, as: UTF8.self), "\u{1b}[200~echo hello\n\u{1b}[201~")
    }
    func testControlBracketAndApplicationKeypad() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24)); defer { tc_terminal_free(terminal) }
        var buffer = [CChar](repeating: 0, count: 128)
        let bracket = tc_terminal_key(terminal, 33, 2, "[", 1, &buffer, buffer.count)
        XCTAssertEqual(Array(buffer.prefix(bracket)), [27], "Ctrl+[ must behave like Escape in Vim")
        let controlI = tc_terminal_key(terminal, 34, 2, "i", 1, &buffer, buffer.count)
        XCTAssertEqual(Array(buffer.prefix(controlI)), [9], "Legacy Ctrl+I must remain Tab")
        let controlM = tc_terminal_key(terminal, 46, 2, "m", 1, &buffer, buffer.count)
        XCTAssertEqual(Array(buffer.prefix(controlM)), [13], "Legacy Ctrl+M must remain Return")
        let keypadEnter = tc_terminal_key(terminal, 76, 0, nil, 0, &buffer, buffer.count)
        XCTAssertEqual(Array(buffer.prefix(keypadEnter)), [13], "Numeric keypad Enter must not be dropped")
        feed(terminal, "\u{1b}[?1035l\u{1b}=")
        let applicationEnter = tc_terminal_key(terminal, 76, 0, nil, 0, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(applicationEnter).map { UInt8(bitPattern: $0) }, as: UTF8.self), "\u{1b}OM")
        let applicationOne = tc_terminal_key(terminal, 83, 0, "1", 1, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(applicationOne).map { UInt8(bitPattern: $0) }, as: UTF8.self), "\u{1b}Oq")
    }
    func testLocalResetClearsHeldScreensHistorySelectionSearchAndModes() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(40, 6))
        defer { tc_terminal_free(terminal) }
        tc_terminal_theme(terminal, true)
        feed(terminal, String(repeating: "old history\r\n", count: 30))
        tc_terminal_selection_all(terminal)
        let query = Array("old".utf8)
        XCTAssertTrue(tc_terminal_search_set(terminal, query, query.count))
        feed(terminal, "\u{1b}[?1049hALT_RESET\u{1b}[?1h\u{1b}[?1000h\u{1b}[?2004h\u{1b}[?2026hHELD_RESET")
        XCTAssertTrue(tc_terminal_render_held(terminal))
        tc_terminal_reset(terminal)
        XCTAssertFalse(tc_terminal_render_held(terminal))
        XCTAssertFalse(tc_terminal_mouse_tracking(terminal))
        XCTAssertTrue(capture(terminal).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        feed(terminal, "\u{1b}[?1049l")
        XCTAssertFalse(capture(terminal).contains("old history"))
        var scrollbar = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(terminal, &scrollbar))
        XCTAssertEqual(scrollbar.visible, 6)
        XCTAssertEqual(scrollbar.total, scrollbar.visible)
        var count = 0
        let selection = tc_terminal_selection_text(terminal, &count)
        if let selection { tc_buffer_free(selection, count) }
        XCTAssertEqual(count, 0)
        var search = TCSearchState()
        _ = tc_terminal_search_step(terminal, &search)
        XCTAssertEqual(search.total, 0)
        var background: UInt32 = 0
        XCTAssertTrue(tc_terminal_background(terminal, &background))
        XCTAssertEqual(background, tc_vt_theme_colors(true).background)
        var bytes = [CChar](repeating: 0, count: 64)
        let arrow = tc_terminal_key(terminal, 126, 0, nil, 0, &bytes, bytes.count)
        XCTAssertEqual(Array(bytes.prefix(arrow)), [27, 91, 65])
        let paste = tc_terminal_paste(terminal, "ok", 2, &bytes, bytes.count)
        XCTAssertEqual(Array(bytes.prefix(paste)), [111, 107])
        feed(terminal, "AFTER_RESET")
        XCTAssertTrue(capture(terminal).contains("AFTER_RESET"))
    }
    func testRealPTYResizeAndClose() throws {
        var pid: Int32 = 0
        let fd = tc_spawn("/bin/sh", "/tmp", "test-pane", 80, 24, &pid)
        XCTAssertGreaterThanOrEqual(fd, 0); XCTAssertGreaterThan(pid, 0)
        guard fd >= 0 else { return }
        var closed = false
        defer { if !closed { tc_close_pty(fd, pid) }; var status: Int32 = 0; _ = waitpid(pid, &status, 0) }
        XCTAssertEqual(tc_resize_pty(fd, 97, 31), 0)
        XCTAssertEqual(tc_resize_pty_cells(fd, 97, 31, 14, 28), 0)
        var geometry = winsize()
        XCTAssertEqual(ioctl(fd, TIOCGWINSZ, &geometry), 0)
        XCTAssertEqual(geometry.ws_xpixel, 1358)
        XCTAssertEqual(geometry.ws_ypixel, 868)
        XCTAssertEqual(tc_resize_pty_cells(fd, 97, 31, 16, 32), 0)
        XCTAssertEqual(ioctl(fd, TIOCGWINSZ, &geometry), 0)
        XCTAssertEqual(geometry.ws_xpixel, 1552, "Pixel-only changes must reach the existing PTY")
        XCTAssertEqual(geometry.ws_ypixel, 992)
        XCTAssertEqual(tc_resize_pty_cells(fd, 97, 31, UInt32.max, UInt32.max), 0)
        XCTAssertEqual(ioctl(fd, TIOCGWINSZ, &geometry), 0)
        XCTAssertEqual(geometry.ws_xpixel, UInt16.max)
        XCTAssertEqual(geometry.ws_ypixel, UInt16.max)
        XCTAssertEqual(tc_resize_pty_cells(fd, 97, 31, 0, 0), -1)
        let command = Array("printf '\\nPTY_MARKER:'; stty size; printf '%s\\n' \"$FUGUE_PANE\"\n".utf8)
        _ = command.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
        var collected = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { collected.append(contentsOf: bytes.prefix(count)) }
            let output = String(decoding: collected, as: UTF8.self)
            if output.contains("PTY_MARKER:31 97") && output.contains("test-pane") { break }
            usleep(10000)
        }
        let output = String(decoding: collected, as: UTF8.self)
        XCTAssertTrue(output.contains("PTY_MARKER:31 97"), output)
        XCTAssertTrue(output.contains("test-pane"), output)
        tc_close_pty(fd, pid); closed = true
    }

    func testNativeCellGeometryRepliesMatchReferenceAndUpdateWithoutChangingGrid() throws {
        final class Replies { var bytes = Data() }
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        let replies = Replies()
        defer { tc_terminal_callbacks(terminal, nil, nil, nil); tc_terminal_free(terminal) }
        tc_terminal_callbacks(terminal, Unmanaged.passUnretained(replies).toOpaque(), { context, kind, bytes, length in
            if kind == 1, let context, let bytes {
                Unmanaged<Replies>.fromOpaque(context).takeUnretainedValue().bytes.append(bytes, count: length)
            }
        }, nil)
        tc_terminal_resize_cells(terminal, 360, 93, 14, 28)
        feed(terminal, "\u{1b}[16t\u{1b}[14t\u{1b}[18t")
        XCTAssertEqual(String(decoding: replies.bytes, as: UTF8.self),
                       "\u{1b}[6;28;14t\u{1b}[4;2604;5040t\u{1b}[8;93;360t")
        replies.bytes.removeAll()
        tc_terminal_resize_cells(terminal, 360, 93, 16, 32)
        feed(terminal, "\u{1b}[16t\u{1b}[14t")
        XCTAssertEqual(String(decoding: replies.bytes, as: UTF8.self), "\u{1b}[6;32;16t\u{1b}[4;2976;5760t")
        replies.bytes.removeAll()
        feed(terminal, "\u{1b}[?2048h")
        XCTAssertEqual(String(decoding: replies.bytes, as: UTF8.self), "\u{1b}[48;93;360;2976;5760t")
        replies.bytes.removeAll()
        tc_terminal_resize_cells(terminal, 360, 93, 14, 28)
        XCTAssertEqual(String(decoding: replies.bytes, as: UTF8.self), "\u{1b}[48;93;360;2604;5040t")
    }

    func testCaptureTailAndTerminalGeneration() throws {
        func captureTail(_ terminal: OpaquePointer, maxRows: UInt32) -> String {
            var count = 0
            guard let buffer = tc_terminal_capture_tail(terminal, maxRows, &count) else {
                if count == 0 { return "" }
                XCTFail("capture_tail failed")
                return ""
            }
            defer { tc_buffer_free(buffer, count) }
            return String(
                decoding: UnsafeBufferPointer(
                    start: UnsafeRawPointer(buffer).assumingMemoryBound(to: UInt8.self),
                    count: count
                ),
                as: UTF8.self
            )
        }

        let terminal = try XCTUnwrap(tc_terminal_new(40, 10))
        defer { tc_terminal_free(terminal) }

        XCTAssertEqual(tc_terminal_generation(terminal), 0)
        XCTAssertEqual(captureTail(terminal, maxRows: 10), "")

        tc_terminal_write(terminal, nil, 0)
        XCTAssertEqual(tc_terminal_generation(terminal), 0)

        for i in 1...60 {
            feed(terminal, String(format: "row-%03d\r\n", i))
        }
        let genAfterWrites = tc_terminal_generation(terminal)
        XCTAssertGreaterThanOrEqual(genAfterWrites, 60)

        tc_terminal_resize(terminal, 42, 10)
        let genAfterResize = tc_terminal_generation(terminal)
        XCTAssertEqual(genAfterResize, genAfterWrites + 1)

        let tail = captureTail(terminal, maxRows: 15)
        XCTAssertTrue(tail.contains("row-060"), "Tail capture must include the most recent line: \(tail)")
        XCTAssertTrue(tail.contains("row-050"), "Tail capture must include recent scrollback: \(tail)")
        XCTAssertFalse(tail.contains("row-001"), "Tail capture must omit ancient scrollback outside maxRows")
        XCTAssertFalse(tail.contains("row-035"), "Tail capture must omit rows before the tail window")

        let fullViaTail = captureTail(terminal, maxRows: 500)
        XCTAssertEqual(fullViaTail, capture(terminal))

        tc_terminal_reset(terminal)
        XCTAssertGreaterThan(tc_terminal_generation(terminal), genAfterResize)
    }

    func testProcessInfoForegroundAndDescribeMatchDetailsAndCommand() throws {
        var name = [CChar](repeating: 0, count: 256)
        var cwd = [CChar](repeating: 0, count: 4096)
        var fgMeta = TCProcessMetadata()
        let fgResult = tc_process_info_foreground(-1, getpid(), &name, name.count, &cwd, cwd.count, &fgMeta)
        XCTAssertGreaterThan(fgResult, 0)
        XCTAssertEqual(fgMeta.process, getpid())
        XCTAssertEqual(fgMeta.foreground_group, getpid())
        XCTAssertFalse(fgMeta.interactive_shell)

        var cmdDirect = [CChar](repeating: 0, count: 256)
        var cmdDescribed = [CChar](repeating: 0, count: 256)
        var describedShell = true
        XCTAssertEqual(tc_process_command(getpid(), &cmdDirect, cmdDirect.count), 0)
        XCTAssertEqual(tc_process_describe(getpid(), String(cString: name), &cmdDescribed, cmdDescribed.count, &describedShell), 0)
        XCTAssertEqual(String(cString: cmdDescribed), String(cString: cmdDirect))
        XCTAssertFalse(describedShell)

        // Calling tc_process_describe with command == NULL must still return 0 on success for both non-shells and shells.
        var nonShellOnly = true
        XCTAssertEqual(tc_process_describe(getpid(), nil, nil, 0, &nonShellOnly), 0)
        XCTAssertFalse(nonShellOnly)

        var shellPID: Int32 = 0
        let fd = tc_spawn("/bin/sh", "/tmp", "describe-test", 80, 24, &shellPID)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { tc_close_pty(fd, shellPID); var status: Int32 = 0; _ = waitpid(shellPID, &status, 0) }
        var shellOnly = false
        var describeRC: Int32 = -1
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            describeRC = tc_process_describe(shellPID, nil, nil, 0, &shellOnly)
            if describeRC == 0 && shellOnly { break }
            usleep(10_000)
        }
        XCTAssertEqual(describeRC, 0, "tc_process_describe must return 0 when parsing a known shell with command == NULL")
        XCTAssertTrue(shellOnly)
    }

    func testLosslessScrollbackCompressionReclaimsResidentBytesAndPreservesCaptureScrollAndSearch() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }

        var initialActivity: UInt64 = 0
        XCTAssertTrue(tc_terminal_compression_activity(terminal, &initialActivity))

        let lineCount = 6000
        let payload = (0..<lineCount).map {
            String(format: "scrollback-line-%05d payload-alpha-beta-gamma-delta-needle-%05d\r\n", $0, $0)
        }.joined()
        feed(terminal, payload)

        var afterWriteActivity: UInt64 = 0
        XCTAssertTrue(tc_terminal_compression_activity(terminal, &afterWriteActivity))
        XCTAssertNotEqual(afterWriteActivity, initialActivity, "Writing scrollback must advance the compression activity token")

        var beforeUsage = TCMemoryUsage()
        XCTAssertTrue(tc_terminal_memory_usage(terminal, &beforeUsage))
        XCTAssertGreaterThan(beforeUsage.primary_pages, 1)

        func captureTail(_ maxRows: UInt32) -> String {
            var count = 0
            guard let buf = tc_terminal_capture_tail(terminal, maxRows, &count) else { return "" }
            defer { tc_buffer_free(buf, count) }
            return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
        }
        let expectedTail = captureTail(40)
        let expectedFull = capture(terminal)

        // Drive incremental compression steps (never MODE_FULL) until complete or unsupported.
        var lastResult: Int32 = -1
        var steps = 0
        for _ in 0..<2000 {
            lastResult = tc_terminal_compress_step(terminal)
            steps += 1
            if lastResult != 1 { break }
        }
        XCTAssertGreaterThan(steps, 0)

        var afterUsage = TCMemoryUsage()
        XCTAssertTrue(tc_terminal_memory_usage(terminal, &afterUsage))
        if beforeUsage.compression_supported {
            XCTAssertEqual(lastResult, 2, "Incremental compression should finish with COMPLETE (2)")
            XCTAssertGreaterThan(afterUsage.primary_compressed_pages, 0, "Eligible inactive scrollback pages must compress")
            XCTAssertLessThan(afterUsage.primary_resident_bytes, beforeUsage.primary_resident_bytes,
                              "Compressing scrollback must reduce primary_resident_bytes")
        } else {
            XCTAssertEqual(lastResult, 0)
        }

        // captureTail reads only recent pages and stays 100% lossless.
        XCTAssertEqual(captureTail(40), expectedTail)

        // Scrolling to the very top transparently decompresses oldest scrollback losslessly.
        tc_terminal_top(terminal)
        var vpCount = 0
        let vpPtr = tc_terminal_viewport_text(terminal, &vpCount)
        let topViewport = vpPtr.map { ptr -> String in
            defer { tc_buffer_free(ptr, vpCount) }
            return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: vpCount), as: UTF8.self)
        } ?? ""
        XCTAssertTrue(topViewport.contains("scrollback-line-00000"), "Oldest compressed scrollback must decompress losslessly on scroll")
        tc_terminal_bottom(terminal)

        // Search across compressed scrollback must find every single match losslessly.
        let needle = Array("needle-".utf8)
        XCTAssertTrue(tc_terminal_search_set(terminal, needle, needle.count))
        var search = TCSearchState()
        for _ in 0..<20000 {
            XCTAssertTrue(tc_terminal_search_step(terminal, &search))
            if !search.busy { break }
        }
        XCTAssertFalse(search.busy)
        XCTAssertEqual(search.total, lineCount, "Search over compressed scrollback must remain 100% lossless")
        tc_terminal_search_end(terminal)

        // Full capture must remain byte-for-byte identical.
        XCTAssertEqual(capture(terminal), expectedFull)
    }

    func testPaneIdleCompressionTimerCompletesAtZeroHzPausesDuringSearchAndCancelsOnClose() throws {
        let prevVisible = TerminalPane.visibleCompressionIdleDelay
        let prevHidden = TerminalPane.hiddenCompressionIdleDelay
        let prevStep = TerminalPane.compressionStepInterval
        TerminalPane.visibleCompressionIdleDelay = 0.05
        TerminalPane.hiddenCompressionIdleDelay = 0.02
        TerminalPane.compressionStepInterval = 0.005
        defer {
            TerminalPane.visibleCompressionIdleDelay = prevVisible
            TerminalPane.hiddenCompressionIdleDelay = prevHidden
            TerminalPane.compressionStepInterval = prevStep
        }

        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { pane.close() }
        let payload = (0..<5000).map { String(format: "pane-compress-%05d-repeated-data-block\r\n", $0) }.joined()
        feed(pane.engine, payload)

        // Trigger idle scheduling (pane has view == nil -> hidden delay).
        pane.noteCompressionActivityIfNeeded()
        XCTAssertTrue(pane.isCompressionScheduled)

        // Opening search must pause/cancel the compression timer.
        pane.openSearch()
        XCTAssertFalse(pane.isCompressionScheduled, "Compression must pause while search is open")
        pane.closeSearch()
        XCTAssertTrue(pane.isCompressionScheduled, "Closing search must resume idle compression scheduling")

        // Wait for incremental compression pass to finish cleanly and stop timer (0 Hz idle overhead).
        let deadline = Date().addingTimeInterval(3.0)
        while (pane.isCompressionScheduled || pane.isCompressionPending), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(pane.isCompressionScheduled, "Completed compression must nil its timer for 0 Hz idle overhead")
        XCTAssertFalse(pane.isCompressionPending)
        if let usage = pane.memoryUsage(), usage.compression_supported {
            XCTAssertGreaterThan(usage.primary_compressed_pages, 0)
        }

        // New output reschedules, and close() immediately cancels the timer.
        feed(pane.engine, "more-output-after-idle\r\n")
        pane.noteCompressionActivityIfNeeded()
        XCTAssertTrue(pane.isCompressionScheduled)
        pane.close()
        XCTAssertFalse(pane.isCompressionScheduled, "Closing pane must cancel compressionTimer")
    }

    func testVisibleScrolledUpPaneStaysAtZeroHzAndCompressesOnReturnToBottomOrHide() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let prevVisible = TerminalPane.visibleCompressionIdleDelay
        let prevHidden = TerminalPane.hiddenCompressionIdleDelay
        let prevStep = TerminalPane.compressionStepInterval
        TerminalPane.visibleCompressionIdleDelay = 0.03
        TerminalPane.hiddenCompressionIdleDelay = 0.02
        TerminalPane.compressionStepInterval = 0.005
        defer {
            TerminalPane.visibleCompressionIdleDelay = prevVisible
            TerminalPane.hiddenCompressionIdleDelay = prevHidden
            TerminalPane.compressionStepInterval = prevStep
        }

        final class VisibleTestWindow: NSWindow {
            var fakeVisible = true
            override var occlusionState: NSWindow.OcclusionState { fakeVisible ? [.visible] : [] }
        }

        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let view = TerminalView(pane: pane)
        let window = VisibleTestWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
                                       styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { pane.close(); window.close() }

        let payload = (0..<5000).map { String(format: "history-pause-%05d-repeated-data-block\r\n", $0) }.joined()
        feed(pane.engine, payload)
        pane.noteCompressionActivityIfNeeded()
        XCTAssertTrue(pane.isCompressionScheduled)

        // Scrolling up while visible must cancel the timer (0 Hz idle) while preserving pending state.
        view.scrollToBeginningOfDocument(nil)
        XCTAssertFalse(pane.isCompressionScheduled, "Visible scrolled-up pane must sit at 0 Hz instead of waking every 10s")
        XCTAssertTrue(pane.isCompressionPending)

        // Returning to bottom must re-arm and complete compression cleanly.
        view.scrollToEndOfDocument(nil)
        XCTAssertTrue(pane.isCompressionScheduled, "Returning to bottom must reschedule pending compression")
        let firstDeadline = Date().addingTimeInterval(3.0)
        while (pane.isCompressionScheduled || pane.isCompressionPending), Date() < firstDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(pane.isCompressionScheduled)
        XCTAssertFalse(pane.isCompressionPending)
        let supported = pane.memoryUsage()?.compression_supported ?? false
        if supported {
            XCTAssertGreaterThan(pane.memoryUsage()?.primary_compressed_pages ?? 0, 0)
        }

        // Scrolling up into already-compressed history decompresses pages; staying visible keeps 0 Hz,
        // and hiding/occluding the pane must schedule and finish background recompression.
        view.scrollToBeginningOfDocument(nil)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        pane.noteCompressionActivityIfNeeded(forceReschedule: true)
        XCTAssertFalse(pane.isCompressionScheduled, "Visible scrolled-up pane must remain at 0 Hz even after decompressing history")

        window.fakeVisible = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        if supported {
            XCTAssertTrue(pane.isCompressionScheduled || pane.isCompressionPending,
                          "Hiding a pane with decompressed history must schedule background recompression")
        }
        let secondDeadline = Date().addingTimeInterval(3.0)
        while (pane.isCompressionScheduled || pane.isCompressionPending), Date() < secondDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(pane.isCompressionScheduled)
        XCTAssertFalse(pane.isCompressionPending)
        if supported {
            XCTAssertGreaterThan(pane.memoryUsage()?.primary_compressed_pages ?? 0, 0)
        }
    }

    func testProcessPollIntervalBacksOffAndPausesWhenHiddenOrBackgrounded() {
        // Active & visible: exponential backoff up to 30 s cap.
        let activeIntervals = (0...6).map {
            TerminalPane.nextProcessPollInterval(idlePolls: $0, hidden: false, appActive: true)
        }
        XCTAssertEqual(activeIntervals, [1.0, 2.0, 4.0, 8.0, 15.0, 30.0, 30.0])

        // Hidden pane: settles briefly then pauses completely (nil -> 0 Hz / App Nap friendly).
        XCTAssertEqual(TerminalPane.nextProcessPollInterval(idlePolls: 0, hidden: true, appActive: true), 2.0)
        XCTAssertEqual(TerminalPane.nextProcessPollInterval(idlePolls: 1, hidden: true, appActive: true), 8.0)
        XCTAssertNil(TerminalPane.nextProcessPollInterval(idlePolls: 2, hidden: true, appActive: true))
        XCTAssertNil(TerminalPane.nextProcessPollInterval(idlePolls: 10, hidden: true, appActive: true))

        // Backgrounded application: pauses completely after settle regardless of pane visibility.
        XCTAssertEqual(TerminalPane.nextProcessPollInterval(idlePolls: 0, hidden: false, appActive: false), 2.0)
        XCTAssertEqual(TerminalPane.nextProcessPollInterval(idlePolls: 1, hidden: false, appActive: false), 8.0)
        XCTAssertNil(TerminalPane.nextProcessPollInterval(idlePolls: 2, hidden: false, appActive: false))
    }

    @MainActor
    func testSharedCompressionSchedulerCoalescesMultiplePanesAndReachesZeroHz() throws {
        let prevVisible = TerminalPane.visibleCompressionIdleDelay
        let prevHidden = TerminalPane.hiddenCompressionIdleDelay
        let prevStep = TerminalPane.compressionStepInterval
        TerminalPane.visibleCompressionIdleDelay = 0.02
        TerminalPane.hiddenCompressionIdleDelay = 0.01
        TerminalPane.compressionStepInterval = 0.005
        defer {
            TerminalPane.visibleCompressionIdleDelay = prevVisible
            TerminalPane.hiddenCompressionIdleDelay = prevHidden
            TerminalPane.compressionStepInterval = prevStep
        }

        let paneA = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let paneB = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { paneA.close(); paneB.close() }

        let line = String(repeating: "shared-scheduler-compression-line ", count: 3) + "\r\n"
        let burst = Array(String(repeating: line, count: 600).utf8)
        tc_terminal_write(paneA.engine, burst, burst.count)
        tc_terminal_write(paneB.engine, burst, burst.count)
        paneA.noteCompressionActivityIfNeeded()
        paneB.noteCompressionActivityIfNeeded()
        XCTAssertTrue(paneA.isCompressionScheduled)
        XCTAssertTrue(paneB.isCompressionScheduled)
        XCTAssertTrue(TerminalPane.hasActiveCompressionSchedulerTimerForTesting)

        let deadline = Date().addingTimeInterval(3.0)
        while (paneA.isCompressionScheduled || paneA.isCompressionPending ||
               paneB.isCompressionScheduled || paneB.isCompressionPending),
              Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(paneA.isCompressionScheduled)
        XCTAssertFalse(paneB.isCompressionScheduled)
        XCTAssertFalse(TerminalPane.hasActiveCompressionSchedulerTimerForTesting,
                       "Shared compression scheduler must park at 0 Hz once all panes finish")
    }

    func testCTerminalSafetyGuardsAndOpenVnodeWalker() throws {
        // Guarded NULL terminal resize must never dereference NULL.
        tc_terminal_resize(nil, 80, 24)

        // Guarded tc_terminal_paste with NULL text must never trigger memcpy UB.
        let engine = try XCTUnwrap(tc_terminal_new(40, 8))
        defer { tc_terminal_free(engine) }
        var out = [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(tc_terminal_paste(engine, nil, 0, &out, out.count), 0)
        XCTAssertEqual(tc_terminal_paste(engine, nil, 8, &out, out.count), 0)

        // Input write buffer cap stays bounded.
        XCTAssertEqual(TerminalPane.maxPendingInputBytes, 4 * 1024 * 1024)

        // Generic tc_process_group_foreach_open_vnode visits newest (highest) FD first and respects early stop.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-vnode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let olderFile = dir.appendingPathComponent("older.tmp")
        let newerFile = dir.appendingPathComponent("newer.tmp")
        let fd1 = Darwin.open(olderFile.path, O_CREAT | O_RDWR, 0o600)
        let fd2 = Darwin.open(newerFile.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd1, 0)
        XCTAssertGreaterThanOrEqual(fd2, 0)
        XCTAssertNotEqual(fd1, fd2)
        // The kernel hands out the lowest free descriptor, so while other tests open and close
        // files the second file can get the lower number: what "highest first" means is decided
        // by the numbers actually given, not by the order of opening.
        let highestFirst = fd2 > fd1 ? ["newer.tmp", "older.tmp"] : ["older.tmp", "newer.tmp"]
        defer {
            if fd1 >= 0 { Darwin.close(fd1) }
            if fd2 >= 0 { Darwin.close(fd2) }
        }

        final class Collector {
            let marker: String
            var seen: [String] = []
            var stopOnFirst = false
            init(marker: String) { self.marker = marker }
        }
        let collector = Collector(marker: dir.lastPathComponent)
        let stopped = tc_process_group_foreach_open_vnode(
            getpid(),
            0,
            true,
            { rawPath, ctx in
                guard let rawPath, let ctx else { return false }
                let collector = Unmanaged<Collector>.fromOpaque(ctx).takeUnretainedValue()
                let path = String(cString: rawPath)
                if path.contains(collector.marker) {
                    collector.seen.append(URL(fileURLWithPath: path).lastPathComponent)
                    return collector.stopOnFirst
                }
                return false
            },
            Unmanaged.passUnretained(collector).toOpaque()
        )
        XCTAssertFalse(stopped)
        XCTAssertEqual(collector.seen, highestFirst, "highest_first=true must visit highest FD first (fds \(fd1), \(fd2))")

        collector.seen.removeAll()
        collector.stopOnFirst = true
        let stoppedEarly = tc_process_group_foreach_open_vnode(
            getpid(),
            0,
            true,
            { rawPath, ctx in
                guard let rawPath, let ctx else { return false }
                let collector = Unmanaged<Collector>.fromOpaque(ctx).takeUnretainedValue()
                let path = String(cString: rawPath)
                if path.contains(collector.marker) {
                    collector.seen.append(URL(fileURLWithPath: path).lastPathComponent)
                    return collector.stopOnFirst
                }
                return false
            },
            Unmanaged.passUnretained(collector).toOpaque()
        )
        XCTAssertTrue(stoppedEarly)
        XCTAssertEqual(collector.seen, [highestFirst[0]], "Returning true from callback must stop walking immediately")
    }

    func testNarrowTCVTThemeColorsMatchesLegacyAndAppliesCleanly() throws {
        let ansi16: [UInt32] = [
            0x000000, 0xaa0000, 0x00aa00, 0xaa5500, 0x0000aa, 0xaa00aa, 0x00aaaa, 0xaaaaaa,
            0x555555, 0xff5555, 0x55ff55, 0xffff55, 0x5555ff, 0xff55ff, 0x55ffff, 0xffffff,
        ]
        for dark in [false, true] {
            let roles = WorkspaceThemeRoles.defaults(dark: dark)
            var vt = tc_vt_theme_colors(dark)
            XCTAssertEqual(vt.foreground, roles.foreground)
            XCTAssertEqual(vt.background, roles.background)
            XCTAssertEqual(vt.cursor, roles.cursor)

            var vtPalette = [UInt32](repeating: 0, count: 256)
            ansi16.withUnsafeBufferPointer { ansiPtr in
                tc_vt_theme_palette(&vt, ansiPtr.baseAddress, true, true, &vtPalette)
            }
            XCTAssertEqual(Array(vtPalette.prefix(16)), ansi16)
            XCTAssertGreaterThan(Set(vtPalette[16...]).count, 200)
        }

        let engine = try XCTUnwrap(tc_terminal_new(40, 8))
        defer { tc_terminal_free(engine) }
        var custom = TCVTThemeColors(foreground: 0x112233, background: 0x445566, cursor: 0x778899)
        var palette = [UInt32](repeating: 0, count: 256)
        ansi16.withUnsafeBufferPointer { ansiPtr in
            tc_vt_theme_palette(&custom, ansiPtr.baseAddress, true, false, &palette)
        }
        palette.withUnsafeBufferPointer {
            tc_terminal_apply_vt_theme_palette(engine, &custom, $0.baseAddress)
        }
        // Verify engine stays healthy and renders after applying narrow VT theme.
        feed(engine, "theme-ok")
        XCTAssertTrue(capture(engine).contains("theme-ok"))
    }

    func testTerminalWebGridArbitratorOwnershipAndGeometryReclaim() {
        final class MockWebGridHost: TerminalWebGridHost {
            var isClosed = false
            var currentGridSize: (columns: UInt16, rows: UInt16) = (100, 30)
            var isActivelyDisplayedOnDesktop = true
            var reclaimViewCalls = 0
            var viewReclaimSucceeds = true
            var savedRestore: (columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)?
            func reclaimDesktopGridSizeFromView() -> Bool {
                reclaimViewCalls += 1
                return viewReclaimSucceeds
            }
            func applySavedDesktopGridSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
                savedRestore = (columns, rows, cellWidth, cellHeight)
            }
        }

        var now: TimeInterval = 100
        let host = MockWebGridHost()
        let arbitrator = TerminalWebGridArbitrator(clock: { now }, idleGrace: { 30 })
        arbitrator.host = host
        arbitrator.recordDesktopSize(columns: 120, rows: 40, cellWidth: 9, cellHeight: 18)

        var notifications: [(TerminalWebGridArbitrator.GridOwner, UInt16, UInt16)] = []
        arbitrator.addObserver(for: "c1") { owner, cols, rows in
            notifications.append((owner, cols, rows))
        }

        // Desktop recently active: `.auto` web client stays follower.
        arbitrator.markDesktopInteraction(reclaimSize: false)
        XCTAssertEqual(arbitrator.registerWritableWebClientOnConnect(connectionID: "c1", preferredMode: .auto), .desktop)
        XCTAssertFalse(arbitrator.canWebClientResize("c1"))

        // Past idle grace: `.auto` client claims ownership.
        now = 140
        XCTAssertEqual(arbitrator.registerWritableWebClientOnConnect(connectionID: "c1", preferredMode: .auto), .web("c1"))
        XCTAssertTrue(arbitrator.canWebClientResize("c1"))
        XCTAssertEqual(notifications.last?.0, .web("c1"))
        XCTAssertEqual(notifications.last?.1, 100)
        XCTAssertEqual(notifications.last?.2, 30)

        // Desktop interaction reclaims ownership and restores saved geometry when view reclaim fails.
        host.viewReclaimSucceeds = false
        arbitrator.markDesktopInteraction(reclaimSize: true)
        XCTAssertEqual(arbitrator.gridOwner, .desktop)
        XCTAssertEqual(host.reclaimViewCalls, 1)
        XCTAssertEqual(host.savedRestore?.columns, 120)
        XCTAssertEqual(host.savedRestore?.rows, 40)

        // Follow mode ignores non-explicit web claims until explicit claim overrides it.
        XCTAssertEqual(arbitrator.registerWritableWebClientOnConnect(connectionID: "c2", preferredMode: .follow), .desktop)
        arbitrator.claimWebOwnership(connectionID: "c2", explicit: false)
        XCTAssertEqual(arbitrator.gridOwner, .desktop)
        arbitrator.claimWebOwnership(connectionID: "c2", explicit: true)
        XCTAssertEqual(arbitrator.gridOwner, .web("c2"))

        // Disconnecting c2 while desktop is inactive promotes eligible c1.
        host.isActivelyDisplayedOnDesktop = false
        arbitrator.removeObserver(for: "c2")
        XCTAssertEqual(arbitrator.gridOwner, .web("c1"))
    }

    func testTerminalWebGridArbitratorSideBySideDesktopVisibilityPreventsFocusPingPong() {
        final class SideBySideHost: TerminalWebGridHost {
            var isClosed = false
            var currentGridSize: (columns: UInt16, rows: UInt16) = (120, 40)
            var isActivelyDisplayedOnDesktop = true
            var isVisiblyDisplayedOnDesktop = true
            func reclaimDesktopGridSizeFromView() -> Bool { true }
            func applySavedDesktopGridSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {}
        }

        var now: TimeInterval = 200
        let host = SideBySideHost()
        let arbitrator = TerminalWebGridArbitrator(clock: { now }, idleGrace: { 30 })
        arbitrator.host = host
        arbitrator.markDesktopInteraction(reclaimSize: false)

        // User clicks browser side-by-side (desktop loses app focus, but remains visibly displayed < 30s).
        host.isActivelyDisplayedOnDesktop = false
        host.isVisiblyDisplayedOnDesktop = true
        XCTAssertEqual(arbitrator.registerWritableWebClientOnConnect(connectionID: "web-1", preferredMode: .auto), .desktop,
                       "Opening Web Terminal side-by-side while desktop was recently active must NOT steal grid ownership")
        XCTAssertFalse(arbitrator.handleDesktopVisibilityOrActivityChanged())
        XCTAssertEqual(arbitrator.gridOwner, .desktop,
                       "App deactivation alone while desktop stays visible within idle grace must not flash to web size")

        // Real user typing in web claims ownership cleanly under Last-Active-Writer Wins.
        arbitrator.claimWebOwnership(connectionID: "web-1", explicit: false)
        XCTAssertEqual(arbitrator.gridOwner, .web("web-1"))

        // Returning app focus to desktop reclaims once; subsequent app deactivation within 30s stays desktop.
        host.isActivelyDisplayedOnDesktop = true
        XCTAssertTrue(arbitrator.handleDesktopVisibilityOrActivityChanged())
        XCTAssertEqual(arbitrator.gridOwner, .desktop)
        host.isActivelyDisplayedOnDesktop = false
        _ = arbitrator.handleDesktopVisibilityOrActivityChanged()
        XCTAssertEqual(arbitrator.gridOwner, .desktop)

        // Hiding/occluding desktop OR passing the 30s idle grace hands ownership to web cleanly.
        host.isVisiblyDisplayedOnDesktop = false
        _ = arbitrator.handleDesktopVisibilityOrActivityChanged()
        XCTAssertEqual(arbitrator.gridOwner, .web("web-1"))

        // Reset back to visible desktop, advance past 30s idle grace -> auto-yields to web.
        host.isVisiblyDisplayedOnDesktop = true
        host.isActivelyDisplayedOnDesktop = true
        _ = arbitrator.handleDesktopVisibilityOrActivityChanged()
        XCTAssertEqual(arbitrator.gridOwner, .desktop)
        now += 35
        host.isActivelyDisplayedOnDesktop = false
        _ = arbitrator.handleDesktopVisibilityOrActivityChanged()
        XCTAssertEqual(arbitrator.gridOwner, .web("web-1"))
    }

    func testTerminalSGRSnapshotExporterEscapesAndViewportCursor() throws {
        XCTAssertEqual(TerminalSGRSnapshotExporter.SGRStyle.defaultStyle.escapeSequence, "\u{1B}[m")

        var styled = TerminalSGRSnapshotExporter.SGRStyle()
        styled.bold = true
        styled.italic = true
        styled.underline = true
        styled.strike = true
        styled.foregroundSource = -2
        styled.foreground = 0x123456
        styled.backgroundSource = 10
        XCTAssertEqual(styled.escapeSequence, "\u{1B}[0;1;3;4;9;38;2;18;52;86;102m")

        var indexed = TerminalSGRSnapshotExporter.SGRStyle()
        indexed.foregroundSource = 200
        indexed.backgroundSource = 2
        XCTAssertEqual(indexed.escapeSequence, "\u{1B}[0;38;5;200;42m")

        let engine = try XCTUnwrap(tc_terminal_new(20, 4))
        defer { tc_terminal_free(engine) }
        feed(engine, "\u{1B}[1;31mhi\u{1B}[m\r\nnext")
        let vp = try XCTUnwrap(TerminalSGRSnapshotExporter.viewportCursorSnapshot(engine: engine))
        XCTAssertEqual(vp.cursorRow, 1)
        XCTAssertEqual(vp.cursorColumn, 4)
        XCTAssertTrue(vp.isScrolledToBottom)
        XCTAssertTrue(vp.viewportLines.first?.contains("hi") == true)

        let exported = TerminalSGRSnapshotExporter.exportWebTerminalInitialSnapshot(
            engine: engine,
            columns: 20,
            rows: 4,
            captureTail: { _ in "" }
        )
        XCTAssertTrue(exported.contains("\u{1B}[0;1;31m"))
        XCTAssertTrue(exported.contains("hi"))
        XCTAssertTrue(exported.contains("next"))
        XCTAssertTrue(exported.contains("\u{1B}[2;5H"), "Snapshot should position cursor at 1-based row 2 col 5")
    }
}
