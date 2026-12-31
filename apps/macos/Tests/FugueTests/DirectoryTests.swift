import AppKit
import Combine
import CTerminal
import Darwin
import XCTest
@testable import Fugue

final class DirectoryTests: XCTestCase {
    private enum DirectoryChange { case shell, foreground, pipeline }
    private var shellConfiguration: URL?
    private var originalZdotdir: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalZdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"]
        let original = originalZdotdir ?? FileManager.default.homeDirectoryForCurrentUser.path
        let configuration = FileManager.default.temporaryDirectory.appendingPathComponent("FugueShell-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true)
        shellConfiguration = configuration
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let source = "'" + (original + "/" + file).replacingOccurrences(of: "'", with: "'\\''") + "'"
            var wrapper = "if [[ -r \(source) ]]; then builtin source \(source); fi\n"
            if file == ".zshrc" || file == ".zlogin" {
                // Preserve real startup hooks, but never share or write the user's history.
                wrapper += "HISTFILE=\"$ZDOTDIR/$FUGUE_PANE.history\"\n"
            }
            try wrapper.write(to: configuration.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        // compinit keeps its cache in $ZDOTDIR; reuse the user's so each test shell does
        // not rebuild the completion dump from scratch (tens of seconds on a loaded machine).
        let dump = URL(fileURLWithPath: original).appendingPathComponent(".zcompdump")
        if FileManager.default.fileExists(atPath: dump.path) {
            try? FileManager.default.copyItem(at: dump, to: configuration.appendingPathComponent(".zcompdump"))
        }
        setenv("ZDOTDIR", configuration.path, 1)
    }

    override func tearDownWithError() throws {
        let drained = expectation(description: "Startup and shutdown finish before private login files are removed")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        if let originalZdotdir { setenv("ZDOTDIR", originalZdotdir, 1) }
        else { unsetenv("ZDOTDIR") }
        if let shellConfiguration { try? FileManager.default.removeItem(at: shellConfiguration) }
        shellConfiguration = nil
        try super.tearDownWithError()
    }

    private func directory() throws -> URL {
        let path = URL(fileURLWithPath: "/tmp").appendingPathComponent("FugueDirectory-" + UUID().uuidString)
            .appendingPathComponent("space ' \u{4e2d}\u{6587}", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let canonical = try XCTUnwrap(path.path.withCString { realpath($0, nil) })
        defer { free(canonical) }
        return URL(fileURLWithPath: String(cString: canonical))
    }

    private func removeDirectory(_ path: URL) {
        try? FileManager.default.removeItem(at: path.deletingLastPathComponent())
    }

    private func waitForShell(in pane: TerminalPane) {
        let marker = "SHELL_READY_" + UUID().uuidString
        let ready = expectation(description: "Source login shell finishes startup before dependent input")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        pane.send(Data("builtin printf '\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [ready], timeout: 60)
    }

    private func enter(_ directory: URL, in pane: TerminalPane, mode: DirectoryChange = .shell) throws {
        let marker = "CWD_READY_" + UUID().uuidString
        let ready = expectation(description: "Real shell changes directory without OSC 7")
        var reported = false
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in
            reported = true
            ready.fulfill()
        }
        defer { observation.cancel() }
        let quoted = "'" + directory.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // Keep synchronization in the shell: external printf creates a short-lived foreground group.
        // zsh's `command cd` also invokes an external utility instead of changing this shell.
        let command = "builtin cd \(quoted) && builtin printf '\\033]2;\(marker)\\007'"
        let input: String
        switch mode {
        case .shell: input = command + "\n"
        case .foreground: input = "(\(command); /bin/sleep 10)\n"
        case .pipeline:
            input = "/usr/bin/true | (builtin cd \(quoted); /bin/cat >/dev/null; /bin/sleep 0.05; builtin printf '\\033]2;\(marker)\\007'; /bin/sleep 10)\n"
        }
        pane.send(Data(input.utf8))
        // Default-shell fixtures include the user's login startup, which runs concurrently for splits.
        wait(for: [ready], timeout: 60)
        XCTAssertTrue(reported, pane.capture())
        // Model the interval before the 500 ms metadata poll publishes the new directory.
        pane.cwd = "/tmp"
    }

    private func assertChildDirectory(_ pane: TerminalPane, equals directory: URL) {
        let marker = "PWD_VERIFIED_" + UUID().uuidString
        let finished = expectation(description: "New child reports its actual kernel directory")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in finished.fulfill() }
        defer { observation.cancel() }
        pane.send(Data("builtin printf '\\nPWD_BEGIN\\n'; builtin pwd -P | /usr/bin/od -An -tx1; builtin printf '\\nPWD_DONE\\n\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [finished], timeout: 60)
        let output = (pane.capture().components(separatedBy: "PWD_BEGIN\n").last ?? "")
            .components(separatedBy: "PWD_DONE").first ?? ""
        let expected = Data((directory.path + "\n").utf8)
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testNewTabInheritsActualDirectoryBeforeMetadataPoll() throws {
        _ = NSApplication.shared
        let directory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(directory) }
        let source = try XCTUnwrap(model.focusedPane)
        try enter(directory, in: source)
        model.newTab()
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertNotEqual(added.id, source.id)
        XCTAssertEqual(added.cwd, directory.path, "New Tab must not inherit a stale cached directory")
        assertChildDirectory(added, equals: directory)
    }

    func testSplitUsesSpecifiedSourceDirectoryRatherThanFocusedPaneOrCache() throws {
        _ = NSApplication.shared
        let directory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(directory) }
        let source = try XCTUnwrap(model.focusedPane)
        waitForShell(in: source)
        model.split(.rows)
        let other = try XCTUnwrap(model.focusedPane)
        try enter(directory, in: source)
        XCTAssertEqual(model.focusedPane?.id, other.id)
        model.split(.columns, pane: source.id)
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertNotEqual(added.id, source.id)
        XCTAssertNotEqual(added.id, other.id)
        XCTAssertEqual(added.cwd, directory.path, "Pane controls must resolve the clicked source, not the currently focused pane")
        assertChildDirectory(added, equals: directory)
    }

    func testRunningCommandKeepsTheShellDirectoryInTheTitle() throws {
        // The reference app shows "rm ~/repos" while `rm -r` walks the tree; the path does not follow the command.
        let directory = try directory()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close(); removeDirectory(directory) }
        waitForShell(in: pane)
        let shellDirectory = pane.currentDirectory()
        let marker = "JOB_READY_" + UUID().uuidString
        let ready = expectation(description: "Foreground command changed its own directory")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        let quoted = "'" + directory.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        pane.send(Data("/bin/sh -c \"cd \(quoted) && printf '\\033]2;\(marker)\\007' && /bin/sleep 10\"\n".utf8))
        wait(for: [ready], timeout: 60)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertEqual(pane.cwd, shellDirectory)
        XCTAssertEqual(pane.currentDirectory(), directory.path, "a new pane still starts where the command is")
        XCTAssertEqual(pane.cwd, shellDirectory)
    }
    func testSubshellKeepsTheShellDirectoryInTheTitle() throws {
        // `(cd dir; sleep)` is a fork of the interactive shell, not a shell the user is typing into.
        let directory = try directory()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/zsh")
        defer { pane.close(); removeDirectory(directory) }
        waitForShell(in: pane)
        let shellDirectory = pane.currentDirectory()
        let marker = "SUBSHELL_READY_" + UUID().uuidString
        let ready = expectation(description: "Subshell changed its own directory")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        let quoted = "'" + directory.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // The trailing builtin keeps zsh from exec'ing sleep in place of the subshell.
        pane.send(Data("(builtin cd \(quoted); builtin printf '\\033]2;\(marker)\\007'; /bin/sleep 10; builtin true)\n".utf8))
        wait(for: [ready], timeout: 60)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertEqual(pane.cwd, shellDirectory)
        XCTAssertEqual(pane.currentDirectory(), directory.path)
        XCTAssertEqual(pane.cwd, shellDirectory)
    }
    func testNewTabInheritsForegroundJobDirectoryWithoutChangingParentShellDirectory() throws {
        _ = NSApplication.shared
        let directory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(directory) }
        let source = try XCTUnwrap(model.focusedPane)
        try enter(directory, in: source, mode: .foreground)
        model.newTab()
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(added.cwd, directory.path, "A foreground program can have a different directory from its parent shell")
        assertChildDirectory(added, equals: directory)
    }

    func testExplicitNewTabDirectoryOverridesFocusedProcessDirectory() throws {
        _ = NSApplication.shared
        let sourceDirectory = try directory()
        let explicitDirectory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(sourceDirectory); removeDirectory(explicitDirectory) }
        let source = try XCTUnwrap(model.focusedPane)
        try enter(sourceDirectory, in: source)
        model.newTab(cwd: explicitDirectory.path)
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(added.cwd, explicitDirectory.path)
        assertChildDirectory(added, equals: explicitDirectory)
    }

