import AppKit
import XCTest
@testable import Fugue

final class ShellShortcutTests: XCTestCase {
    private final class ShortcutEvent: NSEvent {
        var code: UInt16 = 123
        var flags: NSEvent.ModifierFlags = .command
        var repeating = false
        override var keyCode: UInt16 { code }
        override var modifierFlags: NSEvent.ModifierFlags { flags }
        override var isARepeat: Bool { repeating }
        override var characters: String? { charactersIgnoringModifiers }
        override var charactersIgnoringModifiers: String? {
            code == 123 ? "\u{f702}" : code == 124 ? "\u{f703}" : "\u{7f}"
        }
        override func characters(byApplyingModifiers modifiers: NSEvent.ModifierFlags) -> String? { charactersIgnoringModifiers }
    }

    private func receive(mode: String, expected: String, input: (TerminalView) -> Void) throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        pane.send(Data("stty raw -echo; printf '\\033\(mode)\\nSHELL_KEYS_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\nSHELL_KEYS_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Shell shortcut raw PTY is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nSHELL_KEYS_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        input(view)
        pane.send(Data("END".utf8))
        let exited = expectation(description: "Mapped native shortcut bytes arrived")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "SHELL_KEYS_READY\n").last ?? "")
            .components(separatedBy: "SHELL_KEYS_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
            expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "), pane.capture())
    }

    func testCommandLineEditingShortcutsSendControlBytesToLegacyShell() throws {
        try receive(mode: "[<u", expected: "\u{1}\u{5}\u{15}\u{1}\u{1}END") { view in
            let event = ShortcutEvent()
            view.keyUp(with: event)
            for code in [UInt16(123), 124, 51] {
                event.code = code
                view.keyDown(with: event); view.keyUp(with: event)
            }
            event.code = 123
            event.flags = [.command, .capsLock]
            view.keyDown(with: event)
            event.repeating = true
            view.keyDown(with: event); view.keyUp(with: event)
        }
    }
    func testOptionWordMovementShortcutsSendAltLettersToLegacyShell() throws {
        try receive(mode: "[<u", expected: "\u{1b}b\u{1b}f\u{1b}b\u{1b}bEND") { view in
            let event = ShortcutEvent()
            event.flags = .option
            for code in [UInt16(123), 124] {
                event.code = code
                view.keyDown(with: event); view.keyUp(with: event)
            }
            event.code = 123; event.flags = [.option, .capsLock]
            view.keyDown(with: event)
            event.repeating = true
            view.keyDown(with: event); view.keyUp(with: event)
        }
    }
    func testOptionMappedLogicalKeySurvivesNegotiatedReleaseAfterModifierLift() throws {
        let expected = "\u{1b}[98;3u\u{1b}[98;3:2u\u{1b}[98;3:3u\u{1b}[102;3u\u{1b}[102;3:3uEND"
        try receive(mode: "[>3u", expected: expected) { view in
            let event = ShortcutEvent()
            event.flags = .option
            view.keyDown(with: event)
            event.repeating = true
            view.keyDown(with: event)
            event.flags = []
            view.keyUp(with: event)
            event.code = 124; event.flags = .option; event.repeating = false
            view.keyDown(with: event)
            event.flags = []
            view.keyUp(with: event)
        }
    }

