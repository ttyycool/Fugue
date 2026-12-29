import AppKit
import CTerminal
import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

private final class MockRelayFeishuMessaging: FeishuBridgeMessaging, @unchecked Sendable {
    var postedCards: [(data: Data, receiveID: String, receiveType: String)] = []
    var repliedCards: [(rootID: String, data: Data)] = []
    var patchedCards: [(messageID: String, data: Data)] = []
    var repliedTexts: [(rootID: String, text: String)] = []
    var nextMessageID = "om_root_relay_1"
    var nextReplyID = "om_reply_relay_1"

    func validateCredentials(preferences: FeishuBridgePreferences) async throws {}

    func postCard(
        cardData: Data,
        preferences: FeishuBridgePreferences,
        receiveIDOverride: String?,
        receiveIDTypeOverride: String?
    ) async throws -> String {
        let rID = receiveIDOverride ?? preferences.trimmedTargetID
        let rType = receiveIDTypeOverride ?? preferences.effectiveReceiveIDType.rawValue
        postedCards.append((cardData, rID, rType))
        return "om_root_relay_\(postedCards.count)"
    }

    func replyCardInThread(
        rootMessageID: String,
        cardData: Data,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        repliedCards.append((rootID: rootMessageID, data: cardData))
        return "om_reply_relay_\(repliedCards.count)"
    }

    func patchCard(
        messageID: String,
        cardData: Data,
        preferences: FeishuBridgePreferences
    ) async throws {
        patchedCards.append((messageID, cardData))
    }

    func replyText(
        rootMessageID: String,
        text: String,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        repliedTexts.append((rootMessageID, text))
        return "om_text_1"
    }
}

