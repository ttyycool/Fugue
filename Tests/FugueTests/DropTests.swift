import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue

private final class DropInfo: NSObject, NSDraggingInfo {
    weak var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    let draggingPasteboard: NSPasteboard
    var draggingSource: Any? { nil }
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(board: NSPasteboard, view: TerminalView) {
        draggingPasteboard = board
        draggingDestinationWindow = view.window
        let cell = view.cellRect(0, 0)
        draggingLocation = view.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

final class DropTests: XCTestCase {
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
    private func fixture() throws -> (TerminalPane, TerminalView, NSWindow, NSPasteboard) {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let view = TerminalView(pane: pane, pasteboard: board)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (pane, view, window, board)
    }

    func testFileHoverAdvertisesCopyWithoutChangingFocusOrSelection() throws {
        let (pane, view, window, board) = try fixture()
        defer { pane.close(); window.close(); board.releaseGlobally() }
        board.writeObjects([NSURL(fileURLWithPath: "/tmp/file with spaces.txt")])
        feed(view, "keep selected output")
        view.selectAll(nil)
        let field = NSTextField(frame: NSRect(x: 10, y: 100, width: 200, height: 24))
        view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let responder = window.firstResponder
        let info = DropInfo(board: board, view: view)
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
        XCTAssertTrue(view.registeredDraggedTypes.contains(.string))
        let operation = view.draggingEntered(info)
        XCTAssertEqual(operation, .copy)
        guard operation == .copy else { return }
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertTrue(view.prepareForDragOperation(info))
        XCTAssertTrue(window.firstResponder === responder, "Hovering must not steal a field editor's focus")
        XCTAssertEqual(view.selectionText(), "keep selected output")
        view.draggingExited(info)
    }

    func testTextDropFocusesTargetAndCancelsUncommittedPreedit() throws {
        let (pane, view, window, board) = try fixture()
        defer { pane.close(); window.close(); board.releaseGlobally() }
        board.setString("\u{4e2d}\u{6587} dropped", forType: .string)
        feed(view, "old output")
        view.selectAll(nil)
        view.setMarkedText("uncommitted", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let info = DropInfo(board: board, view: view)
        let operation = view.draggingEntered(info)
        XCTAssertEqual(operation, .copy)
        guard operation == .copy else { return }
        XCTAssertTrue(view.prepareForDragOperation(info))
        XCTAssertTrue(view.performDragOperation(info))
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertFalse(view.hasMarkedText(), "Dropped input must not leave or commit the old IME preedit")
        XCTAssertNil(view.selectionText())
        XCTAssertEqual(board.string(forType: .string), "\u{4e2d}\u{6587} dropped")
        XCTAssertFalse(view.performDragOperation(info), "A completed drag must not paste twice")
    }

    func testClipboardPasteCancelsUncommittedPreedit() throws {
        let (pane, view, window, board) = try fixture()
        defer { pane.close(); window.close(); board.releaseGlobally() }
        board.setString("clipboard input", forType: .string)
        view.setMarkedText("uncommitted", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.paste(nil)
        XCTAssertFalse(view.hasMarkedText(), "An admitted paste must cancel, not retain, uncommitted IME text")
        view.setMarkedText("retain on rejection", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        board.clearContents()
        view.paste(nil)
        XCTAssertTrue(view.hasMarkedText(), "An empty clipboard must not cancel composition")
        board.setString("rejected input", forType: .string)
        pane.send(Data("\u{03}exit\n".utf8))
        let deadline = Date().addingTimeInterval(30)
        while pane.acceptsInput, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(pane.acceptsInput)
        view.paste(nil)
        XCTAssertTrue(view.hasMarkedText(), "A closed PTY must not cancel composition")
    }

    func testDropActivatesOnlyItsDestinationAndDoesNotEnterFindField() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let model = WorkspaceModel(cwd: "/tmp")
        let first = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.window = window
        defer { model.closeAll(); window.close(); board.releaseGlobally() }
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
        let firstView = try XCTUnwrap(first.view)
        let secondView = try XCTUnwrap(second.view)
        feed(firstView, "retained first pane")
        firstView.selectAll(nil)
        let selection = try XCTUnwrap(firstView.selectionText())
        model.focus(first.id)
        model.find()
        first.updateSearchQuery("retained query")
        host.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(first.searchBar)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        board.setString("drop into second pane", forType: .string)
        let intoFind = DropInfo(board: board, view: firstView)
        intoFind.draggingLocation = bar.convert(NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
        XCTAssertEqual(firstView.draggingEntered(intoFind), [], "Dropping over Find must not send query text to the terminal")
        XCTAssertFalse(firstView.performDragOperation(intoFind))
        let intoTerminal = DropInfo(board: board, view: secondView)
        XCTAssertEqual(secondView.draggingEntered(intoTerminal), .copy)
        XCTAssertEqual(model.focusedPane?.id, first.id)
        XCTAssertTrue(window.firstResponder === editor, "Hovering a different pane must leave Find focused")
        XCTAssertTrue(secondView.performDragOperation(intoTerminal))
        XCTAssertEqual(model.focusedPane?.id, second.id)
        XCTAssertTrue(window.firstResponder === secondView)
        XCTAssertTrue(first.searchOpen)
        XCTAssertEqual(first.searchQuery, "retained query")
        XCTAssertEqual(firstView.selectionText(), selection)
    }

    private func fileItem(_ value: String, label: String? = nil) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(value, forType: .fileURL)
        if let label { item.setString(label, forType: .string) }
        return item
    }

    func testFilePayloadQuotesShellCharactersInOrderAndPrefersURLs() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paths = ["/tmp/file with spaces.txt", "/tmp/owner's $(echo wrong);* \u{4e2d}\u{6587}.txt"]
        board.writeObjects(paths.map { fileItem(URL(fileURLWithPath: $0).absoluteString, label: "not the path") })
        XCTAssertEqual(TerminalDropPayload.read(from: board),
                       "'/tmp/file with spaces.txt' '/tmp/owner'\\''s $(echo wrong);* \u{4e2d}\u{6587}.txt' ")
        let literalPaths = paths + ["/tmp/literal %00 #?\\.txt", "/tmp/e\u{301}\u{1f468}\u{200d}\u{1f469}.txt"]
        board.clearContents()
        board.writeObjects(literalPaths.map { NSURL(fileURLWithPath: $0) })
        let quoted = try XCTUnwrap(TerminalDropPayload.read(from: board))
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s\\0' " + quoted]
        process.standardOutput = output
        try process.run()
        let received = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(received, Data((literalPaths.joined(separator: "\0") + "\0").utf8),
                       "Shell parsing must preserve literal paths without evaluating their metacharacters")
    }

    func testPayloadRejectsUnsafeFileURLsPromisesAndMixedItems() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for value in ["https://example.com/file", "file://remote.example/tmp/file", "file:relative",
                      "file:///tmp/new%0Aline", "file:///tmp/escape%1B", "file:///tmp/nul%00",
                      "file:///tmp/file?query", "file:///tmp/file#fragment", "file://user@localhost/tmp/file", "not a URL"] {
            board.clearContents()
            board.writeObjects([fileItem(value, label: "do not fall back to this text")])
            XCTAssertNil(TerminalDropPayload.read(from: board), value)
        }
        let text = NSPasteboardItem()
        text.setString("text", forType: .string)
        board.clearContents()
        board.writeObjects([fileItem("file:///tmp/file"), text])
        XCTAssertNil(TerminalDropPayload.read(from: board), "Mixed file/nonfile input must not be partially pasted")
        board.clearContents()
        board.setString("promised filename", forType: .string)
        board.setString("public.data", forType: NSPasteboard.PasteboardType(NSFilePromiseReceiver.readableDraggedTypes[0]))
        XCTAssertNil(TerminalDropPayload.read(from: board), "A file promise must not be mistaken for an existing path")
        board.clearContents()
        board.setData(Data([0]), forType: .png)
        XCTAssertNil(TerminalDropPayload.read(from: board))
        board.clearContents()
        board.setString("", forType: .string)
        XCTAssertNil(TerminalDropPayload.read(from: board))
    }

    func testMultipleTextItemsPreserveTheirOrder() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([NSString(string: "first"), NSString(string: "\u{4e2d}\u{6587} second")])
        XCTAssertEqual(TerminalDropPayload.read(from: board), "first\n\u{4e2d}\u{6587} second")
    }

    func testFileDropsSendExactQuotedBytesWithAndWithoutBracketedPaste() throws {
        for bracketed in [false, true] {
            try assertRawInput(text: "'/tmp/file with spaces.txt' '/tmp/owner'\\''s \u{4e2d}\u{6587}.txt' ",
                               bracketed: bracketed, populate: { board in
                board.writeObjects(["/tmp/file with spaces.txt", "/tmp/owner's \u{4e2d}\u{6587}.txt"].map {
                    fileItem(URL(fileURLWithPath: $0).absoluteString, label: "wrong representation")
                })
            })
        }
    }

    func testTextDropAndClipboardPasteSendOnlyAcceptedUnicodeBytesDuringIME() throws {
        for clipboard in [false, true] {
            let text = "\u{4e2d}\u{6587}\u{1f642}\nsecond line"
            try assertRawInput(text: text, bracketed: true, clipboard: clipboard,
                               populate: { $0.setString(text, forType: .string) })
        }
    }

    func testDropRevalidatesOperationPasteboardAndSessionBeforeSending() throws {
        try assertRawInput(text: "new source text", bracketed: true,
                           populate: { $0.setString("stale source text", forType: .string) }) { view, board, info in
            info.draggingSourceOperationMask = .move
            XCTAssertEqual(view.draggingUpdated(info), [])
            XCTAssertFalse(view.prepareForDragOperation(info))
            XCTAssertFalse(view.performDragOperation(info))
            XCTAssertTrue(view.hasMarkedText(), "Rejected input must keep the old composition")
            info.draggingSourceOperationMask = .copy
            XCTAssertEqual(view.draggingUpdated(info), .copy, "Restoring copy should not require leaving the pane")
            info.draggingSequenceNumber = 2
            XCTAssertEqual(view.draggingUpdated(info), [])
            XCTAssertFalse(view.performDragOperation(info), "An orphan sequence must not use another drag's payload")
            info.draggingSequenceNumber = 1
            board.clearContents()
            board.setString("new source text", forType: .string)
            XCTAssertEqual(view.draggingUpdated(info), .copy)
        }
    }

    func testInterruptedDropsIgnoreLateCommitsAndAllowFreshEntry() throws {
        for boundary in 0..<6 {
            let (pane, view, window, board) = try fixture()
            defer { pane.close(); window.close(); board.releaseGlobally() }
            board.setString("dropped text", forType: .string)
            feed(view, "retained selection")
            view.selectAll(nil)
            view.setMarkedText("retained preedit", selectedRange: NSRange(location: 3, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            let info = DropInfo(board: board, view: view)
            XCTAssertEqual(view.draggingEntered(info), .copy)
            switch boundary {
            case 0: view.draggingExited(info)
            case 1: view.draggingEnded(info)
            case 2: view.isHidden = true; view.isHidden = false
            case 3: window.contentView = nil; window.contentView = view
            case 4:
                NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            default:
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            }
            let responder = window.firstResponder
            XCTAssertEqual(view.draggingUpdated(info), [])
            XCTAssertFalse(view.prepareForDragOperation(info))
            XCTAssertFalse(view.performDragOperation(info))
            XCTAssertEqual(view.selectionText(), "retained selection")
            XCTAssertTrue(view.hasMarkedText())
            XCTAssertTrue(window.firstResponder === responder)
            XCTAssertEqual(view.draggingEntered(info), .copy)
            XCTAssertTrue(view.performDragOperation(info), "A fresh entry must work after cancellation")
        }
    }

    func testDropAdmissionRechecksClosedPaneGeometryWindowAndNativeSheet() throws {
        for boundary in 0..<5 {
            let (pane, view, window, board) = try fixture()
            let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                                styleMask: [.titled], backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            defer {
                if sheet.sheetParent === window { window.endSheet(sheet) }
                pane.close(); sheet.close(); window.close(); board.releaseGlobally()
            }
            board.setString("blocked input", forType: .string)
            feed(view, "retained selection")
            view.selectAll(nil)
            view.setMarkedText("retained preedit", selectedRange: NSRange(location: 3, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            let info = DropInfo(board: board, view: view)
            XCTAssertEqual(view.draggingEntered(info), .copy)
            switch boundary {
            case 0: pane.close()
            case 1: view.isHidden = true
            case 2: info.draggingLocation = NSPoint(x: -1000, y: -1000)
            case 3: info.draggingDestinationWindow = sheet
            default: window.beginSheet(sheet)
            }
            let responder = window.firstResponder
            XCTAssertEqual(view.draggingUpdated(info), [])
            XCTAssertFalse(view.prepareForDragOperation(info))
            XCTAssertFalse(view.performDragOperation(info))
            XCTAssertEqual(view.selectionText(), "retained selection")
            XCTAssertEqual(view.hasMarkedText(), boundary != 0)
            XCTAssertTrue(window.firstResponder === responder)
        }
    }

    func testUnsafeTextDropAsksBeforeSendingLikeClipboardPaste() throws {
        let original = TerminalInputController.presentUnsafePasteConfirmation
        defer { TerminalInputController.presentUnsafePasteConfirmation = original }
        var asked: [String] = []
        var reply: ((Bool) -> Void)?
        TerminalInputController.presentUnsafePasteConfirmation = { _, text, answer in
            asked.append(text); reply = answer
            return true
        }
        let text = "echo one\necho two"
        for accept in [true, false] {
            asked = []; reply = nil
            let (pane, view, window, board) = try fixture()
            defer { pane.close(); window.close(); board.releaseGlobally() }
            board.setString(text, forType: .string)
            // The program reads exactly these bytes: the drop arrives only after "A", and only when accepted.
            // Outside bracketed paste a newline is sent as Return.
            let expected = Data(("A" + (accept ? "echo one\recho two" : "") + "END").utf8)
            pane.send(Data("stty raw -echo; printf '\\033[?2004l\\nDROP_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nDROP_DONE\\n'; exit\n".utf8))
            XCTAssertTrue(pollUntil(timeout: 30) { pane.capture().contains("\nDROP_READY") })
            let info = DropInfo(board: board, view: view)
            XCTAssertEqual(view.draggingEntered(info), .copy)
            XCTAssertTrue(view.prepareForDragOperation(info))
            XCTAssertTrue(view.performDragOperation(info), "The drop is taken; the confirmation decides whether it is sent")
            XCTAssertEqual(asked, [text], "Multi-line text without bracketed paste must be confirmed first")
            pane.send(Data("A".utf8))
            reply?(accept)
            pane.send(Data("END".utf8))
            XCTAssertTrue(pollUntil(timeout: 30) { pane.exited != nil })
            let output = (pane.capture().components(separatedBy: "DROP_READY\n").last ?? "")
                .components(separatedBy: "DROP_DONE").first ?? ""
            XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                           expected.map { String(format: "%02x", $0) }.joined(separator: " "), "accept=\(accept)")
        }
    }

    func testFileAndBracketedTextDropsAreSentWithoutAsking() throws {
        let original = TerminalInputController.presentUnsafePasteConfirmation
        defer { TerminalInputController.presentUnsafePasteConfirmation = original }
        var asked: [String] = []
        TerminalInputController.presentUnsafePasteConfirmation = { _, text, _ in asked.append(text); return true }
        try assertRawInput(text: "'/tmp/file with spaces.txt' '/tmp/second file.txt' ", bracketed: false, populate: { board in
            board.writeObjects(["/tmp/file with spaces.txt", "/tmp/second file.txt"].map {
                self.fileItem(URL(fileURLWithPath: $0).absoluteString)
            })
        })
        try assertRawInput(text: "one line", bracketed: false, populate: { $0.setString("one line", forType: .string) })
        try assertRawInput(text: "first\nsecond", bracketed: true, populate: { $0.setString("first\nsecond", forType: .string) })
        XCTAssertEqual(asked, [], "Quoted paths, single lines and bracketed pastes cannot run before review")
    }

    func testPasteTooLargeToQueueIsRefusedWholeAndReported() throws {
        let original = TerminalInputController.reportRefusedPaste
        defer { TerminalInputController.reportRefusedPaste = original }
        var reports = 0
        TerminalInputController.reportRefusedPaste = { reports += 1 }
        let (pane, view, window, board) = try fixture()
        defer { pane.close(); window.close(); board.releaseGlobally() }
        view.setMarkedText("uncommitted", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let idle = pane.pendingInputBytes
        board.setString(String(repeating: "x", count: TerminalPane.maxPendingInputBytes + 1), forType: .string)
        view.paste(nil)
        XCTAssertEqual(reports, 1, "A paste that cannot be delivered must be reported to the user")
        XCTAssertEqual(pane.pendingInputBytes, idle, "No part of a refused paste may be queued")
        XCTAssertTrue(view.hasMarkedText(), "A refused paste must keep the composition")
        board.clearContents()
        board.setString("fits", forType: .string)
        view.paste(nil)
        XCTAssertEqual(reports, 1)
        XCTAssertFalse(view.hasMarkedText())
    }

    private func assertRawInput(text: String, bracketed: Bool, clipboard: Bool = false,
                                populate: (NSPasteboard) -> Void,
                                mutate: ((TerminalView, NSPasteboard, DropInfo) -> Void)? = nil) throws {
        let (pane, view, window, board) = try fixture()
        defer { pane.close(); window.close(); board.releaseGlobally() }
        populate(board)
        let expected = Data(((bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text) + "END").utf8)
        let mode = bracketed ? "h" : "l"
        pane.send(Data("stty raw -echo; printf '\\033[?2004\(mode)\\nDROP_READY\\n'; dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1; printf '\\nDROP_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY configures paste mode")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nDROP_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        view.setMarkedText("NEVER_COMMIT_THIS", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        if clipboard { view.paste(nil) }
        else {
            let info = DropInfo(board: board, view: view)
            let operation = view.draggingEntered(info)
            XCTAssertEqual(operation, .copy)
            guard operation == .copy else { return }
            mutate?(view, board, info)
            XCTAssertTrue(view.prepareForDragOperation(info))
            let committed = view.performDragOperation(info)
            XCTAssertTrue(committed)
            guard committed else { return }
            XCTAssertFalse(view.performDragOperation(info))
        }
        XCTAssertFalse(view.hasMarkedText())
        pane.send(Data("END".utf8))
        let exited = expectation(description: "Exact input reaches the real program")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "DROP_READY\n").last ?? "")
            .components(separatedBy: "DROP_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
    }
}
