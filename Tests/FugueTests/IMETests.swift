import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class IMETests: XCTestCase {
    func testDarkPreeditKeepsReadableUnselectedTextAcrossThemeChanges() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        view.setMarkedText("候选ABC", selectedRange: NSRange(location: 2, length: 2),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        for dark in [true, false, true] {
            view.dark = dark
            let text = try XCTUnwrap(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 5), actualRange: nil))
            let foreground = try XCTUnwrap(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            let background = try XCTUnwrap(text.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? NSColor)
            let theme = tc_vt_theme_colors(dark)
            XCTAssertEqual(foreground, NSColor(rgb: theme.foreground))
            XCTAssertEqual(background, NSColor(rgb: theme.background))
            XCTAssertNotEqual(foreground, background)
        }
    }

    private func fixture() throws -> (TerminalView, NSWindow) {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh", deferredStartup: true)
        addTeardownBlock { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 90, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (view, window)
    }
    private func screenRect(_ view: TerminalView, _ rect: NSRect) throws -> NSRect {
        try XCTUnwrap(view.window).convertToScreen(view.convert(rect, to: nil))
    }
    private func paint(_ view: TerminalView) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        view.draw(view.bounds)
    }

    func testCandidatePositionUsesCurrentCursorBeforePainting() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        for (column, row) in [(9, 3), (20, 6), (2, 1)] {
            feed(view, "\u{1b}[\(row + 1);\(column + 1)H")
            let rect = view.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil)
            let expected = try screenRect(view, view.cellRect(column, row))
            XCTAssertEqual(rect.minX, expected.minX, accuracy: 0.5)
            XCTAssertEqual(rect.minY, expected.minY, accuracy: 0.5,
                           "Candidate placement must not wait for a terminal repaint")
            XCTAssertEqual(rect.width, 0, "An insertion caret is not a selected terminal cell")
        }
    }

    func testCandidateRectUsesTheMarkedCaretAndReportsActualRange() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, "\u{1b}[3;5H")
        try paint(view)
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let prefix = try XCTUnwrap(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 3), actualRange: nil))
        var actual = NSRange()
        let rect = view.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: &actual)
        let start = try screenRect(view, view.cellRect(4, 2))
        XCTAssertEqual(rect.minX, start.minX + prefix.size().width, accuracy: 0.5)
        XCTAssertEqual(actual, NSRange(location: 3, length: 0))
        XCTAssertEqual(rect.width, 0)
    }

    func testPreeditAndCandidateWrapTogetherAtTheRightEdge() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        let cell = view.cellRect(0, 0)
        let columns = Int((view.bounds.width - TerminalMetrics.horizontalInset * 2) / cell.width)
        feed(view, "\u{1b}[2;\(columns)H")
        try paint(view)
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 6, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let suffix = try XCTUnwrap(view.attributedSubstring(forProposedRange: NSRange(location: 1, length: 5), actualRange: nil))
        let rect = view.firstRect(forCharacterRange: NSRange(location: 6, length: 0), actualRange: nil)
        let nextLine = try screenRect(view, view.cellRect(0, 2))
        XCTAssertEqual(rect.minX, nextLine.minX + suffix.size().width, accuracy: 0.5)
        XCTAssertEqual(rect.minY, nextLine.minY, accuracy: 0.5)
        XCTAssertLessThanOrEqual(rect.maxX, window.convertToScreen(view.convert(view.bounds, to: nil)).maxX)
    }

    func testMarkedGeometryHandlesUnicodeBoundariesAndOversizedRanges() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        view.setMarkedText("a\u{1f642}e\u{301}z", selectedRange: NSRange(location: 1, length: 2),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        var actual = NSRange()
        let emoji = view.firstRect(forCharacterRange: NSRange(location: 2, length: 1), actualRange: &actual)
        XCTAssertEqual(actual, NSRange(location: 1, length: 2), "Geometry must not split a surrogate pair")
        XCTAssertGreaterThan(emoji.width, 0)
        _ = view.firstRect(forCharacterRange: NSRange(location: 4, length: 0), actualRange: &actual)
        XCTAssertEqual(actual, NSRange(location: 3, length: 0), "Caret geometry must not split a combining cluster")
        let substring = view.attributedSubstring(forProposedRange: NSRange(location: 1, length: Int.max), actualRange: &actual)
        XCTAssertEqual(substring?.string, "\u{1f642}e\u{301}z")
        XCTAssertEqual(actual, NSRange(location: 1, length: 5))
    }

    func testCandidateUsesFirstLogicalRectAcrossWrappedRange() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        let columns = Int((view.bounds.width - TerminalMetrics.horizontalInset * 2) / view.cellRect(0, 0).width)
        feed(view, "\u{1b}[2;\(columns)H")
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 0, length: 6),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        var actual = NSRange()
        let rect = view.firstRect(forCharacterRange: NSRange(location: 0, length: Int.max), actualRange: &actual)
        XCTAssertEqual(actual, NSRange(location: 0, length: 1), "A wrapped query must report only its first rectangle's characters")
        XCTAssertEqual(rect.minY, try screenRect(view, view.cellRect(columns - 1, 1)).minY, accuracy: 0.5)
    }

    func testFontAndViewChangesUpdateMarkedStyleGeometryAndHitTesting() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, "\u{1b}[3;4H")
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        for size: CGFloat in [14, 24, 18] {
            view.fontSize = size
            view.setFrameOrigin(NSPoint(x: size, y: size))
            let text = try XCTUnwrap(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 3), actualRange: nil))
            XCTAssertEqual((text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, size)
            var cursor = TCCursor()
            XCTAssertTrue(tc_terminal_cursor(view.pane.engine, &cursor))
            let base = try screenRect(view, view.cellRect(Int(cursor.column), Int(cursor.row)))
            let caret = view.firstRect(forCharacterRange: NSRange(location: 3, length: 0), actualRange: nil)
            XCTAssertEqual(caret.minX, base.minX + text.size().width, accuracy: 0.5)
            XCTAssertEqual(caret.minY, base.minY, accuracy: 0.5)
            let character = view.firstRect(forCharacterRange: NSRange(location: 2, length: 1), actualRange: nil)
            XCTAssertEqual(view.characterIndex(for: NSPoint(x: character.minX + 1, y: character.midY)), 2)
        }
    }

    func testCursorReadPreservesSelectionAndOffscreenCursorDoesNotAnchorCandidate() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, "chosen")
        view.selectAll(nil)
        var cursor = TCCursor()
        XCTAssertTrue(tc_terminal_cursor(view.pane.engine, &cursor))
        XCTAssertEqual(view.selectionText(), "chosen")
        feed(view, "\u{1b}[?25l\u{1b}[3 q")
        XCTAssertTrue(tc_terminal_cursor(view.pane.engine, &cursor), "A hidden cursor still has usable IME geometry")
        XCTAssertFalse(cursor.visible)
        XCTAssertEqual(cursor.style, 2)
        try paint(view)
        XCTAssertEqual(view.selectionText(), "chosen", "The geometry query must not consume subsequent rendering/selection state")
        feed(view, (0..<40).map { "\r\nline-\($0)" }.joined())
        tc_terminal_scroll(view.pane.engine, -30)
        XCTAssertFalse(tc_terminal_cursor(view.pane.engine, &cursor))
        XCTAssertEqual(view.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil), .zero)
        tc_terminal_bottom(view.pane.engine)
        XCTAssertTrue(tc_terminal_cursor(view.pane.engine, &cursor))
    }

    func testCancelledPreeditIsLocalAndCommittedUnicodeReachesPTYExactlyOnce() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let text = "\u{4e2d}\u{6587}\u{1f642}"
        let expected = Data(text.utf8)
        pane.send(Data("stty raw -echo; printf '\\nIME_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nIME_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY is ready for composition")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nIME_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        view.setMarkedText("cancelled", selectedRange: NSRange(location: 9, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.doCommand(by: NSSelectorFromString("cancelOperation:"))
        XCTAssertFalse(view.hasMarkedText())
        view.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        let exited = expectation(description: "Only committed UTF-8 reaches the program")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "IME_READY\n").last ?? "")
            .components(separatedBy: "IME_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testWrappedPreeditActuallyPaintsOnTheCandidateLine() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        let columns = Int((view.bounds.width - TerminalMetrics.horizontalInset * 2) / view.cellRect(0, 0).width)
        feed(view, "\u{1b}[2;\(columns)H")
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 6, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let rect = view.cellRect(0, 2)
        var markedPixels = 0
        // These cacheDisplay device samples must not receive a second calibrated-RGB transform.
        for y in Int(rect.minY * scaleY)..<Int(rect.maxY * scaleY) {
            for x in Int(rect.minX * scaleX)..<Int((rect.minX + 40) * scaleX) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                if abs(color.redComponent - 64.0 / 255) < 0.02 &&
                    abs(color.greenComponent - 55.0 / 255) < 0.02 &&
                    abs(color.blueComponent - 79.0 / 255) < 0.02 { markedPixels += 1 }
            }
        }
        let artifact = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/ime-preedit-wrap.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: artifact)
        XCTAssertGreaterThan(markedPixels, 20, "The wrapped preedit must be painted where its candidate geometry points")
    }

    func testPreeditCaretIsPaintedAtTheSharedInsertionGeometry() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, "\u{1b}[3;5H")
        view.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let screen = view.firstRect(forCharacterRange: NSRange(location: 3, length: 0), actualRange: nil)
        let rect = view.convert(window.convertFromScreen(screen), from: nil)
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        var caretPixels = 0
        // cacheDisplay supplies device RGB samples; do not reinterpret those bytes as calibrated RGB.
        for y in Int((rect.minY + 2) * scaleY)..<Int((rect.maxY - 2) * scaleY) {
            for x in Int(rect.minX * scaleX)..<Int((rect.minX + 2) * scaleX) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                if abs(color.redComponent - 122.0 / 255) < 0.02 &&
                    abs(color.greenComponent - 91.0 / 255) < 0.02 &&
                    abs(color.blueComponent - 191.0 / 255) < 0.02 { caretPixels += 1 }
            }
        }
        let artifact = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/ime-preedit-caret.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: artifact)
        XCTAssertGreaterThan(caretPixels, 10, "A composition must show its own caret, not only hide the terminal cursor")
    }

    func testExplicitNewlineDoesNotRepeatFirstLineIndent() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, "\u{1b}[2;5H")
        view.setMarkedText("abc\ndef", selectedRange: NSRange(location: 7, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let suffix = try XCTUnwrap(view.attributedSubstring(forProposedRange: NSRange(location: 4, length: 3), actualRange: nil))
        let rect = view.firstRect(forCharacterRange: NSRange(location: 7, length: 0), actualRange: nil)
        let nextLine = try screenRect(view, view.cellRect(0, 2))
        XCTAssertEqual(rect.minX, nextLine.minX + suffix.size().width, accuracy: 0.5)
        XCTAssertEqual(rect.minY, nextLine.minY, accuracy: 0.5)
    }

    func testBottomEdgeKeepsWrappedCompositionAndCaretVisible() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        let cell = view.cellRect(0, 0)
        let columns = Int((view.bounds.width - TerminalMetrics.horizontalInset * 2) / cell.width)
        let rows = Int((view.bounds.height - TerminalMetrics.verticalInset * 2) / cell.height)
        feed(view, "\u{1b}[\(rows);\(columns)H")
        view.setMarkedText("abcdef", selectedRange: NSRange(location: 6, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let rect = view.firstRect(forCharacterRange: NSRange(location: 6, length: 0), actualRange: nil)
        let local = view.convert(window.convertFromScreen(rect), from: nil)
        XCTAssertEqual(local.minY, view.cellRect(0, rows - 1).minY, accuracy: 0.5)
        XCTAssertLessThanOrEqual(local.maxY, view.bounds.maxY - TerminalMetrics.verticalInset,
                                 "The preedit overlay must shift up before its caret leaves the viewport")
    }

    func testShiftedFullWidthPunctuationInKittyModeSendsDirectUTF8() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let expected = Data("？！".utf8)
        pane.send(Data("stty raw -echo; printf '\\033[>7u\\nIME_PUNCT_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nIME_PUNCT_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Kitty mode PTY is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nIME_PUNCT_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let shiftedSlash = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 1,
            windowNumber: 0, context: nil, characters: "?", charactersIgnoringModifiers: "/",
            isARepeat: false, keyCode: 44
        ))
        let shiftedOne = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 2,
            windowNumber: 0, context: nil, characters: "!", charactersIgnoringModifiers: "1",
            isARepeat: false, keyCode: 18
        ))
        view.withTextInputEvent(shiftedSlash) {
            view.insertText("？", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        view.withTextInputEvent(shiftedOne) {
            view.insertText("！", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let exited = expectation(description: "Shifted IME punctuation UTF-8 bytes were received")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "IME_PUNCT_READY\n").last ?? "")
            .components(separatedBy: "IME_PUNCT_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testUnmarkBeforeInsertDuringReturnCommitSendsCommittedTextInsteadOfNewline() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let expected = Data("你a".utf8)
        pane.send(Data("stty raw -echo; printf '\\nIME_COMMIT_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nIME_COMMIT_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY is ready for Return-committed IME text")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nIME_COMMIT_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        // Third-party Chinese IMEs (e.g. Sogou / Rime) can call unmarkText() or
        // setMarkedText("", ...) before insertText within the same interpretKeyEvents turn.
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.withTextInputEvent(returnEvent) {
            view.unmarkText()
            view.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.withTextInputEvent(returnEvent) {
            view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let exited = expectation(description: "Committed UTF-8 bytes were received without Return")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "IME_COMMIT_READY\n").last ?? "")
            .components(separatedBy: "IME_COMMIT_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testScrollShortcutsAreNotInterceptedByTerminalDuringActiveComposition() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        feed(view, (0..<100).map { "history-\($0)" }.joined(separator: "\r\n"))
        XCTAssertFalse((view.accessibilityValue() as? String)?.contains("history-0\n") == true)
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let cmdUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 1,
            windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 126
        ))
        view.keyDown(with: cmdUp)
        XCTAssertFalse((view.accessibilityValue() as? String)?.contains("history-0\n") == true,
                       "Cmd+Up during IME composition must be routed to the IME rather than scrolling terminal history")
    }

    func testNativeSearchAndHexFieldsPreserveMarkedTextAndDeferPublishingUntilCommit() throws {
        let (view, window) = try fixture()
        defer { window.close() }
        let findView = TerminalFindView(pane: view.pane, dark: true)
        findView.frame = NSRect(x: 0, y: 0, width: 320, height: 32)
        view.addSubview(findView)
        view.pane.openSearch()
        findView.refresh()
        XCTAssertTrue(window.makeFirstResponder(findView.field))
        let findEditor = try XCTUnwrap(findView.field.currentEditor() as? NSTextView)
        findEditor.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        findView.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: findView.field))
        XCTAssertEqual(view.pane.searchQuery, "", "Uncommitted IME preedit must not trigger a terminal search")
        findView.refresh()
        XCTAssertTrue(findEditor.hasMarkedText(), "TerminalFindView.refresh must not overwrite active IME marked text")
        findEditor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        findView.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: findView.field))
        XCTAssertEqual(view.pane.searchQuery, "中文")

        let hexView = ThemePickerHexView(frame: NSRect(x: 0, y: 40, width: 80, height: 22))
        view.addSubview(hexView)
        var publishedHex = "112233"
        hexView.configure(text: publishedHex, label: "Background", change: { publishedHex = $0 }, cancel: {})
        XCTAssertTrue(window.makeFirstResponder(hexView.editor))
        hexView.editor.setMarkedText("ff", selectedRange: NSRange(location: 2, length: 0),
                                     replacementRange: NSRange(location: 0, length: 6))
        hexView.textDidChange(Notification(name: NSText.didChangeNotification, object: hexView.editor))
        XCTAssertEqual(publishedHex, "112233", "Uncommitted IME preedit in hex field must not publish")
        hexView.configure(text: publishedHex, label: "Background", change: { publishedHex = $0 }, cancel: {})
        XCTAssertTrue(hexView.editor.hasMarkedText(), "ThemePickerHexView.configure must not clobber active IME marked text")
    }
}
