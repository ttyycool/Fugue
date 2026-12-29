import AppKit
import CTerminal
import XCTest
import FugueControlProtocol
@testable import Fugue

/// Terminal-level behavior Build 1758 has: OSC 52 clipboard writes, BEL events,
/// Program Status Protocol titles / app inheritance / LRU eviction,
/// `pane.send_key`, and the key-binding-only pane and tab actions.
final class Baseline1758TerminalParityTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        pasteboard = NSPasteboard(name: NSPasteboard.Name("fugue-test-" + UUID().uuidString))
        TerminalPane.clipboard = pasteboard
    }
    override func tearDown() {
        TerminalPane.clipboard = .general
        pasteboard.releaseGlobally()
        super.tearDown()
    }
    private func catPane() throws -> TerminalPane {
        try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
    }
    private func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    func testOSC52WritesTextToTheClipboardAndReportsIt() throws {
        let pane = try catPane()
        defer { pane.close() }
        var written: [String] = []
        pane.onClipboardWritten = { written.append($0) }
        feed(pane, "\u{1b}]52;c;" + base64("copied from a program") + "\u{7}")
        XCTAssertEqual(pasteboard.string(forType: .string), "copied from a program")
        XCTAssertEqual(written, ["copied from a program"])
        // A read request is not answered and leaves the clipboard alone.
        feed(pane, "\u{1b}]52;c;?\u{7}")
        XCTAssertEqual(pasteboard.string(forType: .string), "copied from a program")
        XCTAssertEqual(written.count, 1)
    }

    func testBellIsReported() throws {
        let pane = try catPane()
        defer { pane.close() }
        var bells = 0
        pane.onBell = { bells += 1 }
        feed(pane, "a\u{7}b\u{7}")
        XCTAssertEqual(bells, 2)
    }

    func testProgramStatusTitleAndAppInheritance() throws {
        let pane = try catPane()
        defer { pane.close() }
        feed(pane, "\u{1b}]7501;state=working:id=build:app=cargo:msg=" + base64("Building") + "\u{7}")
        feed(pane, "\u{1b}]7501;state=blocked:kind=question:id=build/test:title=" + base64("Tests") + ":msg=" + base64("Which suite?") + "\u{7}")
        var child = try XCTUnwrap(pane.statuses["build/test"])
        XCTAssertEqual(child.app, "cargo", "A record without app takes its nearest ancestor's")
        XCTAssertEqual(child.ownApp, "")
        XCTAssertEqual(child.title, "Tests")
        XCTAssertEqual(child.label, "Tests", "title is the record's label")
        XCTAssertEqual(pane.statuses["build"]?.label, "cargo")
        // Each report replaces its record; the child follows the ancestor's new app.
        feed(pane, "\u{1b}]7501;state=working:id=build:app=make\u{7}")
        child = try XCTUnwrap(pane.statuses["build/test"])
        XCTAssertEqual(child.app, "make")
        // An ancestor that loses its app no longer provides one.
        feed(pane, "\u{1b}]7501;state=working:id=build\u{7}")
        XCTAssertEqual(pane.statuses["build/test"]?.app, "")
    }

    func testProgramStatusCapEvictsTheLeastRecentlyUpdatedRecord() throws {
        let pane = try catPane()
        defer { pane.close() }
        for index in 0..<256 { feed(pane, "\u{1b}]7501;state=working:id=r\(index)\u{7}") }
        XCTAssertEqual(pane.statuses.count, 256)
        feed(pane, "\u{1b}]7501;state=done:id=r0\u{7}")
        feed(pane, "\u{1b}]7501;state=working:id=overflow\u{7}")
        XCTAssertEqual(pane.statuses.count, 256)
        XCTAssertNotNil(pane.statuses["r0"], "r0 was updated most recently but one")
        XCTAssertNil(pane.statuses["r1"], "r1 is the least recently updated record")
        XCTAssertNotNil(pane.statuses["overflow"])
    }

    func testSendKeyParsesReferenceKeyNames() throws {
        let ctrlU = try XCTUnwrap(TerminalKeyBinding.parse("ctrl+u"))
        XCTAssertEqual(ctrlU.code, 32); XCTAssertEqual(ctrlU.modifiers, 2); XCTAssertEqual(ctrlU.unshifted, 117)
        let altB = try XCTUnwrap(TerminalKeyBinding.parse("alt+b"))
        XCTAssertEqual(altB.code, 11); XCTAssertEqual(altB.modifiers, 4); XCTAssertTrue(altB.logicalAlt)
        XCTAssertEqual(TerminalKeyBinding.parse("shift+tab")?.modifiers, 1)
        XCTAssertEqual(TerminalKeyBinding.parse("f5")?.code, 96)
        XCTAssertEqual(TerminalKeyBinding.parse("cmd+backspace")?.modifiers, 8)
        XCTAssertNil(TerminalKeyBinding.parse("hyper+x"))
        XCTAssertNil(TerminalKeyBinding.parse("ctrl+"))
        XCTAssertNil(TerminalKeyBinding.parse("ctrl+notakey"))
    }

    func testSendKeyEncodesThroughTheTerminal() throws {
        let pane = try catPane()
        defer { pane.close() }
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.acceptsInput && !pane.starting }, object: nil)
        wait(for: [started], timeout: 30)
        XCTAssertTrue(pane.sendKey(try XCTUnwrap(TerminalKeyBinding.parse("ctrl+a"))))
        // The PTY echoes a control character as caret notation.
        let echoed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.capture().contains("^A") }, object: nil)
        wait(for: [echoed], timeout: 30)
    }

    func testBaseline1758BindingOnlyActionsResolveToNativeActions() {
        let expected: [String: String] = [
            "client.scroll.page_up": "scrollFocusedPageUp", "client.scroll.page_down": "scrollFocusedPageDown",
            "client.tab.close_others": "closeOtherTabs", "pane.close_others": "closeOtherPanes",
            "pane.new_floating": "newFloatingPane", "pane.rename": "renamePane",
            "pane.copy": "copyFromPane", "pane.paste": "pasteIntoPane", "pane.select_all": "selectAllInPane",
            "pane.move_to_new_tab": "movePaneToNewTab", "pane.move_to_tab": "movePaneToTab",
            "pane.go_to": "goToAnything", "session.select": "changeSession", "pane.view_activity": "activity"]
        for (name, id) in expected {
            XCTAssertEqual(ShortcutFileReference.nativeID(ShortcutInvocation(name: name, args: nil)), id, name)
        }
        // Aliases must not change the canonical names native actions export as.
        XCTAssertEqual(ShortcutFileReference.invocation(for: "changeSession").name, "session.switch")
        // Build 1853 binds ⌘P to pane.go_to; Fugue's Go to Anything item exports under that name.
        XCTAssertEqual(ShortcutFileReference.invocation(for: "goToAnything").name, "pane.go_to")
        XCTAssertEqual(ShortcutFileReference.invocation(for: "activity").name, "client.sidebar.activity.toggle")
        XCTAssertEqual(ShortcutFileReference.invocation(for: "movePaneToNewTab").name, "pane.move_to_new_tab")
    }

    func testCloseOthersFloatingAndPaneLabels() throws {
        let model = WorkspaceModel(cwd: "/tmp", startShell: false)
        defer { model.closeAll() }
        model.newTab(); model.newTab()
        XCTAssertGreaterThanOrEqual(model.tabs.count, 2)
        let kept = try XCTUnwrap(model.selectedTab)
        model.closeOtherTabs()
        XCTAssertEqual(model.tabs.map(\.id), [kept])

        model.split(.right); model.split(.down)
        XCTAssertEqual(model.tabs[0].paneIDs.count, 3)
        let focused = try XCTUnwrap(model.focusedPane?.id)
        model.closeOtherPanes()
        XCTAssertEqual(model.tabs[0].paneIDs, [focused])

        model.newFloatingPane()
        XCTAssertEqual(model.tabs[0].floating.count, 1)
        XCTAssertEqual(model.tabs[0].paneIDs.count, 2)

        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(try pane.setLabel("  api server "), "api server")
        XCTAssertEqual(pane.displayTitle, "api server")
        XCTAssertThrowsError(try pane.setLabel("bad\u{7}label"))
        XCTAssertNil(try pane.setLabel(""))
        XCTAssertEqual(pane.displayTitle, pane.title)
    }
}