    func testSplitRejectsSourceFromInactiveTabWithoutCreatingPane() throws {
        _ = NSApplication.shared
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let inactive = try XCTUnwrap(model.focusedPane)
        model.newTab(cwd: "/tmp")
        let active = try XCTUnwrap(model.focusedPane)
        let layout = model.currentTab?.layout
        let count = model.panes.count
        model.split(.columns, pane: inactive.id)
        XCTAssertEqual(model.panes.count, count, "A stale pane control must not create an invisible PTY")
        XCTAssertEqual(model.currentTab?.layout, layout)
        XCTAssertEqual(model.focusedPane?.id, active.id)
    }

    func testDirectoryRefreshKeepsTitleAndDoesNotPublishUnchangedOrClosedState() throws {
        let directory = try directory()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh", deferredStartup: true)
        defer { pane.close(); removeDirectory(directory) }
        try enter(directory, in: pane)
        pane.title = "keep explicit title"
        var changes = 0
        let observation = pane.$cwd.dropFirst().sink { _ in changes += 1 }
        defer { observation.cancel() }
        for _ in 0..<4 { XCTAssertEqual(pane.currentDirectory(), directory.path) }
        XCTAssertEqual(pane.title, "keep explicit title")
        XCTAssertEqual(changes, 1)
        pane.close()
        XCTAssertEqual(pane.currentDirectory(), directory.path)
        XCTAssertEqual(changes, 1, "A closed pane must retain its last known directory without publishing")
    }

