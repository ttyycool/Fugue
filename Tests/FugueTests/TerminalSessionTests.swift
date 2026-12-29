import AppKit
import Combine
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalSessionTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    override func tearDown() {
        let done = expectation(description: "All owned PTYs reaped")
        PTYShutdown.shared.whenFinished { done.fulfill() }
        wait(for: [done], timeout: 5)
        super.tearDown()
    }
    func testLiteralArgumentGrammarAndInvalidDrafts() throws {
        struct Reference: Decodable { let defaults: TerminalSessionPreferences; let observedArgumentCommand: String; let observedArguments: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-session-settings-1696", withExtension: "json", subdirectory: "Fixtures"))
        let source = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(source.defaults, .standard)
        XCTAssertEqual(try TerminalLaunchCommand.parse(source.observedArgumentCommand)?.arguments, source.observedArguments)
        XCTAssertNil(try TerminalLaunchCommand.parse(" \n\t"))
        let command = try XCTUnwrap(TerminalLaunchCommand.parse(#"tool "space arg" 'single arg' "" '$HOME' "a\q" a\ b pre"fix""#))
        XCTAssertEqual(command.arguments, ["tool", "space arg", "single arg", "", "$HOME", "aq", "a b", "prefix"])
        for invalid in ["\"unfinished", "tool \\", "''", "tool\0arg", String(repeating: "a", count: 8193)] {
            XCTAssertThrowsError(try TerminalLaunchCommand.parse(invalid))
        }
    }
    func testTitleOwnershipAndReturnToShell() {
        var title = TerminalTitleState()
        title.receive("shell cwd", interactiveShell: true, foregroundGroup: 1)
        XCTAssertEqual(title.display(generated: "sh", foregroundGroup: 1, preferGenerated: true), "sh")
        XCTAssertEqual(title.display(generated: "sh", foregroundGroup: 1, preferGenerated: false), "shell cwd")
        title.receive("Editor — file", interactiveShell: false, foregroundGroup: 2)
        XCTAssertEqual(title.display(generated: "editor", foregroundGroup: 2, preferGenerated: true), "Editor — file")
        XCTAssertEqual(title.display(generated: "sh", foregroundGroup: 1, preferGenerated: true), "sh")
        title.receive("", interactiveShell: false, foregroundGroup: 2)
        XCTAssertEqual(title.display(generated: "editor", foregroundGroup: 2, preferGenerated: false), "editor")
    }
    func testPersistenceSharedWindowsInvalidCommandAndClosedGuard() throws {
        let name = TestDefaults.name("fugue-session-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let a = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let b = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { a.closeAll(); b.closeAll() }
        a.terminalSession.preferGeneratedTitles = false
        a.terminalSession.startupCommand = "tool 'unfinished"
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(a.terminalSession, b.terminalSession)
        XCTAssertEqual(TerminalSessionPreferences.load(defaults), a.terminalSession)
        a.newTab(); XCTAssertTrue(a.panes.isEmpty); XCTAssertNotNil(a.error)
        let saved = defaults.data(forKey: "terminalSession")
        a.closeAll(); a.terminalSession.startupCommand = ""
        XCTAssertEqual(defaults.data(forKey: "terminalSession"), saved)
        defaults.set(Data(#"{"format":"unknown","preferGeneratedTitles":true,"startupCommand":""}"#.utf8), forKey: "terminalSession")
        XCTAssertEqual(TerminalSessionPreferences.load(defaults), .standard)
    }
    private func reported(_ expected: String, pane: TerminalPane) {
        let done = expectation(description: "Owned program emits OSC title")
        let token = pane.$reportedTitle.filter { $0 == expected }.prefix(1).sink { _ in done.fulfill() }
        defer { token.cancel() }
        wait(for: [done], timeout: 5)
    }
    func testInteractiveShellTitlePreferenceAndNoninteractiveScriptTitle() throws {
        let interactive = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand.parse("/usr/bin/env ENV= HISTFILE=/dev/null /bin/sh -i"))
        defer { interactive.close() }
        interactive.send(Data("printf '\\033]2;INTERACTIVE_TITLE\\007'\n".utf8))
        reported("INTERACTIVE_TITLE", pane: interactive)
        XCTAssertNotEqual(interactive.title, "INTERACTIVE_TITLE")
        let engine = interactive.engine
        interactive.preferGeneratedTitles = false
        XCTAssertEqual(interactive.title, "INTERACTIVE_TITLE")
        interactive.preferGeneratedTitles = true
        XCTAssertNotEqual(interactive.title, "INTERACTIVE_TITLE"); XCTAssertEqual(interactive.engine, engine)
        let script = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/sh", "-c", "printf '\\033]2;SCRIPT_TITLE\\007'; read line"]))
        defer { script.close() }
        reported("SCRIPT_TITLE", pane: script)
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        XCTAssertEqual(script.title, "SCRIPT_TITLE", "Metadata polling must retain a program's own title")
    }
    func testRapidOSCTitleUpdatesReuseProcessCommandAndInteractiveShellCache() throws {
        let interactive = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand.parse("/usr/bin/env ENV= HISTFILE=/dev/null /bin/sh -i"))
        defer { interactive.close() }
        interactive.send(Data("printf '\\033]2;WARMUP\\007'\n".utf8))
        reported("WARMUP", pane: interactive)
        let baselineDescribes = interactive.processDescribeCountForTesting
        let burst = (0..<20).map { "printf '\\033]2;SPINNER_\($0)\\007'" }.joined(separator: "; ")
        interactive.send(Data((burst + "\n").utf8))
        reported("SPINNER_19", pane: interactive)
        XCTAssertEqual(interactive.reportedTitle, "SPINNER_19")
        XCTAssertNotEqual(interactive.title, "SPINNER_19", "Interactive shell preference must still be preserved with cached metadata")
        XCTAssertLessThanOrEqual(
            interactive.processDescribeCountForTesting - baselineDescribes,
            2,
            "Rapid OSC title updates must reuse command/interactive-shell cache instead of repeating KERN_PROCARGS2 sysctls"
        )
    }
    func testNewTabsAndSplitsUseLiteralCommandAndKeepExistingPane() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Fugue args " + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = directory.appendingPathComponent("argv probe.py")
        try "import json,os,sys,time\njson.dump({'argv':sys.argv[1:],'cwd':os.getcwd()},open(os.environ['FUGUE_PANE']+'.json','w'))\nprint('\\033]2;OWNED_COMMAND\\007',flush=True)\ntime.sleep(20)\n".write(to: probe, atomically: true, encoding: .utf8)
        let name = TestDefaults.name("fugue-command-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: directory.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        model.terminalSession.startupCommand = "/usr/bin/env PATH=/usr/bin:/bin python3 -u " + quote(probe.path) + #" "space arg" 'single arg' "" '$HOME' "a\q""#
        model.newTab(); let first = try XCTUnwrap(model.focusedPane)
        reported("OWNED_COMMAND", pane: first)
        model.tabs[0].label = "User name"
        model.terminalSession.preferGeneratedTitles = false
        model.newTab(); let tab = try XCTUnwrap(model.focusedPane)
        reported("OWNED_COMMAND", pane: tab)
        model.split(.rows); let split = try XCTUnwrap(model.focusedPane)
        reported("OWNED_COMMAND", pane: split)
        for pane in [first, tab, split] {
            let data = try Data(contentsOf: directory.appendingPathComponent(pane.id.uuidString + ".json"))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["argv"] as? [String], ["space arg", "single arg", "", "$HOME", "aq"])
            XCTAssertEqual(URL(fileURLWithPath: object["cwd"] as! String).resolvingSymlinksInPath(), directory.resolvingSymlinksInPath())
        }
        let count = model.panes.count, engine = first.engine
        model.terminalSession.startupCommand = "/bin/sh -i"
        XCTAssertEqual(model.panes.count, count); XCTAssertEqual(model.panes[first.id]?.engine, engine)
        XCTAssertEqual(model.tabs.first?.label, "User name")
    }

    func testConfigurableScrollbackPersistenceValidationAndLiveApply() throws {
        // Legacy JSON without scrollbackMiB must default cleanly to 16 MiB
        let legacyJSON = Data(#"{"format":"fugue-terminal-session-v1","preferGeneratedTitles":true,"startupCommand":""}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(TerminalSessionPreferences.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.scrollbackMiB, 16)
        XCTAssertEqual(decodedLegacy.scrollbackMaxBytes, 16 * 1024 * 1024)
        XCTAssertTrue(decodedLegacy.isValid)
        XCTAssertTrue(TerminalSessionPreferences.scrollbackPresetsMiB.contains(8))

        // Explicit 64 MiB saved preferences remain preserved on decode
        let explicit64JSON = Data(#"{"format":"fugue-terminal-session-v1","preferGeneratedTitles":true,"startupCommand":"","scrollbackMiB":64}"#.utf8)
        let decoded64 = try JSONDecoder().decode(TerminalSessionPreferences.self, from: explicit64JSON)
        XCTAssertEqual(decoded64.scrollbackMiB, 64)
        XCTAssertEqual(decoded64.scrollbackMaxBytes, 64 * 1024 * 1024)

        // Out-of-range scrollbackMiB is rejected by isValid
        var invalid = TerminalSessionPreferences.standard
        invalid.scrollbackMiB = 2
        XCTAssertFalse(invalid.isValid)
        invalid.scrollbackMiB = 1024
        XCTAssertFalse(invalid.isValid)

        // Round-trip + live apply on WorkspaceModel panes
        let name = TestDefaults.name("fugue-scrollback-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.terminalSession.scrollbackMiB = 128
        XCTAssertEqual(TerminalSessionPreferences.load(defaults).scrollbackMiB, 128)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        pane.setScrollbackMaxBytes(model.terminalSession.scrollbackMaxBytes)
    }
}