/// Bound functions and actions in init.lua reach the app the way the reference app's do:
/// `fugue.call`, `fugue.session.*`, `fugue.block.call` and a waiting `fugue.exec`.
final class Baseline1758ConfigurationAPITests: XCTestCase {
    override func tearDown() { LuaConfigurationHost.call = nil; super.tearDown() }

    func testConfigurationActionsCallTheAppAndRunCommands() throws {
        var calls: [(String, [String: Any])] = []
        LuaConfigurationHost.call = { method, args in
            calls.append((method, args))
            if method == "session.view" { return ["windows": [["window_id": "window:1"]]] }
            if method == "com.superlogical.terminal.title" { return ["title": "zsh"] }
            throw LocalControlFailure("method_not_found: " + method)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueConfigAPI-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("init.lua")
        try """
        local loadValue, loadError = fugue.call("session.list")
        fugue.action{ name = "probe", title = "Probe", run = function(ctx, args)
          local view = fugue.session.view{}
          local title = fugue.block.call("terminal", "title")
          local missing, missingError = fugue.call("session.nope", {})
          local r = fugue.exec({ "/bin/sh", "-c", "printf out; printf err >&2; exit 3" })
          local timed = fugue.exec({ "/bin/sleep", "5" }, { timeout = 0.2 })
          return { windows = #view.windows, title = title.title, missing = missing == nil and missingError or "unexpected",
                   code = r.code, ok = r.ok, stdout = r.stdout, stderr = r.stderr, timed_out = timed.timed_out,
                   load_error = loadError }
        end }
        """.write(to: file, atomically: true, encoding: .utf8)
        let configuration = try LuaConfiguration.load(at: file)
        XCTAssertTrue(configuration.document.diagnostics.contains { $0.message.contains("fugue.call") && $0.message.contains("not available while loading") })
        let action = try XCTUnwrap(configuration.document.actions.first { $0.name == "probe" })
        let result = try configuration.call(callback: action.callback,
                                            context: ["session_id": .string("session:S"), "block_id": .string("block:B"), "origin": .string("cli")],
                                            isAction: true)
        XCTAssertNil(result.error)
        let fields = try XCTUnwrap(result.result?.fields)
        XCTAssertEqual(fields["windows"]?.number, 1)
        XCTAssertEqual(fields["title"]?.string, "zsh")
        XCTAssertEqual(fields["missing"]?.string, "method_not_found: session.nope")
        XCTAssertEqual(fields["code"]?.number, 3)
        XCTAssertEqual(fields["ok"]?.boolean, false)
        XCTAssertEqual(fields["stdout"]?.string, "out")
        XCTAssertEqual(fields["stderr"]?.string, "err")
        XCTAssertEqual(fields["timed_out"]?.boolean, true)
        XCTAssertEqual(fields["load_error"]?.string, "not available while loading")
        // Session calls default to the callback's session; block calls to its block.
        XCTAssertEqual(calls.first { $0.0 == "session.view" }?.1["session_id"] as? String, "session:S")
        XCTAssertEqual(calls.first { $0.0 == "com.superlogical.terminal.title" }?.1["block_id"] as? String, "block:B")
    }

    func testProgressReportsAreDelivered() throws {
        let pane = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
        defer { pane.close() }
        var reports: [[Int]] = []
        pane.onProgressReport = { reports.append([$0, $1]) }
        for sequence in ["\u{1b}]9;4;1;40\u{7}", "\u{1b}]9;4;3\u{7}", "\u{1b}]9;4;0\u{7}"] {
            let bytes = Array(sequence.utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
        }
        XCTAssertEqual(reports.first, [1, 40])
        XCTAssertEqual(reports.count, 3)
        XCTAssertEqual(reports.last?.first, 0)
    }
}
