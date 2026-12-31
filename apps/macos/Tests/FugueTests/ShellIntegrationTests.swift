import AppKit
import Combine
import Darwin
import XCTest
@testable import Fugue

final class ShellIntegrationTests: XCTestCase {
    private func withEnvironment(_ values: [String: String], run: () throws -> Void) rethrows {
        let previous = ProcessInfo.processInfo.environment
        for (key, value) in values { setenv(key, value, 1) }
        defer {
            for key in values.keys {
                if let value = previous[key] { setenv(key, value, 1) }
                else { unsetenv(key) }
            }
        }
        try run()
    }

    private func verify(_ pane: TerminalPane, command: String, expected: [String]) {
        let title = "SHELL_VERIFIED_" + UUID().uuidString
        let ready = expectation(description: "Shell finishes the verification command")
        let observation = pane.$reportedTitle.filter { $0 == title }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        pane.send(Data((command + "; builtin printf '\\033]2;\(title)\\007'\n").utf8))
        wait(for: [ready], timeout: 10)
        for text in expected { XCTAssertTrue(pane.capture().contains(text), pane.capture()) }
    }

    func testZshKeepsOriginalStartupLookupHooksAndEnvironment() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueZshHooks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let variable = "user_" + file.dropFirst()
            var script = "\(variable)=$(( ${\(variable):-0} + 1 ))\n"
            if file == ".zshrc" {
                script += "PS1='configured> '; HISTFILE=/dev/null\nprecmd() { user_status=$?; return $user_status; }\npreexec() { user_preexec=called; }\n"
            }
            try script.write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        try withEnvironment(["ZDOTDIR": directory.path, "ENV": "user-env-preserved", "HISTFILE": "/dev/null"]) {
            let pane = try TerminalPane(cwd: "/private/tmp", shell: "/bin/zsh")
            defer { pane.close() }
            pane.send(Data("false\n".utf8))
            verify(pane, command: "printf '\\nSTARTUP:%s:%s:%s:%s STATUS:%s PREEXEC:%s HOOK:%s ENV:%s\\n' \"$user_zshenv\" \"$user_zprofile\" \"$user_zshrc\" \"$user_zlogin\" \"$user_status\" \"$user_preexec\" \"${+functions[__fugue_zsh_prompt]}\" \"$ENV\"; printf 'ZDOTDIR:%s\\n' \"$ZDOTDIR\"",
                   expected: ["\nSTARTUP:1:1:1:1 STATUS:1 PREEXEC:called HOOK:1 ENV:user-env-preserved", "ZDOTDIR:" + directory.path])
        }
    }

    func testShKeepsOriginalENVAndPromptCommandExitStatus() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueBashHooks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let startup = directory.appendingPathComponent("user-env.sh")
        try "user_env_count=$(( ${user_env_count:-0} + 1 )); PS1='configured> '; PROMPT_COMMAND='user_status=$?'\n"
            .write(to: startup, atomically: true, encoding: .utf8)
        try withEnvironment(["ENV": startup.path, "HISTFILE": "/dev/null"]) {
            let pane = try TerminalPane(cwd: "/private/tmp", shell: "/bin/sh")
            defer { pane.close() }
            pane.send(Data("false\n".utf8))
            verify(pane, command: "printf '\\nUSER_ENV:%s STATUS:%s ENV:%s\\n' \"$user_env_count\" \"$user_status\" \"$ENV\"",
                   expected: ["\nUSER_ENV:1 STATUS:1 ENV:" + startup.path])
        }
    }
}
