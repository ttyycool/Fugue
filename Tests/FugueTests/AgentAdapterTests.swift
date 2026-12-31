import Foundation
import FugueCodingAgents
import SQLite3
import XCTest
@testable import Fugue

/// `CodingAgent` identity and the per-agent adapters behind Feishu, relay and session tracking.
final class AgentAdapterTests: XCTestCase {
    func testProgramDetection() {
        XCTAssertEqual(CodingAgent.detect(programName: "claude"), .claude)
        XCTAssertEqual(CodingAgent.detect(programName: "/opt/homebrew/bin/codex"), .codex)
        XCTAssertEqual(CodingAgent.detect(programName: "trae-cli"), .traex)
        XCTAssertEqual(CodingAgent.detect(programName: "agy"), .agy)
        XCTAssertEqual(CodingAgent.detect(programName: "cursor-agent"), .cursor)
        XCTAssertNil(CodingAgent.detect(programName: "opencode"), "no longer supported")
        XCTAssertNil(CodingAgent.detect(programName: "pi"), "no longer supported")
        XCTAssertNil(CodingAgent.detect(programName: "zsh"))
        XCTAssertNil(CodingAgent.detect(programName: "node"))
        XCTAssertNil(CodingAgent.detect(programName: "cursor"), "the Cursor editor is not its CLI")
    }

    /// The command name is cut out of the string. Resolving it with `URL(fileURLWithPath:)` asked
    /// the system for the working directory each time (it runs on the main thread every frame of
    /// an agent's TUI), and an empty name came back as that directory's name.
    func testProgramNameIsCutFromTheStringWithoutTheWorkingDirectory() {
        XCTAssertEqual(CodingAgent.normalizedProgramName(""), "")
        XCTAssertEqual(CodingAgent.normalizedProgramName("   "), "")
        XCTAssertEqual(CodingAgent.normalizedProgramName("claude"), "claude")
        XCTAssertEqual(CodingAgent.normalizedProgramName("/opt/homebrew/bin/Codex --resume"), "codex")
        XCTAssertEqual(CodingAgent.normalizedProgramName("-zsh"), "zsh")
        XCTAssertEqual(CodingAgent.normalizedProgramName("/usr/bin/python3.12 x.py"), "python")
        XCTAssertEqual(CodingAgent.normalizedProgramName("tools/agent/"), "agent")
    }

    func testTextDetection() {
        XCTAssertEqual(CodingAgent.detect(text: "Claude Code"), .claude)
        XCTAssertEqual(CodingAgent.detect(text: "TRAE CLI · repo"), .traex)
        XCTAssertEqual(CodingAgent.detect(text: "Antigravity"), .agy)
        XCTAssertEqual(CodingAgent.detect(text: "Cursor"), .cursor)
        XCTAssertNil(CodingAgent.detect(text: "build"))
    }

    func testPersistedEnumsMapToTheAgent() {
        for agent in CodingAgent.allCases {
            XCTAssertEqual(AgentRelayHarness(agent: agent).agent, agent)
            XCTAssertEqual(FeishuLauncherAgent(agent: agent)?.agent, agent)
        }
        XCTAssertEqual(FeishuLauncherAgent.antigravity.agent, .agy)
    }

    func testIdentityKeyNamesAgentAndSession() {
        let location = AgentSessionLocation(agent: .agy, sessionID: "conv-1", url: URL(fileURLWithPath: "/tmp/x.jsonl"))
        XCTAssertEqual(location.identityKey, "agy:conv-1")
    }

    func testAPlainShellHasNoRecord() {
        XCTAssertNil(AgentRegistry.locateSession(programName: "zsh", pid: 1, foregroundGroup: 0, homeDirectory: URL(fileURLWithPath: "/tmp/none")))
    }

    func testCodexRolloutCacheBoundsPositiveAndNegativeEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-rollout-cap-" + UUID().uuidString, isDirectory: true)
        let dayDir = root.appendingPathComponent("sessions/2026/11/20", isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            CodexAgentAdapter.clearRolloutCache()
        }

        let previousTTL = CodexAgentAdapter.negativeRolloutCacheTTL
        CodexAgentAdapter.negativeRolloutCacheTTL = 0.05
        defer { CodexAgentAdapter.negativeRolloutCacheTTL = previousTTL }
        CodexAgentAdapter.clearRolloutCache()

