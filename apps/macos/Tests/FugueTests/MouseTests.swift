import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class MouseTests: XCTestCase {
    private final class FocusWindow: NSWindow {
        var key = true
        override var isKeyWindow: Bool { key }
    }
    private final class WheelEvent: NSEvent {
        var delta: CGFloat = 0
        var point = NSPoint.zero
        override var scrollingDeltaY: CGFloat { delta }
        override var hasPreciseScrollingDeltas: Bool { true }
        override var locationInWindow: NSPoint { point }
    }

    private func mouse(_ view: TerminalView, modifiers: NSEvent.ModifierFlags = [],
                       type: NSEvent.EventType = .leftMouseDown, column: Int = 0, row: Int = 0) throws -> NSEvent {
        let cell = view.cellRect(column, row)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type,
            location: NSPoint(x: cell.midX, y: view.bounds.height - cell.midY),
            modifierFlags: modifiers, timestamp: 1, windowNumber: 0, context: nil,
            eventNumber: 1, clickCount: 2, pressure: 1))
    }

    func testTrackingUsesApplicationInputUnlessShiftOverridesIt() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        pane.detachPTYReadForTesting()
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        feed(pane.engine, "chosen\u{1b}[?1000h\u{1b}[?1006h")
        view.mouseDown(with: try mouse(view))
        XCTAssertNil(view.selectionText(), "A TUI mouse click must not select terminal text")
        view.mouseDown(with: try mouse(view, modifiers: .shift))
        XCTAssertEqual(view.selectionText(), "chosen", "Shift must permit copying from mouse-enabled TUIs")
    }

    private func encode(_ terminal: OpaquePointer, action: Int32 = 0, button: Int32 = 1,
                        x: Float = 19, y: Float = 24, modifiers: UInt8 = 0) -> String {
        var input = TCMouseEvent(action: action, button: button, modifiers: modifiers,
            any_button_pressed: button > 0 && button < 4 && action != 1, x: x, y: y,
            screen_width: 160, screen_height: 100, cell_width: 10, cell_height: 20,
            padding_top: 4, padding_bottom: 16, padding_right: 4, padding_left: 6)
        var output = [CChar](repeating: 0, count: 128)
        let count = tc_terminal_mouse(terminal, &input, &output, output.count)
        return String(decoding: output.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func testNormalAndSGRMouseModesFollowProgramChanges() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(15, 4))
        defer { tc_terminal_free(terminal) }
        XCTAssertFalse(tc_terminal_mouse_tracking(terminal))
        XCTAssertEqual(encode(terminal), "")
        feed(terminal, "\u{1b}[?1000h")
        XCTAssertTrue(tc_terminal_mouse_tracking(terminal))
        XCTAssertEqual(Array(encode(terminal).utf8), [27, 91, 77, 32, 34, 34])
        XCTAssertEqual(encode(terminal, action: 2), "", "Normal tracking does not report drag motion")
        feed(terminal, "\u{1b}[?1006h")
        XCTAssertEqual(encode(terminal), "\u{1b}[<0;2;2M")
        XCTAssertEqual(encode(terminal, action: 1), "\u{1b}[<0;2;2m")
        XCTAssertEqual(encode(terminal, button: 4), "\u{1b}[<64;2;2M")
        XCTAssertEqual(encode(terminal, button: 5), "\u{1b}[<65;2;2M")
        XCTAssertEqual(encode(terminal, button: 2, modifiers: 6), "\u{1b}[<26;2;2M")
        feed(terminal, "\u{1b}[?1000l")
        XCTAssertFalse(tc_terminal_mouse_tracking(terminal))
        XCTAssertEqual(encode(terminal), "")
    }

    func testMotionDeduplicatesCellsAndRespectsButtonMode() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(15, 4))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "\u{1b}[?1002h\u{1b}[?1006h")
        XCTAssertEqual(encode(terminal, action: 2, button: 0), "")
        XCTAssertEqual(encode(terminal, action: 2), "\u{1b}[<32;2;2M")
        XCTAssertEqual(encode(terminal, action: 2, x: 20), "", "Identical geometry must preserve last-cell tracking")
        XCTAssertEqual(encode(terminal, action: 2, x: 27), "\u{1b}[<32;3;2M")
        feed(terminal, "\u{1b}[?1003h")
        XCTAssertEqual(encode(terminal, action: 2, button: 0), "\u{1b}[<35;2;2M")
        XCTAssertEqual(encode(terminal, action: 2, button: 0, x: -10), "", "Unheld motion outside the viewport is ignored")
        XCTAssertEqual(encode(terminal, action: 1, x: -10), "\u{1b}[<0;1;2m", "Release outside must not leave a TUI button stuck")
    }

    func testAlternateScrollRequiresBothAlternateScreenAndMode() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(15, 4))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "\u{1b}[?1007h")
        XCTAssertFalse(tc_terminal_alternate_scroll(terminal))
        feed(terminal, "\u{1b}[?1049h")
        XCTAssertTrue(tc_terminal_alternate_scroll(terminal))
        feed(terminal, "\u{1b}[?1007l")
        XCTAssertFalse(tc_terminal_alternate_scroll(terminal))
        feed(terminal, "\u{1b}[?1007h\u{1b}[?1049l")
        XCTAssertFalse(tc_terminal_alternate_scroll(terminal))
    }

    func testNativeClickReleaseAndWheelReachRealPTY() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        pane.send(Data("stty raw -echo; printf '\\033[?1000h\\033[?1006h\\nMOUSE_READY\\n'; dd bs=1 count=46 2>/dev/null | od -An -tx1; printf '\\nMOUSE_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY accepts mouse input")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nMOUSE_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let down = try mouse(view)
        view.mouseDown(with: down)
        view.mouseUp(with: down)
        let wheel = WheelEvent()
        wheel.point = down.locationInWindow
        wheel.delta = view.cellRect(0, 0).height
        view.scrollWheel(with: wheel)
        view.rightMouseUp(with: try mouse(view, modifiers: .shift, type: .rightMouseUp))
        view.rightMouseDown(with: try mouse(view, type: .rightMouseDown))
        view.rightMouseUp(with: try mouse(view, type: .rightMouseUp))
        let received = expectation(description: "AppKit events were encoded into PTY bytes")
        let resultPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); received.fulfill() }
        }
        defer { resultPoll.invalidate() }
        wait(for: [received], timeout: 5)
        let output = (pane.capture().components(separatedBy: "MOUSE_READY\n").last ?? "")
            .components(separatedBy: "MOUSE_DONE").first ?? ""
        let hex = output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        XCTAssertEqual(hex, "1b 5b 3c 30 3b 31 3b 31 4d 1b 5b 3c 30 3b 31 3b 31 6d 1b 5b 3c 36 34 3b 31 3b 31 4d 1b 5b 3c 32 3b 31 3b 31 4d 1b 5b 3c 32 3b 31 3b 31 6d")
    }

    private func assertNativeMouseBytes(_ expected: String, operation: (TerminalView) throws -> Void) throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        pane.send(Data("stty raw -echo; printf '\\033[?1002h\\033[?1006h\\nGESTURE_READY\\n'; IFS= read -r received; printf '%s' \"$received\" | od -An -tx1; printf '\\nGESTURE_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw PTY is ready for gesture input")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nGESTURE_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 30)
        try operation(view)
        pane.send(Data("END\n".utf8))
        let exited = expectation(description: "Gesture input reached the PTY")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "GESTURE_READY\n").last ?? "")
            .components(separatedBy: "GESTURE_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
            (expected + "END").utf8.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testUnpairedMouseDragAndReleaseDoNotReachTUI() throws {
        try assertNativeMouseBytes("") { view in
            view.mouseDragged(with: try mouse(view, type: .leftMouseDragged))
            view.mouseUp(with: try mouse(view, type: .leftMouseUp))
            view.rightMouseDragged(with: try mouse(view, type: .rightMouseDragged))
            view.rightMouseUp(with: try mouse(view, type: .rightMouseUp))
            view.otherMouseDragged(with: try mouse(view, type: .otherMouseDragged))
            view.otherMouseUp(with: try mouse(view, type: .otherMouseUp))
        }
    }

    func testFocusLossReleasesReportedButtonsOnceAndIgnoresLateInput() throws {
        let presses = "\u{1b}[<0;1;1M\u{1b}[<2;1;1M\u{1b}[<1;1;1M"
        let releases = "\u{1b}[<0;1;1m\u{1b}[<2;1;1m\u{1b}[<1;1;1m"
        try assertNativeMouseBytes(presses + releases + "CANCEL") { view in
            view.mouseDown(with: try mouse(view))
            view.rightMouseDown(with: try mouse(view, type: .rightMouseDown))
            view.otherMouseDown(with: try mouse(view, type: .otherMouseDown))
            XCTAssertTrue(view.resignFirstResponder())
            XCTAssertTrue(view.resignFirstResponder())
            view.pane.send(Data("CANCEL".utf8))
            view.mouseDragged(with: try mouse(view, type: .leftMouseDragged))
            view.mouseUp(with: try mouse(view, type: .leftMouseUp))
            view.rightMouseDragged(with: try mouse(view, type: .rightMouseDragged))
            view.rightMouseUp(with: try mouse(view, type: .rightMouseUp))
            view.otherMouseDragged(with: try mouse(view, type: .otherMouseDragged))
            view.otherMouseUp(with: try mouse(view, type: .otherMouseUp))
        }
    }

    func testNativeLifecycleNotificationsEndReportedGestureBeforeLateEvents() throws {
        for boundary in 0..<3 {
            try assertNativeMouseBytes("\u{1b}[<0;1;1M\u{1b}[<0;1;1mCANCEL") { view in
                let window = FocusWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                let center = NotificationCenter.default
                center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                XCTAssertTrue(window.makeFirstResponder(view))
                XCTAssertTrue(view.terminalFocused)
                view.mouseDown(with: try mouse(view))
                switch boundary {
                case 0:
                    center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                    view.pane.send(Data("CANCEL".utf8))
                    center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                case 1:
                    window.key = false
                    center.post(name: NSWindow.didResignKeyNotification, object: window)
                    view.pane.send(Data("CANCEL".utf8))
                    window.key = true
                    center.post(name: NSWindow.didBecomeKeyNotification, object: window)
                default:
                    view.isHidden = true
                    view.pane.send(Data("CANCEL".utf8))
                    view.isHidden = false
                }
                view.mouseDragged(with: try mouse(view, type: .leftMouseDragged))
                view.mouseUp(with: try mouse(view, type: .leftMouseUp))
            }
        }
    }

    func testProgramDisablingMouseTrackingCannotLeaveAStaleRelease() throws {
        try assertNativeMouseBytes("\u{1b}[<0;1;1M") { view in
            view.mouseDown(with: try mouse(view))
            feed(view.pane.engine, "\u{1b}[?1002l")
            XCTAssertTrue(view.resignFirstResponder())
            feed(view.pane.engine, "\u{1b}[?1002h")
            view.mouseDragged(with: try mouse(view, type: .leftMouseDragged))
            view.mouseUp(with: try mouse(view, type: .leftMouseUp))
        }
    }

    func testCancellationReleaseUsesLastReportedPointerPosition() throws {
        try assertNativeMouseBytes("\u{1b}[<0;1;1M\u{1b}[<32;5;3M\u{1b}[<0;5;3mCANCEL") { view in
            view.mouseDown(with: try mouse(view))
            view.mouseDragged(with: try mouse(view, type: .leftMouseDragged, column: 4, row: 2))
            XCTAssertTrue(view.resignFirstResponder())
            view.pane.send(Data("CANCEL".utf8))
            view.mouseUp(with: try mouse(view, type: .leftMouseUp))
        }
    }

    func testMiddleButtonPreservesModifiersAndRejectsDuplicateRelease() throws {
        try assertNativeMouseBytes("\u{1b}[<5;1;1M\u{1b}[<5;1;1m") { view in
            view.otherMouseDown(with: try mouse(view, modifiers: .shift, type: .otherMouseDown))
            view.otherMouseUp(with: try mouse(view, modifiers: .shift, type: .otherMouseUp))
            view.otherMouseUp(with: try mouse(view, modifiers: .shift, type: .otherMouseUp))
        }
    }
}
