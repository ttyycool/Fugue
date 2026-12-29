import AppKit
import CTerminal
import XCTest
import Darwin
@testable import Fugue
import FugueTestDefaults

final class ResizeTests: XCTestCase {
    private var originalHistory: String?
    private var originalZdotdir: String?
    private var shellConfiguration: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalHistory = ProcessInfo.processInfo.environment["HISTFILE"]
        setenv("HISTFILE", "/dev/null", 1)
        originalZdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"]
        let original = originalZdotdir ?? FileManager.default.homeDirectoryForCurrentUser.path
        let configuration = FileManager.default.temporaryDirectory.appendingPathComponent("FugueResize-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true)
        shellConfiguration = configuration
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let source = "'" + (original + "/" + file).replacingOccurrences(of: "'", with: "'\\''") + "'"
            var wrapper = "if [[ -r \(source) ]]; then builtin source \(source); fi\n"
            if file == ".zshrc" || file == ".zlogin" {
                wrapper += "HISTFILE=\"$ZDOTDIR/$FUGUE_PANE.history\"\n"
            }
            try wrapper.write(to: configuration.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        // compinit keeps its cache in $ZDOTDIR; reuse the user's so each test shell does
        // not rebuild the completion dump from scratch.
        let dump = URL(fileURLWithPath: original).appendingPathComponent(".zcompdump")
        if FileManager.default.fileExists(atPath: dump.path) {
            try? FileManager.default.copyItem(at: dump, to: configuration.appendingPathComponent(".zcompdump"))
        }
        setenv("ZDOTDIR", configuration.path, 1)
    }

    override func tearDownWithError() throws {
        if let originalHistory { setenv("HISTFILE", originalHistory, 1) }
        else { unsetenv("HISTFILE") }
        if let originalZdotdir { setenv("ZDOTDIR", originalZdotdir, 1) }
        else { unsetenv("ZDOTDIR") }
        if let shellConfiguration { try? FileManager.default.removeItem(at: shellConfiguration) }
        shellConfiguration = nil
        try super.tearDownWithError()
    }

    private func viewport(_ pane: TerminalPane) -> String {
        viewport(pane.engine)
    }

    private func viewport(_ engine: OpaquePointer) -> String {
        var count = 0
        guard let bytes = tc_terminal_viewport_text(engine, &count) else { return "" }
        defer { tc_buffer_free(bytes, count) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes)
            .assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
    }

    func testBashWrappedPromptAndPendingInputSurviveRepeatedResizes() throws {
        try assertBashResizes()
    }

    func testBashRapidResizeReversalsKeepPendingInput() throws {
        try assertBashResizes(rapid: true)
    }

    func testBashResizePreservesHistoryAndCompletedOutput() throws {
        try assertBashResizes(history: true)
    }

    func testBashResizeWithCursorInsidePendingInputAllowsFurtherInsertion() throws {
        try assertBashResizes(cursorBack: 20)
    }

    func testSystemBashWithManualIntegrationHasSameResizeBehavior() throws {
        try assertBashResizes(shell: "/bin/bash", manualIntegration: true)
    }

    func testZshWrappedPromptAndPendingInputSurviveRepeatedResizes() throws {
        try assertBashResizes(shell: "/bin/zsh")
    }

    func testZshRapidResizeReversalsKeepPendingInput() throws {
        try assertBashResizes(shell: "/bin/zsh", rapid: true)
    }

    func testZshResizePreservesHistoryAndCompletedOutput() throws {
        try assertBashResizes(shell: "/bin/zsh", history: true)
    }

    func testConfiguredZshKeepsCompletedStatusCommandVisibleAcrossNativeSplit() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-native-split-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let model = WorkspaceModel(cwd: repo, defaults: defaults, startShell: false)
        model.fontSize = 12
        model.newTab()
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let pane = try XCTUnwrap(model.focusedPane)
        func ready(_ description: String, _ condition: @escaping () -> Bool) -> Bool {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            guard XCTWaiter.wait(for: [expectation], timeout: 90) == .completed else {
                XCTFail("Precondition: \(description). Captured: \(pane.capture())")
                return false
            }
            return true
        }
        guard ready("native surface mounted", { pane.view?.window === window }) else { return }
        // This diagnostic intentionally retains the installed Starship prompt.
        // Waiting for command completion before splitting would mask the trigger.
        guard ready("configured Starship prompt visible", { self.viewport(pane).contains("✔") }) else { return }
        let command = "printf '\\033]7501;state=done:id=fugue-first:app=probe:msg=Rmlyc3QgdGFzaw\\007\\n'"
        pane.send(Data(command.utf8))
        func flattened(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "") }
        guard ready("pending command fully echoed", { flattened(self.viewport(pane)).contains(command) }) else { return }
        let before = viewport(pane)
        XCTAssertTrue(flattened(before).contains(command), "The command must be visible before the trigger")
        for cycle in 0..<1 {
            model.focus(pane.id)
            pane.send(Data("\r".utf8))
            model.split(.columns)
            let sibling = try XCTUnwrap(model.focusedPane)
            XCTAssertFalse(sibling === pane)
            guard ready("split surface mounted", { sibling.view?.window === window && pane.view?.window === window }) else { return }
            guard ready("status command executed after split", { pane.statuses["fugue-first"]?.state == 2 }) else { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let after = viewport(pane)
            let capture = pane.capture()
            XCTAssertTrue(flattened(capture).contains(command), "Completed command must remain in capture at split \(cycle): \(capture)")
            XCTAssertTrue(flattened(after).contains(command), "Short completed command must stay visible at split \(cycle): \(after)")
            model.closePane(sibling.id)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            XCTAssertTrue(flattened(viewport(pane)).contains(command), "Joining panes must retain completed command at cycle \(cycle)")
        }
    }