    func testNativeWindowRoutesEditingChordsWithProductMenuInstalled() throws {
        try receive(mode: "[<u", expected: "\u{1}\u{5}\u{15}\u{1b}b\u{1b}fEND") { view in
            let originalMenu = NSApp.mainMenu
            let originalWindowMenu = NSApp.windowsMenu
            let delegate = AppDelegate()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer {
                window.close()
                NSApp.mainMenu = originalMenu
                NSApp.windowsMenu = originalWindowMenu
                withExtendedLifetime(delegate) {}
            }
            delegate.buildMenu()
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            XCTAssertTrue(window.makeFirstResponder(view))
            for (code, character, flags) in [(UInt16(123), "\u{f702}", NSEvent.ModifierFlags.command),
                (124, "\u{f703}", .command), (51, "\u{7f}", .command), (123, "\u{f702}", .option), (124, "\u{f703}", .option)] {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: code) else {
                    return XCTFail("Cannot create native key event")
                }
                // This fixture verifies window-local dispatch; real app dispatch is checked in live QA.
                window.sendEvent(event)
                XCTAssertTrue(window.firstResponder === view)
            }
        }
    }

    func testMappedLogicalKeyIsRetainedForNegotiatedRepeatAndRelease() throws {
        let expected = "\u{1b}[97;5u\u{1b}[97;5:2u\u{1b}[97;5:3u\u{1b}[101;5u\u{1b}[101;5:3u\u{1b}[117;5u\u{1b}[117;5:3uEND"
        try receive(mode: "[>3u", expected: expected) { view in
            let event = ShortcutEvent()
            view.keyDown(with: event)
            event.repeating = true
            view.keyDown(with: event); view.keyUp(with: event)
            event.repeating = false
            for code in [UInt16(124), 51] {
                event.code = code
                view.keyDown(with: event)
                event.flags = []
                view.keyUp(with: event)
                event.flags = .command
            }
        }
    }

    func testMappingsRequireExactEditingChordAndIgnoreCapsLock() {
        let event = ShortcutEvent()
        for code in [UInt16(123), 124, 51] {
            event.code = code
            for flags: NSEvent.ModifierFlags in [.command, [.command, .capsLock]] {
                event.flags = flags
                XCTAssertNotNil(TerminalKeyBinding.shellEditing(for: event))
            }
            for flags: NSEvent.ModifierFlags in [.option, [.option, .capsLock]] {
                event.flags = flags
                XCTAssertEqual(TerminalKeyBinding.shellEditing(for: event) != nil, code != 51)
            }
            for flags: NSEvent.ModifierFlags in [[], .control, .shift, [.command, .shift], [.option, .shift],
                [.option, .control], [.command, .option], [.command, .control], [.command, .option, .shift]] {
                event.flags = flags
                XCTAssertNil(TerminalKeyBinding.shellEditing(for: event))
            }
        }
        event.code = 117; event.flags = .command
        XCTAssertNil(TerminalKeyBinding.shellEditing(for: event), "Forward Delete is not the Delete/Backspace shortcut")
    }

    func testFocusLossDiscardsMappedPhysicalRelease() throws {
        for (flags, expected) in [(NSEvent.ModifierFlags.command, "\u{1b}[97;5uEND"), (.option, "\u{1b}[98;3uEND")] {
            try receive(mode: "[>3u", expected: expected) { view in
                let event = ShortcutEvent()
                event.flags = flags
                view.keyDown(with: event)
                _ = view.resignFirstResponder()
                _ = view.becomeFirstResponder()
                view.keyUp(with: event)
            }
        }
    }

    func testIMECompositionSuppressesAndDiscardsMappedRelease() throws {
        for (flags, expected) in [(NSEvent.ModifierFlags.command, "\u{1b}[97;5uEND"), (.option, "\u{1b}[98;3uEND")] {
            try receive(mode: "[>3u", expected: expected) { view in
                let event = ShortcutEvent()
                event.flags = flags
                view.keyDown(with: event)
                view.setMarkedText("composition", selectedRange: NSRange(location: 3, length: 0),
                                   replacementRange: NSRange(location: NSNotFound, length: 0))
                view.keyUp(with: event)
                XCTAssertTrue(view.hasMarkedText())
                view.unmarkText()
                view.keyUp(with: event)
            }
        }
    }

    func testFieldEditorKeepsNativeCommandAndOptionEditingWithoutSendingTerminalInput() throws {
        try receive(mode: "[<u", expected: "END") { view in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let field = NSTextField(frame: NSRect(x: 0, y: 540, width: 400, height: 24))
            field.stringValue = "query value"
            root.addSubview(view); root.addSubview(field)
            window.contentView = root
            window.makeKeyAndOrderFront(nil)
            XCTAssertTrue(window.makeFirstResponder(field))
            guard let editor = field.currentEditor() as? NSTextView else { return XCTFail("Missing native field editor") }
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            for (code, character, position) in [(UInt16(123), "\u{f702}", 6), (124, "\u{f703}", 11)] {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) else {
                    return XCTFail("Cannot create native word editing event")
                }
                window.sendEvent(event)
                XCTAssertEqual(editor.selectedRange().location, position)
                XCTAssertEqual(editor.string, "query value")
                XCTAssertTrue(window.firstResponder === editor)
            }
            for (code, character, position) in [(UInt16(123), "\u{f702}", 0), (124, "\u{f703}", 11)] {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) else {
                    return XCTFail("Cannot create native key event")
                }
                window.sendEvent(event)
                XCTAssertEqual(editor.selectedRange().location, position)
                XCTAssertEqual(editor.string, "query value")
                XCTAssertTrue(window.firstResponder === editor)
            }
            guard let deletion = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
                isARepeat: false, keyCode: 51) else {
                return XCTFail("Cannot create native deletion event")
            }
            window.sendEvent(deletion)
            XCTAssertEqual(editor.string, "")
            XCTAssertTrue(window.firstResponder === editor)
        }
    }
}
