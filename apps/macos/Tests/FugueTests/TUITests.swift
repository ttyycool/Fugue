import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class TUITests: XCTestCase {
    func testVimUnicodeEditingControlEscapeAndSaveThroughNativeInput() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/vim") else {
            throw XCTSkip("System Vim is unavailable")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-vim-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("input.txt")
        let pane = try TerminalPane(cwd: directory.path, shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        pane.send(Data("exec /usr/bin/vim -Nu NONE -n -i NONE -c 'set encoding=utf-8 mouse=a' -c startinsert input.txt\n".utf8))
        let ready = expectation(description: "Vim entered its mouse-enabled TUI")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if tc_terminal_mouse_tracking(pane.engine) { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let text = "Terminal 中文 café 🙂"
        view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .control, timestamp: 1, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "[", isARepeat: false, keyCode: 33))
        view.keyDown(with: escape)
        view.insertText(":wq\r", replacementRange: NSRange(location: NSNotFound, length: 0))
        let exited = expectation(description: "Vim saved the file and exited")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        XCTAssertEqual(pane.exited, 0)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text + "\n")
        XCTAssertFalse(tc_terminal_mouse_tracking(pane.engine), "Vim must restore shell mouse modes when it exits")
    }
}