        // Positive cache stays capped at rolloutCacheLimit.
        for i in 0..<280 {
            let threadID = "thread-\(i)"
            let file = dayDir.appendingPathComponent("rollout-2026-\(threadID).jsonl")
            try "{}".write(to: file, atomically: true, encoding: .utf8)
            let found = CodexAgentAdapter.rollout(threadID: threadID, dataDirectory: root)
            XCTAssertEqual(found?.lastPathComponent, file.lastPathComponent)
        }
        XCTAssertLessThanOrEqual(CodexAgentAdapter.cachedRolloutCount, CodexAgentAdapter.rolloutCacheLimit)
        XCTAssertEqual(CodexAgentAdapter.cachedRolloutCount, CodexAgentAdapter.rolloutCacheLimit)

        // Negative cache stays capped and expires after TTL so newly created files are discovered.
        for i in 0..<280 {
            XCTAssertNil(CodexAgentAdapter.rollout(threadID: "missing-\(i)", dataDirectory: root))
        }
        XCTAssertLessThanOrEqual(CodexAgentAdapter.cachedNegativeRolloutCount, CodexAgentAdapter.rolloutCacheLimit)

        let delayedThread = "delayed-thread"
        XCTAssertNil(CodexAgentAdapter.rollout(threadID: delayedThread, dataDirectory: root))
        let delayedFile = dayDir.appendingPathComponent("rollout-2026-\(delayedThread).jsonl")
        try "{}".write(to: delayedFile, atomically: true, encoding: .utf8)
        XCTAssertNil(CodexAgentAdapter.rollout(threadID: delayedThread, dataDirectory: root), "negative lookup should be served from short TTL cache")
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertEqual(CodexAgentAdapter.rollout(threadID: delayedThread, dataDirectory: root)?.lastPathComponent, delayedFile.lastPathComponent)

