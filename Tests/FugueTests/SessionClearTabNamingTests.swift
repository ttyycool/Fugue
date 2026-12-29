import AppKit
import Foundation
import FugueCodingAgents
import FugueControlProtocol
import SwiftUI
import XCTest
@testable import Fugue

final class SessionClearTabNamingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "fugue-clear-tab-naming-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    private func builtCLIBinaryURL() -> URL? {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let direct = bundleDir.appendingPathComponent("FugueCLI")
        return FileManager.default.isExecutableFile(atPath: direct.path) ? direct : nil
    }

    func testPlaceholderFormattingRecognitionAndLengthLimit() {
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue"), "new · Fugue")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue", agent: .claude), "new · Fugue · Claude")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue", agent: .codex), "new · Fugue · Codex")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue", agent: .agy), "new · Fugue · Antigravity")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue", agent: .traex), "new · Fugue · TRAE")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "Fugue", agent: .cursor), "new · Fugue · Cursor")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "  My Project \n ", agent: .claude), "new · My Project · Claude")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "   ", agent: .claude), "new · Claude")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "   "), "new")
        XCTAssertEqual(SessionClearTabNaming.placeholderLabel(workspaceName: "a\u{0007}b", agent: .codex), "new · ab · Codex")

        let overlong = String(repeating: "x", count: 160)
        let formatted = SessionClearTabNaming.placeholderLabel(workspaceName: overlong)
        XCTAssertTrue(formatted.hasPrefix("new · "))
        XCTAssertLessThanOrEqual(formatted.unicodeScalars.count, 128)

        let formattedWithAgent = SessionClearTabNaming.placeholderLabel(workspaceName: overlong, agent: .claude)
        XCTAssertTrue(formattedWithAgent.hasPrefix("new · "))
        XCTAssertTrue(formattedWithAgent.hasSuffix(" · Claude"), "Overlong workspace truncation must preserve agent suffix: \(formattedWithAgent)")
        XCTAssertLessThanOrEqual(formattedWithAgent.unicodeScalars.count, 128)

        XCTAssertEqual(SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "new · Agent · Claude"), .claude)
        XCTAssertEqual(SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "new · Agent · Codex"), .codex)
        XCTAssertEqual(SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "new · Agent · Antigravity"), .agy)
        XCTAssertNil(SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "new · Codex"))
        XCTAssertNil(SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "fix-login-bug"))

        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("new · Fugue"))
        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("new · Fugue · Claude"))
        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("NEW · Fugue · Codex"))
        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("new"))
        XCTAssertFalse(SessionClearTabNaming.isPlaceholderLabel(nil))
        XCTAssertFalse(SessionClearTabNaming.isPlaceholderLabel(""))
        XCTAssertFalse(SessionClearTabNaming.isPlaceholderLabel("new-feature"))
        XCTAssertFalse(SessionClearTabNaming.isPlaceholderLabel("fix-login-bug"))

        // Custom templates, aliases, empty-segment cleanup, and recognition.
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(
                workspaceName: "Agent",
                agent: .claude,
                cwd: "/Users/me/Fugue",
                template: "[{{agent}}] {{group}}"
            ),
            "[Claude] Agent"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(
                workspaceName: "Agent",
                agent: nil,
                cwd: "/Users/me/Fugue",
                template: "[{{agent}}] {{group}}"
            ),
            "Agent"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(
                workspaceName: "Agent",
                agent: nil,
                template: "{{group}} ({{agent}})"
            ),
            "Agent"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(
                workspaceName: "Agent",
                agent: .agy,
                cwd: "/Users/me/Fugue",
                template: "🆕 {{ Session }} / {{AGENT}} / {{dir}}"
            ),
            "🆕 Agent / Antigravity / Fugue"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(
                workspaceName: "Agent",
                agent: .codex,
                cwd: "/Users/me/Fugue",
                template: "{{workspace}} · {{cwd}}"
            ),
            "Agent · Fugue"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(workspaceName: "Agent", agent: nil, template: "{{agent}}"),
            "new"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(workspaceName: "Agent", agent: .claude, template: "   "),
            "new · Agent · Claude"
        )
        XCTAssertEqual(
            SessionClearTabNaming.placeholderLabel(workspaceName: "Agent", agent: .claude, template: "待命 {{unknown}}"),
            "待命 {{unknown}}"
        )

        XCTAssertEqual(
            SessionClearTabNaming.extractAgent(fromPlaceholderLabel: "[Codex] Agent", template: "[{{agent}}] {{group}}"),
            .codex
        )
        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("[Claude] Agent", template: "[{{agent}}] {{group}}"))
        XCTAssertTrue(SessionClearTabNaming.isPlaceholderLabel("🆕 Agent", template: "🆕 {{group}} · {{agent}}"))
        XCTAssertFalse(SessionClearTabNaming.isPlaceholderLabel("fix-login-bug", template: "[{{agent}}] {{group}}"))
        XCTAssertFalse(
            SessionClearTabNaming.isPlaceholderLabel("fix-login-bug", template: "{{group}}"),
            "Unanchored pure-variable template must not falsely match arbitrary tab labels"
        )
    }

    func testPreferenceDefaultsOffPersistsAndSyncsAcrossWindows() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        XCTAssertFalse(SessionClearTabNamingPreference.isEnabled(defaults))

        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer {
            first.closeAll()
            second.closeAll()
        }

        XCTAssertFalse(first.resetTabNameOnSessionClear)
        XCTAssertFalse(second.resetTabNameOnSessionClear)

        first.resetTabNameOnSessionClear = true
        XCTAssertTrue(SessionClearTabNamingPreference.isEnabled(defaults))
        waitUntil("second workspace observes resetTabNameOnSessionClear = true") {
            second.resetTabNameOnSessionClear
        }

        SessionClearTabNamingPreference.setEnabled(false, defaults: defaults)
        waitUntil("both workspaces observe direct preference disable") {
            !first.resetTabNameOnSessionClear && !second.resetTabNameOnSessionClear
        }

        // Template defaults to `new · {{group}} · {{agent}}`, syncs across windows, preserves blank raw edits,
        // and refreshes active clear placeholders live across workspaces.
        XCTAssertEqual(first.sessionClearTabNameTemplate, SessionClearTabNamingPreference.defaultTemplate)
        XCTAssertEqual(second.sessionClearTabNameTemplate, SessionClearTabNamingPreference.defaultTemplate)

        _ = try first.setWorkspaceName("Work")
        let claudePane = try XCTUnwrap(first.newTab(cwd: "/tmp/Fugue", label: "old-a"))
        claudePane.cwd = "/tmp/Fugue"
        let claudeTabID = try XCTUnwrap(first.currentTab?.id)
        let codexPane = try XCTUnwrap(first.newTab(cwd: "/tmp/Fugue", label: "old-b"))
        codexPane.cwd = "/tmp/Fugue"
        let codexTabID = try XCTUnwrap(first.currentTab?.id)
        XCTAssertEqual(first.applySessionClearTabPlaceholder(forPaneID: claudePane.id, detectedAgent: .claude), "new · Work · Claude")
        XCTAssertEqual(first.applySessionClearTabPlaceholder(forPaneID: codexPane.id, detectedAgent: .codex), "new · Work · Codex")

        first.sessionClearTabNameTemplate = "[{{agent}}] {{group}} ({{dir}})"
        XCTAssertEqual(first.tabs.first(where: { $0.id == claudeTabID })?.label, "[Claude] Work (Fugue)")
        XCTAssertEqual(first.tabs.first(where: { $0.id == codexTabID })?.label, "[Codex] Work (Fugue)")
        waitUntil("second workspace observes updated template") {
            second.sessionClearTabNameTemplate == "[{{agent}}] {{group}} ({{dir}})"
        }

        // Clearing the field keeps rawTemplate empty (no snap-back while editing) while rendering falls back to default.
        first.sessionClearTabNameTemplate = ""
        XCTAssertEqual(first.sessionClearTabNameTemplate, "")
        XCTAssertEqual(SessionClearTabNamingPreference.effectiveTemplate(defaults), SessionClearTabNamingPreference.defaultTemplate)
        XCTAssertEqual(first.tabs.first(where: { $0.id == claudeTabID })?.label, "new · Work · Claude")
    }

    func testClearPlaceholderYieldsOnNewDynamicTitleAndTracksWorkspaceRenamesAndMoves() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        let source = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let destination = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer {
            source.closeAll()
            destination.closeAll()
        }
        _ = try source.setWorkspaceName("Fugue")
        _ = try destination.setWorkspaceName("Notes")

        let pane = try XCTUnwrap(source.newTab(cwd: "/tmp", label: "fix-login-bug"))
        let tabID = try XCTUnwrap(source.currentTab?.id)
        pane.title = "Fix login bug"

        // Apply clear placeholder.
        let applied = source.applySessionClearTabPlaceholder(forPaneID: pane.id, detectedAgent: .claude)
        XCTAssertEqual(applied, "new · Fugue · Claude")
        XCTAssertEqual(source.currentTab?.label, "new · Fugue · Claude")
        XCTAssertEqual(source.currentTab?.clearPlaceholder?.previousTabLabel, "fix-login-bug")

        // Stale pre-clear title re-emission must NOT prematurely yield the placeholder.
        pane.title = "Fix login bug"
        XCTAssertEqual(source.currentTab?.label, "new · Fugue · Claude")

        // Generic agent product names / shell names keep the placeholder active and record sawResetTitle.
        pane.title = "✳ Claude Code"
        XCTAssertEqual(source.currentTab?.label, "new · Fugue · Claude")
        XCTAssertEqual(source.currentTab?.clearPlaceholder?.sawResetTitle, true)

        pane.title = "zsh"
        XCTAssertEqual(source.currentTab?.label, "new · Fugue · Claude")

        // A second tab with a different agent keeps its own agent suffix when the workspace renames.
        let codexTabPane = try XCTUnwrap(source.newTab(cwd: "/tmp", label: "codex-task"))
        let codexTabID = try XCTUnwrap(source.currentTab?.id)
        XCTAssertEqual(
            source.applySessionClearTabPlaceholder(forPaneID: codexTabPane.id, detectedAgent: .codex),
            "new · Fugue · Codex"
        )

        // Renaming the workspace updates each active clear placeholder while preserving its agent.
        _ = try source.setWorkspaceName("Fugue-v2")
        XCTAssertEqual(source.tabs.first(where: { $0.id == tabID })?.label, "new · Fugue-v2 · Claude")
        XCTAssertEqual(source.tabs.first(where: { $0.id == codexTabID })?.label, "new · Fugue-v2 · Codex")

        // Moving the tab to another workspace updates the active clear placeholder to the destination name + agent.
        XCTAssertTrue(source.moveTab(tabID, to: destination))
        let movedTab = try XCTUnwrap(destination.tabs.first(where: { $0.id == tabID }))
        XCTAssertEqual(movedTab.label, "new · Notes · Claude")
        XCTAssertEqual(movedTab.clearPlaceholder?.label, "new · Notes · Claude")

        // A sibling split pane changing title must NOT yield the cleared pane's placeholder.
        destination.split(.right)
        let sibling = try XCTUnwrap(destination.focusedPane)
        XCTAssertNotEqual(sibling.id, pane.id)
        sibling.title = "tail -f server.log"
        XCTAssertEqual(destination.tabs.first(where: { $0.id == tabID })?.label, "new · Notes · Claude")

        // Once the cleared pane emits a genuine non-generic title (even matching the old title
        // after seeing a generic reset title), the placeholder automatically yields back to dynamic titles.
        pane.title = "Fix login bug"
        XCTAssertNil(destination.tabs.first(where: { $0.id == tabID })?.label)
        XCTAssertNil(destination.tabs.first(where: { $0.id == tabID })?.clearPlaceholder)

        // Applying placeholder again then explicitly renaming clears placeholder tracking.
        _ = destination.applySessionClearTabPlaceholder(forPaneID: pane.id, detectedAgent: .codex)
        XCTAssertEqual(destination.tabs.first(where: { $0.id == tabID })?.label, "new · Notes · Codex")
        _ = try destination.setTabLabel(tabID, label: "webhook-retry")
        XCTAssertEqual(destination.tabs.first(where: { $0.id == tabID })?.label, "webhook-retry")
        XCTAssertNil(destination.tabs.first(where: { $0.id == tabID })?.clearPlaceholder)
        pane.title = "Something else"
        XCTAssertEqual(destination.tabs.first(where: { $0.id == tabID })?.label, "webhook-retry")
    }

    func testSessionRestorePreservesClearPlaceholderYieldAcrossRestarts() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        let original = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { original.closeAll() }
        _ = try original.setWorkspaceName("Fugue")
        let clearedPane = try XCTUnwrap(original.newTab(cwd: "/tmp", label: "old-task"))
        _ = original.applySessionClearTabPlaceholder(forPaneID: clearedPane.id, detectedAgent: .codex)
        _ = original.newTab(cwd: "/tmp", label: "pinned-user-tab")

        let record = try XCTUnwrap(original.sessionRestoreRecord())
        XCTAssertEqual(record.tabs.count, 2)
        XCTAssertEqual(record.tabs[0].label, "new · Fugue · Codex")
        XCTAssertEqual(record.tabs[0].isClearPlaceholder, true)
        XCTAssertEqual(record.tabs[1].label, "pinned-user-tab")
        XCTAssertNil(record.tabs[1].isClearPlaceholder)

        // Round-trip encode/decode including legacy JSON without isClearPlaceholder.
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(SessionRestoreSnapshot.Session.self, from: encoded)
        XCTAssertEqual(decoded.tabs[0].isClearPlaceholder, true)
        XCTAssertNil(decoded.tabs[1].isClearPlaceholder)

        let restored = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { restored.closeAll() }
        XCTAssertEqual(restored.restore(decoded), 2)
        XCTAssertEqual(restored.tabs[0].label, "new · Fugue · Codex")
        XCTAssertEqual(restored.tabs[0].clearPlaceholder?.agent, .codex)
        XCTAssertEqual(restored.tabs[1].label, "pinned-user-tab")
        XCTAssertNil(restored.tabs[1].clearPlaceholder)

        // Renaming workspace after restore preserves the extracted agent tail.
        _ = try restored.setWorkspaceName("Fugue2")
        XCTAssertEqual(restored.tabs[0].label, "new · Fugue2 · Codex")

        let restoredClearedPane = try XCTUnwrap(restored.panes[restored.tabs[0].focused])
        restoredClearedPane.title = "Codex"
        XCTAssertEqual(restored.tabs[0].label, "new · Fugue2 · Codex", "Generic title keeps restored placeholder")
        restoredClearedPane.title = "Implement retry queue"
        XCTAssertNil(restored.tabs[0].label, "Real new session title yields restored placeholder")

        let restoredPinnedPane = try XCTUnwrap(restored.panes[restored.tabs[1].focused])
        restoredPinnedPane.title = "Something new"
        XCTAssertEqual(restored.tabs[1].label, "pinned-user-tab", "Explicit user label stays pinned")
    }

    func testSessionStartHookClearRespectsToggleAndReturnsUpdatedWindowLabelInCLI() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        _ = try model.setWorkspaceName("Fugue")
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]), label: "fix-login-bug"))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer { for w in delegate.windows.reversed() { w.close() } }

        let router = LocalControlRouter(delegate)

        // Switch OFF by default: SessionStart(clear) must not touch tab label.
        var hookReq = LocalControlRequest(op: "call", block: "block:" + pane.id.uuidString)
        hookReq.method = LocalControlAPI.terminalCreator + ".agent_hook"
        hookReq.args = [
            "block_id": .string("block:" + pane.id.uuidString),
            "agent": .string("claude"),
            "event": .string("SessionStart"),
            "source": .string("clear"),
            "session_id": .string("sid-off"),
        ]
        let offReply = try router.handle(hookReq)
        let offResult = try XCTUnwrap(offReply["result"] as? [String: Any])
        XCTAssertEqual(offResult["handled"] as? Bool, true)
        XCTAssertEqual(offResult["window_label"] as? String, "fix-login-bug")
        XCTAssertEqual(model.currentTab?.label, "fix-login-bug")

        // Naming instructions explicitly describe `new · ...` placeholders as replaceable.
        let instructions = ControlCLIParser.sessionNamingInstructions(enabled: true)
        XCTAssertTrue(instructions.contains("new · ..."), instructions)

        // Switch ON: end-to-end `fugue __internal session-start` with source=clear returns the fresh
        // `new · Fugue` label immediately in SessionStart stdout.
        model.resetTabNameOnSessionClear = true
        let cliURL = try XCTUnwrap(builtCLIBinaryURL(), "Expected FugueCLI next to test bundle")
        let sockDir = URL(fileURLWithPath: "/tmp/fugue-clear-cli-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("local.sock").path
        let server = try LocalControlServer(path: sockPath, delegate: delegate)
        defer { server.stop() }

        let proc = Process()
        proc.executableURL = cliURL
        proc.arguments = ["__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"]
        proc.environment = [
            "HOME": sockDir.path,
            "PATH": "/usr/bin:/bin",
            "FUGUE_SOCKET": sockPath,
            "FUGUE_PANE": pane.id.uuidString,
        ]
        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        try proc.run()
        stdinPipe.fileHandleForWriting.write(Data(#"{"source":"clear","session_id":"sid-on"}"#.utf8))
        try stdinPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(5)
        while proc.isRunning && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(proc.isRunning)
        XCTAssertEqual(proc.terminationStatus, 0)
        let stdout = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(model.currentTab?.label, "new · Fugue · Claude")
        XCTAssertTrue(stdout.contains("window_label: new · Fugue · Claude"), stdout)
    }

    @MainActor
    func testUnboundTabLocalPTYClearAndStartupSessionRotationUpdateTabName() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try model.setWorkspaceName("Fugue")
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", label: "old-task"))
        pane.title = "Codex"

        var currentScreen = "› Previous question\n• Previous answer\n• More output\n› /new"
        var currentSnapshot = TerminalViewportCursorSnapshot(
            viewportLines: ["› Previous question", "• Previous answer", "• More output", "› /new"],
            cursorRow: 3,
            cursorColumn: 6,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        var currentSessionKey: String? = "codex:sess-1"

        model.localTabClearMonitor.confirmationDelay = 0.01
        model.localTabClearMonitor.confirmationRetryDelay = 0.01
        model.localTabClearMonitor.sleepProvider = { _ in await Task.yield() }
        model.localTabClearMonitor.agentRunningProvider = { _ in true }
        model.localTabClearMonitor.terminalCaptureProvider = { _ in currentScreen }
        model.localTabClearMonitor.viewportSnapshotProvider = { _ in currentSnapshot }
        model.localTabClearMonitor.sessionIdentityProvider = { _ in currentSessionKey }

        // 1. Switch OFF: Signal 1 local `/new` does not rename the tab.
        model.localTabClearMonitor.handleLocalPaneInput(pane: pane, in: model, data: Data("\r".utf8), origin: .terminal)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(model.currentTab?.label, "old-task")

        // 2. Switch ON: Signal 1 local `/new` confirms and updates the tab label to `new · Fugue · Codex`.
        model.resetTabNameOnSessionClear = true
        model.localTabClearMonitor.handleLocalPaneInput(pane: pane, in: model, data: Data("\r".utf8), origin: .terminal)
        currentScreen = "OpenAI Codex\n› "
        currentSnapshot = TerminalViewportCursorSnapshot(
            viewportLines: ["OpenAI Codex", "› "],
            cursorRow: 1,
            cursorColumn: 2,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        currentSessionKey = "codex:sess-2"
        let deadline = Date().addingTimeInterval(2)
        while model.currentTab?.label != "new · Fugue · Codex" && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.currentTab?.label, "new · Fugue · Codex")

        // 3. Signal 2 startup session rotation on an unbound tab (e.g. Codex `/new` without Signal 1):
        let tabID = try XCTUnwrap(model.currentTab?.id)
        _ = try model.setTabLabel(tabID, label: "second-task")
        pane.lastObservedHookSessionKey = nil

        // First startup records the initial session key without resetting the tab label.
        _ = model.localTabClearMonitor.handleUnboundSessionStartHook(
            pane: pane,
            in: model,
            agent: "codex",
            source: "startup",
            sessionID: "sess-a"
        )
        XCTAssertEqual(pane.lastObservedHookSessionKey, "codex:sess-a")
        XCTAssertEqual(model.currentTab?.label, "second-task")

        // `resume` and `compact` never reset the tab label.
        _ = model.localTabClearMonitor.handleUnboundSessionStartHook(
            pane: pane,
            in: model,
            agent: "codex",
            source: "resume",
            sessionID: "sess-b"
        )
        XCTAssertEqual(pane.lastObservedHookSessionKey, "codex:sess-b")
        XCTAssertEqual(model.currentTab?.label, "second-task")

        // A new `startup` session ID rotates from `sess-b` -> `sess-c` and resets the tab label.
        currentSessionKey = "codex:sess-c"
        _ = model.localTabClearMonitor.handleUnboundSessionStartHook(
            pane: pane,
            in: model,
            agent: "codex",
            source: "startup",
            sessionID: "sess-c"
        )
        let rotateDeadline = Date().addingTimeInterval(2)
        while model.currentTab?.label != "new · Fugue · Codex" && Date() < rotateDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.currentTab?.label, "new · Fugue · Codex")
    }

    func testSettingsSearchLocalizationAndSwitchRendering() throws {
        let navigation = SettingsNavigation()
        navigation.query = "reset tab name"
        XCTAssertEqual(navigation.results.first?.id, "session-clear-tab-naming")
        XCTAssertEqual(navigation.results.first?.page, .integrations)

        navigation.query = "name tabs"
        XCTAssertEqual(navigation.results.first?.id, "session-naming", "Existing 'Let agents name tabs' query ranking stays intact")

        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Reset tab name on new session"), "切换新会话时重置标签页名称")
        XCTAssertEqual(L("Name template"), "名称模板")
        XCTAssertTrue(
            L("Renames the tab using the template below on /clear or /new")
                .contains("模板")
        )
        XCTAssertTrue(
            L("Variables: {{group}} (workspace), {{agent}} (Claude/Codex/…), {{dir}} (folder). Leave blank for default.")
                .contains("{{group}}")
        )
        navigation.query = "换新会话"
        XCTAssertEqual(navigation.results.first?.id, "session-clear-tab-naming")
        XCTAssertEqual(navigation.results.first?.page, .integrations)
        navigation.query = "模板"
        XCTAssertTrue(navigation.results.contains { $0.id == "session-clear-tab-naming" })
    }

    @MainActor
    func testClearPlaceholderDoesNotPrematurelyYieldToCodexSpinnerDirectoryTitlesOrClaudeSpinnerTicks() throws {
        // A folder below the real home: "~/Documents/projects/Fugue" below is then its title.
        let projectFolder = NSHomeDirectory() + "/Documents/projects/Fugue"
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: projectFolder, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try model.setWorkspaceName("Fugue dev")

        // 1. Live Codex scenario: Codex sets OSC title to `<braille-spinner> <cwd-basename>` and `<cwd-basename>`
        //    (e.g. "⠴ Fugue" -> "⠹ Fugue" -> "⠋ Fugue" -> "Fugue") during and after `/clear`.
        let codexPane = try XCTUnwrap(model.newTab(cwd: projectFolder, label: "codex-verify"))
        codexPane.cwd = projectFolder
        codexPane.title = "⠹ Fugue"

        let appliedCodex = model.applySessionClearTabPlaceholder(forPaneID: codexPane.id, detectedAgent: .codex)
        XCTAssertEqual(appliedCodex, "new · Fugue dev · Codex")
        XCTAssertEqual(model.currentTab?.label, "new · Fugue dev · Codex")

        for spinnerOrDirTitle in ["⠋ Fugue", "⠧ Fugue", "⠹ Fugue", "Fugue", "⠐ Fugue", "~/Documents/projects/Fugue"] {
            codexPane.title = spinnerOrDirTitle
            XCTAssertEqual(
                model.currentTab?.label,
                "new · Fugue dev · Codex",
                "Codex spinner/directory OSC title '\(spinnerOrDirTitle)' must NOT wipe out the clear placeholder"
            )
            XCTAssertNotNil(model.currentTab?.clearPlaceholder)
        }

        // Once Codex emits a genuine non-directory conversation title (even with a spinner prefix), placeholder yields.
        codexPane.title = "⠹ Fix Feishu paste bug"
        XCTAssertNil(model.currentTab?.label)
        XCTAssertNil(model.currentTab?.clearPlaceholder)

        // 2. Live Claude Code scenario: spinner tick on the stale pre-clear title ("✳ Old topic" -> "⠐ Old topic")
        //    must NOT prematurely yield the placeholder before Claude resets or names the new session.
        let claudePane = try XCTUnwrap(model.newTab(cwd: projectFolder, label: "old-task"))
        claudePane.cwd = projectFolder
        claudePane.title = "✳ Old topic"

        let appliedClaude = model.applySessionClearTabPlaceholder(forPaneID: claudePane.id, detectedAgent: .claude)
        XCTAssertEqual(appliedClaude, "new · Fugue dev · Claude")
        claudePane.title = "⠐ Old topic"
        XCTAssertEqual(model.currentTab?.label, "new · Fugue dev · Claude", "Spinner tick on stale pre-clear title must not prematurely yield")
        claudePane.title = "⠋ Claude Code"
        XCTAssertEqual(model.currentTab?.label, "new · Fugue dev · Claude")
        XCTAssertEqual(model.currentTab?.clearPlaceholder?.sawResetTitle, true)

        claudePane.title = "✳ Fresh session title"
        XCTAssertNil(model.currentTab?.label)
        XCTAssertNil(model.currentTab?.clearPlaceholder)
    }
}
