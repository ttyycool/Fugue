import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalInputPreferencesTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    func testOptionLayoutAndDeviceSidePolicies() throws {
        struct Reference: Decodable { let optionLabels: [String]; let smoothScrollingDefault: Bool }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-terminal-input-1696", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(TerminalOptionKey.allCases.map(\.label), reference.optionLabels)
        XCTAssertEqual(TerminalInputPreferences.standard.smoothScrolling, reference.smoothScrollingDefault)
        let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | TerminalOptionKey.leftMask)
        let right = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | TerminalOptionKey.rightMask)
        XCTAssertTrue(TerminalOptionKey.automatic.sendsAlt(flags: left, layout: "com.apple.keylayout.US"))
        XCTAssertTrue(TerminalOptionKey.automatic.sendsAlt(flags: right, layout: "com.apple.keylayout.ABC"))
        for layout in [nil, "com.apple.keylayout.German", "com.apple.keylayout.French"] {
            XCTAssertFalse(TerminalOptionKey.automatic.sendsAlt(flags: left, layout: layout))
        }
        XCTAssertTrue(TerminalOptionKey.sendsAlt.sendsAlt(flags: .option, layout: nil))
        XCTAssertFalse(TerminalOptionKey.composesCharacters.sendsAlt(flags: left, layout: "com.apple.keylayout.US"))
        XCTAssertTrue(TerminalOptionKey.leftSendsAlt.sendsAlt(flags: left, layout: nil))
        XCTAssertFalse(TerminalOptionKey.leftSendsAlt.sendsAlt(flags: right, layout: nil))
        XCTAssertTrue(TerminalOptionKey.rightSendsAlt.sendsAlt(flags: right, layout: nil))
        XCTAssertFalse(TerminalOptionKey.rightSendsAlt.sendsAlt(flags: left, layout: nil))
        XCTAssertFalse(TerminalOptionKey.leftSendsAlt.sendsAlt(flags: .option, layout: nil), "Unknown device side must not be guessed")
    }
    func testPreferencesPersistSynchronizeAndRejectClosedWrites() throws {
        let name = TestDefaults.name("fugue-input-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        first.terminalInput.optionKey = .rightSendsAlt; first.terminalInput.smoothScrolling = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(second.terminalInput, first.terminalInput)
        XCTAssertEqual(TerminalInputPreferences.load(defaults), first.terminalInput)
        let data = defaults.data(forKey: "terminalInput")
        first.closeAll(); first.terminalInput.optionKey = .composesCharacters
        XCTAssertEqual(defaults.data(forKey: "terminalInput"), data)
    }
    private final class Key: NSEvent {
        var flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | TerminalOptionKey.leftMask)
        var repeating = false
        override var keyCode: UInt16 { 11 }
        override var modifierFlags: NSEvent.ModifierFlags { flags }
        override var characters: String? { "∫" }
        override var charactersIgnoringModifiers: String? { flags.contains(.shift) ? "B" : "b" }
        override var isARepeat: Bool { repeating }
        override func characters(byApplyingModifiers modifiers: NSEvent.ModifierFlags) -> String? { modifiers.contains(.shift) ? "B" : "b" }
    }
    func testAltSideShiftRepeatAndHeldDecisionReachTheRealPTYAndCompositionKeepsUnicode() throws {
        let expected = "\u{1b}b\u{1b}b\u{1b}B∫∫\u{1b}[98;3u\u{1b}[98;3:2u\u{1b}[98;3:2u\u{1b}[98;3:3u"
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); defer { pane.close() }
        let view = TerminalView(pane: pane, keyboardLayout: { "com.apple.keylayout.US" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; defer { window.close() }
        pane.send(Data("stty raw -echo; printf '\\033[2J\\033[HINPUT_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\nINPUT_DONE\\n'; exit\n".utf8))
        func waitFor(_ condition: () -> Bool) { let end = Date().addingTimeInterval(5); while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }; XCTAssertTrue(condition(), pane.capture()) }
        waitFor { pane.capture().hasSuffix("INPUT_READY") }
        let event = Key(); view.inputPreferences.optionKey = .leftSendsAlt
        view.keyDown(with: event); event.repeating = true; view.keyDown(with: event)
        event.flags = []; view.keyUp(with: event)
        event.flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | NSEvent.ModifierFlags.shift.rawValue | TerminalOptionKey.rightMask)
        event.repeating = false; view.inputPreferences.optionKey = .rightSendsAlt; view.keyDown(with: event); view.keyUp(with: event)
        view.inputPreferences.optionKey = .composesCharacters
        let composed = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "∫", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        view.keyDown(with: composed)
        view.inputPreferences.optionKey = .sendsAlt
        let composedRepeat = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "∫", charactersIgnoringModifiers: "b", isARepeat: true, keyCode: 11))
        view.keyDown(with: composedRepeat); view.keyUp(with: composed)
        let negotiation = Array("\u{1b}[>3u".utf8); tc_terminal_write(pane.engine, negotiation, negotiation.count)
        view.inputPreferences.optionKey = .sendsAlt
        event.flags = [.option]; event.repeating = false; view.keyDown(with: event)
        event.repeating = true; view.keyDown(with: event)
        view.inputPreferences.optionKey = .composesCharacters; event.flags = []; view.keyDown(with: event); view.keyUp(with: event)
        waitFor { pane.exited != nil }
        let output = pane.capture().components(separatedBy: "INPUT_READY\n").last?.components(separatedBy: "INPUT_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "), expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "))
    }
}
