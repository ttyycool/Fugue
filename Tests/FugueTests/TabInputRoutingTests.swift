import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TabInputRoutingTests: XCTestCase {
    private func waitUntil(_ description: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard condition() else {
            throw NSError(domain: "TabInputRoutingPrecondition", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: description])
        }
    }

    private func key(_ window: NSWindow, text: String, code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code))
    }

    private func withReceivers(_ run: (WorkspaceModel, WorkspaceWindow, TerminalPane, UUID, TerminalPane, UUID) throws -> Void) throws {
        _ = NSApplication.shared
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer {
            if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueTabInput-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("receiver.py")
        try """
        import os, sys, tty
        tag = sys.argv[1].encode()
        tty.setraw(0)
        os.write(1, b'\\r\\nREADY:' + tag + b'\\r\\n')
        while True:
            byte = os.read(0, 1)
            if not byte: break
            os.write(1, b'RX:' + tag + b':' + byte.hex().encode() + b'\\r\\n')
        """.write(to: script, atomically: true, encoding: .utf8)
        let suite = TestDefaults.name("fugue-tab-input-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: directory.path, defaults: defaults)
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        func startReceiver(_ pane: TerminalPane, tag: String) throws {
            let path = "'" + script.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            pane.send(Data("exec /usr/bin/python3 -u \(path) \(tag)\n".utf8))
            try waitUntil("Receiver \(tag) ready", { pane.capture().contains("READY:\(tag)") })
        }
        let left = try XCTUnwrap(model.focusedPane)
        let leftTab = try XCTUnwrap(model.selectedTab)
        try startReceiver(left, tag: "left")
        model.newTab()
        let right = try XCTUnwrap(model.focusedPane)
        try startReceiver(right, tag: "right")
        try waitUntil("Second tab mounted and focused", {
            right.view?.window === window && window.firstResponder === right.view
        })
        try run(model, window, left, leftTab, right, XCTUnwrap(model.selectedTab))
    }

    func testImmediateReturnAfterTabSelectionReachesNewPTY() throws {
        try withReceivers { model, window, left, leftTab, right, _ in
            model.selectTab(leftTab)
            // No run-loop spin/layout wait between selection and the next real key.
            window.sendEvent(try self.key(window, text: "\r", code: 36))
            try self.waitUntil("One receiver consumed Return", {
                left.capture().contains("RX:left:0d") || right.capture().contains("RX:right:0d")
            })
            XCTAssertTrue(left.capture().contains("RX:left:0d"), "The newly selected PTY must receive Return: \(left.capture())")
            XCTAssertFalse(right.capture().contains("RX:right:0d"), "The old PTY must never receive input after selection: \(right.capture())")
        }
    }

    func testRapidAlternatingTabsKeepCharactersAndReturnsWithTheirOwnPTY() throws {
        try withReceivers { model, window, left, leftTab, right, rightTab in
            for _ in 0..<3 {
                model.selectTab(leftTab)
                window.sendEvent(try self.key(window, text: "l", code: 37))
                window.sendEvent(try self.key(window, text: "\r", code: 36))
                model.selectTab(rightTab)
                window.sendEvent(try self.key(window, text: "r", code: 15))
                window.sendEvent(try self.key(window, text: "\r", code: 36))
            }
            func count(_ pane: TerminalPane, _ marker: String) -> Int { pane.capture().components(separatedBy: marker).count - 1 }
            try self.waitUntil("Both receivers got their key pairs", {
                count(left, "RX:left:0d") >= 3 && count(right, "RX:right:0d") >= 3
            })
            XCTAssertEqual(count(left, "RX:left:6c"), 3)
            XCTAssertEqual(count(right, "RX:right:72"), 3)
            XCTAssertEqual(count(left, "RX:left:0d"), 3)
            XCTAssertEqual(count(right, "RX:right:0d"), 3)
            XCTAssertFalse(left.capture().contains("RX:left:72"))
            XCTAssertFalse(right.capture().contains("RX:right:6c"))
        }
    }

    func testLateInactivePaneFocusCannotOverrideTabSelection() throws {
        try withReceivers { model, window, left, leftTab, right, _ in
            let lateFocus = right.onFocus
            model.selectTab(leftTab)
            lateFocus?()
            XCTAssertEqual(model.selectedTab, leftTab)
            XCTAssertTrue(model.focusedPane === left)
            window.sendEvent(try self.key(window, text: "\r", code: 36))
            try self.waitUntil("Selected receiver got Return", { left.capture().contains("RX:left:0d") })
            XCTAssertFalse(right.capture().contains("RX:right:0d"))
        }
    }

    func testImmediateTypingAfterSwitchingFindFieldsEditsOnlyTheNewQuery() throws {
        try withReceivers { model, window, left, leftTab, right, rightTab in
            model.find(); right.updateSearchQuery("right-query")
            model.selectTab(leftTab)
            model.find(); left.updateSearchQuery("left-query")
            model.selectTab(rightTab)
            model.selectTab(leftTab)
            window.sendEvent(try self.key(window, text: "n", code: 45))
            try self.waitUntil("New find query edited", { left.searchQuery == "n" || right.searchQuery != "right-query" })
            XCTAssertEqual(left.searchQuery, "n")
            XCTAssertEqual(right.searchQuery, "right-query")
            XCTAssertFalse(left.capture().contains("RX:left:6e"))
            XCTAssertFalse(right.capture().contains("RX:right:6e"))
        }
    }
}
