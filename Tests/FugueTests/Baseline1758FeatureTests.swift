import AppKit
import CTerminal
import XCTest
@testable import Fugue

/// Build 1758 additions: minimized floating windows and prompt navigation.
final class Baseline1758FeatureTests: XCTestCase {
    private var shell: String?
    override func setUp() { super.setUp(); _ = NSApplication.shared; shell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1) }
    override func tearDown() {
        let drained = expectation(description: "PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }

    func testMinimizingFloatingWindowKeepsPaneRunningAndMovesFocus() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let left = try XCTUnwrap(model.focusedPane)
        model.split(.columns)
        let right = try XCTUnwrap(model.focusedPane)
        model.toggleFloating()
        XCTAssertTrue(model.hasFloatingLayers)
        XCTAssertTrue(model.focusedPane === right)

        model.toggleMinimizeFloating()
        let group = try XCTUnwrap(model.currentTab?.floating.first)
        XCTAssertTrue(group.minimized, "The focused floating window is minimized")
        XCTAssertTrue(model.focusedPane === left, "Focus moves to the layer used before it")
        XCTAssertFalse(model.paneFrames().contains { $0.id == right.id }, "A minimized layer is not drawn")
        XCTAssertEqual(model.currentTab?.visiblePaneIDs, [left.id])
        XCTAssertTrue(model.panes[right.id] === right && right.acceptsInput, "Its terminal keeps running")
        model.nextPane(); XCTAssertTrue(model.focusedPane === left, "Focus navigation skips minimized layers")

        model.toggleMinimizeFloating()
        XCTAssertEqual(model.currentTab?.floating.first?.minimized, false, "The second toggle shows it again")
        XCTAssertTrue(model.focusedPane === right)

        model.toggleMinimizeAllFloating()
        XCTAssertEqual(model.currentTab?.floating.map(\.minimized), [true])
        model.focus(right.id)
        XCTAssertEqual(model.currentTab?.floating.first?.minimized, false, "Focusing a block in a minimized layer restores it")
        model.toggleMinimizeAllFloating(); model.toggleMinimizeAllFloating()
        XCTAssertEqual(model.currentTab?.floating.map(\.minimized), [false], "Minimize all toggles every floating window back")
    }

    func testJumpToPromptMovesViewportBetweenShellIntegrationMarks() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 200)
        var text = ""
        for index in 0..<6 {
            text += "\u{1b}]133;A\u{7}$ command \(index)\r\n"
            for line in 0..<40 { text += "output \(index)-\(line)\r\n" }
        }
        let bytes = Array(text.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        var bottom = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &bottom))
        view.jumpToPrompt(-1)
        var older = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &older))
        XCTAssertLessThan(older.offset, bottom.offset, "Jump to Previous Prompt scrolls back to a prompt mark")
        view.jumpToPrompt(-1)
        var oldest = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &oldest))
        XCTAssertLessThan(oldest.offset, older.offset)
        view.jumpToPrompt(1)
        var newer = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &newer))
        XCTAssertEqual(newer.offset, older.offset, "Jump to Next Prompt returns to the later mark")
    }
}
