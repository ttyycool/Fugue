import CTerminal
import Foundation
import XCTest
@testable import Fugue

/// Writes UTF-8 text into a raw `CTerminal` engine.
func feed(_ terminal: OpaquePointer, _ text: String) {
    let bytes = Array(text.utf8)
    tc_terminal_write(terminal, bytes, bytes.count)
}

/// Writes UTF-8 text into a `TerminalPane`'s underlying VT engine.
func feed(_ pane: TerminalPane, _ text: String) {
    feed(pane.engine, text)
}

/// Writes UTF-8 text into a `TerminalView`'s underlying VT engine.
func feed(_ view: TerminalView, _ text: String) {
    feed(view.pane.engine, text)
}

/// Pumps `RunLoop.main` at `pollInterval` increments until `condition()` returns `true`
/// or `timeout` elapses, returning whether the condition was satisfied.
@discardableResult
func pollUntil(
    timeout: TimeInterval = 3,
    pollInterval: TimeInterval = 0.01,
    _ condition: () -> Bool
) -> Bool {
    if condition() { return true }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(pollInterval))
        if condition() { return true }
    }
    return condition()
}

/// Pumps `RunLoop.main` at `pollInterval` increments until `condition()` returns `true`
/// or `timeout` elapses, failing the test if the condition is still `false` at the deadline.
func waitUntil(
    _ description: String? = nil,
    timeout: TimeInterval = 6,
    pollInterval: TimeInterval = 0.01,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
) {
    let satisfied = pollUntil(timeout: timeout, pollInterval: pollInterval, condition)
    if let description {
        XCTAssertTrue(satisfied, "Timed out waiting for: \(description)", file: file, line: line)
    } else {
        XCTAssertTrue(satisfied, file: file, line: line)
    }
}

extension UserDefaults {
    /// Empties a test's defaults suite. Its file lives in `TestDefaults.directory`, which is deleted
    /// when the test process exits.
    func removeTestSuite(named suiteName: String) {
        removePersistentDomain(forName: suiteName)
    }
}

extension TerminalLaunchCommand {
    private static let testAgentLock = NSLock()
    private static var testAgentDirectory: URL?

    /// A process Fugue takes for the coding agent `name` (`claude`, `codex`, `agy`, `cursor-agent`…),
    /// for tests that need a pane running one. Fugue judges a pane by its foreground process, never by
    /// its title or label, so setting `pane.title` does not make an agent pane. This starts an inert
    /// system tool (`wait4path` on a path that never appears: no output, no input read) through a link
    /// named after the agent, which is how an agent launched through a link looks: the kernel names
    /// the file it runs and argv[0] carries the agent's name.
    static func testAgent(_ name: String = "claude") -> TerminalLaunchCommand {
        testAgentLock.lock()
        defer { testAgentLock.unlock() }
        let fileManager = FileManager.default
        let directory = testAgentDirectory ?? fileManager.temporaryDirectory
            .appendingPathComponent("fugue-test-agents-\(getpid())", isDirectory: true)
        testAgentDirectory = directory
        let link = directory.appendingPathComponent(name)
        if (try? fileManager.destinationOfSymbolicLink(atPath: link.path)) == nil {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/wait4path")
        }
        return TerminalLaunchCommand(arguments: [link.path, "/var/empty/fugue-test-agent-never-appears"])
    }
}

/// `command` as a stand-in agent's on a real fugue-server: started reading its input raw (no line
/// editing, no echo), as an agent's terminal UI does, and keeping its name and arguments. The
/// server names a tab's agent only once its program has; one that only prints (`codex update`)
/// is none.
func rawInputCommand(_ command: [String]) -> [String] {
    ["/bin/sh", "-c", "stty -icanon -echo; exec \"$0\" \"$@\""] + command
}

/// Waits until `pane`'s process is running. A new tab starts its process a moment after it opens,
/// and until then the pane has no foreground program for Fugue to judge.
@MainActor
func waitForProcess(in pane: TerminalPane, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = Date().addingTimeInterval(5)
    while pane.controlMetrics.pid <= 0, Date() < deadline {
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    guard pane.controlMetrics.pid > 0 else {
        // Stop the test here: what follows reads state the missing process would have produced, and
        // indexing into it crashed the whole run on a machine where the process could not start.
        let screen = pane.capture().trimmingCharacters(in: .whitespacesAndNewlines)
        let launcher = TerminalPane.ptyBootstrapExecutable ?? "none"
        XCTFail("The pane's process never started (launcher: \(launcher); screen: \(screen.suffix(300)))", file: file, line: line)
        throw PaneProcessNeverStarted()
    }
    _ = pane.liveForegroundProcessAndDirectoryForCapture()
}

struct PaneProcessNeverStarted: Error {}

/// Parses a file-backed launch command ending in `"$(/bin/cat '<posix-single-quoted-path>')"`
/// and reads the prompt file's UTF-8 contents for test verification.
func extractLaunchPromptFile(
    from command: String,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> (prefix: String, path: String, contents: String) {
    let marker = "\"$(/bin/cat '"
    guard let markerRange = command.range(of: marker),
          command.hasSuffix("')\"") else {
        XCTFail("Expected file-backed launch command using $(/bin/cat '...'), got: \(command)", file: file, line: line)
        throw NSError(domain: "LaunchPromptTest", code: 1)
    }
    let prefix = String(command[..<markerRange.lowerBound]).trimmingCharacters(in: .whitespaces)
    let quotedStart = markerRange.upperBound
    let quotedEnd = command.index(command.endIndex, offsetBy: -3)
    let escapedPath = String(command[quotedStart..<quotedEnd])
    let path = escapedPath.replacingOccurrences(of: "'\\''", with: "'")
    let contents = try String(contentsOfFile: path, encoding: .utf8)
    return (prefix, path, contents)
}
