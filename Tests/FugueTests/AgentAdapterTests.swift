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
        XCTAssertEqual(FeishuLauncherAgent.suggestedPartner(forSourceAgentName: "Cursor", preferred: .cursor).agent, .claude)
    }

    func testIdentityKeyNamesAgentAndSession() {
        let location = AgentSessionLocation(agent: .agy, sessionID: "conv-1", url: URL(fileURLWithPath: "/tmp/x.jsonl"))
        XCTAssertEqual(location.identityKey, "agy:conv-1")
    }

    private func steps(_ objects: [[String: Any]]) -> [[String: Any]] { objects }

    func testAntigravitySummaryNarratesBeforeToolsAndLeavesTheEndToHooks() {
        let adapter = CodingAgent.agy.adapter
        let running = steps([
            ["type": "USER_INPUT", "content": "<USER_REQUEST>\n检查构建\n</USER_REQUEST>"],
            ["type": "PLANNER_RESPONSE", "content": "I will build first.", "tool_calls": [["name": "run_command", "args": ["CommandLine": "swift build"]]]]
        ])
        let mid = try? XCTUnwrap(adapter.summarizeLatestTurn(running, fileAgeSeconds: 1))
        XCTAssertEqual(mid?.userPrompt, "检查构建")
        XCTAssertEqual(mid?.narrationSteps, ["I will build first."])
        XCTAssertEqual(mid?.recentTools.first?.name, "Bash")
        XCTAssertEqual(mid?.recentTools.first?.detail, "swift build")
        XCTAssertEqual(mid?.turnState, .streaming, "waiting on a tool")
        XCTAssertEqual(adapter.summarizeLatestTurn(running, fileAgeSeconds: 30)?.turnState, .completed, "a quiet record settles")

        let done = running + [["type": "PLANNER_RESPONSE", "content": "Build passed."]]
        let summary = adapter.summarizeLatestTurn(done, fileAgeSeconds: 1)
        XCTAssertEqual(summary?.assistantMarkdown, "Build passed.")
        XCTAssertEqual(summary?.turnState, .undetermined, "agy marks no turn end; the Stop hook or the screen decides")

        let next = done + [["type": "USER_INPUT", "content": "<USER_REQUEST>\n下一个\n</USER_REQUEST>"]]
        let fresh = adapter.summarizeLatestTurn(next, fileAgeSeconds: 1)
        XCTAssertEqual(fresh?.userPrompt, "下一个")
        XCTAssertNil(fresh?.assistantMarkdown)
        XCTAssertEqual(fresh?.turnState, .streaming, "no reply yet")
    }

    func testCursorSummarySkipsReasoningAndRetries() {
        let adapter = CodingAgent.cursor.adapter
        let record: [[String: Any]] = [
            ["role": "user", "content": [["type": "text", "text": "<user_query>\nRun the tests\n</user_query>"]]],
            ["role": "assistant", "content": [["type": "text", "text": "Running them."], ["type": "tool-call", "toolName": "Shell", "args": ["command": "swift test"]]]],
            ["role": "assistant", "content": [["type": "text", "text": "All passed."]]],
            ["role": "user", "interruption": true],
            ["role": "assistant", "content": [["type": "text", "text": "All passed."]]]
        ]
        let summary = adapter.summarizeLatestTurn(record, fileAgeSeconds: 1)
        XCTAssertEqual(summary?.userPrompt, "Run the tests")
        XCTAssertEqual(summary?.narrationSteps, ["Running them."])
        XCTAssertEqual(summary?.recentTools.map(\.name), ["Shell"])
        XCTAssertEqual(summary?.assistantMarkdown, "All passed.", "a reply repeated after a retry counts once")
    }

    func testReaderReturnsLinesSummaryAndModificationDate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-read-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("session.jsonl")
        let lines = [
            #"{"type":"user","message":{"content":"Fix the bug"}}"#,
            #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Fixed."}]}}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let reading = try XCTUnwrap(AgentTranscriptTailReader().read(AgentSessionLocation(agent: .claude, sessionID: "s", url: url)))
        XCTAssertEqual(reading.lines, ["> Fix the bug", "", "  Fixed."])
        XCTAssertEqual(reading.summary?.assistantMarkdown, "Fixed.")
        XCTAssertEqual(reading.summary?.turnState, .completed)
        XCTAssertLessThan(abs(reading.modifiedAt.timeIntervalSinceNow), 60)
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

        // Drift bug #3: resume patterns recognize `agy --conversation` and `cursor-agent --resume`.
        XCTAssertTrue(CodingAgent.matchesResumedCommand("agy --conversation conv-123"))
        XCTAssertTrue(CodingAgent.matchesResumedCommand("cursor-agent --resume sess-456"))
        XCTAssertTrue(CodingAgent.matchesResumedCommand("agent --resume sess-456"))
        XCTAssertFalse(CodingAgent.matchesResumedCommand("the agent resumed the migration"))
        XCTAssertTrue(CodingAgent.matchesResumedCommand("claude --resume prev"))
        XCTAssertFalse(CodingAgent.matchesResumedCommand("agy --model gemini"))

        // Drift bug #4: displayName prefix matching includes cursor / cursor-agent.
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "cursor"), "Cursor")
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "cursor-agent"), "Cursor")
        XCTAssertEqual(CodingAgent.displayName(matchingPrefix: "antigravity"), "Antigravity")

        // Drift bug #5: shell launch token stripping includes `cursor-agent`.
        XCTAssertTrue(CodingAgent.allShellLaunchTokens.contains("cursor-agent"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("cursor-agent --model sonnet"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("~/repo $ cursor-agent"))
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

    func testAgentTranscriptTailReaderCapsPerTurnStepsAndRetainedBytes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tail-reader-cap-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("session.jsonl")
        var jsonl: [String] = [
            #"{"type":"user","message":{"content":"Turn 1 prompt"}}"#,
            #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Turn 1 answer"}]}}"#,
            #"{"type":"user","message":{"content":"Turn 2 prompt"}}"#
        ]
        for i in 0..<40 {
            let stopReason = (i == 39) ? "end_turn" : "tool_use"
            jsonl.append(#"{"type":"assistant","message":{"stop_reason":"\#(stopReason)","content":[{"type":"text","text":"Step \#(i)"}]}}"#)
        }
        try (jsonl.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let stepBoundedReader = AgentTranscriptTailReader(maxStepsPerTurn: 6, maxRetainedStepBytes: 256 * 1024)
        let reading = try XCTUnwrap(stepBoundedReader.read(AgentSessionLocation(agent: .claude, sessionID: "s1", url: url), maxTurns: 2))
        let cachedSteps = try XCTUnwrap(stepBoundedReader.cachedStepCount(for: url.path))
        XCTAssertLessThanOrEqual(cachedSteps, 12, "Each turn must retain at most maxStepsPerTurn steps")
        XCTAssertTrue(reading.lines.contains("> Turn 2 prompt"), "Turn user prompt must always be preserved")
        XCTAssertTrue(reading.lines.contains("  Step 39"), "Latest step must always be preserved")
        XCTAssertFalse(reading.lines.contains("  Step 1"), "Old intermediate steps beyond per-turn cap should be dropped")
        XCTAssertEqual(reading.summary?.userPrompt, "Turn 2 prompt")
        XCTAssertEqual(reading.summary?.assistantMarkdown, "Step 35\n\nStep 36\n\nStep 37\n\nStep 38\n\nStep 39")

        // Byte-budget cap drops bulky middle steps while keeping the user prompt and final step.
        let bigUrl = dir.appendingPathComponent("big-steps.jsonl")
        let bigPayload = String(repeating: "x", count: 800)
        var bigLines: [String] = [#"{"type":"user","message":{"content":"Keep my prompt"}}"#]
        for i in 0..<12 {
            bigLines.append(#"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(bigPayload)-item-\#(i)"}]}}"#)
        }
        bigLines.append(#"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Final concise reply"}]}}"#)
        try (bigLines.joined(separator: "\n") + "\n").write(to: bigUrl, atomically: true, encoding: .utf8)

        let byteBoundedReader = AgentTranscriptTailReader(maxStepsPerTurn: 64, maxRetainedStepBytes: 2048)
        let byteReading = try XCTUnwrap(byteBoundedReader.read(AgentSessionLocation(agent: .claude, sessionID: "s2", url: bigUrl), maxTurns: 2))
        let byteCachedCount = try XCTUnwrap(byteBoundedReader.cachedStepCount(for: bigUrl.path))
        XCTAssertLessThan(byteCachedCount, 8, "Byte budget must trim older bulky steps within a turn")
        XCTAssertTrue(byteReading.lines.contains("> Keep my prompt"))
        XCTAssertTrue(byteReading.lines.contains("  Final concise reply"))
    }

    func testAgentTranscriptTailReaderMergeStepsLinearTwoPointer() {
        let jsonlSteps: [[String: Any]] = [
            ["step_index": 10, "tag": "j10"],
            ["tag": "unindexed_between_10_and_20"],
            ["step_index": 20, "tag": "j20"],
            ["step_index": 30, "tag": "j30"]
        ]
        let dbErrors: [[String: Any]] = [
            ["step_index": 5, "tag": "below_min_ignored"],
            ["step_index": 20, "tag": "duplicate_ignored"],
            ["step_index": 25, "tag": "e25"],
            ["step_index": 15, "tag": "e15"],
            ["step_index": 40, "tag": "e40"]
        ]
        let merged = AgentTranscriptTailReader.mergeSteps(jsonlSteps: jsonlSteps, dbErrorSteps: dbErrors)
        let tags = merged.compactMap { $0["tag"] as? String }
        XCTAssertEqual(tags, ["j10", "unindexed_between_10_and_20", "e15", "j20", "e25", "j30", "e40"])

        // Large linear-time stress check (2,000 jsonl steps + 200 db error steps).
        let bigJsonl: [[String: Any]] = (0..<2_000).map { ["step_index": $0 * 2] }
        let bigErrors: [[String: Any]] = (0..<200).reversed().map { ["step_index": $0 * 20 + 1] }
        let start = Date()
        let bigMerged = AgentTranscriptTailReader.mergeSteps(jsonlSteps: bigJsonl, dbErrorSteps: bigErrors)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        XCTAssertEqual(bigMerged.count, 2_200)
        let indices = bigMerged.compactMap { $0["step_index"] as? Int }
        XCTAssertEqual(indices, indices.sorted())
    }

    func testAgentTranscriptTailReaderPreFilterAndMultiChunkScan() throws {
        // Pre-filter skips bulky ignored JSONL records and synthesizes lightweight markers without JSONSerialization.
        let claudeProgress = Data(#"{"type":"progress","data":{"blob":"huge"}}"#.utf8)
        if case .skip = AgentTranscriptTailReader.preFilterJSONLLine(claudeProgress, for: .claude) {} else {
            XCTFail("Claude progress line must be skipped by pre-filter")
        }
        let claudeToolResult = Data(#"{"type":"user","toolUseResult":{"stdout":"megabytes"},"message":{"content":[]}}"#.utf8)
        if case .synthetic(let obj) = AgentTranscriptTailReader.preFilterJSONLLine(claudeToolResult, for: .claude) {
            XCTAssertEqual(obj["type"] as? String, "user")
            XCTAssertEqual(obj["toolUseResult"] as? Bool, true)
        } else {
            XCTFail("Claude toolUseResult line should synthesize lightweight marker")
        }
        let claudeTurnDur = Data(#"{"type":"system","subtype":"turn_duration","durationMs":1200}"#.utf8)
        if case .synthetic(let obj) = AgentTranscriptTailReader.preFilterJSONLLine(claudeTurnDur, for: .claude) {
            XCTAssertEqual(obj["subtype"] as? String, "turn_duration")
        } else {
            XCTFail("Claude turn_duration line should synthesize lightweight marker")
        }
        let codexOutput = Data(#"{"type":"response_item","payload":{"type":"function_call_output","output":"huge"}}"#.utf8)
        if case .skip = AgentTranscriptTailReader.preFilterJSONLLine(codexOutput, for: .codex) {} else {
            XCTFail("Codex function_call_output must be skipped by pre-filter")
        }
        let codexStart = Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8)
        if case .synthetic = AgentTranscriptTailReader.preFilterJSONLLine(codexStart, for: .codex) {} else {
            XCTFail("Codex task_started should synthesize lightweight marker")
        }
        let agyGeneric = Data(#"{"type":"GENERIC","step_index":42,"content":"ignored"}"#.utf8)
        if case .synthetic(let obj) = AgentTranscriptTailReader.preFilterJSONLLine(agyGeneric, for: .agy) {
            XCTAssertEqual(obj["step_index"] as? Int, 42)
        } else {
            XCTFail("Antigravity non-rendered step with step_index should synthesize lightweight marker")
        }

        // Truncated or trailing-garbage JSON objects must fall through to `.parseJSON` (never synthesize).
        let truncatedCases: [(CodingAgent, String)] = [
            (.claude, #"{"type":"result""#),
            (.claude, #"{"type":"user","toolUseResult":true"#),
            (.claude, #"{"type":"result"} trailing"#),
            (.agy, #"{"step_index":42"#),
            (.codex, #"{"type":"event_msg","payload":{"type":"task_started"}"#),
            (.codex, #"{"type":"event_msg","payload":{"type":"task_started""#)
        ]
        for (agent, raw) in truncatedCases {
            if case .parseJSON = AgentTranscriptTailReader.preFilterJSONLLine(Data(raw.utf8), for: agent) {
                // expected
            } else {
                XCTFail("Truncated/malformed line \(raw) for \(agent) must fall back to .parseJSON")
            }
        }

        // `trimTurns` clamps non-positive `maxTurns` safely to 1 without trapping.
        var clampSteps: [[String: Any]] = [
            ["type": "user", "message": ["content": "First"]],
            ["type": "user", "message": ["content": "Second"]]
        ]
        XCTAssertTrue(AgentTranscriptTailReader.trimTurns(&clampSteps, adapter: CodingAgent.claude.adapter, maxTurns: 0))
        XCTAssertEqual(clampSteps.count, 1)

        // Multi-chunk (>512 KiB) file with bulky ignored progress records crossing chunk boundaries
        // plus a truncated malformed line that must be rejected rather than synthesized.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tail-reader-chunks-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("chunked.jsonl")
        let junk = String(repeating: "A", count: 80_000)
        var lines: [String] = [
            #"{"type":"user","message":{"content":"Chunked prompt"}}"#
        ]
        for _ in 0..<8 {
            lines.append(#"{"type":"progress","payload":"\#(junk)"}"#)
        }
        lines.append(#"{"type":"result""#)
        lines.append(#"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"After chunks"}]}}"#)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let reader = AgentTranscriptTailReader()
        let reading = try XCTUnwrap(reader.read(AgentSessionLocation(agent: .claude, sessionID: "chunks", url: url)))
        XCTAssertEqual(reading.lines, ["> Chunked prompt", "", "  After chunks"])
        XCTAssertEqual(reading.summary?.turnState, .completed)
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
        _ = FeishuStreamingCardBuilder.redactSecrets("DB_PASSWORD=placeholder")
        _ = FeishuStreamingCardBuilder.redactSensitiveAuditPatterns("test@example.com 13812345678", aggressive: true)
        _ = FeishuTerminalOutputSegmenter.stripANSI("\u{1B}[31mred\u{1B}[0m")
        _ = FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("claude --model sonnet")
        _ = FeishuViewportExtractor.detectLikelyWorking(in: ["⠋ Working (esc to interrupt)"])
        _ = FeishuOutputClassifier.classifyNormalizedLines(["⏺ Done", "  Ran 2 commands"])
        _ = FeishuInboundParser.stripCardMarkup("<text_tag color='blue'>tag</text_tag><font color='grey'>hi</font>")
        _ = FeishuInboundParser.extractEmbeddedFuguePaneID(from: "block:11111111-2222-3333-4444-555555555555")
        _ = FeishuInboundParser.stripMentionPlaceholders("@_user_1 hello")
        _ = AgentModelCatalog.parseAntigravity("gemini-4-pro (High) (default)")
        _ = AgentModelCatalog.parseCursor("auto - Auto (default)")
        for agent in CodingAgent.allCases {
            _ = agent.adapter.screenChrome
        }
    }

    func testConsolidatedShellQuotingAndNeutralAgentTypes() {
        XCTAssertEqual(AgentShellQuoting.singleQuoted("a'b"), "'a'\\''b'")
        XCTAssertEqual(CodingAgent.shellQuoted("line1\nline2"), "$'line1\\nline2'")
        XCTAssertEqual(CodingAgent.shellQuotedIfNeeded("gpt-6.1-sol"), "gpt-6.1-sol")
        XCTAssertEqual(CodingAgent.shellQuotedIfNeeded("claude-opus-5-5[1m]"), "'claude-opus-5-5[1m]'")
        XCTAssertEqual(CodingAgent.shellQuoteArgument("--model=claude opus"), "--model='claude opus'")
        XCTAssertEqual(AgentHookFileStore.shellQuote("/tmp/it's here"), "'/tmp/it'\\''s here'")

        // Neutral CodingAgents types match their Feishu compatibility shims identically.
        XCTAssertTrue(AgentTrackATranscript.self == FeishuTrackATranscript.self)
        XCTAssertTrue(AgentTrackBViewport.self == FeishuTrackBViewport.self)
        XCTAssertTrue(AgentTranscriptExtractor.self == FeishuTranscriptExtractor.self)
        XCTAssertTrue(AgentModelCatalog.self == FeishuAgentModelCatalog.self)
        XCTAssertTrue(AgentClassificationResult.self == FeishuClassificationResult.self)
        XCTAssertEqual(CodingAgent.traex.descriptor.iconGlyphID, "trae")
    }

    func testWave3FastTruncateThinkingSummaryLaunchFilterAndActivityClassifier() throws {
        // 1. Streaming truncateInline matches multi-line trimming, internal spaces, exact boundaries, and huge inputs.
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("   \n\t \r\n ", maxLength: 10), "")
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("  hello  world \n\n  foo  ", maxLength: 40), "hello  world foo")
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("abc   \n", maxLength: 3), "abc")
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("abc   def", maxLength: 4), "abc…")
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("ab c", maxLength: 1), "a…")
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline("a\r\nb", maxLength: 10), "a b")
        let huge = "  First line  \n" + String(repeating: "x", count: 100_000)
        XCTAssertEqual(AgentTranscriptExtractor.truncateInline(huge, maxLength: 12), "First line …")

        // 2. Backwards last-paragraph thinkingSummary handles CRLF, trailing blanks, and odd backticks.
        XCTAssertNil(AntigravityTranscriptRenderer.thinkingSummary(from: "   \r\n\n  "))
        let thinking = "Early paragraph\nstill early\r\n\r\nFinal `code` line 1\r\nline 2 `unclosed\n\n  "
        XCTAssertEqual(
            AntigravityTranscriptRenderer.thinkingSummary(from: thinking, maxLength: 80),
            "Final `code` line 1 line 2 unclosed"
        )

        // 3. UTF-8 pre-filter in isShellAgentLaunchCommand preserves launch matches and skips prose fast.
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("claude --model sonnet"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("~/repos ✔ agy --dangerously-skip-permissions"))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("FOO=bar npx codex --full-auto"))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("> claude --model sonnet"))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.isShellAgentLaunchCommand("This is ordinary terminal output with no CLI launch"))

        // 4. Lightweight classifyActivity detects prompts, working markers, spinners, and ignores ASCII-art banners.
        XCTAssertTrue(FeishuViewportExtractor.classifyActivity(from: ["Do you want to proceed? [Y/n]"]).hasInteractivePrompt)
        XCTAssertTrue(FeishuViewportExtractor.classifyActivity(from: ["Running tests (ctrl+c to interrupt)"]).isLikelyWorking)
        XCTAssertTrue(FeishuViewportExtractor.classifyActivity(from: ["✻ Thinking…"]).isLikelyWorking)
        XCTAssertTrue(FeishuViewportExtractor.classifyActivity(from: ["⠋ Building target"]).isLikelyWorking)
        XCTAssertFalse(FeishuViewportExtractor.classifyActivity(from: ["⣿⣷⣯⣟ Banner logo"]).isLikelyWorking)
        XCTAssertEqual(FeishuViewportExtractor.classifyActivity(from: ["just an idle shell prompt"]).isLikelyWorking, false)

        // 5. AgentTranscriptTailReader.trimToRecent evicts oldest cached sessions cleanly.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave3-trim-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = AgentTranscriptTailReader(maxCachedSessions: 8)
        for i in 0..<4 {
            let file = dir.appendingPathComponent("s\(i).jsonl")
            try #"{"type":"user","message":{"content":"Hi \#(i)"}}"#.appending("\n").write(to: file, atomically: true, encoding: .utf8)
            _ = reader.read(AgentSessionLocation(agent: .claude, sessionID: "s\(i)", url: file), includeSummary: false)
        }
        XCTAssertEqual(reader.cachedSessionCount, 4)
        reader.trimToRecent(maxCount: 2)
        XCTAssertEqual(reader.cachedSessionCount, 2)
    }

    func testAntigravityLongTurnGenericStepsDoNotEvictRenderedPlannerResponses() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-long-turn-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("transcript_full.jsonl")
        var jsonl: [String] = [
            #"{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nImplement four features\n</USER_REQUEST>"}"#
        ]
        var stepIdx = 1
        for i in 0..<140 {
            jsonl.append(#"{"step_index":\#(stepIdx),"type":"PLANNER_RESPONSE","thinking":"Working on milestone \#(i)","tool_calls":[{"name":"run_command","args":{"CommandLine":"echo step-\#(i)"}}]}"#)
            stepIdx += 1
            // Interleave 3 non-rendered tool-result / system steps per planner response (560+ total lines).
            jsonl.append(#"{"step_index":\#(stepIdx),"type":"GENERIC","content":"tool output \#(i)"}"#)
            stepIdx += 1
            jsonl.append(#"{"step_index":\#(stepIdx),"type":"GENERIC","content":"extra output \#(i)"}"#)
            stepIdx += 1
            if i % 4 == 0 {
                jsonl.append(#"{"step_index":\#(stepIdx),"type":"SYSTEM_MESSAGE","content":"system reminder \#(i)"}"#)
                stepIdx += 1
            }
        }
        jsonl.append(#"{"step_index":\#(stepIdx),"type":"PLANNER_RESPONSE","content":"All four MRs have been submitted."}"#)
        try (jsonl.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let reader = AgentTranscriptTailReader()
        let location = AgentSessionLocation(agent: .agy, sessionID: "conv-long", url: url)
        let reading = try XCTUnwrap(reader.read(location, maxTurns: 4, includeSummary: true, includeThinking: true))

        XCTAssertTrue(reading.lines.contains("> Implement four features"))
        XCTAssertTrue(reading.lines.contains("  💭 Working on milestone 0"), "Early planner responses must not be evicted by non-rendered GENERIC steps")
        XCTAssertTrue(reading.lines.contains("  💭 Working on milestone 70"))
        XCTAssertTrue(reading.lines.contains("  All four MRs have been submitted."))
        XCTAssertEqual(reading.summary?.assistantMarkdown, "All four MRs have been submitted.")
        let cachedSteps = try XCTUnwrap(reader.cachedStepCount(for: url.path))
        XCTAssertLessThanOrEqual(cachedSteps, 150, "Non-rendered GENERIC/SYSTEM_MESSAGE placeholders must not bloat cached step count")

        // Claude historical toolUseResult markers also must not consume step budget while a trailing one still signals streaming.
        let claudeURL = dir.appendingPathComponent("claude-long.jsonl")
        var claudeLines: [String] = [
            #"{"type":"user","message":{"content":"Long Claude turn"}}"#
        ]
        for i in 0..<80 {
            claudeLines.append(#"{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","input":{"command":"echo \#(i)"}}]}}"#)
            claudeLines.append(#"{"type":"user","toolUseResult":{"stdout":"ok"},"message":{"content":[]}}"#)
        }
        try (claudeLines.joined(separator: "\n") + "\n").write(to: claudeURL, atomically: true, encoding: .utf8)

        let claudeReader = AgentTranscriptTailReader(maxStepsPerTurn: 90, maxRetainedStepBytes: 256 * 1024)
        let claudeLoc = AgentSessionLocation(agent: .claude, sessionID: "claude-long", url: claudeURL)
        let claudeReading = try XCTUnwrap(claudeReader.read(claudeLoc, maxTurns: 2, includeSummary: true))
        XCTAssertTrue(claudeReading.lines.contains("● Bash(echo 0)"), "Historical toolUseResult rows must not crowd out earlier tool calls")
        XCTAssertEqual(claudeReading.summary?.turnState, .streaming, "Trailing toolUseResult must still keep turn streaming")
    }

    func testAgentSessionTitleResolutionAcrossAdapters() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-title-adapters-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Claude Code: `custom-title` beats `ai-title` beats `summary`, including head fallback on >64 KB files.
        let claudeFile = root.appendingPathComponent("claude-1.jsonl")
        let claudeContent = [
            #"{"type":"summary","summary":"Summary title"}"#,
            #"{"type":"ai-title","aiTitle":"AI generated title"}"#,
            #"{"type":"custom-title","customTitle":"Renamed Feishu Session"}"#
        ].joined(separator: "\n") + "\n"
        try claudeContent.write(to: claudeFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentRegistry.sessionTitle(for: AgentSessionLocation(agent: .claude, sessionID: "claude-1", url: claudeFile)),
            "Renamed Feishu Session"
        )

        let claudeAIOnly = root.appendingPathComponent("claude-2.jsonl")
        try (#"{"type":"summary","summary":"Old summary"}"# + "\n" + #"{"type":"ai-title","aiTitle":"Auto AI title"}"# + "\n")
            .write(to: claudeAIOnly, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentRegistry.sessionTitle(for: AgentSessionLocation(agent: .claude, sessionID: "claude-2", url: claudeAIOnly)),
            "Auto AI title"
        )

        let claudeLarge = root.appendingPathComponent("claude-large.jsonl")
        let padding = String(repeating: #"{"type":"assistant","message":{"content":[{"type":"text","text":"0123456789abcdef"}]}}"# + "\n", count: 1000)
        try (#"{"type":"summary","summary":"Leading summary beyond tail"}"# + "\n" + padding)
            .write(to: claudeLarge, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentRegistry.sessionTitle(for: AgentSessionLocation(agent: .claude, sessionID: "claude-large", url: claudeLarge)),
            "Leading summary beyond tail"
        )

        // 2. Codex / TRAE: resolves thread title from `<data>/state_5.sqlite` via rollout URL.
        let codexRoot = root.appendingPathComponent("codex-data", isDirectory: true)
        let codexSessionsDir = codexRoot.appendingPathComponent("sessions/2026/11/26", isDirectory: true)
        try FileManager.default.createDirectory(at: codexSessionsDir, withIntermediateDirectories: true)
        let codexThreadID = "0196a3f2-1111-2222-3333-444455556666"
        let codexRollout = codexSessionsDir.appendingPathComponent("rollout-2026-11-26-\(codexThreadID).jsonl")
        try "{}\n".write(to: codexRollout, atomically: true, encoding: .utf8)
        try createSQLiteDB(
            at: codexRoot.appendingPathComponent("state_5.sqlite"),
            statements: [
                "CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT);",
                "INSERT INTO threads (id, name, title, first_user_message) VALUES ('\(codexThreadID)', 'Codex Thread Title', 'Fallback Title', 'First prompt');"
            ]
        )
        XCTAssertEqual(
            AgentRegistry.sessionTitle(for: AgentSessionLocation(agent: .codex, sessionID: codexThreadID, url: codexRollout)),
            "Codex Thread Title"
        )

        // 3. Antigravity: resolves title from `<data>/conversation_summaries.db` via brain transcript URL.
        let agyRoot = root.appendingPathComponent("agy-data", isDirectory: true)
        let agyConvID = "7c2c60ec-dc8f-4a58-ba97-e2c2e4bb379b"
        let agyLogs = agyRoot.appendingPathComponent("brain/\(agyConvID)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyLogs, withIntermediateDirectories: true)
        let agyTranscript = agyLogs.appendingPathComponent("transcript_full.jsonl")
        try "{}\n".write(to: agyTranscript, atomically: true, encoding: .utf8)
        try createSQLiteDB(
            at: agyRoot.appendingPathComponent("conversation_summaries.db"),
            statements: [
                "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, parent_conversation_id TEXT);",
                "INSERT INTO conversation_summaries (conversation_id, title, preview, parent_conversation_id) VALUES ('\(agyConvID)', 'Antigravity Session Title', 'Preview text', '');"
            ]
        )
        XCTAssertEqual(
            AgentRegistry.sessionTitle(for: AgentSessionLocation(agent: .agy, sessionID: agyConvID, url: agyTranscript)),
            "Antigravity Session Title"
        )
    }

    func testAntigravitySummarizeLatestTurnResetsUsageOnNewUserInput() throws {
        let adapter = AntigravityAgentAdapter()
        let stepsWithTurn5WithoutUsage: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n第四轮\n</USER_REQUEST>"],
            [
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "content": "第四轮回答。",
                "model": "gemini-4-neon-high",
                "input_tokens": 47_000,
                "output_tokens": 250
            ],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n第五轮\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "content": "第五轮回答。"]
        ]
        let summaryNoUsage = try XCTUnwrap(adapter.summarizeLatestTurn(stepsWithTurn5WithoutUsage, fileAgeSeconds: 1.0))
        XCTAssertEqual(summaryNoUsage.userPrompt, "第五轮")
        XCTAssertEqual(summaryNoUsage.assistantMarkdown, "第五轮回答。")
        XCTAssertNil(summaryNoUsage.usage, "Turn 5 without usage must not inherit Turn 4's model/inputTokens")

        var stepsWithTurn5Usage = stepsWithTurn5WithoutUsage
        stepsWithTurn5Usage.append([
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "content": "第五轮补充。",
            "model": "gemini-4-neon-high",
            "input_tokens": 1_800,
            "output_tokens": 90
        ])
        let summaryWithUsage = try XCTUnwrap(adapter.summarizeLatestTurn(stepsWithTurn5Usage, fileAgeSeconds: 1.0))
        XCTAssertEqual(summaryWithUsage.usage?.model, "gemini-4-neon-high")
        XCTAssertEqual(summaryWithUsage.usage?.inputTokens, 1_800)
        XCTAssertEqual(summaryWithUsage.usage?.outputTokens, 90)
    }

    private func createSQLiteDB(at url: URL, statements: [String]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in statements {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, "SQL failed: \(sql)")
        }
    }
}