    func testResizeBetweenReturnAndShellExecutionMarkerPreservesCommandEcho() throws {
        for (command, echoedReturn) in [
            ("prompt> command-to-preserve", false),
            ("prompt> command-to-preserve", true),
            ("prompt> echo 中文🙂 " + String(repeating: "accepted-input-", count: 12), false),
            ("prompt> echo 中文🙂 " + String(repeating: "accepted-input-", count: 12), true)
        ] {
            let engine = try XCTUnwrap(tc_terminal_new(80, 24))
            defer { tc_terminal_free(engine) }
            feed(engine, "\u{1b}]133;A;redraw=1;cl=line\u{7}" + command + (echoedReturn ? "\r\n" : ""))
            XCTAssertTrue(viewport(engine).replacingOccurrences(of: "\n", with: "").contains(command))
            tc_terminal_resize(engine, 40, 24)
            tc_terminal_resize(engine, 60, 24)
            feed(engine, "\u{1b}]133;C\u{7}\r\ncommand-result\r\n\u{1b}]133;D;0\u{7}\u{1b}]133;A;redraw=1;cl=line\u{7}next> ")
            var count = 0
            let bytes = try XCTUnwrap(tc_terminal_capture(engine, &count))
            defer { tc_buffer_free(bytes, count) }
            let text = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
            XCTAssertTrue(text.replacingOccurrences(of: "\n", with: "").contains(command), "Resize must preserve a command committed before its execution marker, echoedReturn=\(echoedReturn): \(text)")
            XCTAssertTrue(text.contains("command-result"))
            XCTAssertTrue(text.contains("next>"))
        }
    }

    func testEditingAfterResizeDoesNotMistakeBackspaceOrPartialEraseForFullRedraw() throws {
        for (edit, expected) in [("\u{8} \u{8}", "prompt> ab"),
                                 ("\u{1b}[DZ", "prompt> abZ"),
                                 ("\u{1b}[D\u{1b}[K", "prompt> ab")] {
            let engine = try XCTUnwrap(tc_terminal_new(80, 24))
            defer { tc_terminal_free(engine) }
            feed(engine, "\u{1b}]133;A;redraw=1\u{7}prompt> abc")
            tc_terminal_resize(engine, 40, 24)
            feed(engine, edit + "\u{1b}]133;C\u{7}\r\nresult")
            XCTAssertTrue(viewport(engine).contains(expected), viewport(engine))
            XCTAssertTrue(viewport(engine).contains("result"))
        }
    }

    func testZshResizeWithCursorInsidePendingInputAllowsFurtherInsertion() throws {
        try assertBashResizes(shell: "/bin/zsh", cursorBack: 20)
    }

    func testMultilineBashAndZshPromptsPreserveEarlierLinesDuringResize() throws {
        for shell in ["/bin/sh", "/bin/zsh"] {
            try assertBashResizes(shell: shell, prompt: "completed-prompt-line\nresize-fixture:/a/long/workspace/directory/for/readline> ")
        }
    }