@MainActor
final class AgentRelayTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        for suite in suites {
            UserDefaults.standard.removeTestSuite(named: suite)
        }
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = TestDefaults.name("fugue-agent-relay-tests-\(UUID().uuidString)")
        suites.append(name)
        return try XCTUnwrap(TestDefaults.suite(name))
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    func testPreferencesPersistenceAndPartnerSuggestion() throws {
        let defaults = try makeDefaults()
        var prefs = AgentRelayPreferences.load(defaults)
        XCTAssertEqual(prefs.defaultTarget, .codex)
        XCTAssertEqual(prefs.defaultDisposition, .splitRight)
        XCTAssertEqual(prefs.defaultRole, .continueTask)

        prefs.defaultTarget = .claude
        prefs.defaultDisposition = .newTab
        prefs.defaultRole = .implementPlan
        prefs.includeGitContext = false
        prefs.save(defaults)

        let reloaded = AgentRelayPreferences.load(defaults)
        XCTAssertEqual(reloaded, prefs)

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.agentRelayPreferences, prefs)

        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        pane.title = "claude"
        // Since source pane is already running claude, suggestedTarget automatically flips to codex
        XCTAssertEqual(AgentRelayHarness.suggestedTarget(for: pane, preferred: .claude), .codex)
        pane.title = "codex"
        XCTAssertEqual(AgentRelayHarness.suggestedTarget(for: pane, preferred: .claude), .claude)
    }

    /// Settings saved while Fugue still relayed to OpenCode or Pi: the target is the default one
    /// again, the rest stays as set.
    func testPreferencesWithATargetNoLongerSupportedKeepTheOtherSettings() throws {
        let defaults = try makeDefaults()
        for target in ["opencode", "pi"] {
            let saved = """
            {"format":"fugue-agent-relay-v1","defaultTarget":"\(target)","defaultDisposition":"newTab","defaultRole":"implementPlan",
             "includeGitContext":false,"includeViewport":true,"autoSyncFeishuOnRelay":false}
            """
            defaults.set(Data(saved.utf8), forKey: AgentRelayPreferences.defaultsKey)
            let prefs = AgentRelayPreferences.load(defaults)
            XCTAssertEqual(prefs, AgentRelayPreferences(defaultTarget: .codex, defaultDisposition: .newTab, defaultRole: .implementPlan,
                                                        includeGitContext: false, autoSyncFeishuOnRelay: false), target)
        }
    }

    func testRelayPacketBuilderWritesMarkdownAndFormatsKickoffPrompt() throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let pane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        pane.title = "claude"
        pane.cwd = tempDir.path
        let terminalBytes = Array("build error: missing return in Sources/Foo.swift:42\r\n".utf8)
        tc_terminal_write(pane.engine, terminalBytes, terminalBytes.count)

        let packet = AgentRelayBuilder.buildPacket(
            from: pane,
            in: model,
            target: .codex,
            disposition: .splitRight,
            role: .implementPlan,
            customInstruction: "Implement the parser and add unit tests"
        )

        let savedPath = try XCTUnwrap(packet.savedFilePath)
        XCTAssertTrue(savedPath.hasSuffix(".fugue/relay/latest.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath))
        let gitignorePath = tempDir.appendingPathComponent(".fugue/.gitignore").path
        XCTAssertEqual(try String(contentsOfFile: gitignorePath, encoding: .utf8), "*\n")
        let archiveRel = try XCTUnwrap(packet.savedArchiveRelativePath)
        XCTAssertTrue(archiveRel.hasPrefix(".fugue/relay/handoff-"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(archiveRel).path))

        let markdown = try String(contentsOfFile: savedPath, encoding: .utf8)
        XCTAssertTrue(markdown.contains("# Fugue Multi-Agent Relay Packet"))
        XCTAssertTrue(markdown.contains("Claude Code"))
        XCTAssertTrue(markdown.contains("Codex"))
        XCTAssertTrue(markdown.contains("Implement Plan (`Plan → Code`)"))
        XCTAssertTrue(markdown.contains("Implement the parser and add unit tests"))
        XCTAssertTrue(markdown.contains("missing return in Sources/Foo.swift:42"))

        let kickoff = packet.buildKickoffPrompt()
        XCTAssertTrue(kickoff.contains(".fugue/relay/latest.md"))
        XCTAssertTrue(kickoff.contains("Plan → Code"))
        XCTAssertTrue(kickoff.contains("Implement the parser and add unit tests"))

        let shellCmd = packet.buildShellLaunchCommand()
        XCTAssertTrue(shellCmd.hasPrefix("codex -- '"), shellCmd)

        XCTAssertEqual(AgentRelayHarness.parse("traex"), .traex)
        XCTAssertEqual(AgentRelayHarness.parse("trae-cli"), .traex)
        XCTAssertEqual(AgentRelayHarness.parse("trae"), .traex)
        XCTAssertEqual(AgentRelayHarness.traex.label, "TRAE")
        XCTAssertEqual(AgentRelayHarness.traex.executable, "traex")

        let traexPacket = AgentRelayPacket(
            workspaceName: "project",
            sourcePaneID: pane.id,
            sourceBlockID: "block-2",
            sourceTitle: "claude",
            sourceProgram: "claude",
            cwd: tempDir.path,
            targetHarness: .traex,
            disposition: .splitRight,
            role: .implementPlan,
            customInstruction: "Fix edge case"
        )
        XCTAssertTrue(traexPacket.buildShellLaunchCommand().hasPrefix("traex -- '"))
    }

    func testPerformAgentRelaySplitRightNewTabAndSiblingPane() throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let sourcePane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        sourcePane.title = "claude"
        sourcePane.cwd = tempDir.path

        // 1. Split Right relay
        let splitOutcome = try XCTUnwrap(model.performAgentRelay(
            from: sourcePane.id,
            to: .codex,
            disposition: .splitRight,
            role: .implementPlan,
            customInstruction: "Write the implementation"
        ))
        XCTAssertEqual(model.tabs.count, 1)
        XCTAssertEqual(model.currentTab?.paneIDs.count, 2)
        XCTAssertNotEqual(splitOutcome.targetPane.id, sourcePane.id)
        XCTAssertEqual(splitOutcome.targetPane.label, "Codex · Plan → Code")
        XCTAssertEqual(model.agentRelayHistory.count, 1)
        XCTAssertEqual(model.agentRelayHistory.first?.targetHarness, .codex)

        // 2. Sibling Pane relay (reuses the sibling pane in the same tab without opening a 3rd pane)
        let siblingOutcome = try XCTUnwrap(model.performAgentRelay(
            from: splitOutcome.targetPane.id,
            to: .claude,
            disposition: .siblingPane,
            role: .reviewAndTest,
            customInstruction: "Review the diff"
        ))
        XCTAssertEqual(model.currentTab?.paneIDs.count, 2, "Sibling relay reuses the existing sibling pane")
        XCTAssertEqual(siblingOutcome.targetPane.id, sourcePane.id)
        XCTAssertEqual(model.agentRelayHistory.count, 2)

        // 3. New Tab relay
        let tabOutcome = try XCTUnwrap(model.performAgentRelay(
            from: sourcePane.id,
            to: .cursor,
            disposition: .newTab,
            role: .debugFailure,
            customInstruction: "Check test failure"
        ))
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(tabOutcome.targetPane.label, "Cursor · Debug → Fix")
        XCTAssertEqual(model.agentRelayHistory.count, 3)
    }

    func testAgentRelayPaletteSubpageOpensAndExecutesOnReturn() throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        _ = model.newTab(cwd: tempDir.path, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); model.closeAll() }

        let deadline = Date().addingTimeInterval(3)
        while (model.paletteSearchField?.window !== window || model.focusedPane == nil) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        let sourcePane = try XCTUnwrap(model.focusedPane)
        sourcePane.title = "claude"
        sourcePane.cwd = tempDir.path

        model.openAgentRelayPalette(for: sourcePane.id)
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .agentRelay(sourcePane.id))
        XCTAssertEqual(model.paletteSubpage?.chip, "Relay to Agent")
        XCTAssertEqual(model.paletteSubpage?.placeholder, "Add handoff note or filter agents…")

        let editorDeadline = Date().addingTimeInterval(3)
        while model.paletteSearchField?.currentEditor() == nil && Date() < editorDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let editor = try XCTUnwrap(model.paletteSearchField?.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("codex please finish the remaining tests", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        editor.doCommand(by: NSSelectorFromString("insertNewline:"))
        let relayDeadline = Date().addingTimeInterval(3)
        while model.agentRelayHistory.isEmpty && Date() < relayDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.agentRelayHistory.count, 1)
        XCTAssertEqual(model.agentRelayHistory.first?.targetHarness, .codex)
        XCTAssertEqual(model.agentRelayHistory.first?.customInstruction, "please finish the remaining tests")
    }

    @MainActor
    func testLocalAgentRelayAutoBindsPartnerTopicAndRoutesTopicReplies() async throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let sourcePane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: .testAgent()))
        sourcePane.title = "claude"
        sourcePane.cwd = tempDir.path
        try await waitForProcess(in: sourcePane)

        let messaging = MockRelayFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            modelsProvider: { [model] }
        )
        var deliveredPrompts: [(UUID, String)] = []
        coordinator.textDeliveryObserver = { id, text, _ in deliveredPrompts.append((id, text)) }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_group",
            receiveIDType: .chatID,
            domain: .feishu,
            autoBindAgentPanes: true,
            ownerOpenID: "ou_user_1"
        ))

        // 1. Bind source pane (`claude`) to its Feishu topic
        let synced = try await coordinator.syncPaneInternal(pane: sourcePane, in: model, force: true, allowCreateTopic: true)
        XCTAssertNotNil(synced)

        // 2. Relay from Fugue (`claude` -> `codex`) and run streaming tick -> partner pane auto-binds its own Feishu topic
        let outcome = try XCTUnwrap(model.performAgentRelay(
            from: sourcePane.id,
            to: .codex,
            disposition: .newTab,
            role: .implementPlan,
            customInstruction: "implement the API"
        ))
        XCTAssertEqual(model.agentRelayHistory.count, 1)
        let relayRecord = try XCTUnwrap(model.agentRelayHistory.first)
        XCTAssertEqual(relayRecord.targetHarness, .codex)
        XCTAssertEqual(relayRecord.customInstruction, "implement the API")

        // The partner tab is labelled after its agent at once, but a label is not an agent: the tab
        // gets its topic when the relayed agent runs there, seen here through its status hook
        // ("done", which the shell's prompts in this tab do not clear).
        try await waitForProcess(in: outcome.targetPane)
        await coordinator.tickStreamingLoop()
        XCTAssertNil(coordinator.boundTopics[outcome.targetPane.id])
        outcome.targetPane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 2, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
        )
        await coordinator.tickStreamingLoop()
        let partnerBinding = try XCTUnwrap(coordinator.boundTopics[outcome.targetPane.id])
        XCTAssertEqual(partnerBinding.agentName, "Codex")

        // 3. Replying inside the partner topic delivers the follow-up prompt directly to the relayed `codex` pane
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_partner_reply_1",
            messageID: "om_user_reply_1",
            rootID: partnerBinding.rootMessageID,
            parentID: partnerBinding.streamingMessageID,
            chatID: "oc_group",
            chatType: "group",
            senderOpenID: "ou_user_1",
            text: "Add unit tests for the new endpoint"
        )))
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].0, outcome.targetPane.id)
        XCTAssertEqual(deliveredPrompts[0].1, "Add unit tests for the new endpoint")
    }

    func testReturnFindingsToPartnerAndParallelAgentComparison() throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let sourcePane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        sourcePane.title = "claude"
        sourcePane.cwd = tempDir.path

        // 1. Relay from Claude -> Codex
        let relayOutcome = try XCTUnwrap(model.performAgentRelay(
            from: sourcePane.id,
            to: .codex,
            disposition: .splitRight,
            role: .reviewAndTest,
            customInstruction: "Verify edge cases"
        ))
        let reviewerPane = relayOutcome.targetPane
        let partnerLookup = try XCTUnwrap(model.relayPartnerPane(for: reviewerPane.id))
        XCTAssertEqual(partnerLookup.partner.id, sourcePane.id)
        XCTAssertTrue(partnerLookup.isReturnToSource)

        // 2. Return review findings from Reviewer (Codex) back to Partner (Claude)
        let returned = try XCTUnwrap(model.returnRelayFindingsToPartner(
            from: reviewerPane.id,
            customInstruction: "All 12 tests pass; please clean up the unused helper."
        ))
        XCTAssertEqual(returned.targetPane.id, sourcePane.id)
        XCTAssertEqual(model.agentRelayHistory.first?.sourcePaneID, reviewerPane.id)
        XCTAssertEqual(model.agentRelayHistory.first?.targetPaneID, sourcePane.id)

        // 3. Parallel Side-by-Side Comparison
        let compareTabPane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))
        compareTabPane.title = "zsh"
        compareTabPane.cwd = tempDir.path

        let compared = try XCTUnwrap(model.performParallelAgentComparison(
            from: compareTabPane.id,
            primary: .claude,
            secondary: .codex,
            role: .implementPlan,
            customInstruction: "Compare both implementations"
        ))
        XCTAssertNotEqual(compared.first.targetPane.id, compared.second.targetPane.id)
        XCTAssertEqual(compared.first.packet.targetHarness, .claude)
        XCTAssertEqual(compared.second.packet.targetHarness, .codex)
        XCTAssertNotEqual(
            compared.first.packet.preferredRelativePacketPath,
            compared.second.packet.preferredRelativePacketPath,
            "Parallel relays must reference distinct immutable archive files to avoid latest.md race"
        )
        let firstArchive = try XCTUnwrap(compared.first.packet.preferredRelativePacketPath)
        let secondArchive = try XCTUnwrap(compared.second.packet.preferredRelativePacketPath)
        let firstMarkdown = try String(contentsOf: tempDir.appendingPathComponent(firstArchive), encoding: .utf8)
        let secondMarkdown = try String(contentsOf: tempDir.appendingPathComponent(secondArchive), encoding: .utf8)
        XCTAssertTrue(firstMarkdown.contains("**To Agent**: Claude Code"))
        XCTAssertTrue(secondMarkdown.contains("**To Agent**: Codex"))

        // 4. Verify Simplified Chinese dynamic format strings for Relay UI
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }
        XCTAssertEqual(L(format: "Relay to %@ in Split Pane", "Codex"), "在分屏中接力至 Codex")
        XCTAssertEqual(L(format: "Return Findings to %@", "claude"), "将结论回传至 claude")
    }

    private func runGitCommand(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }

    func testBuildPacketAsyncRunsOffMainAndCapturesParallelGitContext() async throws {
        let defaults = try makeDefaults()
        let repoDir = try makeTempDir()
        try runGitCommand(["init", "-b", "feature/relay-async"], in: repoDir)
        try runGitCommand(["config", "user.email", "test@fugue.local"], in: repoDir)
        try runGitCommand(["config", "user.name", "Fugue Test"], in: repoDir)
        let trackedFile = repoDir.appendingPathComponent("hello.txt")
        try "initial line\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        try runGitCommand(["add", "hello.txt"], in: repoDir)
        try runGitCommand(["commit", "-m", "initial"], in: repoDir)
        try "initial line\nmodified line\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        try "untracked\n".write(to: repoDir.appendingPathComponent("extra.txt"), atomically: true, encoding: .utf8)

        let model = WorkspaceModel(cwd: repoDir.path, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: repoDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        pane.title = "claude"
        pane.cwd = repoDir.path
        let terminalBytes = Array("async relay diagnostic line\r\n".utf8)
        tc_terminal_write(pane.engine, terminalBytes, terminalBytes.count)

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            var ranOffMain = false
            var callCount = 0
            func record(offMain: Bool) {
                lock.lock(); defer { lock.unlock() }
                ranOffMain = offMain
                callCount += 1
            }
        }
        let flag = FlagBox()
        AgentRelayBuilder.testCaptureContextHook.set { snapshot in
            flag.record(offMain: !Thread.isMainThread)
            let trackB = snapshot.rawViewportCapture.flatMap { FeishuViewportExtractor.extract(from: $0, maxLines: 22) }
            let gitCtx = AgentRelayGitContext.capture(in: snapshot.cwd)
            return AgentRelayCapturedContext(trackA: nil, trackB: trackB, gitContext: gitCtx)
        }
        defer { AgentRelayBuilder.testCaptureContextHook.set(nil) }

        let packet = await AgentRelayBuilder.buildPacketAsync(
            from: pane,
            in: model,
            target: .codex,
            disposition: .splitRight,
            role: .reviewAndTest,
            customInstruction: "Verify async relay packet"
        )

        XCTAssertTrue(flag.ranOffMain, "buildPacketAsync must run context capture off the main thread")
        XCTAssertEqual(flag.callCount, 1)
        let gitContext = try XCTUnwrap(packet.gitContext)
        XCTAssertEqual(gitContext.branch, "feature/relay-async")
        XCTAssertTrue(gitContext.statusShort.contains("hello.txt"))
        XCTAssertTrue(gitContext.statusShort.contains("extra.txt"))
        XCTAssertTrue(gitContext.diffStat.contains("hello.txt"))

        let savedPath = try XCTUnwrap(packet.savedFilePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath))
        let markdown = try String(contentsOfFile: savedPath, encoding: .utf8)
        XCTAssertTrue(markdown.contains("feature/relay-async"))
        XCTAssertTrue(markdown.contains("async relay diagnostic line"))
        XCTAssertTrue(markdown.contains("Verify async relay packet"))
    }

    func testPerformParallelAgentComparisonAsyncReusesSingleContextCapture() async throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let sourcePane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        sourcePane.title = "zsh"
        sourcePane.cwd = tempDir.path

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            var allOffMain = true
            func record(offMain: Bool) {
                lock.lock(); defer { lock.unlock() }
                count += 1
                allOffMain = allOffMain && offMain
            }
        }
        let counter = CounterBox()
        AgentRelayBuilder.testCaptureContextHook.set { _ in
            counter.record(offMain: !Thread.isMainThread)
            return AgentRelayCapturedContext(
                trackA: nil,
                trackB: FeishuTrackBViewport(viewportTail: "shared viewport line"),
                gitContext: AgentRelayGitContext(branch: "main", statusShort: "M Foo.swift", diffStat: "Foo.swift | 2 +-")
            )
        }
        defer { AgentRelayBuilder.testCaptureContextHook.set(nil) }

        let rawCompared = await model.performParallelAgentComparisonAsync(
            from: sourcePane.id,
            primary: .claude,
            secondary: .codex,
            role: .implementPlan,
            customInstruction: "Compare async implementations"
        )
        let compared = try XCTUnwrap(rawCompared)

        XCTAssertEqual(counter.count, 1, "performParallelAgentComparisonAsync must capture git/Track-A/Track-B only ONCE across both target panes")
        XCTAssertTrue(counter.allOffMain)
        XCTAssertNotEqual(compared.first.targetPane.id, compared.second.targetPane.id)
        XCTAssertEqual(compared.first.packet.targetHarness, .claude)
        XCTAssertEqual(compared.second.packet.targetHarness, .codex)
        XCTAssertEqual(compared.first.packet.gitContext?.branch, "main")
        XCTAssertEqual(compared.second.packet.gitContext?.branch, "main")
        XCTAssertNotEqual(
            compared.first.packet.preferredRelativePacketPath,
            compared.second.packet.preferredRelativePacketPath,
            "Parallel async relays must still write distinct immutable archive files"
        )
        let firstArchive = try XCTUnwrap(compared.first.packet.preferredRelativePacketPath)
        let secondArchive = try XCTUnwrap(compared.second.packet.preferredRelativePacketPath)
        let firstMd = try String(contentsOf: tempDir.appendingPathComponent(firstArchive), encoding: .utf8)
        let secondMd = try String(contentsOf: tempDir.appendingPathComponent(secondArchive), encoding: .utf8)
        XCTAssertTrue(firstMd.contains("**To Agent**: Claude Code"))
        XCTAssertTrue(secondMd.contains("**To Agent**: Codex"))
        XCTAssertTrue(firstMd.contains("shared viewport line"))
        XCTAssertTrue(secondMd.contains("shared viewport line"))
    }

    func testAsyncRelayMethodsGuardClosedPaneAndClosedModelAfterAwait() async throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        // Keep an anchor tab open so closing `pane1` closes only the source pane while `model` remains open.
        _ = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        let pane1 = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        pane1.title = "claude"
        pane1.cwd = tempDir.path

        // Deterministic gate: signal when off-main capture begins, close pane1 on @MainActor, then release capture.
        let enteredCapture = DispatchSemaphore(value: 0)
        let releaseCapture = DispatchSemaphore(value: 0)
        AgentRelayBuilder.testCaptureContextHook.set { _ in
            enteredCapture.signal()
            _ = releaseCapture.wait(timeout: .now() + 3)
            return AgentRelayCapturedContext(trackA: nil, trackB: nil, gitContext: nil)
        }
        defer {
            releaseCapture.signal()
            AgentRelayBuilder.testCaptureContextHook.set(nil)
        }

        let relayTask = Task { @MainActor in
            await model.performAgentRelayAsync(
                from: pane1.id,
                to: .codex,
                disposition: .splitRight,
                role: .continueTask,
                customInstruction: "Should abort when closed"
            )
        }

        // Wait via DispatchQueue + continuation (not blocking main) until off-main capture is in-flight, then close pane1 on @MainActor.
        let entered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredCapture.wait(timeout: .now() + 3) == .success)
            }
        }
        XCTAssertTrue(entered, "Off-main capture hook should have started")
        model.closePane(pane1.id)
        XCTAssertFalse(model.isClosed, "Anchor tab should keep model open so this specifically exercises !sourcePane.isClosed")
        XCTAssertTrue(pane1.isClosed)
        releaseCapture.signal()

        let outcome = await relayTask.value
        XCTAssertNil(outcome, "performAgentRelayAsync must abort cleanly when sourcePane closes while awaiting packet build")
        XCTAssertTrue(model.agentRelayHistory.isEmpty, "Aborted relay must not append history")

        // Verify copyAgentRelayPacketAsync also guards closed model after await.
        let model2 = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        defer { model2.closeAll() }
        let pane2 = try XCTUnwrap(model2.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        pane2.title = "claude"
        pane2.cwd = tempDir.path

        let enteredCopy = DispatchSemaphore(value: 0)
        let releaseCopy = DispatchSemaphore(value: 0)
        AgentRelayBuilder.testCaptureContextHook.set { _ in
            enteredCopy.signal()
            _ = releaseCopy.wait(timeout: .now() + 3)
            return AgentRelayCapturedContext(trackA: nil, trackB: nil, gitContext: nil)
        }
        defer { releaseCopy.signal() }

        let copyTask = Task { @MainActor in
            await model2.copyAgentRelayPacketAsync(from: pane2.id, target: .codex, role: .continueTask)
        }
        let copyEntered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredCopy.wait(timeout: .now() + 3) == .success)
            }
        }
        XCTAssertTrue(copyEntered)
        model2.closeAll()
        releaseCopy.signal()

        let copiedPacket = await copyTask.value
        XCTAssertNil(copiedPacket, "copyAgentRelayPacketAsync must abort cleanly when model closes while awaiting packet build")
    }

    func testReturnRelayFindingsToPartnerAsyncAbortsWhenSameTabPartnerClosesMidAwait() async throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let partnerPane = try XCTUnwrap(model.newTab(
            cwd: tempDir.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        partnerPane.title = "claude"
        partnerPane.cwd = tempDir.path

        // Establish a same-tab relay partner (`partnerPane` -> `reviewerPane`) plus an unrelated sibling pane.
        let initialRelay = try XCTUnwrap(model.performAgentRelay(
            from: partnerPane.id,
            to: .codex,
            disposition: .splitRight,
            role: .reviewAndTest,
            customInstruction: "Initial handoff"
        ))
        let reviewerPane = initialRelay.targetPane
        let unrelatedSibling = try XCTUnwrap(model.split(.down, pane: reviewerPane.id, cwd: tempDir.path, focus: false))
        let initialHistoryCount = model.agentRelayHistory.count
        let initialTabCount = model.tabs.count
        XCTAssertTrue(model.siblingPanes(for: reviewerPane.id).contains { $0.id == partnerPane.id })

        let enteredCapture = DispatchSemaphore(value: 0)
        let releaseCapture = DispatchSemaphore(value: 0)
        AgentRelayBuilder.testCaptureContextHook.set { _ in
            enteredCapture.signal()
            _ = releaseCapture.wait(timeout: .now() + 3)
            return AgentRelayCapturedContext(trackA: nil, trackB: nil, gitContext: nil)
        }
        defer {
            releaseCapture.signal()
            AgentRelayBuilder.testCaptureContextHook.set(nil)
        }

        let returnTask = Task { @MainActor in
            await model.returnRelayFindingsToPartnerAsync(
                from: reviewerPane.id,
                customInstruction: "Should abort when partner closes"
            )
        }
        let entered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredCapture.wait(timeout: .now() + 3) == .success)
            }
        }
        XCTAssertTrue(entered)

        // Close the partner pane mid-await while an unrelated sibling remains in the same tab.
        model.closePane(partnerPane.id)
        XCTAssertTrue(partnerPane.isClosed)
        XCTAssertFalse(reviewerPane.isClosed)
        XCTAssertFalse(unrelatedSibling.isClosed)
        releaseCapture.signal()

        let returned = await returnTask.value
        XCTAssertNil(returned, "returnRelayFindingsToPartnerAsync must abort cleanly instead of falling back to an unrelated sibling or new split when same-tab partner closes mid-await")
        XCTAssertEqual(model.agentRelayHistory.count, initialHistoryCount)
        XCTAssertEqual(model.tabs.count, initialTabCount)
        XCTAssertEqual(model.currentTab?.paneIDs.count, 2, "Must not spawn a replacement split pane")
    }

    @MainActor
    func testAgentRelayToRunningAgentWrapsSingleLineKickoffPromptInBracketedPasteWhenMode2004Enabled() throws {
        let defaults = try makeDefaults()
        let tempDir = try makeTempDir()
        let model = WorkspaceModel(cwd: tempDir.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close(); model.closeAll() }

        let sourcePane = try XCTUnwrap(model.newTab(cwd: tempDir.path, command: .testAgent()))
        sourcePane.title = "claude"
        sourcePane.cwd = tempDir.path

        let targetPane = try XCTUnwrap(model.split(.right, pane: sourcePane.id, cwd: tempDir.path, focus: false))
        targetPane.title = "codex"
        targetPane.cwd = tempDir.path
        targetPane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 2, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
        )
        let enable2004 = Array("\u{1b}[?2004h".utf8)
        tc_terminal_write(targetPane.engine, enable2004, enable2004.count)

        var sentPayloads: [Data] = []
        let token = targetPane.addInputObserver { data, _ in
            sentPayloads.append(data)
        }
        defer { targetPane.removeInputObserver(token) }

        let outcome = try XCTUnwrap(model.performAgentRelay(
            from: sourcePane.id,
            to: .codex,
            disposition: .siblingPane,
            role: .reviewAndTest,
            customInstruction: "review the single-line paste fix"
        ))
        XCTAssertEqual(outcome.targetPane.id, targetPane.id)
        let expectedPrompt = outcome.packet.buildKickoffPrompt(relativeFilePath: outcome.packet.preferredRelativePacketPath)
        XCTAssertFalse(expectedPrompt.contains("\n"))
        let firstSent = try XCTUnwrap(sentPayloads.first)
        XCTAssertEqual(
            firstSent,
            Data("\u{1b}[200~\(expectedPrompt)\u{1b}[201~".utf8),
            "Agent relay kickoff prompt to a running DEC-2004 agent pane must use bracketed paste so Enter is not swallowed"
        )
    }
}