        // Miss -> hit -> miss cycles must keep missOrder aligned with misses without premature eviction.
        try FileManager.default.removeItem(at: delayedFile)
        XCTAssertNil(CodexAgentAdapter.rollout(threadID: delayedThread, dataDirectory: root))
        XCTAssertLessThanOrEqual(CodexAgentAdapter.cachedNegativeRolloutCount, CodexAgentAdapter.rolloutCacheLimit)
    }

    func testUnifiedCodingAgentCodableCompatibilityAndDriftFixes() throws {
        // Legacy raw aliases decode cleanly into canonical CodingAgent cases and re-encode canonically.
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        XCTAssertEqual(try decoder.decode(CodingAgent.self, from: Data(#""antigravity""#.utf8)), .agy)
        XCTAssertEqual(try decoder.decode(CodingAgent.self, from: Data(#""cursor-agent""#.utf8)), .cursor)
        XCTAssertEqual(try decoder.decode(CodingAgent.self, from: Data(#""trae""#.utf8)), .traex)
        XCTAssertEqual(try decoder.decode(CodingAgent.self, from: Data(#""trae-cli""#.utf8)), .traex)
        XCTAssertEqual(String(decoding: try encoder.encode(CodingAgent.agy), as: UTF8.self), #""agy""#)
        XCTAssertEqual(String(decoding: try encoder.encode(CodingAgent.cursor), as: UTF8.self), #""cursor""#)

        // Drift bug #4: displayName prefix matching includes cursor / cursor-agent.
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "cursor"), "Cursor")
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "cursor-agent"), "Cursor")
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "antigravity"), "Antigravity")

        // Drift bug #5: shell launch token stripping includes `cursor-agent`.
        XCTAssertTrue(CodingAgent.allShellLaunchTokens.contains("cursor-agent"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("cursor-agent --model sonnet"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("~/repo $ cursor-agent"))
    }

    func testClaudeAdapterRespectsClaudeConfigDirEnvironment() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-config-dir-" + UUID().uuidString, isDirectory: true)
        let customConfig = root.appendingPathComponent("custom-claude", isDirectory: true)
        let emptyHome = root.appendingPathComponent("home", isDirectory: true)
        let workspaceDir = root.appendingPathComponent("my_repo", isDirectory: true)
        try FileManager.default.createDirectory(at: customConfig.appendingPathComponent("sessions", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pid = getpid()
        let sessionID = "sess-custom-config-1"
        let projectDirs = ClaudeAgentAdapter.projectDirectories(cwd: workspaceDir.path, configDirectory: customConfig)
        let projectDir = try XCTUnwrap(projectDirs.first)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let transcriptURL = projectDir.appendingPathComponent("\(sessionID).jsonl")
        try #"{"type":"user","message":{"content":"hello"}}"# .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let sessionReg: [String: Any] = ["sessionId": sessionID, "cwd": workspaceDir.path]
        let regData = try JSONSerialization.data(withJSONObject: sessionReg)
        try regData.write(to: customConfig.appendingPathComponent("sessions/\(pid).json"))

        // The process's own environment cannot be read: the app's CLAUDE_CONFIG_DIR is used.
        let customAdapter = ClaudeAgentAdapter(environment: ["CLAUDE_CONFIG_DIR": customConfig.path], processEnvironment: { _ in nil })
        let located = try XCTUnwrap(customAdapter.locateSession(pid: pid, foregroundGroup: 0, homeDirectory: emptyHome))
        XCTAssertEqual(located.agent, .claude)
        XCTAssertEqual(located.sessionID, sessionID)
        XCTAssertEqual(located.url.standardizedFileURL, transcriptURL.standardizedFileURL)

        // Without CLAUDE_CONFIG_DIR, the empty home directory does not find the custom-located session.
        let defaultAdapter = ClaudeAgentAdapter(environment: [:], processEnvironment: { _ in nil })
        XCTAssertNil(defaultAdapter.locateSession(pid: pid, foregroundGroup: 0, homeDirectory: emptyHome))
    }

    /// A Claude Code started with its own config folder (`CLAUDE_CONFIG_DIR=… claude`, a wrapper)
    /// registers and logs there: it is found there by its own environment, whatever the app's is.
    /// A registration for its pid under `~/.claude` is another, ended process's and never names it.
    func testClaudeAdapterFindsTheSessionInTheProcessOwnConfigDir() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-own-config-" + UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let custom = root.appendingPathComponent("claude work", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pid = getpid()

        func register(_ sessionID: String, in configDir: URL) throws -> URL {
            let sessions = configDir.appendingPathComponent("sessions", isDirectory: true)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["sessionId": sessionID, "cwd": workspace.path])
                .write(to: sessions.appendingPathComponent("\(pid).json"))
            let project = try XCTUnwrap(ClaudeAgentAdapter.projectDirectories(cwd: workspace.path, configDirectory: configDir).first)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let log = project.appendingPathComponent("\(sessionID).jsonl")
            try #"{"type":"user","message":{"content":"hello"}}"#.write(to: log, atomically: true, encoding: .utf8)
            return log
        }
        let own = try register("own-session", in: custom)
        let other = try register("other-session", in: home.appendingPathComponent(".claude", isDirectory: true))

        let customPath = custom.path
        let adapter = ClaudeAgentAdapter(environment: [:], processEnvironment: { candidate in
            candidate == pid ? ["CLAUDE_CONFIG_DIR": customPath] : [:]
        })
        let located = try XCTUnwrap(adapter.locateSession(pid: pid, foregroundGroup: 0, homeDirectory: home))
        XCTAssertEqual(located.sessionID, "own-session")
        XCTAssertEqual(located.url.standardizedFileURL, own.standardizedFileURL)

        // Without CLAUDE_CONFIG_DIR of its own, the process's folder is `~/.claude`.
        let plain = ClaudeAgentAdapter(environment: ["CLAUDE_CONFIG_DIR": customPath], processEnvironment: { _ in [:] })
        XCTAssertEqual(plain.locateSession(pid: pid, foregroundGroup: 0, homeDirectory: home)?.url.standardizedFileURL,
                       other.standardizedFileURL)

        // Not registered (yet) in its own folder: nothing, not the registration under `~/.claude`.
        try FileManager.default.removeItem(at: custom.appendingPathComponent("sessions/\(pid).json"))
        XCTAssertNil(adapter.locateSession(pid: pid, foregroundGroup: 0, homeDirectory: home))
    }

    /// The same with a real process: its `CLAUDE_CONFIG_DIR` is read from its environment.
    func testClaudeAdapterReadsALiveProcessOwnConfigDir() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("needs /usr/bin/python3")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-live-config-" + UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let custom = root.appendingPathComponent("claude work", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/sessions"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Not Apple's `/bin/sleep`: macOS withholds the environment of its own binaries, not of
        // Xcode's Python (nor of Claude Code).
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import time; print('ready', flush=True); time.sleep(30)"]
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_CONFIG_DIR"] = custom.path
        child.environment = environment
        child.standardOutput = pipe
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        _ = try pipe.fileHandleForReading.read(upToCount: 6)
        let pid = child.processIdentifier
        XCTAssertEqual(ProcessEnvironment.read(pid: pid)?["CLAUDE_CONFIG_DIR"], custom.path)

        let sessions = custom.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": "live-session", "cwd": workspace.path])
            .write(to: sessions.appendingPathComponent("\(pid).json"))
        let project = try XCTUnwrap(ClaudeAgentAdapter.projectDirectories(cwd: workspace.path, configDirectory: custom).first)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try #"{"type":"user","message":{"content":"hi"}}"#
            .write(to: project.appendingPathComponent("live-session.jsonl"), atomically: true, encoding: .utf8)

        let located = ClaudeAgentAdapter(environment: [:]).locateSession(pid: pid, foregroundGroup: 0, homeDirectory: home)
        XCTAssertEqual(located?.sessionID, "live-session")
    }

    func testProcessEnvironmentIsReadAfterTheArgumentsOfProcargs2() {
        func buffer(argc: Int32, _ strings: String) -> [UInt8] {
            withUnsafeBytes(of: argc) { Array($0) } + Array(strings.utf8)
        }
        let full = buffer(argc: 2, "/opt/claude/2.1.339\0\0\0claude\0CLAUDE_CONFIG_DIR=/arg\0HOME=/Users/u\0CLAUDE_CONFIG_DIR=/Users/u/.claude-work\0CLAUDE_CONFIG_DIR=/later\0\0\0executable_path=/x\0")
        XCTAssertEqual(ProcessEnvironment.parse(procargs2: full),
                       ["HOME": "/Users/u", "CLAUDE_CONFIG_DIR": "/Users/u/.claude-work"])
        // Apple's platform binaries: nothing after the arguments, so the environment is unknown.
        XCTAssertNil(ProcessEnvironment.parse(procargs2: buffer(argc: 2, "/bin/zsh\0\0-zsh\0-l\0")))
        XCTAssertNil(ProcessEnvironment.parse(procargs2: [1, 0]))
    }

    /// A Claude Code started by a launcher of its own is reopened only by hand. Account, backend and
    /// config variables are not judged here (the server compares them with the login shell, so an
    /// `ANTHROPIC_API_KEY` from the user's profile no longer counts).
    func testClaudeStartedByALauncherOfItsOwn() {
        let binary = "/Users/u/.local/share/claude/versions/2.1.339"
        let cli = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        func own(_ execPath: String, _ argv: [String]) -> Bool {
            CodingAgent.claude.startedByOwnLauncher(execPath: execPath, argv: argv)
        }
        // Launchers of its own.
        XCTAssertTrue(own(binary, ["claude-work", "--model", "opus"]))
        XCTAssertTrue(own(binary, ["/usr/local/bin/claude-relay"]))
        XCTAssertTrue(own(binary, ["claude-code"]))
        // Started the usual way: by name, by an interpreter or shell, or as the versioned binary.
        XCTAssertFalse(own(binary, ["claude", "--resume", "123e4567-e89b-42d3-a456-426614174000"]))
        XCTAssertFalse(own(binary, ["-claude"]))
        XCTAssertFalse(own(binary, [binary, "--model", "opus"]))
        XCTAssertFalse(own("/opt/homebrew/bin/node", ["node", "--no-warnings", cli]))
        XCTAssertFalse(own("/opt/homebrew/bin/bun", ["bun", cli]))
        XCTAssertFalse(own("/bin/sh", ["/bin/sh", "/Users/u/.local/bin/claude"]))
        XCTAssertFalse(own(binary, ["python3.12", "-u"]))
        XCTAssertFalse(own(binary, ["env"]))
        // Not Claude Code's process, or another agent: never.
        XCTAssertFalse(own("/opt/homebrew/bin/node", ["node", "/Users/u/mcp/server.js"]))
        XCTAssertFalse(CodingAgent.codex.startedByOwnLauncher(execPath: "/opt/homebrew/bin/codex", argv: ["codex-work"]))
    }

    func testClaudeAdapterLocatesSessionRegisteredByForegroundGroupChildProcess() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-pgrp-child-" + UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let sessionsDir = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        let workspaceDir = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Spawn a parent process that becomes its own process-group leader and launches a child
        // in that same group, mirroring `claude --resume` spawning a versioned child binary or a
        // wrapper script keeping the foreground process group.
        let pipe = Pipe()
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        // Its processes keep Claude Code's files in `<home>/.claude` (their own environment says so).
        parent.environment = ProcessInfo.processInfo.environment.filter { $0.key != "CLAUDE_CONFIG_DIR" }
        parent.arguments = [
            "-c",
            "import os, subprocess, sys; os.setpgid(0, 0); child = subprocess.Popen(['/bin/sleep', '30']); print(child.pid, flush=True); child.wait()"
        ]
        parent.standardOutput = pipe
        try parent.run()
        let parentPID = parent.processIdentifier
        defer {
            _ = kill(-parentPID, SIGKILL)
            _ = kill(parentPID, SIGKILL)
            parent.waitUntilExit()
        }

        var lineData = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            lineData.append(byte)
            if byte.first == UInt8(ascii: "\n") { break }
        }
        let childPIDString = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try XCTUnwrap(Int32(childPIDString), "Expected child PID from helper, got '\(childPIDString)'")
        XCTAssertNotEqual(childPID, parentPID)
        XCTAssertEqual(getpgid(childPID), parentPID)

        let childSessionID = "child-sess-11218"
        let projectDir = try XCTUnwrap(ClaudeAgentAdapter.projectDirectories(cwd: workspaceDir.path, homeDirectory: home).first)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let childTranscriptURL = projectDir.appendingPathComponent("\(childSessionID).jsonl")
        try #"{"type":"user","message":{"content":"hello from child"}}"#
            .write(to: childTranscriptURL, atomically: true, encoding: .utf8)

        let childReg = try JSONSerialization.data(withJSONObject: ["pid": childPID, "sessionId": childSessionID, "cwd": workspaceDir.path])
        try childReg.write(to: sessionsDir.appendingPathComponent("\(childPID).json"))
        // An unrelated registration for a nonexistent PID must be ignored.
        let staleReg = try JSONSerialization.data(withJSONObject: ["pid": 999_999, "sessionId": "stale", "cwd": workspaceDir.path])
        try staleReg.write(to: sessionsDir.appendingPathComponent("999999.json"))

        let adapter = ClaudeAgentAdapter(environment: [:])
        let located = try XCTUnwrap(adapter.locateSession(pid: 1, foregroundGroup: parentPID, homeDirectory: home))
        XCTAssertEqual(located.agent, .claude)
        XCTAssertEqual(located.sessionID, childSessionID)
        XCTAssertEqual(located.url.standardizedFileURL, childTranscriptURL.standardizedFileURL)

        // When the foreground group leader itself has a registration, it still takes precedence.
        let leaderSessionID = "leader-sess-9715"
        let leaderTranscriptURL = projectDir.appendingPathComponent("\(leaderSessionID).jsonl")
        try #"{"type":"user","message":{"content":"hello from leader"}}"#
            .write(to: leaderTranscriptURL, atomically: true, encoding: .utf8)
        let leaderReg = try JSONSerialization.data(withJSONObject: ["pid": parentPID, "sessionId": leaderSessionID, "cwd": workspaceDir.path])
        try leaderReg.write(to: sessionsDir.appendingPathComponent("\(parentPID).json"))

        let leaderLocated = try XCTUnwrap(adapter.locateSession(pid: 1, foregroundGroup: parentPID, homeDirectory: home))
        XCTAssertEqual(leaderLocated.sessionID, leaderSessionID)
        XCTAssertEqual(leaderLocated.url.standardizedFileURL, leaderTranscriptURL.standardizedFileURL)
    }

    func testCodexRolloutWalksNewestDateDirFirstAndLengthenedNegativeTTL() throws {
        XCTAssertGreaterThanOrEqual(CodexAgentAdapter.negativeRolloutCacheTTL, 10.0)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-rollout-newest-" + UUID().uuidString, isDirectory: true)
        let olderDay = root.appendingPathComponent("sessions/2025/01/02", isDirectory: true)
        let newerDay = root.appendingPathComponent("sessions/2026/11/21", isDirectory: true)
        try FileManager.default.createDirectory(at: olderDay, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newerDay, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            CodexAgentAdapter.clearRolloutCache()
        }
        CodexAgentAdapter.clearRolloutCache()

        let oldFile = olderDay.appendingPathComponent("rollout-2025-thread-shared.jsonl")
        let newFile = newerDay.appendingPathComponent("rollout-2026-thread-shared.jsonl")
        try "{}".write(to: oldFile, atomically: true, encoding: .utf8)
        try "{}".write(to: newFile, atomically: true, encoding: .utf8)

        let found = CodexAgentAdapter.rollout(threadID: "thread-shared", dataDirectory: root)
        XCTAssertEqual(found?.standardizedFileURL, newFile.standardizedFileURL, "Newest YYYY/MM/DD rollout directory must be scanned first")
    }

    func testCompileStaticRegexAndAllStaticRegexesCompile() {
        let rx = compileStaticRegex(#"^hello\s+(\w+)$"#, options: [.caseInsensitive])
        let sample = "Hello World"
        XCTAssertNotNil(rx.firstMatch(in: sample, range: NSRange(location: 0, length: (sample as NSString).length)))

        // Exercise every subsystem using compileStaticRegex so any bad pattern would fail fast here.
        _ = SecretRedaction.redactSecrets("DB_PASSWORD=placeholder")
        _ = AgentScreenCleaner.stripANSI("\u{1B}[31mred\u{1B}[0m")
        _ = AgentScreenCleaner.isShellAgentLaunchCommand("claude --model sonnet")
        _ = AgentScreenCleaner.cleanTerminalLines(from: "⏺ Done\n  Ran 2 commands\n⠋ Working (esc to interrupt)")
        _ = AgentViewportExtractor.extract(from: "Do you want to proceed? [Y/n]")
        XCTAssertEqual(FeishuInboundParser.messageText(#"{"text":"@_user_1 hello"}"#), "hello")
        for agent in CodingAgent.allCases {
            _ = agent.adapter.screenChrome
        }
    }

    func testConsolidatedShellQuoting() {
        XCTAssertEqual(AgentShellQuoting.singleQuoted("a'b"), "'a'\\''b'")
        XCTAssertEqual(CodingAgent.shellQuoted("line1\nline2"), "$'line1\\nline2'")
        XCTAssertEqual(CodingAgent.shellQuotedIfNeeded("gpt-6.1-sol"), "gpt-6.1-sol")
        XCTAssertEqual(CodingAgent.shellQuotedIfNeeded("claude-opus-5-5[1m]"), "'claude-opus-5-5[1m]'")
        XCTAssertEqual(CodingAgent.shellQuoteArgument("--model=claude opus"), "--model='claude opus'")
        XCTAssertEqual(AgentHookFileStore.shellQuote("/tmp/it's here"), "'/tmp/it'\\''s here'")
        XCTAssertEqual(CodingAgent.traex.descriptor.iconGlyphID, "trae")
    }

    func testTruncateInlineLaunchFilterAndTheRelaysViewport() throws {
        // 1. Streaming truncateInline matches multi-line trimming, internal spaces, exact boundaries, and huge inputs.
        XCTAssertEqual(AgentTextScan.truncateInline("   \n\t \r\n ", maxLength: 10), "")
        XCTAssertEqual(AgentTextScan.truncateInline("  hello  world \n\n  foo  ", maxLength: 40), "hello  world foo")
        XCTAssertEqual(AgentTextScan.truncateInline("abc   \n", maxLength: 3), "abc")
        XCTAssertEqual(AgentTextScan.truncateInline("abc   def", maxLength: 4), "abc…")
        XCTAssertEqual(AgentTextScan.truncateInline("ab c", maxLength: 1), "a…")
        XCTAssertEqual(AgentTextScan.truncateInline("a\r\nb", maxLength: 10), "a b")
        let huge = "  First line  \n" + String(repeating: "x", count: 100_000)
        XCTAssertEqual(AgentTextScan.truncateInline(huge, maxLength: 12), "First line …")

        // 2. UTF-8 pre-filter in isShellAgentLaunchCommand preserves launch matches and skips prose fast.
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("claude --model sonnet"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("~/repos ✔ agy --dangerously-skip-permissions"))
        XCTAssertTrue(AgentScreenCleaner.isShellAgentLaunchCommand("FOO=bar npx codex --full-auto"))
        XCTAssertFalse(AgentScreenCleaner.isShellAgentLaunchCommand("> claude --model sonnet"))
        XCTAssertFalse(AgentScreenCleaner.isShellAgentLaunchCommand("This is ordinary terminal output with no CLI launch"))

        // 3. What a relay hands over of the screen: its last lines, and the question it ends with.
        let viewport = try XCTUnwrap(AgentViewportExtractor.extract(
            from: "one\n\n\ntwo   \nEdit App.swift\nDo you want to proceed? [Y/n]\n\n", maxLines: 3
        ))
        XCTAssertEqual(viewport.viewportTail, "two\nEdit App.swift\nDo you want to proceed? [Y/n]")
        XCTAssertEqual(viewport.interactivePromptHint, "Do you want to proceed? [Y/n]")
        XCTAssertNil(AgentViewportExtractor.extract(from: "just an idle shell prompt")?.interactivePromptHint)
        XCTAssertNil(AgentViewportExtractor.extract(from: " \n\n"))
    }
}