    func testBashStartupInstallsPromptHooks() throws {
        let pane = try TerminalPane(cwd: "/private/tmp", shell: "/bin/sh")
        defer { pane.close() }
        pane.send(Data("if declare -F __fugue_prompt >/dev/null; then printf '\\nINTEGRATION:yes\\n'; else printf '\\nINTEGRATION:no\\n'; fi; printf 'FLAGS:%s MODE:%s\\n' \"$-\" \"${FUGUE_BASH_MODE-clean}\"\n".utf8))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.capture().contains("\nINTEGRATION:") }, object: pane)
        // A login shell reads the user's profile first; that can take seconds.
        wait(for: [ready], timeout: 90)
        XCTAssertTrue(pane.capture().contains("\nINTEGRATION:yes"), pane.capture())
    }

    func testSystemBashKeepsNativeLoginModeWithoutIneffectiveInjection() throws {
        let pane = try TerminalPane(cwd: "/private/tmp", shell: "/bin/bash")
        defer { pane.close() }
        pane.send(Data("printf '\\nNATIVE:%s:%s\\n' \"${FUGUE_BASH_MODE-unset}\" \"$(shopt -q login_shell && printf login)\"\n".utf8))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            pane.capture().contains("\nNATIVE:unset:login")
        }, object: pane)
        wait(for: [ready], timeout: 30)
    }

    func testMarkedReadlineRedrawKeepsPreviousPhysicalCursorRow() throws {
        let engine = try XCTUnwrap(tc_terminal_new(60, 24))
        defer { tc_terminal_free(engine) }
        let prompt = "resize-fixture:/a/long/workspace/directory/for/readline> "
        let pending = ": pending-input-0123456789"
        feed(engine, "completed-output\r\n\u{1b}]133;A;redraw=last;cl=line\u{7}" + prompt + pending)
        tc_terminal_resize(engine, 40, 24)
        // Captured Bash 3.2 SIGWINCH redraw, relative to its old two-row display.
        feed(engine, "\r\u{1b}[K\u{1b}[Aresize-fixture:/a/long/workspace/director\rry/for/readline> : pending-input-01234567\r789")
        XCTAssertEqual(viewport(engine).replacingOccurrences(of: "\n", with: ""),
                       "completed-output" + prompt + pending)
    }

    func testMarkedZshDisplayEraseAdmitsRedrawAfterRelativeCursorMoves() throws {
        let engine = try XCTUnwrap(tc_terminal_new(60, 24))
        defer { tc_terminal_free(engine) }
        let prompt = "resize-fixture:/a/long/workspace/directory/for/readline> "
        let pending = ": pending-input-0123456789"
        feed(engine, "\u{1b}]133;A;redraw=1;cl=line\u{7}" + prompt + pending)
        tc_terminal_resize(engine, 40, 24)
        // Captured ZLE redraw: move relative to its old grid, CR, ED below, A.
        feed(engine, "\u{1b}[A\r\r\u{1b}[0m\u{1b}[27m\u{1b}[24m\u{1b}[J" +
             "\u{1b}]133;A;redraw=1;cl=line\u{7}" + prompt + pending + "\u{1b}[K")
        XCTAssertEqual(viewport(engine).replacingOccurrences(of: "\n", with: ""), prompt + pending)
    }

    func testPromptResizeDoesNotClearUnmarkedOrCompletedProgramOutput() throws {
        for marked in [false, true] {
            let engine = try XCTUnwrap(tc_terminal_new(60, 24))
            defer { tc_terminal_free(engine) }
            let output = String(repeating: "output-only-", count: 20)
            let text = (marked ? "\u{1b}]133;A;redraw=last\u{7}prompt\r\n\u{1b}]133;C\u{7}" : "") + output
            let bytes = Array(text.utf8)
            tc_terminal_write(engine, bytes, bytes.count)
            for columns: UInt16 in [40, 20, 80, 30, 60] {
                tc_terminal_resize(engine, columns, 24)
                XCTAssertTrue(viewport(engine).replacingOccurrences(of: "\n", with: "").hasSuffix(output))
            }
        }
    }

    private func assertBashResizes(shell: String = "/bin/sh", rapid: Bool = false,
                                  history: Bool = false, cursorBack: Int = 0,
                                  manualIntegration: Bool = false,
                                  prompt: String = "resize-fixture:/a/long/workspace/directory/for/readline> ") throws {
        let pane = try TerminalPane(cwd: "/private/tmp", shell: shell)
        defer { pane.close() }
        if manualIntegration {
            var path = try XCTUnwrap(TerminalPane.shellIntegrationPath)
            if shell == "/bin/zsh" { path = String(path.dropLast(4)) + "zsh" }
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            pane.send(Data("source \(quoted)\n".utf8))
        }
        let visiblePrompt = prompt.replacingOccurrences(of: "\n", with: "")
        pane.send(Data("PS1='\(prompt)'; printf '\\033[3J\\033[2J\\033[H'\n".utf8))
        let promptReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.viewport(pane).trimmingCharacters(in: .whitespacesAndNewlines) ==
                prompt.trimmingCharacters(in: .whitespaces)
        }, object: pane)
        // The user's own zsh/bash configuration is sourced; on a loaded machine its
        // startup alone can take tens of seconds. The predicate returns as soon as it holds.
        wait(for: [promptReady], timeout: 90)
        XCTAssertEqual(self.viewport(pane).trimmingCharacters(in: .whitespacesAndNewlines),
                       prompt.trimmingCharacters(in: .whitespaces), pane.capture())
        if history {
            pane.send(Data("i=0; while [ $i -lt 90 ]; do printf 'history:%03d:completed-output-for-resizing\\n' $i; i=$((i+1)); done\n".utf8))
            let outputReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                pane.capture().contains("history:089:completed-output-for-resizing") &&
                    self.viewport(pane).trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(prompt.trimmingCharacters(in: .whitespaces))
            }, object: pane)
            wait(for: [outputReady], timeout: 30)
        }
        let pending = ": pending-input-0123456789"
        pane.send(Data(pending.utf8))
        let inputReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.viewport(pane).replacingOccurrences(of: "\n", with: "").contains(pending)
        }, object: pane)
        wait(for: [inputReady], timeout: 30)
        if cursorBack > 0 {
            pane.send(Data(String(repeating: "\u{1b}[D", count: cursorBack).utf8))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        // The shell redraws asynchronously after SIGWINCH; a user's zsh configuration
        // can take longer than a fixed delay under load. Wait for the redraw to settle
        // (or time out) before asserting, so a real reflow defect still fails.
        //
        // A resize that lands while the shell is still writing output laid out for the
        // previous width (ZLE's line-wrap fixups, a late erase) corrupts that redraw in any
        // terminal, so each resize also waits for the shell's output to go quiet first.
        func quiesce() {
            let deadline = Date().addingTimeInterval(20)
            var last = pane.capture() + "\(cursorRow() ?? -1)"
            var stableSince = Date()
            while Date() < deadline && Date().timeIntervalSince(stableSince) < 0.3 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                let now = pane.capture() + "\(cursorRow() ?? -1)"
                if now != last { last = now; stableSince = Date() }
            }
        }
        func settled(columns: UInt16, _ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(20)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            quiesce()
        }
        func redrawText() -> String {
            viewport(pane).replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .whitespaces)
        }
        func expectedCursorRow(_ columns: UInt16) throws -> Int {
            let lines = (prompt + pending).components(separatedBy: "\n")
            let priorRows = lines.dropLast().reduce(0) { $0 + max(1, ($1.utf8.count + Int(columns) - 1) / Int(columns)) }
            let lastCount = try XCTUnwrap(lines.last).utf8.count
            return priorRows + (lastCount - 1) / Int(columns)
        }
        func cursorRow() -> Int? {
            var cursor = TCCursor()
            return tc_terminal_cursor(pane.engine, &cursor) ? Int(cursor.row) : nil
        }
        if !rapid { quiesce() }
        for columns: UInt16 in [60, 40, 20, 40, 60, 80, 30, 80] {
            pane.resize(columns: columns, rows: 24)
            if rapid { continue }
            let row = try expectedCursorRow(columns)
            settled(columns: columns) {
                let text = redrawText()
                if history {
                    let captured = pane.capture().replacingOccurrences(of: "\n", with: "")
                    return text.hasSuffix(visiblePrompt + pending) &&
                        captured.components(separatedBy: "history:000:completed-output-for-resizing").count == 2 &&
                        captured.components(separatedBy: "history:089:completed-output-for-resizing").count == 2
                }
                return text == visiblePrompt + pending && (cursorBack > 0 || cursorRow() == row)
            }
            let text = redrawText()
            if history {
                XCTAssertTrue(text.hasSuffix(visiblePrompt + pending), "\(shell) redraw at \(columns) columns: \(text)")
                let captured = pane.capture().replacingOccurrences(of: "\n", with: "")
                for index in 0..<90 {
                    let marker = String(format: "history:%03d:completed-output-for-resizing", index)
                    XCTAssertEqual(captured.components(separatedBy: marker).count - 1, 1,
                                   "Completed output must remain exactly once at \(columns) columns")
                }
            } else { XCTAssertEqual(text, visiblePrompt + pending, "\(shell) redraw at \(columns) columns") }
            if !history && cursorBack == 0 {
                XCTAssertEqual(cursorRow(), row,
                               "\(shell) must not introduce blank rows or move the prompt during redraw at \(columns) columns")
            }
        }
        if rapid {
            settled(columns: 80) { redrawText() == visiblePrompt + pending }
            XCTAssertEqual(viewport(pane).replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .whitespaces), visiblePrompt + pending)
        }
        if cursorBack > 0 {
            pane.send(Data("INSERT".utf8))
            let position = pending.index(pending.endIndex, offsetBy: -cursorBack)
            let expected = visiblePrompt + pending[..<position] + "INSERT" + pending[position...]
            settled(columns: 80) { redrawText() == expected }
            XCTAssertEqual(viewport(pane).replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .whitespaces), expected)
        }
        pane.send(Data("\u{5}\u{15}exit\n".utf8))
        let exited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.exited != nil }, object: pane)
        wait(for: [exited], timeout: 30)
        XCTAssertEqual(pane.exited, 0)
    }
}