    func testNewTabFromExitedShellUsesLastKnownDirectory() throws {
        _ = NSApplication.shared
        let directory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(directory) }
        let source = try XCTUnwrap(model.focusedPane)
        try enter(directory, in: source)
        XCTAssertEqual(source.currentDirectory(), directory.path)
        source.send(Data("exit\n".utf8))
        let exited = expectation(description: "Shell exits before New Tab")
        let timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if source.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { timer.invalidate() }
        wait(for: [exited], timeout: 5)
        XCTAssertFalse(source.acceptsInput)
        model.newTab()
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(added.cwd, directory.path)
        assertChildDirectory(added, equals: directory)
    }

    func testNewTabInheritsSurvivingForegroundPipelineDirectory() throws {
        _ = NSApplication.shared
        let directory = try directory()
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll(); removeDirectory(directory) }
        let source = try XCTUnwrap(model.focusedPane)
        // Exercise a running pipeline, independently of concurrent login startup.
        waitForShell(in: source)
        try enter(directory, in: source, mode: .pipeline)
        model.newTab()
        let added = try XCTUnwrap(model.focusedPane)
        XCTAssertEqual(added.cwd, directory.path, "An exited pipeline leader must not hide the active program's directory")
        assertChildDirectory(added, equals: directory)
    }

    func testNativeMetadataClearsFailedOutputsAndSupportsSmallOrOmittedBuffers() {
        var name = [CChar](repeating: 99, count: 8)
        var path = [CChar](repeating: 99, count: 2)
        XCTAssertLessThanOrEqual(tc_process_info(-1, -1, &name, name.count, &path, path.count), 0)
        XCTAssertEqual(name[0], 0)
        XCTAssertEqual(path[0], 0)
        XCTAssertGreaterThan(tc_process_info(-1, getpid(), &name, name.count, &path, path.count), 0)
        XCTAssertTrue(name.contains(0), "Truncated process names must remain NUL-terminated")
        XCTAssertEqual(path, [47, 0], "A two-byte directory buffer must contain a terminated root prefix")
        XCTAssertGreaterThan(tc_process_info(-1, getpid(), nil, 0, nil, 0), 0)
    }

    func testZshFixtureUsesPanePrivateHistory() throws {
        let configuration = try XCTUnwrap(shellConfiguration)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/zsh", deferredStartup: true)
        defer { pane.close() }
        let marker = "HISTORY_READY_" + UUID().uuidString
        let ready = expectation(description: "Real zsh reports its fixture history path")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        pane.send(Data("builtin printf '\\nHISTORY_BEGIN\\n%s\\nHISTORY_END\\n\\033]2;\(marker)\\007' \"$HISTFILE\"\n".utf8))
        wait(for: [ready], timeout: 60)
        let path = (pane.capture().components(separatedBy: "HISTORY_BEGIN\n").last ?? "")
            .components(separatedBy: "\nHISTORY_END").first ?? ""
        XCTAssertEqual(path, configuration.path + "/" + pane.id.uuidString + ".history")
    }
}
