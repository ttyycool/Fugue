import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class KeyboardTests: XCTestCase {
    private func encode(_ terminal: OpaquePointer, code: UInt16 = 0, modifiers: UInt8 = 1,
                        action: UInt8 = 1, text: String = "A", unshifted: UInt32 = 97, logicalAlt: Bool = false) -> String {
        var output = [CChar](repeating: 0, count: 128)
        let count = text.withCString { pointer in
            var input = TCKeyEvent(mac_keycode: code, modifiers: modifiers, action: action,
                                   unshifted_codepoint: unshifted, text: pointer, text_length: text.utf8.count, logical_alt: logicalAlt)
            return tc_terminal_key_event(terminal, &input, &output, output.count)
        }
        return String(decoding: output.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func testKittyKeepsShiftedTextSeparateFromBaseKeyAndEventType() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "\u{1b}[>7u")
        XCTAssertEqual(encode(terminal), "A", "Shifted text stays text unless all keys are reported")
        XCTAssertEqual(encode(terminal, action: 2), "A")
        XCTAssertEqual(encode(terminal, action: 0, text: ""), "\u{1b}[97;2:3u")
        XCTAssertEqual(encode(terminal, code: 18, text: "!", unshifted: 49), "!")
        feed(terminal, "\u{1b}[<u\u{1b}[>15u")
        XCTAssertEqual(encode(terminal), "\u{1b}[97:65;2u")
        XCTAssertEqual(encode(terminal, action: 2), "\u{1b}[97:65;2:2u")
        XCTAssertEqual(encode(terminal, action: 0, text: ""), "\u{1b}[97;2:3u")
        XCTAssertEqual(encode(terminal, code: 18, text: "!", unshifted: 49), "\u{1b}[49:33;2u")
        feed(terminal, "\u{1b}[<u")
        XCTAssertEqual(encode(terminal, action: 0, text: ""), "", "Legacy shells must not receive key-release bytes")
    }
    func testDisambiguateModeSendsShiftedSymbolsAsText() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        // Cursor CLI pushes only the disambiguate flag; Shift+key must still type its text.
        feed(terminal, "\u{1b}[>1u")
        XCTAssertEqual(encode(terminal, code: 19, text: "@", unshifted: 50), "@")
        XCTAssertEqual(encode(terminal, code: 18, text: "!", unshifted: 49), "!")
        XCTAssertEqual(encode(terminal, code: 41, text: ":", unshifted: 59), ":")
        XCTAssertEqual(encode(terminal, code: 44, text: "?", unshifted: 47), "?")
        XCTAssertEqual(encode(terminal), "A")
        XCTAssertEqual(encode(terminal, code: 36, text: "\r", unshifted: 13), "\u{1b}[13;2u",
                       "Shift+Enter keeps its modifier when the caller passes control text")
        XCTAssertEqual(encode(terminal, code: 19, modifiers: 4, text: "\u{2122}", unshifted: 50), "\u{2122}",
                       "Option-produced text is text, not an Alt key")
        XCTAssertEqual(encode(terminal, code: 19, modifiers: 3, text: "@", unshifted: 50), "\u{1b}[50;6u",
                       "Shift with Ctrl still reports the key")
        XCTAssertEqual(encode(terminal, code: 19, modifiers: 5, text: "@", unshifted: 50, logicalAlt: true), "\u{1b}[50;4u",
                       "Shift with logical Alt still reports the key")
        feed(terminal, "\u{1b}[<u\u{1b}[>8u")
        XCTAssertEqual(encode(terminal, code: 19, text: "@", unshifted: 50), "\u{1b}[50;2u",
                       "Report-all mode still encodes shifted keys")
        feed(terminal, "\u{1b}[<u\u{1b}[>4;2m")
        XCTAssertEqual(encode(terminal, code: 19, text: "@", unshifted: 50), "\u{1b}[27;2;64~",
                       "modifyOtherKeys (as xterm) wraps 0x40-0x7F but still carries the shifted character")
    }

    func testLogicalAltIsEventLocalAndStillHonorsTerminalModes() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        func alt(_ logical: Bool, action: UInt8 = 1, text: String = "b") -> String {
            encode(terminal, code: 11, modifiers: 4, action: action, text: text, unshifted: 98, logicalAlt: logical)
        }
        XCTAssertEqual(alt(false), "b")
        XCTAssertEqual(alt(true), "\u{1b}b")
        XCTAssertEqual(alt(true, action: 2), "\u{1b}b")
        XCTAssertEqual(alt(true, action: 0, text: ""), "")
        XCTAssertEqual(alt(false, text: "\u{222b}"), "\u{222b}", "Explicit bindings must not leak into Option-produced Unicode")
        feed(terminal, "\u{1b}[?1036l")
        XCTAssertEqual(alt(true), "b", "Programs still control the legacy Alt escape-prefix mode")
        feed(terminal, "\u{1b}[?1036h\u{1b}[>3u")
        XCTAssertEqual(alt(true), "\u{1b}[98;3u")
        XCTAssertEqual(alt(true, action: 2), "\u{1b}[98;3:2u")
        XCTAssertEqual(alt(true, action: 0, text: ""), "\u{1b}[98;3:3u")
        feed(terminal, "\u{1b}[<u")
        XCTAssertEqual(alt(true), "\u{1b}b")
        XCTAssertEqual(alt(false), "b")
    }

    func testCapsLockControlAndLayoutDependentBaseCodepoint() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        XCTAssertEqual(Array(encode(terminal, modifiers: 18).utf8), [1], "Caps Lock must not break Ctrl+A")
        feed(terminal, "\u{1b}[>15u")
        XCTAssertEqual(encode(terminal, modifiers: 0, text: "\u{0444}", unshifted: 0x0444),
                       "\u{1b}[1092::97u", "The layout's base character must remain distinct from physical A")
    }

    func testControlAliasesRemainDistinctAfterProtocolNegotiation() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        feed(terminal, "\u{1b}[>1u")
        XCTAssertEqual(encode(terminal, code: 33, modifiers: 2, text: "[", unshifted: 91), "\u{1b}[91;5u")
        XCTAssertEqual(encode(terminal, code: 34, modifiers: 2, text: "i", unshifted: 105), "\u{1b}[105;5u")
        feed(terminal, "\u{1b}[<u\u{1b}[>4;2m")
        XCTAssertEqual(encode(terminal, code: 33, modifiers: 2, text: "[", unshifted: 91), "\u{1b}[27;5;91~")
    }

    private final class KeyFixture: NSEvent {
        var repeating = false
        override var keyCode: UInt16 { 0 }
        override var modifierFlags: NSEvent.ModifierFlags { [.control, .shift] }
        override var characters: String? { "A" }
        override var charactersIgnoringModifiers: String? { "A" }
        override var isARepeat: Bool { repeating }
        override func characters(byApplyingModifiers modifiers: NSEvent.ModifierFlags) -> String? { "a" }
    }

    func testNativeShiftRepeatAndMatchedReleaseReachRealPTY() throws {
        let expected = "\u{1b}[97:65;6u\u{1b}[97:65;6:2u\u{1b}[97;6:3u"
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        pane.send(Data("stty raw -echo; printf '\\033[>7u\\nKEY_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\nKEY_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Raw keyboard fixture is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nKEY_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let key = KeyFixture()
        view.keyUp(with: key)
        view.keyDown(with: key)
        key.repeating = true
        view.keyDown(with: key)
        view.keyUp(with: key)
        let exited = expectation(description: "Native keyboard bytes were received")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "KEY_READY\n").last ?? "")
            .components(separatedBy: "KEY_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "))
    }
}
